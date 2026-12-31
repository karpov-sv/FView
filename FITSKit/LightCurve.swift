import CFITSIO
import Foundation

/// The points that a period is looked for in, by bands: each has a level and a shape of its own.
public struct LightCurve: Sendable {
    public struct Band: Sendable {
        /// Empty if there is only one.
        public let name: String
        /// The same for those that have the same shape: of one survey, in one filter.
        public let group: String
        public let times, values: [Double]
        public let errors: [Double]?

        public init(name: String, group: String? = nil, times: [Double], values: [Double], errors: [Double]?) {
            self.group = group ?? name
            (self.name, self.times, self.values, self.errors) = (name, times, values, errors?.count == values.count ? errors : nil)
        }
    }

    public let bands: [Band]
    /// d, h, min or s, if known.
    public let timeUnit: String?
    public let areMagnitudes: Bool
    /// The same for the same points, wherever they come from.
    public let fingerprint: Int

    public init(bands: [Band], timeUnit: String?, areMagnitudes: Bool) {
        self.bands = bands.filter { !$0.times.isEmpty }
        (self.timeUnit, self.areMagnitudes) = (timeUnit, areMagnitudes)
        var hasher = Hasher()
        for band in self.bands {
            func sum(_ values: [Double]) -> Double { values.reduce(0) { $1.isFinite ? $0 + $1 : $0 } }
            hasher.combine(band.times.count)
            hasher.combine(sum(band.times))
            hasher.combine(sum(band.values))
        }
        fingerprint = hasher.finalize()
    }

    /// Light curves plotted together. Nil if the first one is not such.
    public init?(_ plots: [(name: String, plot: Plot)]) {
        guard let first = plots.first?.plot, first.isLightCurve else { return nil }
        self.init(bands: plots.filter(\.plot.isLightCurve).flatMap { name, plot in
            plot.series.filter { !$0.isFlagged }.map { series in
                Band(name: [plots.count > 1 ? name : "", series.band ?? ""].filter { !$0.isEmpty }
                    .joined(separator: " "), group: Self.survey(plot, name) + " " + (series.band ?? ""), times: series.x, values: series.y, errors: series.error)
            }
        }, timeUnit: first.timeUnit, areMagnitudes: first.invertedY)
    }

    /// By the telescope, or by the letters that the name of the file begins with, as those of the sectors of TESS.
    private static func survey(_ plot: Plot, _ name: String) -> String {
        if let telescope = plot.telescope { return telescope.lowercased() }
        let letters = name.prefix { $0.isLetter }.lowercased()
        return letters.isEmpty ? name : letters
    }

    public var times: [Double] { bands.flatMap(\.times) }

    /// When it is the brightest or the faintest, by a smooth curve with this period: the time closest to the middle of all the points. Nil if they do not tell.
    ///
    /// By the band with the most points, as the maxima of the others may be earlier or later.
    /// - Parameter trendWindow: Of the trend to be fitted together with it, if there is one.
    public func extremum(period: Double, isBrightest: Bool, harmonics: Int = 3, trendWindow: Double? = nil) -> Double? {
        let bands = prepared().bands
        guard period > 0, period.isFinite, var band = bands.max(by: { $0.times.count < $1.times.count }), let start = band.times.min() else { return nil }
        band.times = band.times.map { $0 - start }
        guard let phase = PeriodFit.extremum(band, period: period, harmonics: harmonics, trend: trendWindow.map { ($0, Self.day(timeUnit)) }, isHighest: isBrightest != areMagnitudes) else { return nil }
        let count = bands.reduce(0) { $0 + $1.times.count }, middle = bands.reduce(0) { $0 + $1.times.reduce(0) { $0 + ($1 - start) } } / Double(count), first = phase * period
        return start + first + ((middle - first) / period).rounded() * period
    }

    /// Points to be used, with one over the squares of the errors, or ones if there are none in any of the bands.
    struct Prepared {
        /// The values are about their weighted mean, which is the level.
        var times: [Double], values: [Double], weights: [Double], level = 0.0, group = ""
    }

    /// Points without a positive error are left out, unless most of a band are such.
    func prepared() -> (bands: [Prepared], hasErrors: Bool) {
        var kept: [(times: [Double], values: [Double], errors: [Double]?, group: String)] = bands.compactMap { band in
            var rows = band.times.indices.filter { band.times[$0].isFinite && band.values[$0].isFinite }, errors: [Double]?
            if let all = band.errors {
                let known = rows.filter { all[$0].isFinite && all[$0] > 0 }
                if known.count * 2 > rows.count { (rows, errors) = (known, known.map { all[$0] }) }
            }
            // One point tells nothing but its own level
            return rows.count > 1 ? (rows.map { band.times[$0] }, rows.map { band.values[$0] }, errors, band.group) : nil
        }
        func scatter(_ values: [Double]) -> Double {
            let median = Periodogram.median(values)
            return 1.4826 * Periodogram.median(values.map { abs($0 - median) })
        }
        let hasErrors = kept.contains { $0.errors != nil }
        if hasErrors {
            // The others are not to weigh more than those with errors, so all their scatter is taken for one
            for i in kept.indices where kept[i].errors == nil { kept[i].errors = [Double](repeating: scatter(kept[i].values), count: kept[i].values.count) }
            kept.removeAll { $0.errors!.contains { $0 <= 0 } }
        }
        // Fluxes are compared by how much they change, unless they are about zero, as those of difference images
        if !areMagnitudes, kept.count > 1 {
            let medians = kept.map { Periodogram.median($0.values) }
            if zip(kept, medians).allSatisfy({ $1 > 3 * scatter($0.values) }) {
                for (i, median) in medians.enumerated() {
                    kept[i].values = kept[i].values.map { $0 / median }
                    kept[i].errors = kept[i].errors?.map { $0 / median }
                }
            }
        }
        return (kept.map { times, values, errors, group in
            let weights = errors?.map { 1 / ($0 * $0) } ?? [Double](repeating: 1, count: values.count), total = weights.reduce(0, +)
            let mean = zip(values, weights).reduce(0) { $0 + $1.0 * $1.1 } / total
            return Prepared(times: times, values: values.map { $0 - mean }, weights: weights, level: mean, group: group)
        }, hasErrors)
    }
}

// MARK: Bands of the rows

/// Which band each row of a table is in.
public struct RowBands: Sendable {
    /// By wavelength as far as it is known. There may be an empty one.
    public let names: [String]
    /// The number of its name for each row.
    let places: [Int]
    /// More of them are something else.
    public static let most = 12

    static func sorted(_ names: some Sequence<String>) -> [String] {
        func place(_ band: String) -> Int { band.lowercased().last.flatMap { Array("ugrizy").firstIndex(of: $0) } ?? 6 }
        return names.sorted { (place($0), $0) < (place($1), $1) }
    }

    /// Nil if there are too many of them.
    init?(_ rows: some Sequence<String>) {
        var known: [String: Int] = [:], found: [String] = [], places: [Int] = []
        for name in rows {
            if let place = known[name] {
                places.append(place)
                continue
            }
            guard found.count < Self.most else { return nil }
            known[name] = found.count
            places.append(found.count)
            found.append(name)
        }
        let names = Self.sorted(found), order = found.map { names.firstIndex(of: $0)! }
        (self.names, self.places) = (names, places.map { order[$0] })
    }

    /// The given rows of each band, by their places among those given.
    func split(_ rows: [Int]) -> [(name: String, places: [Int])] {
        var result = names.map { (name: $0, places: [Int]()) }
        for (i, row) in rows.enumerated() where places.indices.contains(row) { result[places[row]].places.append(i) }
        return result.filter { !$0.places.isEmpty }
    }
}

extension FITSColumn {
    /// Whether the values may be names of the bands, one in each cell.
    public var mayBeBand: Bool { isScalar && (isText && !isTextList || isNumeric && !isReal && ![TFLOAT, TDOUBLE].contains(abs(typeCode))) }

    /// That with the bands of the rows, by its name.
    public static func bandColumn(in columns: [FITSColumn]) -> FITSColumn? {
        let own = columns.filter(\.mayBeBand)
        func find(_ isIt: (String) -> Bool) -> FITSColumn? { own.first { isIt($0.name.lowercased()) } }
        return find { ["filter", "band", "fid", "filt", "flt", "passband", "filtercode", "phot_filter"].contains($0) }
            ?? find { name in (name.contains("filter") || name.contains("passband") || name.hasSuffix("band")) && !["num", "n_", "count", "width", "flag"].contains { name.contains($0) } }
            // Of the forced photometry of ATLAS
            ?? own.first { $0.isText && $0.name == "F" }
    }
}

extension FITSFile {
    /// The bands that a column has for the rows. Nil if there are too many different values for that.
    public func readRowBands(_ column: FITSColumn, of hdu: FITSHDU) throws -> RowBands? {
        guard case .table(let count, _) = hdu.content, column.mayBeBand else { return nil }
        if column.isNumeric { return RowBands(try readValues(column, of: hdu).lazy.map { $0.isFinite ? String(format: "%.0f", $0) : "" }) }
        try select(hdu)
        return RowBands((0..<count).lazy.map { self.cellText(column, of: hdu, row: $0).trimmingCharacters(in: .whitespaces) })
    }
}

/// Columns of a table against each other, a series for each band.
public struct RowPlot: Sendable {
    public var plot: Plot
    /// More points are plotted all together, to be shaded by their density. The light curve has its bands still.
    static let mostApart = 200_000
    /// Of the series. Empty if they are not by bands.
    public let bands: [String]
    /// Where the points of each series are among the rows shown. Nil if they are all in one.
    private let places: [[Int]]?
    /// The same for the bands of the light curve, also if they are plotted all together.
    private let split: [[Int]]
    /// Nil unless it is asked for.
    public let curve: LightCurve?

    /// - Parameters:
    ///   - order: The rows shown, one after another. Nil for all of them.
    ///   - time: The unit of the times, if this is a light curve.
    public init(x: [Double], y: [Double], error: [Double]?, bands: RowBands?, order: [Int]?, xLabel: String, yLabel: String, time: (unit: String?, areMagnitudes: Bool)?) {
        func shown(_ values: [Double]) -> [Double] { order.map { rows in rows.map { values[$0] } } ?? values }
        let xs = shown(x), ys = shown(y), errors = error.map(shown)
        plot = .points(x: xs, y: ys, xLabel: xLabel, yLabel: yLabel)
        let split = bands.map { $0.split(order ?? Array(x.indices)) } ?? []
        self.split = split.map(\.places)
        var series = [Plot.Series(x: xs, y: ys, error: errors)]
        if split.count > 1 {
            series = split.map { name, places in
                var series = Plot.Series(x: places.map { xs[$0] }, y: places.map { ys[$0] }, error: errors.map { error in places.map { error[$0] } })
                series.band = name
                return series
            }
        }
        if split.count > 1, xs.count <= Self.mostApart {
            plot.series = series
            (self.bands, places) = (split.map(\.name), split.map(\.places))
        } else {
            (self.bands, places) = ([], nil)
        }
        curve = time.map { [series] time in
            LightCurve(bands: series.map { .init(name: $0.band ?? "", times: $0.x, values: $0.y, errors: $0.error) }, timeUnit: time.unit, areMagnitudes: time.areMagnitudes)
        }
    }

    /// The points of the rows that are not shown.
    public static func others(x: [Double], y: [Double], than order: [Int]) -> Plot.Series {
        var isShown = [Bool](repeating: false, count: x.count)
        for row in order { isShown[row] = true }
        let rows = x.indices.filter { !isShown[$0] }
        return Plot.Series(x: rows.map { x[$0] }, y: rows.map { y[$0] })
    }

    /// With the trends of the bands taken off.
    public func without(_ trends: [Trend?]) -> Plot {
        if places != nil || split.count < 2 { return plot.without(trends) }
        var result = plot
        for (its, trend) in zip(split, trends) {
            guard let trend else { continue }
            let left = trend.removed(from: its.map { plot.series[0].y[$0] }, errors: nil, at: its.map { plot.series[0].x[$0] }).values
            for (i, value) in zip(its, left) { result.series[0].y[i] = value }
        }
        return result
    }

    /// The place of a point among the rows shown.
    public func row(series: Int, index: Int) -> Int? {
        guard let places else { return index }
        return places.indices.contains(series) && places[series].indices.contains(index) ? places[series][index] : nil
    }
}

extension FITSFile.ListPlot {
    /// Of the detections, and of the forced photometry where there are none at the same time. Limits are not measurements.
    public func curve(timeUnit: String?, areMagnitudes: Bool) -> LightCurve {
        func bands(_ kind: FITSFile.ListPlot.Kind) -> [String: Plot.Series] {
            Dictionary(zip(parts, plot.series).filter { $0.0.kind == kind }.map { ($0.0.band, $0.1) }, uniquingKeysWith: { first, _ in first })
        }
        let detected = bands(.detection), forced = bands(.forced)
        return LightCurve(bands: RowBands.sorted(Set(detected.keys).union(forced.keys)).map { name in
            var times: [Double] = [], values: [Double] = [], errors: [Double] = []
            func add(_ series: Plot.Series?, except known: Set<Double> = []) {
                guard let series else { return }
                for i in series.x.indices where series.y[i].isFinite && !known.contains(series.x[i]) {
                    times.append(series.x[i])
                    values.append(series.y[i])
                    errors.append(series.error?[i] ?? .nan)
                }
            }
            add(detected[name])
            add(forced[name], except: Set(times))
            return .init(name: name, times: times, values: values, errors: errors)
        }, timeUnit: timeUnit, areMagnitudes: areMagnitudes)
    }
}
