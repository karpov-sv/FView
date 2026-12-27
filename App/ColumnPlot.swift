import FITSKit
import Observation
import SwiftUI

/// One column of a table against another: the values of the rows that are shown, or the lists in the cells of a single row.
@MainActor @Observable
final class ColumnPlotModel {
    let columns: [FITSColumn]
    /// Indices in `columns`.
    var x: Int {
        didSet {
            guard x != oldValue else { return }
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
    private(set) var plot: Plot?
    private(set) var pointCount = 0
    private(set) var problem: String?
    var hovered: PlotPoint?
    var tool = PlotTool.zoom
    @ObservationIgnored let zoom = PlotZoom()

    /// Of the columns plotted, for all the rows of the file.
    @ObservationIgnored private var values: [Int: [Double]] = [:]
    @ObservationIgnored private var generation = 0
    /// Nil once the file is closed, which may be while a column is still being read.
    private weak var table: TableModel?
    private let hdu: FITSHDU
    private let reader: FileReader

    init(table: TableModel, reader: FileReader) {
        self.table = table
        hdu = table.hdu
        self.reader = reader
        let columns = table.plottable
        self.columns = columns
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
        (bands, parts) = ([], [])
        let asked = generation, hdu = hdu, x = x, y = y
        Task {
            do {
                values = values.filter { $0.key == x || $0.key == y }
                for i in Set([x, y]) where values[i] == nil {
                    let column = columns[i]
                    let new = try await reader.read { try $0.readValues(column, of: hdu) }
                    guard asked == generation else { return }
                    values[i] = new
                }
                problem = nil
            } catch {
                guard asked == generation else { return }
                problem = "The column cannot be read"
                plot = nil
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
            plot = nil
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
                typicalRange = new.plot.typicalRange
                pointCount = zip(new.plot.series, new.parts).filter { $1.kind == .detection }.map(\.0).reduce(0) { $0 + zip($1.x, $1.y).reduce(0) { $0 + ($1.0.isFinite && $1.1.isFinite ? 1 : 0) } }
                hasNonPositive = (new.plot.series.contains { $0.x.contains { $0 <= 0 } }, new.plot.series.contains { $0.y.contains { $0 <= 0 } })
            } catch {
                guard asked == generation else { return }
                problem = "Row \(row + 1): \(error.localizedDescription)"
                plot = nil
                (bands, parts) = ([], [])
            }
        }
    }

    /// Takes the points of the rows as they are shown now, in the same order.
    func arrange() {
        if isOfLists { return load() }
        // Still being read, and to come here once it is
        guard let table, let xs = values[x], let ys = values[y] else { return }
        generation += 1
        let asked = generation, order = table.order, xLabel = Self.title(columns[x]), yLabel = Self.title(columns[y])
        Task {
            let (new, range, count, nonPositive) = await Task.detached { () -> (Plot, ClosedRange<Double>?, Int, (x: Bool, y: Bool)) in
                let x = order.map { rows in rows.map { xs[$0] } } ?? xs, y = order.map { rows in rows.map { ys[$0] } } ?? ys
                let plot = Plot.points(x: x, y: y, xLabel: xLabel, yLabel: yLabel)
                return (plot, plot.typicalRange, zip(x, y).reduce(0) { $0 + ($1.0.isFinite && $1.1.isFinite ? 1 : 0) },
                        (x: x.contains { $0 <= 0 }, y: y.contains { $0 <= 0 }))
            }.value
            guard asked == generation else { return }
            hovered = nil
            plot = new
            typicalRange = range
            pointCount = count
            hasNonPositive = nonPositive
        }
    }

    private var typicalRange: ClosedRange<Double>?
    /// The one that the lists plotted are of.
    private var shownRow = 0
    /// The one that they were asked of last.
    @ObservationIgnored private var askedRow: Int?
    /// Whether there are values with no place on a logarithmic scale.
    private var hasNonPositive = (x: false, y: false)

    var data: PlotData {
        guard let plot else { return PlotData(series: [], xLabel: "", yLabel: "") }
        var data = PlotData(series: plot.series.map { .init(x: $0.x, y: $0.y, style: .points, error: $0.error) }, xLabel: plot.xLabel, yLabel: plot.yLabel)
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
        data.yRange = typicalRange
        data.isInverted = isInverted
        data.showsDensity = !isOfLists
        if isOfLists, plot.pointCount < 1000 { data.pointSize = 5 }
        data.isFlippedX = isFlippedX
        data.isLogarithmicX = isLogarithmicX
        return data
    }

    /// The usual ones for the filters, those of ZTF being numbers, and any for others.
    static func colour(of band: String, _ i: Int) -> NSColor {
        let own: [String: NSColor] = ["u": .systemPurple, "g": .systemGreen, "r": .systemRed, "i": .systemOrange, "z": .systemBrown, "y": .labelColor,
                                      "1": .systemGreen, "2": .systemRed, "3": .systemOrange]
        let others: [NSColor] = [.controlAccentColor, .systemPink, .systemTeal, .systemIndigo, .systemYellow, .systemMint]
        return own[band.count == 1 ? band.lowercased() : String(band.suffix(1)).lowercased()] ?? others[i % others.count]
    }

    func select(_ point: PlotPoint) { if !isOfLists { table?.onSelect?(point.index) } }

    var readout: String {
        if let problem { return problem }
        guard let plot, let table else { return "" }
        if isOfLists {
            let row = "row \(shownRow + 1)   "
            guard let hovered, hovered.series < plot.series.count, hovered.index < plot.series[hovered.series].x.count else {
                func count(_ kind: FITSFile.ListPlot.Kind) -> Int { zip(plot.series, parts).reduce(0) { $0 + ($1.1.kind == kind ? $1.0.x.count : 0) } }
                let forced = count(.forced), limits = count(.limit)
                return row + (plot.pointCount == 0 ? "nothing in the lists" : "\(pointCount) point\(pointCount == 1 ? "" : "s")"
                    + (forced > 0 ? "   \(forced) forced" : "") + (limits > 0 ? "   \(limits) limit\(limits == 1 ? "" : "s")" : "")
                    + (typicalRange == nil || isLogarithmicY ? "" : "   far values are out of the range"))
            }
            let series = plot.series[hovered.series], i = hovered.index, part = hovered.series < parts.count ? parts[hovered.series] : nil
            let error = series.error.flatMap { $0[i].isFinite ? String(format: " ± %.3g", $0[i]) : nil } ?? ""
            return row + String(format: "%@ = %.10g   %@ %@ %.8g", columns[x].name, series.x[i], columns[y].name, part?.kind == .limit ? ">" : "=", series.y[i]) + error
                + (part.map { $0.band.isEmpty ? "" : "   " + $0.band } ?? "")
                + (part?.kind == .forced ? "   forced" : part?.kind == .limit ? "   not detected" : hovered == current ? "   this alert" : "")
        }
        guard let i = hovered?.index, i < plot.series[0].x.count else {
            return "\(pointCount) points" + (typicalRange == nil || isLogarithmicY ? "" : "   far values are out of the range")
                + (isLogarithmicX && hasNonPositive.x || isLogarithmicY && hasNonPositive.y ? "   values not above zero are not shown" : "")
        }
        return String(format: "%@ = %.8g   %@ = %.8g   row %d", columns[x].name, plot.series[0].x[i], columns[y].name, plot.series[0].y[i],
                      table.fileRow(i) + 1)
    }
}

struct ColumnPlotPane: View {
    @Bindable var viewer: ViewerModel
    @Bindable var model: ColumnPlotModel
    let isDetached: Bool
    let toggleWindow: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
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
                Spacer(minLength: 0)
                Toggle("Grid", isOn: $viewer.showsPlotGrid)
                PlotWindowButton(isDetached: isDetached, action: toggleWindow)
            }
            .controlSize(.small)
            .padding(8)
            PlotPane(data: model.data, zoom: model.zoom, isLogarithmic: model.isLogarithmicY, showsGrid: viewer.showsPlotGrid, tool: model.tool,
                     onClick: { model.select($0) }, onHover: { model.hovered = $0 })
            HStack {
                ColumnReadout(model: model)
                ForEach(Array(model.bands.enumerated()), id: \.element) { i, band in
                    HStack(spacing: 3) {
                        Circle().fill(Color(nsColor: ColumnPlotModel.colour(of: band, i))).frame(width: 7, height: 7)
                        Text(verbatim: band).font(.callout)
                    }
                    .fixedSize()
                }
            }
            .padding(.trailing, 8)
        }
        // It may have changed while the plot was out of sight
        .onChange(of: model.row, initial: true) { model.followRow() }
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

/// By itself, for moving the pointer not to update the plot.
private struct ColumnReadout: View {
    let model: ColumnPlotModel

    var body: some View {
        Text(model.readout)
            .textSelection(.enabled)
            .font(.callout.monospacedDigit())
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .frame(height: 22)
    }
}
