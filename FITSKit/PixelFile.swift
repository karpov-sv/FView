import CFITSIO
import Foundation

/// A table with the pixels around a star at each time, as the target pixel files of Kepler and TESS and the cutouts of TESScut.
public struct PixelFile: Sendable {
    /// As a cube, with a plane for each row, and the coordinates of the column.
    public let image: FITSHDU
    public let width, height, count: Int
    /// Whether the pipeline has taken the background off already.
    public let isBackgroundSubtracted: Bool
    let table: FITSHDU
    let time: FITSColumn
    let flux: FITSColumn
    let error, quality: FITSColumn?
    let mission: Mission?
    /// Of the star, in pixels from the corner: the middle if it is not known.
    public let target: (x: Double, y: Double)
    public let isTargetKnown: Bool
    /// What a light curve is to have in its header.
    private let cards: [FITSCard]

    /// Nil if it is another kind of table.
    public init?(_ hdu: FITSHDU, primary: FITSHDU?) {
        guard case .table(let rows, let columns) = hdu.content, rows > 0 else { return nil }
        func find(_ names: [String]) -> FITSColumn? { columns.first { names.contains($0.normalizedName) && $0.isNumeric } }
        guard let time = find(["time"]), time.repeatCount == 1, let flux = find(["flux"]),
              let size = hdu.header.string("TDIM\(flux.index)")?.trimmingCharacters(in: CharacterSet(charactersIn: "() ")).split(separator: ",").map({ Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 }),
              size.count == 2, size[0] > 1, size[1] > 1, size[0] <= 100_000, size[1] <= 100_000, size[0] * size[1] == flux.repeatCount else { return nil }
        (table, self.time, self.flux) = (hdu, time, flux)
        (width, height, count) = (size[0], size[1], rows)
        error = find(["flux_err"]).flatMap { $0.repeatCount == flux.repeatCount ? $0 : nil }
        quality = find(["quality"]).flatMap { $0.repeatCount == 1 ? $0 : nil }
        func text(_ key: String) -> String? { hdu.header.string(key) ?? primary?.header.string(key) }
        mission = text("TELESCOP").flatMap(Mission.init)
        // Those of TESScut have a zero there instead of a logical value
        isBackgroundSubtracted = ["T", "1"].contains(text("BACKAPP"))
        let header = Self.header(hdu.header, of: flux)
        image = FITSHDU(index: hdu.index, header: header, content: .image(axes: [size[0], size[1], rows], bitpix: abs(flux.typeCode) == TDOUBLE ? -64 : -32), cells: flux)
        var target = (x: Double(size[0]) / 2, y: Double(size[1]) / 2), isTargetKnown = false
        if let ra = text("RA_OBJ").flatMap(Double.init), let dec = text("DEC_OBJ").flatMap(Double.init),
           let at = SkyCoordinates(header)?.pixel(longitude: ra, latitude: dec, width: size[0], height: size[1]), (0.5...Double(size[0]) + 0.5).contains(at.x), (0.5...Double(size[1]) + 0.5).contains(at.y) { (target, isTargetKnown) = ((at.x - 0.5, at.y - 0.5), true) }
        (self.target, self.isTargetKnown) = (target, isTargetKnown)
        cards = ["TELESCOP", "INSTRUME", "OBJECT", "RA_OBJ", "DEC_OBJ", "SECTOR", "QUARTER", "CAMPAIGN", "CAMERA", "CCD", "TIMEREF", "TIMESYS", "BJDREFI", "BJDREFF", "TIMEUNIT"].compactMap { key in
            [hdu.header, primary?.header].lazy.compactMap { header in header?.string(key) == nil ? nil : header?.cards.first { $0.key == key } }.first
        }
    }

    /// That of the table as if the column was an image.
    private static func header(_ header: FITSHeader, of column: FITSColumn) -> FITSHeader {
        let names = ["CTYP": "CTYPE", "CRPX": "CRPIX", "CRVL": "CRVAL", "CDLT": "CDELT", "CUNI": "CUNIT"]
        let structure: Set<String> = ["XTENSION", "BITPIX", "NAXIS", "NAXIS1", "NAXIS2", "PCOUNT", "GCOUNT", "TFIELDS", "THEAP", "CHECKSUM", "DATASUM"]
        var cards: [FITSCard] = []
        for card in header.cards {
            let key = card.key
            func named(_ new: String) { cards.append(FITSCard(new.padding(toLength: 8, withPad: " ", startingAt: 0) + card.raw.dropFirst(8))) }
            if structure.contains(key) || key.wholeMatch(of: /T(TYPE|FORM|UNIT|DISP|DIM|NULL|SCAL|ZERO|COMM)[0-9]+/) != nil { continue }
            // As 1CRPX5 and 12PC5. Those of other systems of coordinates have a letter after the number
            if let match = key.wholeMatch(of: /([0-9]{1,2})([A-Z]{2,4})([0-9]+)([A-Z]?)/) {
                guard Int(match.3) == column.index, match.4.isEmpty else { continue }
                if let name = names[String(match.2)], match.1.count == 1 { named(name + match.1) }
                if match.2 == "PC" || match.2 == "CD", match.1.count == 2 { named("\(match.2)\(match.1.prefix(1))_\(match.1.suffix(1))") }
                continue
            }
            if let match = key.wholeMatch(of: /(WCAX|WCSN|LONP|LATP|RADE|EQUI)([0-9]+)([A-Z]?)/) {
                if Int(match.2) == column.index, match.3.isEmpty, let name = ["LONP": "LONPOLE", "LATP": "LATPOLE", "RADE": "RADESYS", "EQUI": "EQUINOX"][String(match.1)] { named(name) }
                continue
            }
            cards.append(card)
        }
        if let unit = column.unit { cards.append(FITSCard("BUNIT   = '\(unit.replacingOccurrences(of: "'", with: ""))'")) }
        return FITSHeader(cards: cards)
    }

    /// The pixels of a star: from the brightest one next to it downhill, not to go over to its neighbours, while they stand out from the background and are not too faint for it.
    /// - Parameter reach: How far from there it may begin: the coordinates are good to a tenth of a pixel, and further on it would be a brighter neighbour.
    public static func aperture(_ image: [Double], width: Int, height: Int, around target: (x: Double, y: Double), reach: Double) -> [Bool] {
        var result = [Bool](repeating: false, count: image.count)
        let sorted = image.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return result }
        let level = sorted[sorted.count / 2], deviations = sorted.map { abs($0 - level) }.sorted()
        let near = image.indices.filter { image[$0].isFinite && hypot(Double($0 % width) + 0.5 - target.x, Double($0 / width) + 0.5 - target.y) <= reach }
        guard let peak = near.max(by: { image[$0] < image[$1] }) else { return result }
        func neighbours(_ i: Int) -> [Int] {
            let x = i % width, y = i / width
            return (x > 0 ? [i - 1] : []) + (x < width - 1 ? [i + 1] : []) + (y > 0 ? [i - width] : []) + (y < height - 1 ? [i + width] : [])
        }
        let least = max(level + 3 * 1.4826 * deviations[deviations.count / 2], level + 0.05 * (image[peak] - level))
        var next = [peak], found = 1
        result[peak] = true
        while let i = next.popLast() {
            for other in neighbours(i) where !result[other] && image[other] > least && image[other] <= image[i] {
                result[other] = true
                found += 1
                next.append(other)
            }
        }
        // Too faint for that
        if found < 4 { for i in neighbours(peak) where image[i].isFinite { result[i] = true } }
        return result
    }

    /// The median, or the plane at x = y = 0 without what stands out from it. It is the median too if there are not enough pixels for a plane.
    static func level(_ values: [Double], _ xs: [Double], _ ys: [Double], isPlane: Bool) -> Double {
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            return sorted.isEmpty ? .nan : (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
        }
        let all = values.indices.filter { values[$0].isFinite }, middle = median(all.map { values[$0] })
        guard isPlane else { return middle }
        var used = all, result = middle
        for _ in 0..<3 {
            guard used.count >= 8 else { break }
            let n = Double(used.count)
            var mx = 0.0, my = 0.0, mv = 0.0
            for i in used { mx += xs[i] / n; my += ys[i] / n; mv += values[i] / n }
            var xx = 0.0, xy = 0.0, yy = 0.0, xv = 0.0, yv = 0.0
            for i in used {
                let x = xs[i] - mx, y = ys[i] - my, v = values[i] - mv
                xx += x * x; xy += x * y; yy += y * y; xv += x * v; yv += y * v
            }
            // Not if they are nearly in a line
            let determinant = xx * yy - xy * xy
            guard determinant > 0.01 * pow((xx + yy) / 2, 2), xx + yy > n else { break }
            let a = (xv * yy - yv * xy) / determinant, b = (yv * xx - xv * xy) / determinant, c = mv - a * mx - b * my
            result = c
            let left = all.map { abs(values[$0] - c - a * xs[$0] - b * ys[$0]) }, limit = 3 * 1.4826 * median(left)
            let kept = zip(all, left).filter { $0.1 <= limit }.map(\.0)
            if kept == used { break }
            used = kept
        }
        return result
    }

    /// What is taken off each image: one level, or a plane.
    public enum Background: String, CaseIterable, Sendable { case none = "None", uniform = "Uniform", gradient = "Gradient" }

    /// The times of the images, and what there is to choose the pixels by.
    public struct Frames: Sendable {
        public let times: [Double]
        public let dates: DateAxis?
        public let timeLabel: String
        let flags: [Int64]
        /// Those with a severe flag, and those that are to be seen first.
        public let isBad: [Bool]
        public let best: Int
        /// The median of the good ones, or of some of them.
        let typical: [Double]
        /// Found here, and chosen by the pipeline if it is in the file.
        public let automatic: [Bool]
        public let pipeline: [Bool]?
        /// The faint pixels, that the background is measured in.
        public let sky: [Bool]
    }

    /// The light in some of the pixels.
    public struct Curve: Sendable {
        public let id = UUID()
        public let times, flux: [Double]
        public let errors: [Double]?
        /// For a pixel. Nil if it was not taken off.
        public let background: [Double]?
        public let isBad: [Bool]
        let flags: [Int64]
        fileprivate let unit, timeUnit: String?
        fileprivate let cards: [FITSCard]

        /// A light curve as those of the pipelines, for it to be used as any other.
        public func table(name: String) throws -> FITSFile {
            func column(_ name: String, _ unit: String?, _ comment: String, _ values: [Double]) -> NewColumn {
                let column = NewColumn(name: name, unit: unit, comment: comment, kind: .real)
                for value in values { column.append(value) }
                return column
            }
            var columns = [column("TIME", timeUnit, "Middle of the exposure", times), column("FLUX", unit, "In the pixels of the aperture", flux)]
            if let errors { columns.append(column("FLUX_ERR", unit, "Error of FLUX", errors)) }
            if let background { columns.append(column("BACKGROUND", unit, "Background taken off FLUX, for each pixel", background)) }
            let quality = NewColumn(name: "QUALITY", comment: "Flags of the mission", kind: .integer)
            for flag in flags { quality.append(flag) }
            return try FITSFile(tables: [NewTable(name: "LIGHTCURVE", columns: columns + [quality], cards: cards)], name: name)
        }
    }

    fileprivate func curve(_ frames: Frames, flux: [Double], errors: [Double]?, background: [Double]?) -> Curve {
        Curve(times: frames.times, flux: flux, errors: errors, background: background, isBad: frames.isBad, flags: frames.flags, unit: self.flux.unit, timeUnit: time.unit, cards: cards)
    }
}

extension FITSFile {
    /// Values of a column in some rows, by pieces that fit the memory.
    private func forRows(_ column: FITSColumn, _ file: PixelFile, _ rows: Range<Int>, _ body: (Int, UnsafeBufferPointer<Float>) -> Void) throws {
        let size = file.width * file.height, step = max(1, 4_000_000 / size)
        try select(file.table)
        var values = [Float](repeating: .nan, count: size * min(step, rows.count))
        for first in stride(from: rows.lowerBound, to: rows.upperBound, by: step) {
            let count = min(step, rows.upperBound - first)
            var null = Float.nan
            try check { ffgcv(fptr, TFLOAT, Int32(column.index), Int64(first + 1), 1, Int64(count * size), &null, &values, &anyNull, &$0) }
            values.withUnsafeBufferPointer { values in for i in 0..<count { body(first + i, UnsafeBufferPointer(rebasing: values[(i * size)..<((i + 1) * size)])) } }
        }
    }

    public func readFrames(_ file: PixelFile) throws -> PixelFile.Frames {
        let times = try readColumn(file.time, of: file.table, count: file.count)
        let flags = try file.quality.map { try readIntegers($0, of: file.table, count: file.count).map { $0 ?? 0 } } ?? [Int64](repeating: 0, count: file.count)
        let severe = file.mission?.severeFlags ?? ~0, isBad = flags.map { $0 & severe != 0 }, size = file.width * file.height
        // Those with no flags at all, unless there are too few
        var good = times.indices.filter { times[$0].isFinite && flags[$0] == 0 }
        if good.count < 5 { good = times.indices.filter { times[$0].isFinite && !isBad[$0] } }
        if good.isEmpty { good = Array(times.indices) }
        var samples: [[Float]] = [], sampled: [Int] = []
        for k in stride(from: 0, to: good.count, by: max(1, good.count / 200)) {
            try forRows(file.flux, file, good[k]..<(good[k] + 1)) { row, values in
                if values.contains(where: \.isFinite) { samples.append(Array(values)); sampled.append(row) }
            }
        }
        let typical = (0..<size).map { i -> Double in
            let values = samples.map { $0[i] }.filter(\.isFinite).sorted()
            return values.isEmpty ? .nan : Double(values[values.count / 2])
        }
        let sorted = typical.filter(\.isFinite).sorted(), middle = sorted.isEmpty ? .nan : sorted[sorted.count / 2]
        var pipeline: [Bool]?
        if let hdu = hdus.first(where: { $0.name?.uppercased() == "APERTURE" }), case .image(let axes, _) = hdu.content, axes == [file.width, file.height] {
            let chosen = try readPixels(hdu, start: [1, 1], count: size).map { (Int64(exactly: $0) ?? 0) & 2 != 0 }
            if chosen.contains(true) { pipeline = chosen }
        }
        let middleRow = file.count / 2
        return PixelFile.Frames(times: times, dates: DateAxis(file.time, file.table.header, times: times, mission: file.mission), timeLabel: file.time.unit.map { "TIME, \($0)" } ?? "TIME",
                                flags: flags, isBad: isBad, best: sampled.min { abs($0 - middleRow) < abs($1 - middleRow) } ?? middleRow, typical: typical,
                                automatic: PixelFile.aperture(typical, width: file.width, height: file.height, around: file.target, reach: file.isTargetKnown ? 0.75 : 1.6), pipeline: pipeline,
                                sky: typical.map { $0 < middle })
    }

    /// Sums the pixels at each time. Where any of them has no value there is no sum.
    /// - Parameter sky: Where the background is measured, without those that are summed.
    public func readCurve(_ file: PixelFile, _ frames: PixelFile.Frames, pixels: [Bool], sky: [Bool], background method: PixelFile.Background) throws -> PixelFile.Curve {
        let chosen = pixels.indices.filter { pixels[$0] }
        var sky = pixels.indices.filter { sky[$0] && !pixels[$0] && frames.typical[$0].isFinite }
        guard !chosen.isEmpty else { throw FITSError("There are no pixels in the aperture") }
        guard method == .none || !sky.isEmpty else { throw FITSError("There are no pixels for the background") }
        if sky.count > 1000 { sky = stride(from: 0, to: sky.count, by: sky.count / 500).map { [sky] in sky[$0] } }
        // About the middle of those summed, where the plane is then its first number
        let width = file.width, x0 = chosen.reduce(0) { $0 + Double($1 % width) } / Double(chosen.count), y0 = chosen.reduce(0) { $0 + Double($1 / width) } / Double(chosen.count)
        let xs = sky.map { Double($0 % width) - x0 }, ys = sky.map { Double($0 / width) - y0 }, usual = sky.map { frames.typical[$0] }
        // What the image has always is found once, and only its changes in each one: stars that are in these pixels would distort them otherwise
        let always = PixelFile.level(usual, xs, ys, isPlane: method == .gradient)
        var flux = [Double](repeating: .nan, count: file.count), background = flux
        try forRows(file.flux, file, 0..<file.count) { row, values in
            var level = 0.0
            if method != .none {
                level = always + PixelFile.level(sky.indices.map { Double(values[sky[$0]]) - usual[$0] }, xs, ys, isPlane: method == .gradient)
                background[row] = level
            }
            flux[row] = chosen.reduce(0) { $0 + Double(values[$1]) } - level * Double(chosen.count)
        }
        var errors: [Double]?
        if let column = file.error {
            var its = [Double](repeating: .nan, count: file.count)
            try forRows(column, file, 0..<file.count) { row, values in its[row] = chosen.reduce(0) { $0 + Double(values[$1]) * Double(values[$1]) }.squareRoot() }
            errors = its
        }
        return file.curve(frames, flux: flux, errors: errors, background: method == .none ? nil : background)
    }
}
