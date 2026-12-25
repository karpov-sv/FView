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
    private var isBrightness: Bool { (has("flux") || isMagnitude) && !isError && !has("lim", "ratio", "zp", "flag") }

    // MARK: Light curves in the cells

    /// The times and the brightness, among the lists that go together with a given one, or among any.
    public static func lightCurve(in columns: [FITSColumn], along other: FITSColumn? = nil) -> (x: FITSColumn, y: FITSColumn)? {
        let lists = columns.filter { $0.isList && other?.isAlong($0) != false }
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
        guard isList, !isError else { return nil }
        let own = ownName.replacing("_", with: ""), short = own.replacing("mag", with: "")
        func has(_ name: String, _ column: FITSColumn) -> Bool {
            let other = column.ownName.replacing("_", with: "")
            return ["uncertainty", "error", "err", "sigma", "sig", "unc"].contains { other.contains($0) && other.replacing($0, with: "") == name }
        }
        let others = columns.filter { $0.isList && $0.isError && isAlong($0) }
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
    /// More of them are something else.
    private static let mostBands = 12

    func readList(_ column: FITSColumn, of hdu: FITSHDU, row: Int) throws -> [Double] {
        try readColumn(column, of: hdu, row: row, count: min(cellLength(column, of: hdu, row: row), Self.longestList))
    }

    func readTexts(_ column: FITSColumn, of hdu: FITSHDU, row: Int) -> [String] {
        let text = cellText(column, of: hdu, row: row)
        return text.isEmpty ? [] : text.components(separatedBy: "\n")
    }

    /// Two lists of a row against each other, by the bands if there are any, with the names of these.
    ///
    /// For lists of the previous detections of an alert, its own one is added to them, and told as `current`.
    public func plotLists(of hdu: FITSHDU, row: Int, x: FITSColumn, y: FITSColumn, columns: [FITSColumn]) throws -> (plot: Plot, bands: [String], current: (series: Int, index: Int)?) {
        var xs = try readList(x, of: hdu, row: row), ys = try readList(y, of: hdu, row: row)
        guard xs.count == ys.count else { throw FITSError("The lists are of \(xs.count) and \(ys.count) values") }
        let errorColumn = y.errors(in: columns), bandColumn = y.bands(in: columns)
        var errors = try errorColumn.map { try readList($0, of: hdu, row: row) }
        if errors?.count != ys.count { errors = nil }
        var bands: [String] = []
        if let column = bandColumn {
            bands = column.isTextList ? readTexts(column, of: hdu, row: row)
                : try readList(column, of: hdu, row: row).map { $0.isFinite ? String(format: "%.0f", $0) : "" }
        }
        let hasBands = bandColumn != nil && bands.count == ys.count
        var hasCurrent = false
        if let ownX = x.current(in: columns), let ownY = y.current(in: columns), ownX.isNumber, ownY.isNumber {
            func value(_ column: FITSColumn) throws -> Double { try readColumn(column, of: hdu, row: row, count: 1)[0] }
            let newX = try value(ownX), newY = try value(ownY)
            // Some have it in the list as well
            if newX.isFinite, newY.isFinite, !zip(xs, ys).contains(where: { $0 == newX && $1.isFinite }) {
                xs.append(newX)
                ys.append(newY)
                errors?.append(try errorColumn?.current(in: columns).flatMap { $0.isNumber ? try value($0) : nil } ?? .nan)
                if hasBands { bands.append(bandColumn?.current(in: columns).map { cellText($0, of: hdu, row: row) } ?? "") }
                hasCurrent = true
            }
        }
        // By wavelength, as far as it is known
        func place(_ band: String) -> Int { band.last.flatMap { Array("ugrizy").firstIndex(of: $0) } ?? 6 }
        var names = Array(Set(bands)).sorted { (place($0), $0) < (place($1), $1) }
        if !hasBands || names.count > Self.mostBands { names = [] }
        func title(_ column: FITSColumn) -> String { column.name + (column.unit.map { ", \($0)" } ?? "") }
        var plot = Plot.points(x: xs, y: ys, xLabel: title(x), yLabel: title(y))
        if names.isEmpty {
            plot.series[0].error = errors
            return (plot, names, hasCurrent ? (0, ys.count - 1) : nil)
        } else {
            plot.series = names.map { name in
                let own = bands.indices.filter { bands[$0] == name }
                return Plot.Series(x: own.map { xs[$0] }, y: own.map { ys[$0] }, error: errors.map { all in own.map { all[$0] } })
            }
        }
        // The last one of all is the last one of its band too
        let own = hasCurrent ? names.firstIndex(of: bands[bands.count - 1]) : nil
        return (plot, names, own.map { ($0, plot.series[$0].x.count - 1) })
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
