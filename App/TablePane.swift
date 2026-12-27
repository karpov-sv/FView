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
    let selection: RowSelection
    /// Those with images in their cells. Empty until it is known.
    private(set) var imageColumns: [FITSColumn] = []
    /// The first of those shown, of the file.
    private var firstRow: Int?
    /// What to show the lists and the images of: the first row selected, or else the first one there is.
    var currentRow: Int? { selection.rows.first ?? firstRow }
    /// Of the first rows, in characters. Nil until they are read.
    private(set) var widths: [Int]?
    private(set) var isSorting = false
    private(set) var isFiltering = false
    /// How many rows satisfy the filter.
    private(set) var shownCount: Int
    /// The filter as applied. Empty for none.
    private(set) var filter = ""
    /// Of the rows that satisfy the filter, by the numbers of the columns, as far as they were asked for.
    private(set) var statistics: [Int: ColumnStatistics] = [:]
    /// Counts the filters applied, for the statistics to be asked for again.
    private(set) var filterCount = 0
    /// The plot under the table, if there is one.
    private(set) var plot: ColumnPlotModel?
    /// Whether it is in a window of its own instead.
    var isPlotDetached = false
    @ObservationIgnored var onPlotRemoved: (() -> Void)?
    /// As marked in the header.
    @ObservationIgnored var sortDescriptors: [NSSortDescriptor] = []
    /// Where the view was when last seen, with the rows selected then.
    @ObservationIgnored var seen: (corner: NSPoint, rows: IndexSet)?
    private(set) var message = ""

    /// Called with the rows that have changed.
    @ObservationIgnored var onChange: ((Range<Int>) -> Void)?
    /// Called when there are other rows, or in another order.
    @ObservationIgnored var onRearrange: (() -> Void)?
    /// Called with the row to show and select.
    @ObservationIgnored var onSelect: ((Int) -> Void)?
    /// All the rows of the file as sorted. Nil for as they are.
    @ObservationIgnored private var sorted: [Int]?
    /// Whether the rows of the file satisfy the filter. Nil without it.
    @ObservationIgnored private var passing: [Bool]?
    /// Rows of the file as shown: both sorted and filtered.
    @ObservationIgnored private(set) var order: [Int]?
    /// They change with what is asked, for the answers to what was asked before to be dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var sortGeneration = 0
    @ObservationIgnored private var filterGeneration = 0
    @ObservationIgnored private var blocks: [Block: [String]] = [:]
    @ObservationIgnored private var wanted: [Block] = []
    @ObservationIgnored private var isReading = false
    let reader: FileReader

    init(hdu: FITSHDU, rowCount: Int, columns: [FITSColumn], reader: FileReader, selection: RowSelection) {
        self.hdu = hdu
        self.rowCount = rowCount
        shownCount = rowCount
        self.columns = columns
        self.reader = reader
        self.selection = selection
        firstRow = rowCount > 0 ? 0 : nil
        Task {
            let rows = Array(0..<min(rowCount, 50))
            let sample = try? await reader.read { try $0.readText(hdu, columns: columns, rows: rows) }
            widths = sample?.map { $0.map(\.count).max() ?? 0 } ?? columns.map { _ in 0 }
            if sample == nil { message = "The table cannot be read" }
            imageColumns = (try? await reader.read { $0.imageColumns(of: hdu) }) ?? []
        }
    }

    /// The row of the file, from 0.
    func fileRow(_ row: Int) -> Int { order?[row] ?? row }

    // MARK: Selection

    /// Takes the rows selected in the view.
    func select(shown: IndexSet) {
        guard order != nil else {
            selection.rows = shown
            return
        }
        var rows = IndexSet()
        // One after another these are added at once, and otherwise each looks for its place
        for row in shown.map(fileRow).sorted() { rows.insert(row) }
        selection.rows = rows
    }

    /// Where the selected rows are among those shown.
    func shownSelection() -> IndexSet {
        let rows = selection.rows
        guard let order, !rows.isEmpty else { return rows }
        if rows.count == 1, let row = rows.first { return order.firstIndex(of: row).map { [$0] } ?? [] }
        return IndexSet(order.indices.lazy.filter { rows.contains(order[$0]) })
    }

    /// Tells that a row selected elsewhere is not among those shown.
    func tellHidden() {
        message = selection.rows.count == 1 ? "Row \((selection.rows.first ?? 0) + 1) does not satisfy the filter" : "The selected rows do not satisfy the filter"
    }

    // MARK: Cells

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
            let shown = number * Self.blockSize..<min((number + 1) * Self.blockSize, shownCount)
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
        sortGeneration += 1
        let asked = sortGeneration, hdu = hdu, count = rowCount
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
            guard asked == sortGeneration else { return }
            isSorting = false
            message = problem
            sorted = new
            rearrange()
        }
    }

    /// Leaves the rows satisfying an expression, or all of them if it is empty.
    func filter(_ expression: String) {
        let expression = expression.trimmingCharacters(in: .whitespaces)
        guard expression != filter || isFiltering else { return }
        filterGeneration += 1
        let asked = filterGeneration, hdu = hdu
        isFiltering = true
        Task {
            var new: [Bool]?, problem: String?
            do {
                if !expression.isEmpty { new = try await reader.read { try $0.rows(of: hdu, matching: expression) } }
            } catch {
                problem = error.localizedDescription
            }
            guard asked == filterGeneration else { return }
            isFiltering = false
            // With a mistake in it, what was shown before stays
            message = problem ?? ""
            guard problem == nil else { return }
            filter = expression
            passing = new
            statistics = [:]
            filterCount += 1
            rearrange()
        }
    }

    private func rearrange() {
        if let passing { order = (sorted ?? Array(0..<rowCount)).filter { passing[$0] } } else { order = sorted }
        shownCount = order?.count ?? rowCount
        firstRow = shownCount > 0 ? fileRow(0) : nil
        if let passing, !selection.rows.isEmpty { selection.rows = selection.rows.filteredIndexSet { passing[$0] } }
        generation += 1
        blocks = [:]
        wanted = []
        onRearrange?()
        plot?.arrange()
    }

    // MARK: Statistics

    /// Nothing once it is out of sight.
    func readStatistics(of column: FITSColumn) async {
        guard statistics[column.index] == nil else { return }
        // It may be only passing by
        try? await Task.sleep(for: .milliseconds(100))
        guard !Task.isCancelled else { return }
        let hdu = hdu, passing = passing, asked = filterCount
        guard let new = try? await reader.read({ try $0.statistics(of: column, in: hdu, rows: passing) }), asked == filterCount else { return }
        statistics[column.index] = new
    }

    // MARK: Plot

    var plottable: [FITSColumn] { columns.filter { $0.isNumber || $0.isList } }

    func togglePlot() {
        plot = plot == nil ? ColumnPlotModel(table: self, reader: reader) : nil
        if plot == nil { onPlotRemoved?() }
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

    /// Saves the rows as they are shown, or only those selected.
    func save(to url: URL, as format: TableFormat, isSelectionOnly: Bool) async throws {
        let hdu = hdu, selected = selection.rows
        var rows = order
        if isSelectionOnly { rows = order?.filter { selected.contains($0) } ?? Array(selected) }
        let all = rows, count = rows?.count ?? rowCount
        let note = "Rows saved by FView: " + (isSelectionOnly ? "selected by hand" : filter.isEmpty ? "all" : filter)
        message = "Saving"
        do { try await reader.read { try $0.save(hdu, rows: all, to: url, as: format, note: note) } } catch {
            message = ""
            throw error
        }
        message = "Saved \(count) row\(count == 1 ? "" : "s") to \(url.lastPathComponent)"
    }
}

struct TablePane: View {
    @Bindable var viewer: ViewerModel
    let model: TableModel
    @State private var filter: String
    @AppStorage("showsCutouts") private var showsCutouts = true
    @AppStorage("tablePlotHeight") private var plotHeight = 300.0
    @AppStorage("periodogramHeight") private var periodogramHeight = 200.0
    @AppStorage("cutoutsHeight") private var cutoutsHeight = 240.0

    init(viewer: ViewerModel, model: TableModel) {
        self.viewer = viewer
        self.model = model
        // The table may have been here before
        _filter = State(initialValue: model.filter)
    }

    static let filterHelp = """
        An expression that the rows to show satisfy, applied on Return:
        MAG < 18 && (DEC > 0 || FLAG)
        NAME == 'Vega'
        abs(PMRA) > 10 && !isnull(MAG)
        near(RA, 180, 0.5)
        PSF[3] > 0
        candidate.magpsf < 18
        Names with spaces or signs in them go between dollars: $B-V$ > 1
        """

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                PlotOrDataPicker(viewer: viewer)
                TextField("Filter, as MAG < 18 && DEC > 0", text: $filter)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospaced())
                    .onSubmit { model.filter(filter) }
                    .help(Self.filterHelp)
                if !filter.isEmpty || !model.filter.isEmpty {
                    Button {
                        filter = ""
                        model.filter("")
                    } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .help("Show all the rows")
                }
                if !model.imageColumns.isEmpty {
                    Toggle("Cutouts", systemImage: "photo.on.rectangle", isOn: $showsCutouts)
                        .toggleStyle(.button)
                        .help("Show the images in the cells of the selected row")
                }
                Toggle("Plot", systemImage: "chart.dots.scatter", isOn: Binding(get: { model.plot != nil }, set: { _ in model.togglePlot() }))
                    .toggleStyle(.button)
                    .disabled(model.plottable.isEmpty)
                    .help("Plot one column against another")
            }
            .controlSize(.small)
            .padding(8)
            Divider()
            if let widths = model.widths {
                VStack(spacing: 0) {
                    DataTable(model: model, widths: widths).frame(minHeight: 80, maxHeight: .infinity)
                    if showsCutouts, !model.imageColumns.isEmpty {
                        PaneDivider(height: $cutoutsHeight, range: 180...300)
                        CutoutsPane(model: model).frame(minHeight: 100, maxHeight: cutoutsHeight).layoutPriority(1)
                    }
                    if let plot = model.plot, !model.isPlotDetached {
                        PaneDivider(height: $plotHeight, range: 160...1000)
                        ColumnPlotPane(viewer: viewer, model: plot, isDetached: false) { viewer.togglePlotWindow(of: model) }
                            // Less only if there is no place for it
                            .frame(minHeight: 160, maxHeight: plotHeight + (plot.showsPeriodogram ? periodogramHeight : 0)).layoutPriority(1)
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Text(model.filter.isEmpty ? model.hdu.summary : "\(model.shownCount) of \(model.hdu.summary)")
                Spacer()
                if model.isSorting || model.isFiltering { ProgressView().controlSize(.small) }
                Text(model.isSorting ? "Sorting" : model.isFiltering ? "Filtering" : model.message).help(model.message)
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
        // Before there is a delegate to sort it once more
        table.sortDescriptors = model.sortDescriptors
        table.dataSource = coordinator
        table.delegate = coordinator

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        model.onChange = { [weak table, weak coordinator] rows in
            guard let table else { return }
            // Also those kept ready out of sight. Reloading them would have the system go through all the rows,
            // if anything has used their accessibility
            table.enumerateAvailableRowViews { view, row in
                guard rows.contains(row) else { return }
                for (i, column) in table.tableColumns.enumerated() {
                    if let field = view.view(atColumn: i) as? NSTextField { coordinator?.fill(field, column, row) }
                }
            }
        }
        model.onRearrange = { [weak table, weak model, weak coordinator] in
            guard let table, let model, let coordinator else { return }
            // The selection of the view is by place, and would be of other rows
            coordinator.show(in: table) { table.noteNumberOfRowsChanged() }
            model.onChange?(0..<model.shownCount)
        }
        model.onSelect = { [weak table] row in
            table?.selectRowIndexes([row], byExtendingSelection: false)
            table?.scrollRowToVisible(row)
        }
        if let seen = model.seen {
            // Once it has its size
            DispatchQueue.main.async { [weak scroll] in
                guard let scroll else { return }
                scroll.contentView.scroll(to: seen.corner)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        return scroll
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) { coordinator.keepPlace(view) }

    func updateNSView(_ view: NSScrollView, context: Context) {
        // Reading it here is what makes SwiftUI call this when it changes
        let rows = model.selection.rows, coordinator = context.coordinator
        guard rows != coordinator.known, let table = view.documentView as? NSTableView else { return }
        // Once it has its place in the window, and the model may be changed
        DispatchQueue.main.async { [model] in
            guard model.selection.rows != coordinator.known else { return }
            let isBack = !coordinator.hasShown && model.seen?.rows == model.selection.rows
            coordinator.show(in: table)
            if isBack { return }
            if let first = table.selectedRowIndexes.first { table.scrollRowToVisible(first) } else if !model.selection.rows.isEmpty { model.tellHidden() }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        private let model: TableModel
        /// The rows of the file that are selected in the view, or that it was asked to select.
        private(set) var known = IndexSet()
        private var isShowing = false
        /// Whether the rows selected were shown in the view.
        private(set) var hasShown = false

        func keepPlace(_ view: NSScrollView) { model.seen = (view.contentView.bounds.origin, model.selection.rows) }

        init(_ model: TableModel) { self.model = model }

        /// Selects the rows of the model in the view.
        func show(in table: NSTableView, after change: () -> Void = {}) {
            (isShowing, hasShown) = (true, true)
            defer { isShowing = false }
            table.deselectAll(nil)
            change()
            known = model.selection.rows
            table.selectRowIndexes(model.shownSelection(), byExtendingSelection: false)
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isShowing, let table = notification.object as? NSTableView else { return }
            model.select(shown: table.selectedRowIndexes)
            known = model.selection.rows
        }

        func numberOfRows(in tableView: NSTableView) -> Int { model.shownCount }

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
            model.sortDescriptors = table.sortDescriptors
            guard let order = table.sortDescriptors.first, let key = order.key else { return }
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
