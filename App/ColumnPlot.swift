import FITSKit
import Observation
import SwiftUI

/// How the points of a plot look.
struct PlotMarkers: Equatable {
    /// Nil for as usual.
    var size: Double?
    /// One of `colours`, for points that are not by their bands.
    var colour = 0
    var opacity: Double?
    /// Whether crowded points are coloured by their density instead.
    var showsDensity = true

    static let colours: [(name: String, colour: NSColor)] = [("Accent", .controlAccentColor), ("Red", .systemRed), ("Orange", .systemOrange), ("Green", .systemGreen),
                                                             ("Teal", .systemTeal), ("Purple", .systemPurple), ("Brown", .systemBrown), ("Black", .labelColor)]
    /// Of the points left out by a filter: seen on both backgrounds, and not too dark where there are many.
    static let others = NSColor(name: nil) { NSColor(white: $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0.4 : 0.7, alpha: 1) }
}

/// One column of a table against another: the values of the rows that are shown, or the lists in the cells of a single row.
@MainActor @Observable
final class ColumnPlotModel {
    let columns: [FITSColumn]
    /// Indices in `columns`.
    var x: Int {
        didSet {
            guard x != oldValue else { return }
            // Of other times
            ownPeriod.clear()
            (binCount, binRange) = (nil, nil)
            if isOfLists { isHistogram = false }
            // Those that do not go together bring the other one with them, which then loads both
            if columns[x].isAlong(columns[y]) { load() } else { y = partner(of: x) }
        }
    }
    var y: Int {
        didSet {
            guard y != oldValue else { return }
            isInverted = columns[y].isMagnitude
            if columns[y].isAlong(columns[x]) { load() } else { x = partner(of: y) }
        }
    }
    /// Whether it is of the values of `x` alone, and not against another column.
    var isHistogram = false {
        didSet {
            guard isHistogram != oldValue else { return }
            hovered = nil
            if !isHistogram, tool == .filter { tool = .zoom }
            if !isHistogram, category != nil { category = nil }
            if isHistogram, isOfLists {
                if let i = columns.firstIndex(where: { !$0.isList }) { x = i } else { category = 0 }
            } else {
                load()
            }
        }
    }
    /// That the histogram is of instead of `x`, by its number in `textColumns`.
    var category: Int? {
        didSet {
            guard category != oldValue else { return }
            (binCount, binRange, histogram, ranked, hovered) = (nil, nil, nil, nil, nil)
            if category != nil { isHistogram = true } else if columns[x].isList { isHistogram = false }
            load()
        }
    }
    let textColumns: [FITSColumn]
    var sortsByName = false { didSet { if sortsByName != oldValue { arrange() } } }
    @ObservationIgnored private var texts: (column: Int, values: TextValues)?
    /// The values of it, as they are in the histogram.
    private(set) var ranked: TextValues.Ranked?
    /// What the histogram is of.
    private var binned: [Double]? { category == nil ? values[x] : ranked?.values }
    private var binnedColumn: FITSColumn { category.map { textColumns[$0] } ?? columns[x] }
    private var hasLogarithmicBins: Bool { isLogarithmicX && category == nil }
    /// Nil to choose it by the values.
    var binCount: Int? { didSet { if binCount != oldValue { arrange() } } }
    /// What the bins are for. Nil for all the values.
    var binRange: ClosedRange<Double>? { didSet { if binRange != oldValue { arrange() } } }
    private(set) var histogram: ColumnHistogram?
    /// Of the counts, apart from those of the column.
    var isLogarithmicCount = false
    var isFlippedCount = false
    /// Of the histogram in sight. Nil for all of it.
    var binsSeen: ClosedRange<Double>?
    @ObservationIgnored let histogramZoom = PlotZoom()
    /// Whether it is of the lists in the cells of a row.
    var isOfLists: Bool { category == nil && columns[x].isList }
    /// The row that these lists are in.
    var row: Int? { isOfLists ? table?.currentRow : nil }
    /// The detection of the alert itself, among those of the lists.
    private var current: PlotPoint?
    /// What each series is, for lists.
    private var parts: [FITSFile.ListPlot.Part] = []
    /// Whether to add to them what else there is.
    var showsForced = AppSettings.shared.showsForced { didSet { if showsForced != oldValue { load() } } }
    var showsLimits = AppSettings.shared.showsLimits { didSet { if showsLimits != oldValue { load() } } }
    var hasForced: Bool { isOfLists && FITSColumn.hasForced(x: columns[x], y: columns[y], in: columns) }
    var hasLimits: Bool { isOfLists && columns[y].limits(in: columns) != nil }
    private(set) var bands: [String] = []
    var isInverted: Bool
    var isFlippedX = false
    var isLogarithmicX = false {
        didSet {
            guard isLogarithmicX != oldValue, isHistogram else { return }
            if isLogarithmicX, let low = binRange?.lowerBound, low <= 0 { binRange = nil } else { arrange() }
        }
    }
    var isLogarithmicY = false
    private(set) var plot: Plot? {
        didSet { flat = nil }
    }
    private(set) var pointCount = 0
    private(set) var problem: String?
    var hovered: PlotPoint?
    var tool = PlotTool.zoom
    @ObservationIgnored let zoom = PlotZoom()

    /// The points to look for a period in. Nil unless they are plotted against the time.
    private(set) var curve: LightCurve?
    /// The times as dates, if it is known what they are counted from.
    private(set) var dates: DateAxis?
    /// The column with the bands of the rows, by its number in the table. Nil if they are not told apart.
    var bandColumn: Int? { didSet { if bandColumn != oldValue { load() } } }
    let bandColumns: [FITSColumn]
    /// Why the rows are not by their bands.
    private(set) var bandProblem: String?
    /// The errors of the values, by the names of the columns.
    private var errorColumn: Int? { isAgainstTime ? columns[y].errors(in: columns).flatMap { found in columns.firstIndex { $0.index == found.index } } : nil }
    private var isAgainstTime: Bool { !isHistogram && columns[x].isTimeOfPoints && x != y }
    @ObservationIgnored private let ownPeriod = PeriodModel()
    /// Of the lists in the rows seen, each being another object.
    @ObservationIgnored private var periods: [Int: PeriodModel] = [:]
    var period: PeriodModel {
        guard isOfLists else { return ownPeriod }
        if let known = periods[shownRow] { return known }
        let new = PeriodModel()
        periods[shownRow] = new
        return new
    }
    var isFolded: Bool { curve != nil && period.isFolded && period.period != nil }
    var showsPeriod: Bool { curve != nil && period.showsPlots }
    /// Of the plot, also when it is folded.
    var timeLabel: String { plot?.xLabel ?? "" }
    private var timeUnit: String? { FITSFile.timeUnit(columns[x], hdu.header) }

    /// Of the columns plotted, for all the rows of the file.
    @ObservationIgnored private var values: [Int: [Double]] = [:]
    /// The bands of all the rows, by the column that they are from.
    @ObservationIgnored private var rowBands: (column: Int, bands: RowBands?)?
    /// Those of the rows left out by the filter. Nil if they are not to be shown.
    private var others: Plot.Series?
    /// Which rows the points of each series are.
    private var rows: RowPlot?
    @ObservationIgnored private var generation = 0
    /// Nil once the file is closed, which may be while a column is still being read.
    private(set) weak var table: TableModel?
    private let hdu: FITSHDU
    private let reader: FileReader

    /// - Parameter column: Of the histogram to begin with. Nil for one column against another.
    init(table: TableModel, reader: FileReader, histogramOf column: FITSColumn? = nil) {
        self.table = table
        hdu = table.hdu
        self.reader = reader
        let columns = table.plottable
        self.columns = columns
        bandColumns = table.columns.filter(\.mayBeBand)
        let textColumns = table.columns.filter(\.isCategory)
        self.textColumns = textColumns
        let text = column.flatMap { column in textColumns.firstIndex { $0.index == column.index } } ?? (columns.isEmpty ? 0 : nil)
        bandColumn = FITSColumn.bandColumn(in: table.columns)?.index
        // A light curve, or the first two that are likely to be measurements
        let numbers = columns.indices.filter { !columns[$0].isList }
        var first: (x: Int, y: Int)
        if let curve = FITSColumn.lightCurve(in: columns) {
            first = (columns.firstIndex { $0.index == curve.x.index } ?? 0, columns.firstIndex { $0.index == curve.y.index } ?? 0)
        } else if numbers.isEmpty {
            first = (0, columns.indices.dropFirst().first { columns[$0].isAlong(columns[0]) } ?? 0)
        } else {
            let likely = numbers.filter { columns[$0].isReal } + numbers.filter { !columns[$0].isReal }
            first = (likely[0], likely[min(1, likely.count - 1)])
        }
        let own = column.flatMap { column in columns.firstIndex { $0.index == column.index && !$0.isList } }
        if let own { first = (own, columns[first.y].isList ? own : first.y) }
        (x, y) = first
        isInverted = !columns.isEmpty && columns[first.y].isMagnitude
        category = text
        isHistogram = own != nil || text != nil
        load()
    }

    func showHistogram(of column: FITSColumn) {
        if let i = textColumns.firstIndex(where: { $0.index == column.index }) {
            category = i
            return
        }
        guard let i = columns.firstIndex(where: { $0.index == column.index && !$0.isList }) else { return }
        (x, category) = (i, nil)
        isHistogram = true
    }

    /// What to plot against a column, when the other one is a value and this is a list, or the other way round.
    private func partner(of i: Int) -> Int {
        let others = columns.indices.filter { $0 != i && columns[$0].isAlong(columns[i]) }
        if columns[i].isList, let curve = FITSColumn.lightCurve(in: columns, along: columns[i]) {
            let index = curve.x.index == columns[i].index ? curve.y.index : curve.x.index
            if let found = others.first(where: { columns[$0].index == index }) { return found }
        }
        return others.first { columns[$0].isReal } ?? others.first ?? i
    }

    private static func title(_ column: FITSColumn) -> String { column.name + (column.unit.map { ", \($0)" } ?? "") }

    func load() {
        generation += 1
        if isOfLists { return loadLists() }
        parts = []
        let asked = generation, hdu = hdu, x = x, y = y, error = errorColumn, band = isAgainstTime ? bandColumns.first { $0.index == bandColumn } : nil
        let isHistogram = isHistogram, text = category.map { textColumns[$0] }
        Task {
            // It may be asked for something else at once
            guard asked == generation else { return }
            do {
                if let text {
                    if texts?.column != text.index {
                        let new = try await reader.read { try $0.readTextValues(text, of: hdu) }
                        guard asked == generation else { return }
                        texts = (text.index, new)
                    }
                    problem = nil
                    return arrange()
                }
                let wanted = isHistogram ? [x] : Set([x, y] + (error.map { [$0] } ?? []))
                values = values.filter { wanted.contains($0.key) }
                for i in wanted where values[i] == nil {
                    let column = columns[i]
                    let new = try await reader.read { try $0.readValues(column, of: hdu) }
                    guard asked == generation else { return }
                    values[i] = new
                }
                if let band, rowBands?.column != band.index {
                    let new = try await reader.read { try $0.readRowBands(band, of: hdu) }
                    guard asked == generation else { return }
                    rowBands = (band.index, new)
                }
                problem = nil
            } catch {
                guard asked == generation else { return }
                problem = "The column cannot be read"
                (plot, curve, bands, histogram) = (nil, nil, [], nil)
                return
            }
            arrange()
        }
    }

    /// Reads the lists of another row, if it is another one.
    func followRow() { if isOfLists, row != askedRow { load() } }

    private func loadLists() {
        values = [:]
        askedRow = row
        guard let row, let table else {
            (plot, curve) = (nil, nil)
            return
        }
        let asked = generation, hdu = hdu, x = columns[x], y = columns[y], all = table.columns, withForced = showsForced, withLimits = showsLimits
        Task {
            do {
                let new = try await reader.read { try $0.plotLists(of: hdu, row: row, x: x, y: y, columns: all, withForced: withForced, withLimits: withLimits) }
                guard asked == generation else { return }
                hovered = nil
                problem = nil
                plot = new.plot
                (bands, parts) = (new.bands, new.parts)
                current = new.current.map { PlotPoint(series: $0.series, index: $0.index) }
                shownRow = row
                curve = x.isTimeOfPoints && x.index != y.index ? new.curve(timeUnit: timeUnit, areMagnitudes: y.isMagnitude) : nil
                dates = curve.flatMap { DateAxis(x, hdu.header, times: $0.times) }
                typicalRange = new.plot.typicalRange
                pointCount = zip(new.plot.series, new.parts).filter { $1.kind == .detection }.map(\.0).reduce(0) { $0 + zip($1.x, $1.y).reduce(0) { $0 + ($1.0.isFinite && $1.1.isFinite ? 1 : 0) } }
                hasNonPositive = (new.plot.series.contains { $0.x.contains { $0 <= 0 } }, new.plot.series.contains { $0.y.contains { $0 <= 0 } })
            } catch {
                guard asked == generation else { return }
                problem = "Row \(row + 1): \(error.localizedDescription)"
                (plot, curve) = (nil, nil)
                (bands, parts) = ([], [])
            }
        }
    }

    /// Takes the points of the rows as they are shown now, in the same order.
    func arrange() {
        if isOfLists { return load() }
        if isHistogram { return arrangeHistogram() }
        // Still being read, and to come here once it is
        guard let table, let xs = values[x], let ys = values[y] else { return }
        // It may be another column by now, with its errors still to be read
        let error = errorColumn, errors = error.flatMap { values[$0] }, isAgainstTime = isAgainstTime
        guard error == nil || errors != nil else { return }
        let wanted = isAgainstTime ? bandColumn : nil, known = wanted.flatMap { rowBands?.column == $0 ? rowBands : nil }
        guard wanted == nil || known != nil else { return }
        generation += 1
        let asked = generation, order = table.order, xLabel = Self.title(columns[x]), yLabel = Self.title(columns[y]), ofRows = known?.bands
        let showsOthers = table.plotsAll && !table.filter.isEmpty
        let time = isAgainstTime ? (unit: timeUnit, areMagnitudes: columns[y].isMagnitude) : nil
        bandProblem = known != nil && ofRows == nil ? "There are more than \(RowBands.most) different values, so these are not bands" : nil
        Task {
            let (new, others, range, count, nonPositive) = await Task.detached { () -> (RowPlot, Plot.Series?, ClosedRange<Double>?, Int, (x: Bool, y: Bool)) in
                let new = RowPlot(x: xs, y: ys, error: errors, bands: ofRows, order: order, xLabel: xLabel, yLabel: yLabel, time: time), all = new.plot.series
                let others = showsOthers ? order.map { RowPlot.others(x: xs, y: ys, than: $0) } : nil
                // That of all, for the plot to stay in its place as the filter changes
                let whole = others == nil ? new : RowPlot(x: xs, y: ys, error: nil, bands: ofRows, order: nil, xLabel: "", yLabel: "", time: nil)
                return (new, others, whole.plot.typicalRange, all.reduce(0) { $0 + zip($1.x, $1.y).reduce(0) { $0 + ($1.0.isFinite && $1.1.isFinite ? 1 : 0) } },
                        (x: all.contains { $0.x.contains { $0 <= 0 } }, y: all.contains { $0.y.contains { $0 <= 0 } }))
            }.value
            guard asked == generation else { return }
            hovered = nil
            (plot, rows, bands, curve) = (new.plot, new, new.bands, new.curve)
            self.others = others
            dates = curve != nil ? DateAxis(columns[x], hdu.header, times: xs) : nil
            typicalRange = range
            pointCount = count
            hasNonPositive = nonPositive
        }
    }

    private func arrangeHistogram() {
        let texts = category.flatMap { i in self.texts.flatMap { $0.column == textColumns[i].index ? $0.values : nil } }, known = values[x]
        guard let table, category == nil ? known != nil : texts != nil else { return }
        generation += 1
        let asked = generation, order = table.order, withAll = table.plotsAll && !table.filter.isEmpty, range = binRange, count = binCount
        let isOfIntegers = texts != nil || !columns[x].isReal, isLogarithmic = hasLogarithmicBins, byName = sortsByName
        Task {
            let (new, ranked) = await Task.detached { () -> (ColumnHistogram?, TextValues.Ranked?) in
                let ranked = texts?.ranked(rows: withAll ? nil : order, byName: byName)
                return (ColumnHistogram(ranked?.values ?? known ?? [], rows: order, withAll: withAll, range: ranked?.range ?? range, count: ranked?.names.count ?? count,
                                        isOfIntegers: isOfIntegers, isLogarithmic: isLogarithmic), ranked)
            }.value
            guard asked == generation else { return }
            hovered = nil
            (plot, rows, bands, curve, others) = (nil, nil, [], nil, nil)
            (histogram, self.ranked) = (new, ranked)
        }
    }

    private var histogramData: PlotData {
        var data = PlotData(series: [], xLabel: Self.title(binnedColumn), yLabel: "Number of rows")
        guard let histogram else { return data }
        data.names = ranked?.names ?? []
        let edges = histogram.bins.edges, middles = zip(edges, edges.dropFirst()).map { ($0 + $1) / 2 }
        func bars(_ counts: [Int], _ name: String, _ colour: NSColor) -> PlotData.Series { .init(x: middles, y: counts.map(Double.init), style: .bars, edges: edges, colour: colour, name: name) }
        data.series = [bars(histogram.counts, "rows", .controlAccentColor)]
        if let all = histogram.all {
            var behind = bars(all, "all rows", PlotMarkers.others)
            (behind.isBehind, behind.isReadable) = (true, false)
            data.series.append(behind)
        }
        if let selected {
            var own = bars(selected, "selected", .systemOrange)
            (own.isReadable, own.opacity) = (false, 1)
            data.series.append(own)
        }
        let low = edges[0], high = edges[edges.count - 1]
        if hasLogarithmicBins, low > 0 {
            let margin = pow(high / low, 0.02)
            data.xRange = (low / margin)...(high * margin)
        } else {
            data.xRange = (low - (high - low) * 0.02)...(high + (high - low) * 0.02)
        }
        (data.isInverted, data.isFlippedX, data.isLogarithmicX) = (isFlippedCount, isFlippedX, hasLogarithmicBins)
        return data
    }

    /// How many of the selected rows are in each bin. Nil if there are none.
    private var selected: [Int]? {
        guard let histogram, let chosen = table?.selection.rows, !chosen.isEmpty, let values = binned else { return nil }
        return histogram.bins.counts(chosen.lazy.filter { $0 < values.count }.map { values[$0] })
    }

    /// Makes the bins anew for what is in sight.
    func rebin() {
        guard let binsSeen else { return }
        binRange = binsSeen
    }

    private var histogramReadout: String {
        guard let histogram else { return binned == nil ? "" : hasLogarithmicBins ? "no values above zero" : "no values" }
        let edges = histogram.bins.edges, isOfIntegers = histogram.bins.isOfIntegers
        func rows(_ count: Int) -> String { "\(count) row\(count == 1 ? "" : "s")" }
        if let i = hovered?.index, i < histogram.counts.count {
            let count = histogram.counts[i], name = binnedColumn.name, total = histogram.total + (ranked == nil ? 0 : histogram.outside)
            // What is in it, and not the edges between
            let low = isOfIntegers ? edges[i] + 0.5 : edges[i], high = isOfIntegers ? edges[i + 1] - 0.5 : edges[i + 1]
            let text = ranked.map { "\(name) = \($0.names[i])" }
            return (text ?? (isOfIntegers && low == high ? String(format: "%@ = %.0f", name, low) : String(format: isOfIntegers ? "%@ from %.0f to %.0f" : "%@ from %.6g to %.6g", name, low, high)))
                + "   " + rows(count) + (total > 0 ? String(format: "   %.3g%%", Double(count) / Double(total) * 100) : "")
                + (histogram.all.map { "   \($0[i]) without the filter" } ?? "") + (selected.map { "   \($0[i]) selected" } ?? "")
        }
        if let ranked {
            return rows(histogram.total + histogram.outside) + "   \(ranked.count) value\(ranked.count == 1 ? "" : "s")"
                + (histogram.outside > 0 ? "   \(rows(histogram.outside)) with others than the \(ranked.names.count) most frequent" : "")
                + (histogram.undefined > 0 ? "   \(histogram.undefined) without a value" : "")
        }
        let bins = histogram.bins.count, width = edges[1] - edges[0]
        return rows(histogram.total) + "   \(bins) bin\(bins == 1 ? "" : "s")" + (isLogarithmicX ? "" : String(format: " of %.4g", width))
            + (histogram.undefined > 0 ? "   \(histogram.undefined) without a value" : "")
            + (histogram.outside > 0 ? "   \(histogram.outside) " + (binRange != nil ? "out of the range" : "not above zero") : "")
    }

    private var typicalRange: ClosedRange<Double>?
    /// The plot without these trends.
    @ObservationIgnored private var flat: (plot: Plot, range: ClosedRange<Double>?, by: PeriodModel.Removal)?

    /// The trends of the series plotted. Nil if they are to stay.
    private var trends: [Trend?]? {
        guard let curve, let plot, let all = period.trends(of: curve) else { return nil }
        guard isOfLists else { return all }
        return plot.series.indices.map { i in i < parts.count ? curve.bands.firstIndex { $0.name == parts[i].band }.flatMap { all[$0] } : nil }
    }

    /// What is plotted without the trends.
    private func flattened(_ plot: Plot, _ curve: LightCurve) -> (plot: Plot, range: ClosedRange<Double>?) {
        guard let removal = period.removal(of: curve), let trends else { return (plot, typicalRange) }
        if let flat, flat.by == removal { return (flat.plot, flat.range) }
        let new = isOfLists ? plot.without(trends) : rows?.without(trends) ?? plot
        flat = (new, new.typicalRange, removal)
        return (new, new.typicalRange)
    }
    /// The one that the lists plotted are of.
    private var shownRow = 0
    /// The one that they were asked of last.
    @ObservationIgnored private var askedRow: Int?
    /// Whether there are values with no place on a logarithmic scale.
    private var hasNonPositive = (x: false, y: false)

    var data: PlotData {
        if isHistogram { return histogramData }
        guard var plot else { return PlotData(series: [], xLabel: "", yLabel: "") }
        var typicalRange = typicalRange
        if period.isFlat, let curve { (plot, typicalRange) = flattened(plot, curve) }
        var data = PlotData(series: plot.series.map { .init(x: $0.x, y: $0.y, style: .points, error: isOfLists ? $0.error : nil) }, xLabel: plot.xLabel, yLabel: plot.yLabel)
        data.isPlane = true
        if isOfLists {
            for (i, part) in parts.enumerated() where i < data.series.count {
                // The same for all that is of a band
                data.series[i].colour = bands.firstIndex(of: part.band).map { Self.colour(of: part.band, $0) } ?? .controlAccentColor
                data.series[i].name = part.band
                data.series[i].symbol = part.kind == .detection ? .disc : part.kind == .forced ? .circle : .limit
            }
            data.legend = bands.enumerated().map { ($1, Self.colour(of: $1, $0)) }
            // Alerts have the times without detections too
            let xs = plot.series.lazy.flatMap { zip($0.x, $0.y) }.filter { $0.0.isFinite && $0.1.isFinite }.map(\.0)
            if !isLogarithmicX, let low = xs.min(), let high = xs.max(), low < high {
                // For the points at the ends not to be on the frame
                data.xRange = (low - (high - low) * 0.02)...(high + (high - low) * 0.02)
            }
        }
        if !isOfLists, !bands.isEmpty {
            for (i, band) in bands.enumerated() where i < data.series.count { (data.series[i].name, data.series[i].colour) = (band, Self.colour(of: band, i)) }
            data.legend = bands.enumerated().map { ($1.isEmpty ? "none" : $1, Self.colour(of: $1, $0)) }
        }
        data.yRange = typicalRange
        data.isInverted = isInverted
        let markers = table?.markers ?? PlotMarkers()
        data.showsDensity = !isOfLists && bands.isEmpty && markers.showsDensity
        data.pointSize = markers.size.map { CGFloat($0) } ?? usualSize
        data.opacity = markers.opacity.map { CGFloat($0) }
        if hasOneColour { data.series[0].colour = PlotMarkers.colours[markers.colour].colour }
        // They have no trend of their own to be taken off
        if !isOfLists, !period.isFlat || curve == nil, let others {
            data.series.append(.init(x: others.x, y: others.y, style: .points, opacity: 0.5, colour: PlotMarkers.others, isBehind: true, isReadable: false))
        }
        data.isFlippedX = isFlippedX
        data.isLogarithmicX = isLogarithmicX
        guard isFolded, let curve else {
            if !period.isFlat, let trends { data.addTrends(trends) }
            return data
        }
        (data.isLogarithmicX, data.isFlippedX) = (false, false)
        // Alerts have too few points for medians
        return period.folded(data, curve, measured: isOfLists ? [] : Array(plot.series.indices))
    }

    /// Of the points, if it is not chosen.
    var usualSize: CGFloat { isOfLists && (plot?.pointCount ?? 0) < 1000 ? 5 : 3 }
    /// Whether the points are not by their bands.
    var hasOneColour: Bool { !isOfLists && bands.isEmpty && plot?.series.isEmpty == false }
    var canPlotAll: Bool { !isOfLists && table?.filter.isEmpty == false }

    /// The usual ones for the filters, those of ZTF being numbers, and any for others.
    static func colour(of band: String, _ i: Int) -> NSColor {
        let own: [String: NSColor] = ["u": .systemPurple, "g": .systemGreen, "r": .systemRed, "i": .systemOrange, "z": .systemBrown, "y": .labelColor,
                                      "1": .systemGreen, "2": .systemRed, "3": .systemOrange]
        let others: [NSColor] = [.controlAccentColor, .systemPink, .systemTeal, .systemIndigo, .systemYellow, .systemMint]
        return own[band.count == 1 ? band.lowercased() : String(band.suffix(1)).lowercased()] ?? others[i % others.count]
    }

    /// Each point is there a few times when folded.
    private func original(_ point: PlotPoint) -> PlotPoint? {
        guard let plot, point.series < plot.series.count, !plot.series[point.series].x.isEmpty else { return nil }
        let count = plot.series[point.series].x.count
        return point.index < count * (isFolded ? PeriodModel.copies : 1) ? PlotPoint(series: point.series, index: point.index % count) : nil
    }

    /// Selects the rows of a bin, or adds them to those selected, or takes them off if they all are.
    private func select(bin i: Int, isExtending: Bool) {
        guard let histogram, let table, let values = binned, i < histogram.bins.count else { return }
        let low = histogram.bins.edges[i], high = histogram.bins.edges[i + 1], isLast = i == histogram.bins.count - 1
        func isIn(_ row: Int) -> Bool { values[row] >= low && (values[row] < high || isLast && values[row] == high) }
        var found = IndexSet()
        if let order = table.order {
            // In the order of the file, as otherwise each would have to look for its place
            var isFound = [Bool](repeating: false, count: values.count)
            for row in order where isIn(row) { isFound[row] = true }
            for row in isFound.indices where isFound[row] { found.insert(row) }
        } else {
            for row in values.indices where isIn(row) { found.insert(row) }
        }
        let now = table.selection.rows
        table.selection.rows = !isExtending ? found : found.isSubset(of: now) ? now.subtracting(found) : now.union(found)
    }

    /// Adds a range of the histogram to the filter of the table.
    func filter(_ range: ClosedRange<Double>) {
        if let ranked {
            guard let last = ranked.names.indices.last else { return }
            func place(_ value: Double) -> Int { min(max(Int(value), 0), last) }
            // The one that it is within, if it is that narrow
            let low = place(range.lowerBound.rounded(.up)), high = place(range.upperBound.rounded(.down)), middle = place(((range.lowerBound + range.upperBound) / 2).rounded())
            table?.filter(binnedColumn, by: RangeFilter.condition(binnedColumn, isAnyOf: Array(ranked.names[low <= high ? low...high : middle...middle])), otherwise: "A value with quotes of both kinds cannot be in a filter")
        } else if isHistogram, let histogram { table?.filter(columns[x], in: range, isOfIntegers: histogram.bins.isOfIntegers) }
    }

    func select(_ point: PlotPoint) {
        if isHistogram { return select(bin: point.index, isExtending: !NSEvent.modifierFlags.isDisjoint(with: [.shift, .command])) }
        if !isOfLists, !isHistogram, let point = original(point), let row = rows?.row(series: point.series, index: point.index) { table?.onSelect?(row) }
    }

    private func date(_ time: Double, _ isShown: Bool) -> String { isShown && curve != nil ? dates.map { $0.text(time) + "   " } ?? "" : "" }

    private func phase(of time: Double) -> String {
        guard isFolded, let curve, let phase = period.phase(of: time, in: curve) else { return "" }
        return String(format: "   phase %.4f", phase)
    }

    func readout(showsDates: Bool) -> String {
        if let problem { return problem }
        if isHistogram { return histogramReadout }
        guard let plot, let table else { return "" }
        let hovered = hovered.flatMap(original)
        if isOfLists {
            let row = "row \(shownRow + 1)   "
            guard let hovered else {
                func count(_ kind: FITSFile.ListPlot.Kind) -> Int { zip(plot.series, parts).reduce(0) { $0 + ($1.1.kind == kind ? $1.0.x.count : 0) } }
                let forced = count(.forced), limits = count(.limit)
                return row + (plot.pointCount == 0 ? "nothing in the lists" : "\(pointCount) point\(pointCount == 1 ? "" : "s")"
                    + (forced > 0 ? "   \(forced) forced" : "") + (limits > 0 ? "   \(limits) limit\(limits == 1 ? "" : "s")" : "")
                    + (typicalRange == nil || isLogarithmicY ? "" : "   far values are out of the range"))
            }
            let series = plot.series[hovered.series], i = hovered.index, part = hovered.series < parts.count ? parts[hovered.series] : nil
            let error = series.error.flatMap { $0[i].isFinite ? String(format: " ± %.3g", $0[i]) : nil } ?? ""
            return row + date(series.x[i], showsDates) + String(format: "%@ = %.10g   %@ %@ %.8g", columns[x].name, series.x[i], columns[y].name, part?.kind == .limit ? ">" : "=", series.y[i]) + error + phase(of: series.x[i])
                + (part.map { $0.band.isEmpty ? "" : "   " + $0.band } ?? "")
                + (part?.kind == .forced ? "   forced" : part?.kind == .limit ? "   not detected" : hovered == current ? "   this alert" : "")
        }
        guard let hovered, let row = rows?.row(series: hovered.series, index: hovered.index) else {
            return "\(pointCount) points" + (others.map { "   \($0.x.count) filtered out" } ?? "") + (typicalRange == nil || isLogarithmicY ? "" : "   far values are out of the range")
                + (isLogarithmicX && hasNonPositive.x || isLogarithmicY && hasNonPositive.y ? "   values not above zero are not shown" : "")
        }
        let series = plot.series[hovered.series], time = series.x[hovered.index]
        return date(time, showsDates) + String(format: curve == nil ? "%@ = %.8g   %@ = %.8g" : "%@ = %.10g   %@ = %.8g", columns[x].name, time, columns[y].name, series.y[hovered.index])
            + phase(of: time) + (series.band.map { "   " + ($0.isEmpty ? "no band" : $0) } ?? "") + "   row \(table.fileRow(row) + 1)"
    }
}

/// Which column of a table tells the bands of its rows.
struct BandPicker: View {
    @Bindable var model: ColumnPlotModel

    var body: some View {
        if !model.isOfLists, !model.bandColumns.isEmpty {
            InspectorRow("Bands") {
                Picker("Bands", selection: $model.bandColumn) {
                    Text("None").tag(Int?.none)
                    ForEach(model.bandColumns, id: \.index) { Text(verbatim: $0.name).tag(Int?.some($0.index)) }
                }
                .labelsHidden()
            }
            .help("The column that tells which band each row is in. The bands are searched together, each with its own level and shape")
            if let problem = model.bandProblem { Text(problem).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

struct ColumnPlotPane: View {
    @Bindable var viewer: ViewerModel
    @Bindable var model: ColumnPlotModel
    let isDetached: Bool
    let toggleWindow: () -> Void
    @AppStorage("periodogramHeight") private var periodogramHeight = 200.0

    var body: some View {
        VStack(spacing: 0) {
            SwitchBar { controls } switches: { switches }
            .controlSize(.small)
            .padding(8)
            PlotPane(data: model.data.with(viewer.showsDates && !model.isFolded && model.curve != nil ? model.dates : nil), zoom: model.isHistogram ? model.histogramZoom : model.isFolded ? model.period.foldedZoom : model.zoom,
                     isLogarithmic: model.isHistogram ? model.isLogarithmicCount : model.isLogarithmicY, showsGrid: viewer.showsPlotGrid, tool: model.tool,
                     onSelect: { model.filter($0) }, onClick: { model.select($0) }, onHover: { model.hovered = $0 }, onZoom: { if model.isHistogram, model.binsSeen != $0 { model.binsSeen = $0 } })
            HStack {
                ColumnReadout(model: model, showsDates: viewer.showsDates)
                BandLegend(bands: model.bands)
            }
            .padding(.trailing, 8)
            if let curve = model.curve, model.showsPeriod {
                PaneDivider(height: $periodogramHeight, range: 120...600)
                PeriodPane(viewer: viewer, model: model.period, curve: curve, xLabel: model.timeLabel, dates: model.dates).frame(maxHeight: periodogramHeight)
            }
        }
        // It may have changed while the plot was out of sight
        .onChange(of: model.row, initial: true) { model.followRow() }
    }

    @ViewBuilder
    private var controls: some View {
        Picker("Tool", selection: $model.tool) {
            ForEach([PlotTool.pan, .zoom] + (model.isHistogram ? [.filter] : []), id: \.self) {
                Label($0.title, systemImage: $0.symbol).help($0 == .filter ? "Drag over a range to add it to the filter of the table" : $0.title)
            }
        }
        .pickerStyle(.segmented)
        .labelStyle(.iconOnly)
        .labelsHidden()
        .fixedSize()
        axis("X", xChoice, isLogarithmic: $model.isLogarithmicX, isFlipped: $model.isFlippedX, hasLogarithm: model.category == nil)
        if model.isHistogram {
            axis("Y", yChoice, isLogarithmic: $model.isLogarithmicCount, isFlipped: $model.isFlippedCount)
            if model.category == nil { BinControls(model: model) } else {
                Picker("Order", selection: $model.sortsByName) {
                    Text("By Count").tag(false)
                    Text("By Name").tag(true)
                }
                .fixedSize()
                .help("The order of the bars. When there are too many values, only the \(TextValues.most) most frequent are shown")
            }
        } else {
            axis("Y", yChoice, isLogarithmic: $model.isLogarithmicY, isFlipped: $model.isInverted)
        }
        if model.hasForced { Toggle("Forced", isOn: $model.showsForced).toggleStyle(.button).help("Forced photometry, as open circles") }
        if model.hasLimits { Toggle("Limits", isOn: $model.showsLimits).toggleStyle(.button).help("Limiting magnitudes where there was no detection, as arrows") }
    }

    private static let histogram = -1

    /// A column of numbers or lists, or one of text, for a histogram only.
    private var xChoice: Binding<Int> {
        Binding(get: { model.category.map { Self.histogram - 1 - $0 } ?? model.x }, set: { new in
            if new < Self.histogram { model.category = Self.histogram - 1 - new } else { (model.x, model.category) = (new, nil) }
        })
    }

    /// A column, or none for a histogram.
    private var yChoice: Binding<Int> {
        Binding(get: { model.isHistogram ? Self.histogram : model.y }, set: { new in
            if new == Self.histogram {
                model.isHistogram = true
            } else {
                model.isHistogram = false
                model.y = new
            }
        })
    }

    @ViewBuilder
    private var switches: some View {
        if model.curve != nil {
            FoldToggle(model: model.period)
            DetrendToggle(model: model.period)
        }
        if model.curve != nil, model.dates != nil { DatesToggle(viewer: viewer).disabled(model.isFolded) }
        if model.canPlotAll, let table = model.table {
            Toggle(model.isHistogram ? "All rows" : "All points", isOn: Binding(get: { table.plotsAll }, set: { table.plotsAll = $0 }))
                .help(model.isHistogram ? "Show the histogram of all rows too, in grey behind that of the filtered ones" : "Show the points that the filter leaves out too, in grey behind the others")
        }
        Toggle("Grid", isOn: $viewer.showsPlotGrid)
        if let table = model.table, !model.isHistogram { MarkersButton(table: table, plot: model) }
        PlotWindowButton(isDetached: isDetached, action: toggleWindow)
    }

    @ViewBuilder
    private func axis(_ title: String, _ selection: Binding<Int>, isLogarithmic: Binding<Bool>, isFlipped: Binding<Bool>, hasLogarithm: Bool = true) -> some View {
        Picker(title, selection: selection) {
            let lists = model.columns.indices.filter { model.columns[$0].isList }
            if title == "Y", lists.count < model.columns.count || !model.textColumns.isEmpty {
                Text("Histogram").tag(Self.histogram)
                Divider()
            }
            ForEach(model.columns.indices.filter { !model.columns[$0].isList }, id: \.self) { Text(model.columns[$0].name) }
            if !lists.isEmpty {
                Section("Lists of the selected row") { ForEach(lists, id: \.self) { Text(model.columns[$0].name) } }
            }
            if title == "X", !model.textColumns.isEmpty {
                Section("Text, as a histogram") { ForEach(model.textColumns.indices, id: \.self) { Text(model.textColumns[$0].name).tag(Self.histogram - 1 - $0) } }
            }
        }
        .frame(maxWidth: 170)
        Toggle("Log", isOn: isLogarithmic).toggleStyle(.button).disabled(!hasLogarithm).help("Logarithmic \(title) axis").accessibilityLabel("Log \(title)")
        Toggle("Flip", isOn: isFlipped).toggleStyle(.button).help("\(title) axis the other way round").accessibilityLabel("Flip \(title)")
    }
}

private struct BinControls: View {
    @Bindable var model: ColumnPlotModel

    private var count: Binding<Int> {
        Binding(get: { model.binCount ?? model.histogram?.bins.count ?? 1 }, set: { model.binCount = min(max($0, 1), HistogramBins.most) })
    }

    var body: some View {
        HStack(spacing: 4) {
            Text("Bins")
            TextField("Bins", value: count, format: .number.grouping(.never)).textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 44).labelsHidden()
            Stepper("Bins") { count.wrappedValue += max(count.wrappedValue / 10, 1) } onDecrement: { count.wrappedValue -= max(count.wrappedValue / 10, 1) }.labelsHidden()
        }
        .fixedSize()
        .help("How many bins there are. Those of whole numbers may be fewer, for each to have as many numbers")
        if model.binCount != nil { Button("Auto") { model.binCount = nil }.help("Choose the number of bins by the values") }
        Button("Rebin") { model.rebin() }.disabled(model.binsSeen == nil).help("Make the bins anew for the range in sight")
        if model.binRange != nil { Button("All Values") { model.binRange = nil }.help("Make the bins for all the values again") }
    }
}

private struct MarkersButton: View {
    @Bindable var table: TableModel
    let plot: ColumnPlotModel
    @State private var isShown = false

    var body: some View {
        Button { isShown.toggle() } label: { Image(systemName: "smallcircle.filled.circle") }
            .help("Size, colour and opacity of the markers")
            .accessibilityLabel("Markers")
            .popover(isPresented: $isShown, arrowEdge: .bottom) { controls }
    }

    private var controls: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                Text("Size")
                Slider(value: Binding(get: { table.markers.size ?? plot.usualSize }, set: { table.markers.size = $0 }), in: 1...15).frame(width: 170).accessibilityLabel("Size")
            }
            GridRow {
                Text("Opacity")
                Slider(value: Binding(get: { table.markers.opacity ?? 0.6 }, set: { table.markers.opacity = $0 }), in: 0.05...1).accessibilityLabel("Opacity")
            }
            GridRow {
                Text("Colour")
                HStack(spacing: 5) {
                    ForEach(PlotMarkers.colours.indices, id: \.self) { i in
                        Button { table.markers.colour = i } label: {
                            Circle().fill(Color(PlotMarkers.colours[i].colour)).frame(width: 14, height: 14)
                                .padding(2).overlay { if table.markers.colour == i { Circle().stroke(.primary, lineWidth: 1.5) } }
                        }
                        .buttonStyle(.plain).help(PlotMarkers.colours[i].name).accessibilityLabel(PlotMarkers.colours[i].name)
                    }
                }
                .disabled(!plot.hasOneColour)
                .opacity(plot.hasOneColour ? 1 : 0.4)
                .help(plot.hasOneColour ? "" : "The bands have colours of their own")
            }
            if plot.hasOneColour {
                Toggle("Colour crowded points by density", isOn: $table.markers.showsDensity).gridCellColumns(2)
                    .help("When there are too many points to tell apart. Their size, colour and opacity are not used then")
            }
            Button("Reset") { table.markers = PlotMarkers() }.disabled(table.markers == PlotMarkers()).gridCellColumns(2)
        }
        .controlSize(.small)
        .padding(12)
    }
}

/// By itself, for moving the pointer not to update the plot.
private struct ColumnReadout: View {
    let model: ColumnPlotModel
    let showsDates: Bool

    var body: some View {
        Text(model.readout(showsDates: showsDates))
            .textSelection(.enabled)
            .font(.callout.monospacedDigit())
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .frame(height: 22)
    }
}
