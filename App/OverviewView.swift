import FITSKit
import SwiftUI

/// What the selected HDU is, over its header.
struct OverviewView: View {
    let model: ViewerModel
    @AppStorage("showsOverview") private var isExpanded = true

    private var rows: [Overview.Row] {
        guard let hdu = model.selected else { return [] }
        let file = model.current
        var rows = [Overview.Row("File", file.name, note: file.size.map { $0.formatted(.byteCount(style: .file)) } ?? "")]
        if !file.isConverted { rows.append(Overview.Row("HDU", file.title(of: hdu))) }
        rows += Overview.rows(of: hdu, primary: file.isConverted ? nil : file.hdus.first)
        if let spectrum = model.spectrum { rows += Overview.rows(of: spectrum.plot) }
        return rows
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 3) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        Text(row.title).foregroundStyle(.secondary).fixedSize()
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(row.value).textSelection(.enabled).truncationMode(.middle).layoutPriority(1)
                                .help(row.title == "File" ? model.current.url.path : row.value)
                            if !row.note.isEmpty { Text(row.note).foregroundStyle(.secondary) }
                        }
                    }
                    .lineLimit(1)
                }
            }
            .font(.callout.monospacedDigit())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
        } label: {
            Text("Overview").font(.headline)
        }
        .padding(8)
    }
}

/// Of the columns of a table, for the rows that are shown. Only those in sight are read.
struct ColumnStatisticsView: View {
    let viewer: ViewerModel
    let model: TableModel
    @AppStorage("showsStatistics") private var isExpanded = true

    private struct Row: Identifiable {
        let id: Int
        let column: FITSColumn
        let statistics: ColumnStatistics?
    }

    /// Changes when a column in sight is to be read, maybe once more.
    private struct Wanted: Equatable {
        let column: Int
        let generation: Int?
    }

    var body: some View {
        let columns = model.columns.filter(\.isNumber)
        if !columns.isEmpty {
            DisclosureGroup(isExpanded: $isExpanded) {
                Table(columns.map { Row(id: $0.index, column: $0, statistics: model.statistics[$0.index]) }) {
                    TableColumn("Column") { row in
                        Text(row.column.name).fontWeight(.medium).help(Self.description(row.column, row.statistics))
                            .task(id: Wanted(column: row.id, generation: isExpanded && viewer.showsInspector ? model.filterCount : nil)) {
                                if isExpanded, viewer.showsInspector { await model.readStatistics(of: row.column) }
                            }
                    }.width(min: 50, ideal: 66)
                    TableColumn("Minimum") { Self.cell(Self.short($0.statistics?.minimum, $0.column), full: $0.statistics?.minimum) }.width(min: 40, ideal: 56)
                    TableColumn("Maximum") { Self.cell(Self.short($0.statistics?.maximum, $0.column), full: $0.statistics?.maximum) }.width(min: 40, ideal: 56)
                    TableColumn("Median") { Self.cell(Self.number($0.statistics?.values.median)) }.width(min: 40, ideal: 56)
                    TableColumn("Mean") { Self.cell(Self.number($0.statistics?.values.mean)) }.width(min: 40, ideal: 56)
                    TableColumn("Std. dev.") { Self.cell(Self.number($0.statistics?.values.deviation)) }.width(min: 40, ideal: 56)
                    TableColumn("Undefined") { Self.cell($0.statistics.map { "\($0.values.undefined)" }) }.width(min: 40, ideal: 60)
                }
                .font(.callout.monospacedDigit())
                .frame(height: min(CGFloat(columns.count) * 24 + 34, 230))
                .padding(.top, 4)
            } label: {
                Text(model.filter.isEmpty ? "Statistics" : "Statistics of \(model.shownCount) rows").font(.headline)
            }
            .padding(8)
            Divider()
        }
    }

    private static func cell(_ text: String?, full: String? = nil) -> some View {
        Text(text ?? "…").foregroundStyle(text == nil ? .secondary : .primary).textSelection(.enabled).help(full ?? text ?? "")
    }

    /// Whole numbers stay as they are.
    private static func short(_ text: String?, _ column: FITSColumn) -> String? { column.isReal ? text.map { Double($0).map { String(format: "%.5g", $0) } ?? $0 } : text }

    private static func number(_ value: Double?) -> String? { value.map { $0.isFinite ? String(format: "%.5g", $0) : "" } }

    private static func description(_ column: FITSColumn, _ statistics: ColumnStatistics?) -> String {
        let title = column.name + (column.unit.map { ", \($0)" } ?? "")
        guard let statistics, statistics.values.count > 0 else { return title }
        let values = statistics.values
        return title + "\n\(values.count) values, \(values.undefined) undefined\n\(statistics.minimum) – \(statistics.maximum)\n"
            + String(format: "Median %.7g, robust deviation %.7g\nMean %.7g, standard deviation %.7g", values.median, values.robustDeviation, values.mean, values.deviation)
    }
}
