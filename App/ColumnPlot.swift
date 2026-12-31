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
    /// Whether it is of the lists in the cells of a row.
    var isOfLists: Bool { columns[x].isList }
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
    var isLogarithmicX = false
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
    private var isAgainstTime: Bool { columns[x].isTimeOfPoints && x != y }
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

    init(table: TableModel, reader: FileReader) {
        self.table = table
        hdu = table.hdu
        self.reader = reader
        let columns = table.plottable
        self.columns = columns
        bandColumns = table.columns.filter(\.mayBeBand)
        bandColumn = FITSColumn.bandColumn(in: table.columns)?.index
        // A light curve, or the first two that are likely to be measurements
        let numbers = columns.indices.filter { !columns[$0].isList }, first: (x: Int, y: Int)
        if let curve = FITSColumn.lightCurve(in: columns) {
            first = (columns.firstIndex { $0.index == curve.x.index } ?? 0, columns.firstIndex { $0.index == curve.y.index } ?? 0)
        } else if numbers.isEmpty {
            first = (0, columns.indices.dropFirst().first { columns[$0].isAlong(columns[0]) } ?? 0)
        } else {
            let likely = numbers.filter { columns[$0].isReal } + numbers.filter { !columns[$0].isReal }
            first = (likely[0], likely[min(1, likely.count - 1)])
        }
        (x, y) = first
        isInverted = columns[first.y].isMagnitude
        load()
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
        Task {
            do {
                let wanted = Set([x, y] + (error.map { [$0] } ?? []))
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
                (plot, curve, bands) = (nil, nil, [])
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

    func select(_ point: PlotPoint) {
        if !isOfLists, let point = original(point), let row = rows?.row(series: point.series, index: point.index) { table?.onSelect?(row) }
    }

    private func date(_ time: Double, _ isShown: Bool) -> String { isShown && curve != nil ? dates.map { $0.text(time) + "   " } ?? "" : "" }

    private func phase(of time: Double) -> String {
        guard isFolded, let curve, let phase = period.phase(of: time, in: curve) else { return "" }
        return String(format: "   phase %.4f", phase)
    }

    func readout(showsDates: Bool) -> String {
        if let problem { return problem }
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
            PlotPane(data: model.data.with(viewer.showsDates && !model.isFolded && model.curve != nil ? model.dates : nil), zoom: model.isFolded ? model.period.foldedZoom : model.zoom, isLogarithmic: model.isLogarithmicY, showsGrid: viewer.showsPlotGrid, tool: model.tool,
                     onClick: { model.select($0) }, onHover: { model.hovered = $0 })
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
            ForEach([PlotTool.pan, .zoom], id: \.self) { Label($0.title, systemImage: $0.symbol).help($0.title) }
        }
        .pickerStyle(.segmented)
        .labelStyle(.iconOnly)
        .labelsHidden()
        .fixedSize()
        axis("X", $model.x, isLogarithmic: $model.isLogarithmicX, isFlipped: $model.isFlippedX)
        axis("Y", $model.y, isLogarithmic: $model.isLogarithmicY, isFlipped: $model.isInverted)
        if model.hasForced { Toggle("Forced", isOn: $model.showsForced).toggleStyle(.button).help("Forced photometry, as open circles") }
        if model.hasLimits { Toggle("Limits", isOn: $model.showsLimits).toggleStyle(.button).help("Limiting magnitudes where there was no detection, as arrows") }
    }

    @ViewBuilder
    private var switches: some View {
        if model.curve != nil {
            FoldToggle(model: model.period)
            DetrendToggle(model: model.period)
        }
        if model.curve != nil, model.dates != nil { DatesToggle(viewer: viewer).disabled(model.isFolded) }
        if model.canPlotAll, let table = model.table {
            Toggle("All points", isOn: Binding(get: { table.plotsAll }, set: { table.plotsAll = $0 }))
                .help("Show the points that the filter leaves out too, in grey behind the others")
        }
        Toggle("Grid", isOn: $viewer.showsPlotGrid)
        if let table = model.table { MarkersButton(table: table, plot: model) }
        PlotWindowButton(isDetached: isDetached, action: toggleWindow)
    }

    @ViewBuilder
    private func axis(_ title: String, _ selection: Binding<Int>, isLogarithmic: Binding<Bool>, isFlipped: Binding<Bool>) -> some View {
        Picker(title, selection: selection) {
            let lists = model.columns.indices.filter { model.columns[$0].isList }
            ForEach(model.columns.indices.filter { !model.columns[$0].isList }, id: \.self) { Text(model.columns[$0].name) }
            if !lists.isEmpty {
                Section("Lists of the selected row") { ForEach(lists, id: \.self) { Text(model.columns[$0].name) } }
            }
        }
        .frame(maxWidth: 170)
        Toggle("Log", isOn: isLogarithmic).toggleStyle(.button).help("Logarithmic \(title) axis").accessibilityLabel("Log \(title)")
        Toggle("Flip", isOn: isFlipped).toggleStyle(.button).help("\(title) axis the other way round").accessibilityLabel("Flip \(title)")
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
