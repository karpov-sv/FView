import AppKit
import FITSKit
import Observation
import SwiftUI

/// The rows of a table, read as they come in sight.
@MainActor @Observable
final class TableModel {
    private struct Block: Hashable {
        let column, number: Int
    }

    private static let blockSize = 128
    private static let blocksKept = 4000
    static let rowsCopied = 100_000

    let hdu: FITSHDU
    let rowCount: Int
    let columns: [FITSColumn]
    /// Of the first rows, in characters. Nil until they are read.
    private(set) var widths: [Int]?
    private(set) var isSorting = false
    private(set) var message = ""

    /// Called with the rows that have changed.
    @ObservationIgnored var onChange: ((Range<Int>) -> Void)?
    /// Rows of the file as shown. Nil for as they are.
    @ObservationIgnored private var order: [Int]?
    /// Changes with the order, for what was asked before to be dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var blocks: [Block: [String]] = [:]
    @ObservationIgnored private var wanted: [Block] = []
    @ObservationIgnored private var isReading = false
    private let reader: FileReader

    init(hdu: FITSHDU, rowCount: Int, columns: [FITSColumn], reader: FileReader) {
        self.hdu = hdu
        self.rowCount = rowCount
        self.columns = columns
        self.reader = reader
        Task {
            let rows = Array(0..<min(rowCount, 50))
            let sample = try? await reader.read { try $0.readText(hdu, columns: columns, rows: rows) }
            widths = sample?.map { $0.map(\.count).max() ?? 0 } ?? columns.map { _ in 0 }
            if sample == nil { message = "The table cannot be read" }
        }
    }

    /// The row of the file, from 0.
    func fileRow(_ row: Int) -> Int { order?[row] ?? row }

    /// The text of a cell, or nil if it is only going to be read.
    func text(column: Int, row: Int) -> String? {
        let block = Block(column: column, number: row / Self.blockSize)
        if let texts = blocks[block] { return texts[row % Self.blockSize] }
        if !wanted.contains(block) { wanted.append(block) }
        if !isReading {
            isReading = true
            // Not at once, for all of the visible columns to be read together
            Task { await readBlocks() }
        }
        return nil
    }

    private func readBlocks() async {
        while let number = wanted.last?.number {
            // What was asked last is what is in sight; the rest is asked again if it ever is
            let indices = wanted.filter { $0.number == number }.map(\.column).sorted()
            wanted.removeAll { $0.number == number }
            if wanted.count > 500 { wanted.removeFirst(wanted.count - 500) }
            let shown = number * Self.blockSize..<min((number + 1) * Self.blockSize, rowCount)
            let hdu = hdu, columns = indices.map { self.columns[$0] }, rows = shown.map(fileRow), asked = generation
            let texts = try? await reader.read { try $0.readText(hdu, columns: columns, rows: rows) }
            guard asked == generation else { continue }
            if blocks.count > Self.blocksKept { blocks = [:] }
            for (i, column) in indices.enumerated() {
                blocks[Block(column: column, number: number)] = texts?[i] ?? rows.map { _ in "" }
            }
            onChange?(shown)
        }
        isReading = false
    }

    /// Orders the rows by a column, or as in the file, from the first or from the last.
    func sort(by column: FITSColumn?, ascending: Bool) {
        generation += 1
        let asked = generation, hdu = hdu, count = rowCount
        isSorting = true
        Task {
            var new: [Int]?, problem = ""
            do {
                new = try await reader.read { file -> [Int]? in
                    guard let column else { return ascending ? nil : Array((0..<count).reversed()) }
                    return try file.order(of: hdu, by: column, ascending: ascending)
                }
            } catch {
                problem = "The column cannot be read"
            }
            guard asked == generation else { return }
            isSorting = false
            message = problem
            // Again, for what was asked while sorting
            generation += 1
            order = new
            blocks = [:]
            wanted = []
            onChange?(0..<rowCount)
        }
    }

    /// Puts rows on the pasteboard, with the names of the columns, separated by tabs.
    func copy(_ selected: IndexSet) {
        guard !selected.isEmpty else { return }
        guard selected.count <= Self.rowsCopied else {
            message = "Too many rows to copy: \(Self.rowsCopied) at most"
            return
        }
        let hdu = hdu, columns = columns, rows = selected.map(fileRow)
        Task {
            guard let texts = try? await reader.read({ try $0.readText(hdu, columns: columns, rows: rows) }) else { return }
            let lines = [columns.map(\.name)] + rows.indices.map { row in texts.map { $0[row] } }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.map { $0.joined(separator: "\t") }.joined(separator: "\n") + "\n", forType: .string)
            message = "Copied \(rows.count) row\(rows.count == 1 ? "" : "s")"
        }
    }
}

struct TablePane: View {
    @Bindable var viewer: ViewerModel
    let model: TableModel

    var body: some View {
        VStack(spacing: 0) {
            if viewer.spectrum != nil {
                HStack {
                    PlotOrDataPicker(viewer: viewer)
                    Spacer()
                }
                .controlSize(.small)
                .padding(8)
                Divider()
            }
            if let widths = model.widths {
                DataTable(model: model, widths: widths)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Text(model.hdu.summary)
                Spacer()
                if model.isSorting { ProgressView().controlSize(.small) }
                Text(model.isSorting ? "Sorting" : model.message)
            }
            .font(.callout.monospacedDigit())
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(height: 24)
        }
    }
}

private struct DataTable: NSViewRepresentable {
    let model: TableModel
    let widths: [Int]

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = CopyingTableView(), coordinator = context.coordinator
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.style = .plain
        table.rowHeight = 17
        table.onCopy = { [model] in model.copy($0) }

        let unit = ("0" as NSString).size(withAttributes: [.font: Coordinator.font]).width
        func add(_ key: String, _ title: String, characters: Int, isNumber: Bool, isSortable: Bool, help: String) {
            let column = NSTableColumn(identifier: .init(key))
            column.title = title
            column.headerToolTip = help
            column.headerCell.alignment = isNumber ? .right : .left
            // The header needs room for the mark of the order too
            column.width = min(max(CGFloat(characters) * unit + 12, column.headerCell.cellSize.width + 18, 40), 320)
            column.minWidth = 30
            column.maxWidth = 4000
            if isSortable { column.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: true) }
            table.addTableColumn(column)
        }
        add("row", "#", characters: String(model.rowCount).count, isNumber: true, isSortable: true, help: "Row of the file")
        for (i, column) in model.columns.enumerated() {
            let comment = model.hdu.header.string("TCOMM\(column.index)")
            add("\(i)", column.name + (column.unit.map { " [\($0)]" } ?? ""), characters: max(widths[i], column.isText ? min(column.repeatCount, 24) : 0), isNumber: column.isNumber,
                isSortable: column.isScalar, help: ["\(column.name), \(column.format)", column.unit, comment].compactMap { $0 }.joined(separator: "\n"))
        }
        table.dataSource = coordinator
        table.delegate = coordinator

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        model.onChange = { [weak table, weak coordinator] rows in
            guard let table else { return }
            let visible = table.rows(in: table.visibleRect), range = rows.clamped(to: visible.location..<max(visible.location, NSMaxRange(visible)))
            // Reloading them would have the system go through all the rows, if anything has used their accessibility
            for (i, column) in table.tableColumns.enumerated() {
                for row in range {
                    if let field = table.view(atColumn: i, row: row, makeIfNecessary: false) as? NSTextField { coordinator?.fill(field, column, row) }
                }
            }
        }
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        private let model: TableModel

        init(_ model: TableModel) { self.model = model }

        func numberOfRows(in tableView: NSTableView) -> Int { model.rowCount }

        func tableView(_ table: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column else { return nil }
            let field: NSTextField
            if let old = table.makeView(withIdentifier: column.identifier, owner: nil) as? NSTextField {
                field = old
            } else {
                field = NSTextField(labelWithString: "")
                field.identifier = column.identifier
                field.font = Self.font
                field.lineBreakMode = .byTruncatingTail
                field.alignment = column.headerCell.alignment
            }
            fill(field, column, row)
            return field
        }

        func fill(_ field: NSTextField, _ column: NSTableColumn, _ row: Int) {
            if let i = Int(column.identifier.rawValue) {
                field.stringValue = model.text(column: i, row: row) ?? ""
                field.textColor = .labelColor
            } else {
                field.stringValue = String(model.fileRow(row) + 1)
                field.textColor = .secondaryLabelColor
            }
        }

        func tableView(_ table: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
            guard let order = table.sortDescriptors.first, let key = order.key else { return }
            // The selection is by place, and would be of other rows
            table.deselectAll(nil)
            model.sort(by: Int(key).map { model.columns[$0] }, ascending: order.ascending)
        }
    }
}

private final class CopyingTableView: NSTableView, NSMenuItemValidation {
    var onCopy: ((IndexSet) -> Void)?

    @objc func copy(_ sender: Any?) { onCopy?(selectedRowIndexes) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(copy(_:)) ? !selectedRowIndexes.isEmpty : true
    }
}
