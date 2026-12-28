import Foundation
import SEP

/// What is to be done to the pixels of an image before anything else. The file stays as it is.
public struct Corrections: Equatable, Sendable {
    public enum Crop: Sendable { case none, dataSection, margins }

    /// Pixels to leave out at the sides.
    public struct Margins: Equatable, Sendable {
        public var left = 0, right = 0, bottom = 0, top = 0
        public init() {}
    }

    /// Whether they are applied, for the image to be compared with that without them.
    public var isOn = true
    public var crop = Crop.none
    public var margins = Margins()
    /// A dark, or a bias, and a flat, which take part once they are chosen.
    public var subtractsDark = false, dividesByFlat = false
    public var dark, flat: URL?
    public var subtractsBackground = false
    /// Side of the cells that the background is found in, in pixels.
    public var cell = 128
    public var smoothing = Smoothing.none

    public init() {}

    public var isEmpty: Bool { crop == .none && !subtractsBackground && !hasDark && !hasFlat && smoothing == .none }
    private var hasDark: Bool { subtractsDark && dark != nil }
    private var hasFlat: Bool { dividesByFlat && flat != nil }

    /// Differs when the values are at a quite different level.
    public var level: Int { !isOn ? 0 : subtractsBackground ? 2 : hasDark ? 1 : 0 }

    /// Without what makes no difference, for them to be compared.
    public var effective: Corrections {
        var result = Corrections()
        guard isOn else { return result }
        result.crop = crop
        if crop == .margins { result.margins = margins }
        if hasDark { (result.subtractsDark, result.dark) = (true, dark) }
        if hasFlat { (result.dividesByFlat, result.flat) = (true, flat) }
        result.subtractsBackground = subtractsBackground
        if subtractsBackground { result.cell = cell }
        result.smoothing = smoothing
        return result
    }

    /// Those to choose from. With more cells than this, filling the empty ones would take seconds.
    public static func cells(width: Int, height: Int) -> [Int] {
        [32, 64, 128, 256, 512, 1024].filter { $0 >= 512 || (width / $0 + 1) * (height / $0 + 1) <= 40_000 }
    }

    /// Those that DATASEC leaves out. Nil if there is none that fits the image.
    public static func dataMargins(of hdu: FITSHDU) -> Margins? {
        guard case .image(let axes, _) = hdu.content, let section = DataSection(hdu.header, axes: axes) else { return nil }
        var margins = Margins()
        (margins.left, margins.right) = (section.x.lowerBound, axes[0] - section.x.upperBound)
        (margins.bottom, margins.top) = (section.y.lowerBound, axes[1] - section.y.upperBound)
        return margins
    }
}

/// Corrections made ready for a plane of an image.
public struct ImageCorrection: Sendable {
    /// The pixels left, from 0. The others become undefined.
    public let x, y: Range<Int>
    var dark, flat: Placed?
    /// What the flat is divided by.
    var flatLevel: Float = 1
    var background: BackgroundMap?
    /// Taken off after the background.
    var stars: StarLayer? { didSet { if let stars { notes.append("subtracted \(stars.count) objects as fitted by the PSF") } } }
    /// Done last, and only by what reads the pixels, as it needs those around too.
    var smoothing = Smoothing.none
    /// What was done, for the history in the header of the file saved.
    private(set) var notes: [String] = []
    /// What seems to be wrong with the dark and with the flat.
    public internal(set) var darkProblem, flatProblem: String?

    /// A frame, and the pixel of the image that its first one is for.
    struct Placed: Sendable {
        let frame: CalibrationFrame
        let x, y: Int
    }

    /// For what is found and measured in the image, and not only shown.
    var plain: ImageCorrection {
        var result = self
        (result.stars, result.smoothing) = (nil, .none)
        return result
    }

    init(x: Range<Int>, y: Range<Int>) { (self.x, self.y) = (x, y) }

    /// To be called once everything is found.
    fileprivate mutating func describe(_ corrections: Corrections, axes: [Int]) {
        notes = []
        if (x, y) != (0..<axes[0], 0..<axes[1]) { notes.append("cropped to [\(x.lowerBound + 1):\(x.upperBound),\(y.lowerBound + 1):\(y.upperBound)]") }
        if dark != nil, let url = corrections.dark { notes.append("subtracted \(url.lastPathComponent)") }
        if flat != nil, let url = corrections.flat { notes.append("divided by \(url.lastPathComponent), over its median of \(flatLevel)") }
        if background != nil { notes.append("subtracted the background found by SEP-X in cells of \(corrections.cell) pixels") }
        switch smoothing {
        case .none: break
        case .gaussian(let sigma): notes.append("smoothed by a Gaussian with the sigma of \(sigma) pixels")
        case .blocks(let side): notes.append("averaged in squares of \(side) x \(side) pixels, each of them having the mean")
        }
    }

    /// What the pixel becomes before it is smoothed, and nil for one that is left out.
    func value(_ raw: Double, x column: Int, y row: Int) -> Double? {
        guard x.contains(column), y.contains(row) else { return nil }
        var value = raw
        withUnsafeMutablePointer(to: &value) { apply(to: UnsafeMutableBufferPointer(start: $0, count: 1), x: column, y: row, width: 1, height: 1) }
        return value
    }

    /// - Parameter pixels: Of a rectangle of the plane, by rows, in full resolution.
    func apply<T: BinaryFloatingPoint>(to pixels: UnsafeMutableBufferPointer<T>, x left: Int, y bottom: Int, width: Int, height: Int) {
        let kept = x.clamped(to: left..<(left + width))
        for row in 0..<height {
            let line = UnsafeMutableBufferPointer(rebasing: pixels[(row * width)..<((row + 1) * width)])
            guard y.contains(bottom + row), !kept.isEmpty else {
                line.update(repeating: .nan)
                continue
            }
            for i in 0..<(kept.lowerBound - left) { line[i] = .nan }
            for i in (kept.upperBound - left)..<width { line[i] = .nan }
            let part = UnsafeMutableBufferPointer(rebasing: line[(kept.lowerBound - left)..<(kept.upperBound - left)])
            if let dark {
                dark.frame.pixels.withUnsafeBufferPointer { pixels in
                    let first = (bottom + row - dark.y) * dark.frame.width + kept.lowerBound - dark.x
                    for i in 0..<part.count { part[i] -= T(pixels[first + i]) }
                }
            }
            if let flat {
                flat.frame.pixels.withUnsafeBufferPointer { pixels in
                    let first = (bottom + row - flat.y) * flat.frame.width + kept.lowerBound - flat.x, level = T(flatLevel)
                    // Nothing can be told where it has no light
                    for i in 0..<part.count { part[i] = pixels[first + i] > 0 ? part[i] * level / T(pixels[first + i]) : .nan }
                }
            }
            background?.subtract(from: part, x: kept.lowerBound, y: bottom + row)
            stars?.subtract(from: part, x: kept.lowerBound, y: bottom + row)
        }
    }
}

/// The background of a plane, at points close enough for it to be straight between them.
struct BackgroundMap: Sendable {
    /// What it was found from. Farther pixels have the same as the nearest ones there.
    let x, y: Range<Int>
    /// Pixels between the points, and the position of the first one from the corner of the area.
    let step, first: Float
    let width, height: Int
    let values: [Float]

    private func place(_ position: Int, in range: Range<Int>, count: Int) -> (index: Int, fraction: Float) {
        guard count > 1 else { return (0, 0) }
        let at = (Float(min(max(position, range.lowerBound), range.upperBound - 1) - range.lowerBound) + 0.5 - first) / step
        let index = min(max(Int(at), 0), count - 2)
        return (index, at - Float(index))
    }

    func subtract<T: BinaryFloatingPoint>(from line: UnsafeMutableBufferPointer<T>, x left: Int, y row: Int) {
        let (j, up) = place(row, in: y, count: height), next = min(j + 1, height - 1)
        values.withUnsafeBufferPointer { values in
            for i in 0..<line.count {
                let (k, along) = place(left + i, in: x, count: width), after = min(k + 1, width - 1)
                let low = values[j * width + k] + along * (values[j * width + after] - values[j * width + k])
                let high = values[next * width + k] + along * (values[next * width + after] - values[next * width + k])
                line[i] -= T(low + up * (high - low))
            }
        }
    }
}

extension FITSFile {
    /// Pixels to find the background from. Larger images are averaged for it, and past the second one only some rows are read.
    private static let backgroundPixels = 20_000_000, backgroundBudget = 200_000_000

    /// Nil if there is nothing to correct.
    public func correction(_ corrections: Corrections, of hdu: FITSHDU, plane: Int) throws -> ImageCorrection? {
        let wanted = corrections.effective
        guard !wanted.isEmpty, case .image(let axes, _) = hdu.content, axes.count >= 2 else { return nil }
        let section = DataSection(hdu.header, axes: axes)
        var x = 0..<axes[0], y = 0..<axes[1]
        switch wanted.crop {
        case .none: break
        case .dataSection: if let section { (x, y) = (section.x, section.y) }
        case .margins:
            let margins = wanted.margins, sides = [margins.left, margins.right, margins.bottom, margins.top]
            guard sides.allSatisfy({ $0 >= 0 && $0 < max(axes[0], axes[1]) }), margins.left + margins.right < axes[0], margins.bottom + margins.top < axes[1] else {
                throw FITSError("The margins to crop leave nothing of the image")
            }
            (x, y) = (margins.left..<(axes[0] - margins.right), margins.bottom..<(axes[1] - margins.top))
        }
        // Frames may be of the whole image, or trimmed already
        var places = [(x: 0..<axes[0], y: 0..<axes[1]), (x: x, y: y)]
        if let section { places.append((section.x, section.y)) }
        func place(_ url: URL?, _ title: String) throws -> ImageCorrection.Placed? {
            guard let url else { return nil }
            do {
                let frame = try CalibrationFrame.read(url, for: hdu, plane: plane, sizes: places.map { ($0.x.count, $0.y.count) })
                let place = places.first { ($0.x.count, $0.y.count) == (frame.width, frame.height) }!
                // Nothing is known of the other pixels
                (x, y) = (x.clamped(to: place.x), y.clamped(to: place.y))
                return ImageCorrection.Placed(frame: frame, x: place.x.lowerBound, y: place.y.lowerBound)
            } catch {
                throw FITSError("The \(title), \(url.lastPathComponent), cannot be used: \(error.localizedDescription)")
            }
        }
        let dark = try place(wanted.dark, "dark"), flat = try place(wanted.flat, "flat")
        guard !x.isEmpty, !y.isEmpty else { throw FITSError("The dark, the flat and the crop have no pixels in common") }
        // The overscan has a level of its own
        var sky = (x: x, y: y)
        if let section, section.x.overlaps(x), section.y.overlaps(y) { sky = (section.x.clamped(to: x), section.y.clamped(to: y)) }

        var correction = ImageCorrection(x: x, y: y)
        (correction.dark, correction.flat, correction.smoothing) = (dark, flat, wanted.smoothing)
        if let its = dark?.frame.exposure, its > 0, let exposure = exposure(of: hdu), abs(its - exposure) > 0.01 * max(its, exposure) {
            correction.darkProblem = String(format: "Its exposure is %g s, and that of the image %g s", its, exposure)
        }
        if let flat {
            func moved(_ range: Range<Int>, _ offset: Int) -> Range<Int> { (range.lowerBound - offset)..<(range.upperBound - offset) }
            guard let level = flat.frame.median(x: moved(sky.x, flat.x), y: moved(sky.y, flat.y)), level > 0 else {
                throw FITSError("The flat, \(wanted.flat?.lastPathComponent ?? ""), cannot be used: its median is not positive")
            }
            correction.flatLevel = level
            if let its = flat.frame.filter, let filter = filter(of: hdu), its.caseInsensitiveCompare(filter) != .orderedSame {
                correction.flatProblem = "Its filter is \(its), and that of the image \(filter)"
            }
        }
        guard wanted.subtractsBackground else {
            correction.describe(wanted, axes: axes)
            return correction
        }
        let cell = max(wanted.cell, Corrections.cells(width: axes[0], height: axes[1])[0])
        correction.background = try background(of: hdu, plane: plane, x: sky.x, y: sky.y, cell: cell, corrected: correction)
        correction.describe(wanted, axes: axes)
        return correction
    }

    /// - Parameter correction: What is done to the pixels before.
    private func background(of hdu: FITSHDU, plane: Int, x: Range<Int>, y: Range<Int>, cell: Int, corrected correction: ImageCorrection) throws -> BackgroundMap? {
        var binning = 1
        while x.count / binning * (y.count / binning) > Self.backgroundPixels, binning < cell / 8 { binning += 1 }
        let width = (x.count + binning - 1) / binning, height = (y.count + binning - 1) / binning
        var area = ImageCorrection(x: x, y: y)
        (area.dark, area.flat, area.flatLevel) = (correction.dark, correction.flat, correction.flatLevel)
        var pixels: [Float] = []
        pixels.reserveCapacity(width * height)
        let rows = max(1, 8_000_000 / (x.count * binning))
        for first in stride(from: 0, to: height, by: rows) {
            let count = min(rows, height - first)
            guard let part = try? readTile(hdu, plane: plane, x: x.lowerBound, y: y.lowerBound + first * binning, width: width, height: count, binning: binning,
                                           pixelBudget: max(1, Self.backgroundBudget / height * count), corrected: area) else { break }
            pixels += part
        }
        // Of a truncated file
        pixels += [Float](repeating: .nan, count: width * height - pixels.count)

        // SEP leaves out the undefined ones by itself
        guard pixels.contains(where: \.isFinite) else { return nil }
        let side = Int64((cell + binning / 2) / binning)
        var found: UnsafeMutablePointer<sep_bkg>?
        defer { if let found { sep_bkg_free(found) } }
        let status = pixels.withUnsafeMutableBytes { pixels in
            var image = sep_image()
            (image.data, image.dtype, image.w, image.h) = (UnsafeRawPointer(pixels.baseAddress), SEP_TFLOAT, Int64(width), Int64(height))
            return sep_background(&image, side, side, 3, 3, 0, &found)
        }
        guard status == 0, let found else { throw FITSError("Cannot find the background: " + cString(61) { sep_get_errmsg(status, $0) }) }

        // It is smooth, and 16 points in a cell are enough
        let step = max(1, Int(side) / 16)
        let columns = (width - 1) / step + 1, lines = (height - 1) / step + 1
        var values = [Float](repeating: 0, count: columns * lines), line = [Float](repeating: 0, count: width)
        for j in 0..<lines {
            guard sep_bkg_line(found, Int64(j * step), &line, SEP_TFLOAT) == 0 else { throw FITSError("Cannot find the background") }
            for i in 0..<columns { values[j * columns + i] = line[i * step] }
        }
        return BackgroundMap(x: x, y: y, step: Float(step * binning), first: Float(binning) / 2, width: columns, height: lines, values: values)
    }
}
