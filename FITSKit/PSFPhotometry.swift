import Foundation
import SEP

/// What the light of a star is measured by. A zero point is for one of them only.
public enum Photometry: String, CaseIterable, Sendable {
    /// Circles of the same size.
    case aperture
    case psf
}

/// A star as fitted by the PSF, together with those that it overlaps.
struct PSFLight: Sendable {
    /// One that went further than this from where it was found, in pixels, has the flag.
    static let farthest = 1.0, moved = 1
    /// Of the objects, for being too close to others, and what to put the flags here above those by.
    static let blended = Int(SEP_OBJ_MERGED), shift = 1 << 16
    let light: DetectedObjects.Flux
    /// The first pixel being 1.
    let x, y, xError, yError: Double
    let sky: (longitude: Double, latitude: Double)?
    /// For a degree of freedom.
    let chi2: Double
    let flags: Int
}

extension PSF {
    /// - Parameter origin: Position of the first pixel of the array to be measured, from 0.
    func withSEP<Result>(origin: (x: Double, y: Double), _ body: (UnsafeMutablePointer<sep_psf>) throws -> Result) throws -> Result {
        var made: UnsafeMutablePointer<sep_psf>?
        let status = sep_psf_create(&made, planes.map(Float.init), Int32(nodes), Int32(nodes), Int32(Self.count(degree: degree)), Int32(degree),
                                    middle.x - 1 - origin.x, middle.y - 1 - origin.y, half.x, half.y, Float(sampling), shape(x: middle.x, y: middle.y).fwhm)
        guard status == 0, let made else { throw FITSError("Cannot use the PSF") }
        defer { sep_psf_free(made) }
        // The nodes have what whole pixels get there
        made.pointee.sampled = 1
        return try body(made)
    }
}

extension DetectionArea {
    /// The objects found here with their light by the PSF too, those that overlap being fitted together. Takes a while.
    public func measured(_ found: DetectedObjects, by psf: PSF, gain: Double? = nil) throws -> DetectedObjects {
        // As it was when they were found
        if found.objects.contains(where: { $0.pass > 1 && $0.psf != nil }) {
            let (rest, model, noise) = try rest(of: found, by: psf)
            return try measured(found, by: psf, gain: gain, zip(rest, model).map { $0 + $1 }, noise)
        }
        let (pixels, noise) = try withoutBackground()
        return try measured(found, by: psf, gain: gain, pixels, noise)
    }

    /// - Parameter pixels: Without the background, with the deviations of its noise.
    private func measured(_ found: DetectedObjects, by psf: PSF, gain: Double?, _ pixels: [Float], _ noise: [Float]) throws -> DetectedObjects {
        let undefined = pixels.map { $0.isFinite ? UInt8(0) : 1 }, x = found.objects.map { $0.x - 1 - Double(self.x) }, y = found.objects.map { $0.y - 1 - Double(self.y) }, count = x.count
        func values() -> [Double] { [Double](repeating: .nan, count: count) }
        var flux = values(), error = values(), xs = values(), ys = values(), xErrors = values(), yErrors = values(), chi2 = values(), flags = [Int16](repeating: 0, count: count)
        // Only those close by matter, so parts of the image are fitted at once, each with what is around it. They are the same whatever the computer
        let around = max(Double(psf.nodes - 1) * psf.sampling, 20), side = max(256, 4 * around), columns = Int(Double(width) / side) + 1, rows = Int(Double(height) / side) + 1
        func tile(_ value: Double, _ count: Int) -> Int { min(max(Int(value / side), 0), count - 1) }
        var tiles = [[Int]](repeating: [], count: columns * rows)
        for i in 0..<count {
            for row in tile(y[i] - around, rows)...tile(y[i] + around, rows) { for column in tile(x[i] - around, columns)...tile(x[i] + around, columns) { tiles[row * columns + column].append(i) } }
        }
        let gain = gain ?? self.gain, lock = NSLock()
        var status: Int32 = 0, problem: Error?
        func fit(_ k: Int) {
            let those = tiles[k], own = those.map { tile(y[$0], rows) * columns + tile(x[$0], columns) == k }, n = those.count
            guard own.contains(true), lock.withLock({ status == 0 && problem == nil }) else { return }
            func values() -> [Double] { [Double](repeating: .nan, count: n) }
            var part = (flux: values(), error: values(), x: values(), y: values(), xError: values(), yError: values(), chi2: values()), marks = [Int16](repeating: 0, count: n), steps = [Int32](repeating: 0, count: n)
            let result = Result { try psf.withSEP(origin: (Double(self.x), Double(self.y))) { psf in
                pixels.withUnsafeBytes { pixels in noise.withUnsafeBytes { noise in undefined.withUnsafeBytes { undefined in
                    var image = sep_image()
                    (image.data, image.dtype, image.w, image.h, image.gain) = (pixels.baseAddress, SEP_TFLOAT, Int64(width), Int64(height), gain)
                    (image.noise, image.ndtype, image.noise_type) = (noise.baseAddress, SEP_TFLOAT, Int16(SEP_NOISE_STDDEV))
                    (image.mask, image.mdtype) = (undefined.baseAddress, SEP_TBYTE)
                    return sep_psf_fit_multi(&image, psf, those.map { x[$0] }, those.map { y[$0] }, Int64(n), nil, 2, 0, 20, 1, &part.flux, &part.error, &part.x, &part.y, &part.xError, &part.yError, &steps, &part.chi2, &marks)
                } } }
            } }
            lock.withLock {
                switch result {
                case .failure(let its): problem = its
                case .success(let its) where its != 0: status = its
                case .success:
                    for (j, i) in those.enumerated() where own[j] {
                        (flux[i], error[i], xs[i], ys[i]) = (part.flux[j], part.error[j], part.x[j], part.y[j])
                        (xErrors[i], yErrors[i], chi2[i], flags[i]) = (part.xError[j], part.yError[j], part.chi2[j], marks[j])
                    }
                }
            }
        }
        withUnsafeCurrentTask { task in DispatchQueue.concurrentPerform(iterations: tiles.count) { if task?.isCancelled != true { fit($0) } } }
        try Task.checkCancellation()
        if let problem { throw problem }
        guard status == 0 else { throw FITSError("Cannot fit the objects by the PSF: " + cString(61) { sep_get_errmsg(status, $0) }) }
        var result = found
        for i in 0..<count {
            let isKnown = flux[i].isFinite && error[i].isFinite && error[i] > 0
            let at = (x: xs[i] + Double(self.x) + 1, y: ys[i] + Double(self.y) + 1)
            result.objects[i].psf = PSFLight(light: .init(flux: isKnown ? flux[i] : .nan, error: isKnown ? error[i] : .nan), x: at.x, y: at.y,
                                             xError: xErrors[i], yError: yErrors[i], sky: at.x.isFinite && at.y.isFinite ? sky?.position(x: at.x, y: at.y) : nil, chi2: chi2[i],
                                             flags: Int(flags[i]) | (hypot(xs[i] - x[i], ys[i] - y[i]) > PSFLight.farthest ? PSFLight.moved : 0))
        }
        return result
    }
}

extension PSF {
    /// Adds the light of the objects to an array, at the places where they were fitted.
    /// - Parameter origin: Position of its first pixel in the image, from 0.
    func draw(_ objects: [DetectedObjects.Object], into pixels: inout [Float], width: Int, height: Int, origin: (x: Int, y: Int)) throws {
        try withSEP(origin: (Double(origin.x), Double(origin.y))) { psf in
            pixels.withUnsafeMutableBytes { pixels in
                for light in objects.lazy.compactMap(\.psf) where light.light.flux.isFinite && light.x.isFinite && light.y.isFinite {
                    _ = sep_set_psf(pixels.baseAddress, SEP_TFLOAT, Int64(width), Int64(height), psf, light.x - 1 - Double(origin.x), light.y - 1 - Double(origin.y), light.light.flux)
                }
            }
        }
    }
}

/// The light of the objects fitted, for an image to be seen without it.
struct StarLayer: Sendable {
    /// The first of its pixels, from 0.
    let x, y: Int
    let width, height: Int
    let pixels: [Float]
    let count: Int

    init(_ found: DetectedObjects, by psf: PSF, x: Range<Int>, y: Range<Int>) throws {
        var pixels = [Float](repeating: 0, count: x.count * y.count)
        try psf.draw(found.objects, into: &pixels, width: x.count, height: y.count, origin: (x.lowerBound, y.lowerBound))
        (self.x, self.y, width, height, self.pixels, count) = (x.lowerBound, y.lowerBound, x.count, y.count, pixels, found.count)
    }

    func subtract<T: BinaryFloatingPoint>(from line: UnsafeMutableBufferPointer<T>, x left: Int, y row: Int) {
        guard (y..<(y + height)).contains(row) else { return }
        let part = (left..<(left + line.count)).clamped(to: x..<(x + width))
        pixels.withUnsafeBufferPointer { pixels in
            for column in part { line[column - left] -= T(pixels[(row - y) * width + column - x]) }
        }
    }
}

extension FITSFile {
    /// The corrections with the light of the objects taken off too.
    /// - Parameter found: Measured by the PSF, in the pixels as these corrections make them.
    public func correction(_ correction: ImageCorrection?, without found: DetectedObjects, by psf: PSF, of hdu: FITSHDU) throws -> ImageCorrection {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { throw FITSError("Not an image") }
        var result = correction ?? ImageCorrection(x: 0..<axes[0], y: 0..<axes[1])
        let area = detectionRange(of: hdu, axes, corrected: correction)
        guard area.x.count * area.y.count <= Self.mostPixels else { throw FITSError("The image is too large for that: crop it first") }
        result.stars = try StarLayer(found, by: psf, x: area.x, y: area.y)
        return result
    }
}

extension DetectionArea {
    /// The part of the light that the PSF may be wrong by, for what is left of a star not to be taken for others.
    private static let mismatch: Float = 0.05
    /// Of the new ones: the least flux in its errors, the largest width in that of the others, as the rest of a galaxy is wide, and the least distance from a brighter one in the FWHM of the PSF.
    private static let least = 5.0, widest = 1.5, closest = 0.5

    /// Looks for objects in what is left without those known, and fits them all together, until there are few new ones. Those known come first, as they were.
    /// - Parameter found: Measured by the PSF already.
    public func detectAgain(_ detection: Detection, besides found: DetectedObjects, by psf: PSF) throws -> DetectedObjects {
        var result = found
        for _ in 0..<3 {
            let count = result.count
            result = try detectOnce(detection, besides: result, by: psf)
            if result.count - count <= result.count / 100 { break }
        }
        return result
    }

    private func detectOnce(_ detection: Detection, besides found: DetectedObjects, by psf: PSF) throws -> DetectedObjects {
        let gain = Float(detection.gain ?? self.gain), (rest, model, noise) = try rest(of: found, by: psf), pixels = zip(rest, model).map { $0 + $1 }
        var limits = noise
        for i in rest.indices {
            let light = max(model[i], 0)
            limits[i] = (noise[i] * noise[i] + (gain > 0 ? light / gain : 0) + Self.mismatch * Self.mismatch * light * light).squareRoot()
        }
        let pass = (found.objects.map(\.pass).max() ?? 1) + 1, count = found.objects.count
        var new = try detect(detection, in: rest, limits: limits, pixels: pixels, noise: noise, radius: found.radius).filter { !($0.fwhm > Self.widest * found.width) }
        for i in new.indices { new[i].pass = pass }
        var result = found
        // Those that turn out to be nothing are left out, for the others to be fitted without them
        for _ in 0..<2 where !new.isEmpty {
            try Task.checkCancellation()
            result.objects = found.objects + new
            result = try measured(result, by: psf, gain: detection.gain, pixels, noise)
            let bad = nothing(in: result.objects, from: count, apart: Self.closest * psf.shape(x: psf.middle.x, y: psf.middle.y).fwhm)
            if bad.isEmpty { return result }
            new = result.objects.indices.dropFirst(count).filter { !bad.contains($0) }.map { result.objects[$0] }
        }
        result.objects = found.objects + new
        return new.isEmpty ? found : try measured(result, by: psf, gain: detection.gain, pixels, noise)
    }

    /// The pixels without the background and the light of the objects known, that light, and the noise.
    private func rest(of found: DetectedObjects, by psf: PSF) throws -> (pixels: [Float], model: [Float], noise: [Float]) {
        var model = [Float](repeating: 0, count: pixels.count)
        try psf.draw(found.objects, into: &model, width: width, height: height, origin: (x, y))
        try Task.checkCancellation()
        // The background is seen better there too
        let (rest, noise) = try DetectionArea(x: x, y: y, width: width, height: height, pixels: zip(pixels, model).map { $0 - $1 }, cell: cell, sky: sky, gain: gain, saturation: saturation).withoutBackground()
        return (rest, model, noise)
    }

    /// Those of the objects past the first ones that are not significant, moved away, or are too close to brighter ones.
    private func nothing(in objects: [DetectedObjects.Object], from first: Int, apart: Double) -> Set<Int> {
        let known = objects.indices.filter { objects[$0].psf.map { $0.light.flux.isFinite && $0.x.isFinite && $0.y.isFinite } ?? false }, lights = known.map { objects[$0].psf! }
        let cells = PointCells(x: lights.map(\.x), y: lights.map(\.y), size: max(apart, 1))
        var result = Set(objects.indices.dropFirst(first)).subtracting(known)
        for (k, i) in known.enumerated() where i >= first {
            let its = lights[k]
            // The errors are of the noise only, and not of what the PSF does not fit
            if its.flags & PSFLight.moved != 0 || !(its.light.flux > Self.least * its.light.error * max(its.chi2, 1).squareRoot()) {
                result.insert(i)
                continue
            }
            let hasBrighter = cells.near(its.x, its.y).contains { other in
                other != k && (known[other] < first || lights[other].light.flux > its.light.flux) && hypot(lights[other].x - its.x, lights[other].y - its.y) < apart
            }
            if hasBrighter { result.insert(i) }
        }
        return result
    }
}

extension DetectedObjects {
    public var hasPSF: Bool { objects.contains { $0.psf != nil } }

    /// How many were found only once the light of the others was taken off.
    public var addedCount: Int { objects.count { $0.pass > 1 } }

    /// Without those found by means of it too.
    public var withoutPSF: DetectedObjects {
        var result = self
        result.objects = objects.filter { $0.pass == 1 }
        for i in result.objects.indices { result.objects[i].psf = nil }
        return result
    }

    /// The light by the PSF of the object found at a point of the image, from 0 at its corner. Nil if there is none there.
    public func light(at point: CGPoint) -> (flux: Double, error: Double)? {
        let nearest = objects.lazy.compactMap(\.psf).filter { $0.light.flux.isFinite }.map { (hypot($0.x - 0.5 - point.x, $0.y - 0.5 - point.y), $0.light) }.min { $0.0 < $1.0 }
        return nearest.flatMap { $0.0 < width / 2 ? ($0.1.flux, $0.1.error) : nil }
    }
}

extension DetectedObjects.Object {
    func light(by photometry: Photometry) -> DetectedObjects.Flux { photometry == .aperture ? circle : psf?.light ?? .init(flux: .nan, error: .nan) }

    /// Two stars taken for one at first are where they were fitted.
    func sky(by photometry: Photometry) -> (longitude: Double, latitude: Double)? { photometry == .aperture ? sky : psf?.sky ?? sky }

    /// Those of the apertures say nothing of the fit by the PSF.
    func flags(by photometry: Photometry) -> Int { photometry == .aperture ? flags : flags & ~(Int(SEP_APER_TRUNC) | Int(SEP_APER_HASMASKED) | PSFLight.blended) | (psf?.flags ?? 0) * PSFLight.shift }
}

extension FITSFile {
    /// The light of a star that may be at a point of the image, by the PSF there, as if it was alone. Nil if pixels are missing.
    public func readLight(_ hdu: FITSHDU, plane: Int, at point: CGPoint, by psf: PSF, gain: Double?, corrected correction: ImageCorrection? = nil) throws -> (flux: Double, error: Double)? {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { throw FITSError("Not an image") }
        let shape = psf.shape(x: point.x + 0.5, y: point.y + 0.5), radius = max(1.5 * shape.fwhm, 2), half = max(AperturePhotometry.outer * radius, Double(psf.nodes) * psf.sampling / 2) + 2
        guard half.isFinite else { return nil }
        let x = Double(point.x), y = Double(point.y), left = max(0, Int(x - half)), right = min(axes[0], Int(x + half) + 1), bottom = max(0, Int(y - half)), top = min(axes[1], Int(y + half) + 1)
        guard left < right, bottom < top else { return nil }
        let plain = correction?.plain
        var pixels = [Double](repeating: .nan, count: (right - left) * (top - bottom))
        try select(hdu)
        try readRectangle(axes, plane: plane, x: left, y: bottom, width: right - left, height: top - bottom, into: &pixels, corrected: plain)
        let box = PixelBox(x: left, y: bottom, width: right - left, height: top - bottom, values: pixels)
        guard let (level, scatter, _) = AperturePhotometry.ring(box, around: point, radius: radius) else { return nil }
        let light = psf.light(x: point.x + 0.5, y: point.y + 0.5)
        var product = 0.0, square = 0.0, isWhole = true
        box.forEach(within: 2 * shape.fwhm, of: point) { pixel, _, value in
            let part = light(Double(pixel.x) - x, Double(pixel.y) - y)
            if !value.isFinite { isWhole = false }
            product += part * (value - level)
            square += part * part
        }
        guard isWhole, square > 0 else { return nil }
        let flux = product / square, own = gain.map { $0 > 0 ? max(flux, 0) / $0 : 0 } ?? 0
        return (flux, (scatter * scatter / square + own).squareRoot())
    }
}
