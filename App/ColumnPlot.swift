import FITSKit
import Observation
import SwiftUI

/// One column of a table against another, for the rows that are shown.
@MainActor @Observable
final class ColumnPlotModel {
    let columns: [FITSColumn]
    /// Indices in `columns`.
    var x: Int { didSet { if x != oldValue { load() } } }
    var y: Int {
        didSet {
            guard y != oldValue else { return }
            isInverted = Self.isMagnitude(columns[y])
            load()
        }
    }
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
    /// Nil once another HDU is selected, which may be while a column is still being read.
    private weak var table: TableModel?
    private let hdu: FITSHDU
    private let reader: FileReader

    init(table: TableModel, reader: FileReader) {
        self.table = table
        hdu = table.hdu
        self.reader = reader
        let columns = table.plottable
        self.columns = columns
        // The first two that are likely to be measurements
        let likely = columns.indices.filter { columns[$0].isReal } + columns.indices.filter { !columns[$0].isReal }
        x = likely[0]
        y = likely[min(1, likely.count - 1)]
        isInverted = Self.isMagnitude(columns[likely[min(1, likely.count - 1)]])
        load()
    }

    private static func isMagnitude(_ column: FITSColumn) -> Bool {
        column.unit?.lowercased().hasPrefix("mag") == true || column.name.lowercased().hasPrefix("mag")
    }

    private static func title(_ column: FITSColumn) -> String { column.name + (column.unit.map { ", \($0)" } ?? "") }

    private func load() {
        generation += 1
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

    /// Takes the points of the rows as they are shown now, in the same order.
    func arrange() {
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
    /// Whether there are values with no place on a logarithmic scale.
    private var hasNonPositive = (x: false, y: false)

    var data: PlotData {
        guard let plot else { return PlotData(series: [], xLabel: "", yLabel: "") }
        var data = PlotData(series: plot.series.map { .init(x: $0.x, y: $0.y, style: .points) }, xLabel: plot.xLabel, yLabel: plot.yLabel)
        data.yRange = typicalRange
        data.isInverted = isInverted
        data.showsDensity = true
        data.isFlippedX = isFlippedX
        data.isLogarithmicX = isLogarithmicX
        return data
    }

    func select(_ point: PlotPoint) { table?.onSelect?(point.index) }

    var readout: String {
        if let problem { return problem }
        guard let plot, let table else { return "" }
        guard let i = hovered?.index, i < plot.series[0].x.count else {
            return "\(pointCount) points" + (typicalRange == nil || isLogarithmicY ? "" : "   far values are out of the range")
                + (isLogarithmicX && hasNonPositive.x || isLogarithmicY && hasNonPositive.y ? "   values not above zero are not shown" : "")
        }
        return String(format: "%@ = %.8g   %@ = %.8g   row %d", columns[x].name, plot.series[0].x[i], columns[y].name, plot.series[0].y[i],
                      table.fileRow(i) + 1)
    }
}

struct ColumnPlotPane: View {
    @Bindable var model: ColumnPlotModel
    let isDetached: Bool
    let toggleWindow: () -> Void
    @AppStorage("showsPlotGrid") private var showsGrid = true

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
                Spacer(minLength: 0)
                Toggle("Grid", isOn: $showsGrid)
                PlotWindowButton(isDetached: isDetached, action: toggleWindow)
            }
            .controlSize(.small)
            .padding(8)
            PlotPane(data: model.data, zoom: model.zoom, isLogarithmic: model.isLogarithmicY, showsGrid: showsGrid, tool: model.tool,
                     onClick: { model.select($0) }, onHover: { model.hovered = $0 })
            ColumnReadout(model: model)
        }
    }

    @ViewBuilder
    private func axis(_ title: String, _ selection: Binding<Int>, isLogarithmic: Binding<Bool>, isFlipped: Binding<Bool>) -> some View {
        Picker(title, selection: selection) {
            ForEach(model.columns.indices, id: \.self) { Text(model.columns[$0].name) }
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
