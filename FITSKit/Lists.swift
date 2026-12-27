import CFITSIO
import Foundation

extension FITSColumn {
    /// Whether the cells have several numbers, or any number of them.
    public var isList: Bool { isNumeric && !isScalar && !isBinary && (isVariableLength || repeatCount > 1) }
    /// Whether the cells have texts, one after another, in the columns made of other formats.
    var isTextList: Bool { typeCode == -TSTRING }
    /// Whether the cells may have files in them.
    public var isBinary: Bool { typeCode == -TBYTE }

    /// What it is a field of, for columns made of structures.
    private var group: Substring { name.lastIndex(of: ".").map { name[..<$0] } ?? "" }
    private var ownName: String { name.lastIndex(of: ".").map { String(name[name.index(after: $0)...]) }?.lowercased() ?? name.lowercased() }

    public func isAlong(_ other: FITSColumn) -> Bool { isList == other.isList && (!isList || group == other.group) }

    private func has(_ parts: String...) -> Bool { parts.contains { ownName.contains($0) } }

    public var isMagnitude: Bool { unit?.lowercased().hasPrefix("mag") == true || has("mag") && !has("image", "flux") }
    private var isError: Bool { has("err", "sig", "unc") }
    private var isTime: Bool { has("jd", "time", "tai") && !isError }
    /// Whether these are the times of the points, and not of how long something took.
    public var isTimeOfPoints: Bool { isNumeric && (isTime && !has("exp", "dead", "live", "timedel", "zero") || ["t", "date", "epoch"].contains(ownName) && isReal) }
    private var isBrightness: Bool { (has("flux") || isMagnitude) && !isError && !has("lim", "ratio", "zp", "flag") }

    // MARK: Light curves in the cells

    /// The times and the brightness, among the lists that go together with a given one, or among any.
    public static func lightCurve(in columns: [FITSColumn], along other: FITSColumn? = nil) -> (x: FITSColumn, y: FITSColumn)? {
        let all = columns.filter { $0.isList && other?.isAlong($0) != false }
        // The forced photometry of ZTF is as counted in the images, and makes no light curve by itself
        let lists = all.filter { !$0.group.hasPrefix("fp_hist") } + all.filter { $0.group.hasPrefix("fp_hist") }
        for first in lists where first.isTime {
            let group = lists.filter(first.isAlong), bright = group.filter(\.isBrightness)
            // Next to that of the observation there may be times of its processing, with longer names
            guard let x = group.filter(\.isTime).min(by: { $0.name.count < $1.name.count }),
                  let y = bright.first(where: { $0.has("psf", "psflux") }) ?? bright.first else { continue }
            return (x, y)
        }
        return nil
    }

    /// The errors of the values in this column: csigflux of cflux, sigmapsf of magpsf, psfFluxErr of psfFlux.
    public func errors(in columns: [FITSColumn]) -> FITSColumn? {
        guard isNumeric, !isError else { return nil }
        let own = ownName.replacing("_", with: ""), short = own.replacing("mag", with: "")
        func has(_ name: String, _ column: FITSColumn) -> Bool {
            let other = column.ownName.replacing("_", with: "")
            return ["uncertainty", "error", "err", "sigma", "sig", "unc"].contains { other.contains($0) && other.replacing($0, with: "") == name }
        }
        // Such as e_mag of VizieR and dm of ATLAS
        if !isList, let found = columns.first(where: { $0.isNumber && ["e", "d"].contains($0.ownName.prefix(1)) && $0.ownName.dropFirst().replacing("_", with: "") == own }) { return found }
        let others = columns.filter { $0.isNumeric && $0.isError && isAlong($0) }
        return others.first { has(own, $0) } ?? (short.isEmpty || short == own ? nil : others.first { has(short, $0) })
    }

    /// The value of the alert itself, which is not in the list of the previous ones:
    /// candidate.magpsf for prv_candidates.magpsf, diaSource.psfFlux for prvDiaSources.psfFlux.
    func current(in columns: [FITSColumn]) -> FITSColumn? {
        func plain(_ group: Substring) -> String { group.lowercased().replacing("_", with: "") }
        let previous = plain(group)
        guard previous.hasPrefix("prv") || previous.hasPrefix("prev") else { return nil }
        return columns.first { column in
            let own = plain(column.group)
            return !own.isEmpty && column.isScalar && column.ownName == ownName
                && ["prv", "prev", "previous"].contains { previous == $0 + own || previous == $0 + own + "s" }
        }
    }

    /// The same measured at the known place of the object, whether it was detected or not: prvDiaForcedSources.psfFlux for prvDiaSources.psfFlux.
    public func forced(in columns: [FITSColumn]) -> FITSColumn? {
        let own = group.lowercased()
        guard isList, !own.isEmpty else { return nil }
        return columns.first {
            let other = $0.group.lowercased()
            return $0.isList && $0.ownName == ownName && other != own && other.replacing("forced", with: "") == own
        }
    }

    /// The forced photometry of ZTF, which is in counts, with the zero points that make them magnitudes.
    struct ForcedCounts {
        let x, counts, error, zeroPoint: FITSColumn
    }

    static func forcedCounts(x: FITSColumn, y: FITSColumn, in columns: [FITSColumn]) -> ForcedCounts? {
        guard y.isList, y.isMagnitude, y.has("magpsf"), !y.isError, y.group.lowercased().hasPrefix("prv_candidate"), x.isAlong(y),
              let counts = columns.first(where: { $0.isList && $0.ownName == "forcediffimflux" }) else { return nil }
        func other(_ name: String) -> FITSColumn? { columns.first { $0.isList && $0.isAlong(counts) && $0.ownName == name } }
        guard let time = other(x.ownName), let error = other("forcediffimfluxunc"), let zeroPoint = other("magzpsci") else { return nil }
        return ForcedCounts(x: time, counts: counts, error: error, zeroPoint: zeroPoint)
    }

    /// Whether there is forced photometry to go with these lists.
    public static func hasForced(x: FITSColumn, y: FITSColumn, in columns: [FITSColumn]) -> Bool {
        x.forced(in: columns) != nil && y.forced(in: columns) != nil || forcedCounts(x: x, y: y, in: columns) != nil
    }

    /// The faintest magnitudes that could be detected: diffmaglim for magpsf.
    public func limits(in columns: [FITSColumn]) -> FITSColumn? {
        guard isList, isMagnitude, has("psf"), !isError else { return nil }
        return columns.first { $0.isList && isAlong($0) && $0.isMagnitude && $0.has("maglim") }
    }

    /// The bands that the values in this column are in.
    public func bands(in columns: [FITSColumn]) -> FITSColumn? {
        guard isList else { return nil }
        return columns.first { ($0.isTextList || $0.isList && !$0.isReal && abs($0.typeCode) != TFLOAT && abs($0.typeCode) != TDOUBLE)
            && $0.group == group && $0.has("fid", "filter", "band") }
    }
}

extension FITSFile {
    private static let longestList = 1_000_000
    private static let largestFile = 100_000_000

    func readList(_ column: FITSColumn, of hdu: FITSHDU, row: Int) throws -> [Double] {
        try readColumn(column, of: hdu, row: row, count: min(cellLength(column, of: hdu, row: row), Self.longestList))
    }

    func readTexts(_ column: FITSColumn, of hdu: FITSHDU, row: Int) -> [String] {
        let text = cellText(column, of: hdu, row: row)
        return text.isEmpty ? [] : text.components(separatedBy: "\n")
    }

    /// Lists of a row against each other.
    public struct ListPlot: Sendable {
        public enum Kind: Sendable { case detection, forced, limit }

        public struct Part: Sendable, Equatable {
            public let kind: Kind
            /// Empty if there are none.
            public let band: String
        }

        public var plot: Plot
        /// What each of the series is.
        public var parts: [Part]
        /// Where the detection of the alert itself is, unless it is one of the list.
        public var current: (series: Int, index: Int)?

        /// All of them, by wavelength as far as it is known.
        public var bands: [String]
    }

    private struct ListPoint {
        let x, y, error: Double
        let kind: ListPlot.Kind
        let band: String
        var isCurrent = false
    }

    /// The bands as they are named. Empty if they are not those of all the values.
    private func readBands(_ column: FITSColumn?, of hdu: FITSHDU, row: Int, count: Int) throws -> [String] {
        guard let column else { return [] }
        let bands = column.isTextList ? readTexts(column, of: hdu, row: row)
            : try readList(column, of: hdu, row: row).map { $0.isFinite ? String(format: "%.0f", $0) : "" }
        return bands.count == count ? bands : []
    }

    private func readPoints(of hdu: FITSHDU, row: Int, x: FITSColumn, y: FITSColumn, columns: [FITSColumn], kind: ListPlot.Kind) throws -> [ListPoint] {
        let xs = try readList(x, of: hdu, row: row), ys = try readList(y, of: hdu, row: row)
        guard xs.count == ys.count else { throw FITSError("The lists are of \(xs.count) and \(ys.count) values") }
        let errors = try y.errors(in: columns).map { try readList($0, of: hdu, row: row) } ?? []
        let bands = try readBands(y.bands(in: columns), of: hdu, row: row, count: ys.count)
        return ys.indices.map {
            ListPoint(x: xs[$0], y: ys[$0], error: errors.count == ys.count ? errors[$0] : .nan, kind: kind, band: bands.isEmpty ? "" : bands[$0])
        }
    }

    /// The counts are of difference images, each with a zero point of its own. As the guide of the ZTF forced photometry advises,
    /// what is below three sigma is a limit of five.
    private func readForced(of hdu: FITSHDU, row: Int, _ forced: FITSColumn.ForcedCounts, columns: [FITSColumn]) throws -> [ListPoint] {
        let points = try readPoints(of: hdu, row: row, x: forced.x, y: forced.counts, columns: columns, kind: .forced)
        let errors = try readList(forced.error, of: hdu, row: row), zeroPoints = try readList(forced.zeroPoint, of: hdu, row: row)
        guard errors.count == points.count, zeroPoints.count == points.count else { return [] }
        return zip(points, zip(errors, zeroPoints)).compactMap { point, other in
            let (error, zeroPoint) = other
            // Those that could not be measured are -99999
            guard point.y.isFinite, point.y > -99998, error.isFinite, error > 0, zeroPoint.isFinite, zeroPoint > 0 else { return nil }
            let isDetected = point.y >= 3 * error
            return ListPoint(x: point.x, y: zeroPoint - 2.5 * log10(isDetected ? point.y : 5 * error), error: isDetected ? 2.5 / log(10) * error / point.y : .nan,
                             kind: isDetected ? .forced : .limit, band: point.band)
        }
    }

    /// Two lists of a row against each other, by the bands if there are any.
    ///
    /// For lists of the previous detections of an alert, its own one is added to them. The forced photometry and the limits are
    /// added too, if there are any and they are asked for.
    public func plotLists(of hdu: FITSHDU, row: Int, x: FITSColumn, y: FITSColumn, columns: [FITSColumn],
                          withForced: Bool = false, withLimits: Bool = false) throws -> ListPlot {
        var points = try readPoints(of: hdu, row: row, x: x, y: y, columns: columns, kind: .detection)
        if withLimits, let column = y.limits(in: columns) {
            let limits = try readList(column, of: hdu, row: row)
            if limits.count == points.count {
                for (i, point) in points.enumerated() where !point.y.isFinite && limits[i].isFinite {
                    points[i] = ListPoint(x: point.x, y: limits[i], error: .nan, kind: .limit, band: point.band)
                }
            }
        }
        if let ownX = x.current(in: columns), let ownY = y.current(in: columns), ownX.isNumber, ownY.isNumber {
            func value(_ column: FITSColumn) throws -> Double { try readColumn(column, of: hdu, row: row, count: 1)[0] }
            let newX = try value(ownX), newY = try value(ownY)
            // Some have it in the list as well
            if newX.isFinite, newY.isFinite, !points.contains(where: { $0.x == newX && $0.y.isFinite && $0.kind == .detection }) {
                let error = try y.errors(in: columns)?.current(in: columns).flatMap { $0.isNumber ? try value($0) : nil } ?? .nan
                let band = y.bands(in: columns)?.current(in: columns).map { cellText($0, of: hdu, row: row) } ?? ""
                points.append(ListPoint(x: newX, y: newY, error: error, kind: .detection, band: band, isCurrent: true))
            }
        }
        if withForced, let forcedX = x.forced(in: columns), let forcedY = y.forced(in: columns) {
            points += try readPoints(of: hdu, row: row, x: forcedX, y: forcedY, columns: columns, kind: .forced)
        } else if withForced, let forced = FITSColumn.forcedCounts(x: x, y: y, in: columns) {
            let known = Set(points.filter { $0.kind == .limit }.map(\.x))
            points += try readForced(of: hdu, row: row, forced, columns: columns).filter { $0.kind == .forced || withLimits && !known.contains($0.x) }
        }

        var bands = RowBands.sorted(Set(points.map(\.band)))
        let isByBand = bands.count <= RowBands.most
        if !isByBand { bands = [""] }
        func title(_ column: FITSColumn) -> String { column.name + (column.unit.map { ", \($0)" } ?? "") }
        var result = ListPlot(plot: .points(x: [], y: [], xLabel: title(x), yLabel: title(y)), parts: [], bands: bands.filter { !$0.isEmpty })
        result.plot.series = []
        // The detections go first, to be found by the pointer before what is at the same place
        for kind in [ListPlot.Kind.detection, .forced, .limit] {
            for band in bands {
                let own = points.filter { $0.kind == kind && (!isByBand || $0.band == band) }
                guard !own.isEmpty else { continue }
                if let i = own.firstIndex(where: \.isCurrent) { result.current = (result.plot.series.count, i) }
                let errors = own.map(\.error)
                result.plot.series.append(Plot.Series(x: own.map(\.x), y: own.map(\.y), error: errors.contains(where: \.isFinite) ? errors : nil))
                result.parts.append(ListPlot.Part(kind: kind, band: band))
            }
        }
        return result
    }

    // MARK: Files in the cells

    private func readBytes(_ column: FITSColumn, of hdu: FITSHDU, row: Int, atMost limit: Int = largestFile) throws -> Data {
        let count = min(try cellLength(column, of: hdu, row: row), limit)
        return count > 0 ? Data(try readBytes(column, of: hdu, row: row, count: count)) : Data()
    }

    /// The columns with images in them, as the cutouts of alerts are, by the first cell that has something.
    public func imageColumns(of hdu: FITSHDU) -> [FITSColumn] {
        guard case .table(let count, let columns) = hdu.content else { return [] }
        return columns.filter { column in
            guard column.isBinary, let row = (0..<min(count, 1000)).first(where: { (try? cellLength(column, of: hdu, row: $0)) ?? 0 > 0 }) else { return false }
            return (try? readImage(column, of: hdu, row: row)) != nil
        }
    }

    /// The FITS file in a cell, which may be compressed. Nil for an empty cell.
    public func readFile(_ column: FITSColumn, of hdu: FITSHDU, row: Int) throws -> FITSFile? {
        var data = try readBytes(column, of: hdu, row: row)
        if data.isEmpty { return nil }
        if data.starts(with: [0x1f, 0x8b]) { data = try decompressed(data, atMost: Self.largestFile) }
        guard data.starts(with: Data("SIMPLE  =".utf8)) else { throw FITSError("This is not a FITS file") }
        return try FITSFile(data: data, name: column.name)
    }

    /// The first image of the file in a cell.
    public func readImage(_ column: FITSColumn, of hdu: FITSHDU, row: Int) throws -> FITSPlane? {
        guard let file = try readFile(column, of: hdu, row: row) else { return nil }
        guard let image = file.hdus.first(where: { if case .image(let axes, _) = $0.content { return axes.count > 1 && $0.hasData } else { return false } }) else {
            throw FITSError("There is no image")
        }
        return try file.readPlane(image, maxSize: 512)
    }
}
