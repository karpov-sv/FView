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
    /// How its points look, also when it is closed and shown again.
    var markers = PlotMarkers()
    /// Whether those of the rows that do not satisfy the filter are there too, behind the others.
    var plotsAll = false { didSet { if plotsAll != oldValue { plot?.arrange() } } }
    /// Whether it is in a window of its own instead.
    var isPlotDetached = false
    @ObservationIgnored var onPlotRemoved: (() -> Void)?
    /// As marked in the header.
    @ObservationIgnored var sortDescriptors: [NSSortDescriptor] = []
    /// Where the view was when last seen, with the rows selected then.
    @ObservationIgnored var seen: (corner: NSPoint, rows: IndexSet)?
    private(set) var message = ""
    /// Numbers of the columns that the table is shown without. Filters and plots still have them.
    var hidden: Set<Int> = [] { didSet { if let cell, hidden.contains(cell) { self.cell = nil } } }
    var visible: [FITSColumn] { columns.filter { !hidden.contains($0.index) } }
    /// The column of the cell chosen, which is in the selected row if there is only one. Nil for the whole row.
    @ObservationIgnored var cell: Int?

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

    /// The conditions added by `filter(_:by:)`, by the numbers of the columns.
    @ObservationIgnored private var ranges: [Int: String] = [:]

    /// Leaves the rows with the values of a column within a range, of those that satisfy the filter. Another range of the same column takes the place of it.
    func filter(_ column: FITSColumn, in range: ClosedRange<Double>, isOfIntegers: Bool) {
        filter(column, by: RangeFilter.condition(column.name, in: range, isOfIntegers: isOfIntegers), otherwise: "There are no whole numbers in this range")
    }

    func filter(_ column: FITSColumn, by condition: String?, otherwise problem: String) {
        guard let condition else { return message = problem }
        let new = RangeFilter.adding(condition, to: filter, insteadOf: ranges[column.index])
        ranges[column.index] = condition
        filter(new)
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
    var canPlot: Bool { columns.contains { $0.isNumber || $0.isList || $0.isCategory } }

    /// Under the table, or where the plot is now.
    func plotHistogram(of column: FITSColumn) {
        if let plot { plot.showHistogram(of: column) } else { plot = ColumnPlotModel(table: self, reader: reader, histogramOf: column) }
    }

    func togglePlot() {
        plot = plot == nil ? ColumnPlotModel(table: self, reader: reader) : nil
        if plot == nil { onPlotRemoved?() }
    }

    /// The cell chosen, or else the rows.
    func copy(_ selected: IndexSet) {
        if selected.count == 1, let cell, let column = columns.first(where: { $0.index == cell }) { copy(column, of: selected) } else { copyRows(selected) }
    }

    /// Puts the values of a column on the pasteboard, a line for each row.
    func copy(_ column: FITSColumn, of selected: IndexSet) {
        guard !selected.isEmpty, canCopy(selected) else { return }
        let hdu = hdu, rows = selected.map(fileRow)
        Task {
            guard let texts = try? await reader.read({ try $0.readWhole(column, of: hdu, rows: rows) }) else { return message = "The column cannot be read" }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(texts.joined(separator: "\n"), forType: .string)
            message = "Copied \(column.name) of " + (rows.count == 1 ? "row \(rows[0] + 1)" : "\(rows.count) rows")
        }
    }

    private func canCopy(_ selected: IndexSet) -> Bool {
        if selected.count > Self.rowsCopied { message = "Too many rows to copy: \(Self.rowsCopied) at most" }
        return selected.count <= Self.rowsCopied
    }

    /// Puts rows on the pasteboard, with the names of the columns, separated by tabs.
    func copyRows(_ selected: IndexSet) {
        guard !selected.isEmpty, canCopy(selected) else { return }
        let hdu = hdu, columns = visible, rows = selected.map(fileRow)
        Task {
            guard let texts = try? await reader.read({ try $0.readText(hdu, columns: columns, rows: rows) }) else { return }
            let lines = [columns.map(\.name)] + rows.indices.map { row in texts.map { $0[row] } }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.map { $0.joined(separator: "\t") }.joined(separator: "\n") + "\n", forType: .string)
            message = "Copied \(rows.count) row\(rows.count == 1 ? "" : "s")"
        }
    }

    /// Saves the rows as they are shown, or only those selected.
    func save(to url: URL, as format: TableFormat, isSelectionOnly: Bool, isVisibleOnly: Bool) async throws {
        let hdu = hdu, selected = selection.rows
        var rows = order
        if isSelectionOnly { rows = order?.filter { selected.contains($0) } ?? Array(selected) }
        let all = rows, shown = isVisibleOnly ? Set(visible.map(\.index)) : nil, count = rows?.count ?? rowCount
        let note = "Rows saved by FView: " + (isSelectionOnly ? "selected by hand" : filter.isEmpty ? "all" : filter)
        message = "Saving"
        do { try await reader.read { try $0.save(hdu, rows: all, columns: shown, to: url, as: format, note: note) } } catch {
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
                    // By the plot
                    .onChange(of: model.filter) { filter = model.filter }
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
                    .disabled(!model.canPlot)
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
                            .frame(minHeight: 160, maxHeight: plotHeight + (plot.showsPeriod ? periodogramHeight : 0)).layoutPriority(1)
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
        table.model = model
        table.headerView = ColumnHeaderView()
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.style = .plain
        table.rowHeight = 17
        table.onCell = { [weak table, weak coordinator] in if let table { coordinator?.outline(in: table) } }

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
        let rows = model.selection.rows, coordinator = context.coordinator, hidden = model.hidden
        if let table = view.documentView as? NSTableView {
            coordinator.hide(hidden, in: table)
        }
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
            outline(in: table)
        }

        func hide(_ hidden: Set<Int>, in table: NSTableView) {
            var hasMore = false
            for column in table.tableColumns {
                guard let i = Int(column.identifier.rawValue) else { continue }
                let isHidden = hidden.contains(model.columns[i].index)
                guard column.isHidden != isHidden else { continue }
                column.isHidden = isHidden
                hasMore = hasMore || !isHidden
            }
            // The rows may be others since they were seen
            if hasMore { model.onChange?(0..<model.shownCount) }
        }

        /// Draws a frame around the cell chosen, and around no other.
        func outline(in table: NSTableView) {
            table.enumerateAvailableRowViews { view, row in
                for (i, column) in table.tableColumns.enumerated() where !column.isHidden {
                    if let field = view.view(atColumn: i) as? CellField { field.isOutlined = isChosen(column, row) }
                }
            }
        }

        private func isChosen(_ column: NSTableColumn, _ row: Int) -> Bool {
            guard let cell = model.cell, let i = Int(column.identifier.rawValue), model.columns[i].index == cell else { return false }
            return model.selection.rows.count == 1 && model.selection.rows.first == model.fileRow(row)
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isShowing, let table = notification.object as? NSTableView else { return }
            model.select(shown: table.selectedRowIndexes)
            known = model.selection.rows
            outline(in: table)
        }

        func numberOfRows(in tableView: NSTableView) -> Int { model.shownCount }

        func tableView(_ table: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column else { return nil }
            let field: CellField
            if let old = table.makeView(withIdentifier: column.identifier, owner: nil) as? CellField {
                field = old
            } else {
                field = CellField(labelWithString: "")
                field.identifier = column.identifier
                field.font = Self.font
                field.lineBreakMode = .byTruncatingTail
                field.alignment = column.headerCell.alignment
            }
            fill(field, column, row)
            return field
        }

        func fill(_ field: NSTextField, _ column: NSTableColumn, _ row: Int) {
            (field as? CellField)?.isOutlined = isChosen(column, row)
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

/// A cell, with a frame around it if it is the one chosen.
private final class CellField: NSTextField {
    var isOutlined = false { didSet { if isOutlined != oldValue { needsDisplay = true } } }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isOutlined else { return }
        // As the text is, over the colour of the selected row
        (cell?.backgroundStyle == .emphasized ? NSColor.alternateSelectedControlTextColor : .labelColor).setStroke()
        let path = NSBezierPath(rect: bounds.insetBy(dx: 0.75, dy: 0.75))
        path.lineWidth = 1.5
        path.stroke()
    }
}

/// Selects rows as any other table, and has one of the cells chosen in the row selected.
private final class CopyingTableView: NSTableView, NSMenuItemValidation {
    weak var model: TableModel?
    /// Called when another cell is chosen.
    var onCell: (() -> Void)?

    private func column(_ i: Int) -> FITSColumn? {
        guard let model, tableColumns.indices.contains(i), let number = Int(tableColumns[i].identifier.rawValue) else { return nil }
        return model.columns[number]
    }

    private func choose(_ i: Int) {
        model?.cell = column(i)?.index
        onCell?()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if row(at: point) >= 0 { choose(column(at: point)) }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let step = event.specialKey == .leftArrow ? -1 : event.specialKey == .rightArrow ? 1 : 0
        guard step != 0, selectedRowIndexes.count == 1, event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) else { return super.keyDown(with: event) }
        // In the order they are in, which may be changed by hand
        let shown = tableColumns.indices.filter { !tableColumns[$0].isHidden }
        let now = shown.firstIndex { i in column(i)?.index == model?.cell } ?? 0
        guard shown.indices.contains(now + step) else { return }
        choose(shown[now + step])
        scrollColumnToVisible(shown[now + step])
    }

    // MARK: Copying

    @objc func copy(_ sender: Any?) { model?.copy(selectedRowIndexes) }
    @objc private func copyRows(_ sender: Any?) { model?.copyRows(selectedRowIndexes) }
    @objc private func copyColumn(_ item: NSMenuItem) {
        if let column = item.representedObject as? FITSColumn { model?.copy(column, of: selectedRowIndexes) }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(copy(_:)) ? !selectedRowIndexes.isEmpty : true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil), row = row(at: point), i = column(at: point)
        guard row >= 0 else { return nil }
        if !selectedRowIndexes.contains(row) { selectRowIndexes([row], byExtendingSelection: false) }
        let isSingle = selectedRowIndexes.count == 1, menu = NSMenu()
        if isSingle { choose(i) }
        if let column = column(i) {
            let item = NSMenuItem(title: isSingle ? "Copy Value" : "Copy Values of \(column.name)", action: #selector(copyColumn(_:)), keyEquivalent: "")
            (item.target, item.representedObject) = (self, column)
            menu.addItem(item)
        }
        let item = NSMenuItem(title: isSingle ? "Copy Row" : "Copy \(selectedRowIndexes.count) Rows", action: #selector(copyRows(_:)), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        if let column = column(i) {
            menu.addItem(.separator())
            addHistogram(column, to: menu)
            menu.addItem(hidingItem(column))
        }
        return menu
    }

    // MARK: Hiding columns

    fileprivate func menu(ofColumn i: Int) -> NSMenu? {
        guard let model else { return nil }
        let menu = NSMenu()
        if let column = column(i) {
            addHistogram(column, to: menu)
            menu.addItem(hidingItem(column))
        }
        if !model.hidden.isEmpty {
            let item = NSMenuItem(title: "Show All Columns", action: #selector(showColumns(_:)), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu.items.isEmpty ? nil : menu
    }

    private func addHistogram(_ column: FITSColumn, to menu: NSMenu) {
        guard column.hasHistogram else { return }
        let item = NSMenuItem(title: "Plot Histogram of \(column.name)", action: #selector(plotHistogram(_:)), keyEquivalent: "")
        (item.target, item.representedObject) = (self, column)
        menu.addItem(item)
    }

    @objc private func plotHistogram(_ item: NSMenuItem) {
        if let column = item.representedObject as? FITSColumn { model?.plotHistogram(of: column) }
    }

    private func hidingItem(_ column: FITSColumn) -> NSMenuItem {
        let item = NSMenuItem(title: "Hide Column \(column.name)", action: #selector(hideColumn(_:)), keyEquivalent: "")
        (item.target, item.representedObject) = (self, column)
        return item
    }

    @objc private func hideColumn(_ item: NSMenuItem) {
        if let column = item.representedObject as? FITSColumn { model?.hidden.insert(column.index) }
    }

    @objc private func showColumns(_ sender: Any?) { model?.hidden = [] }
}

private final class ColumnHeaderView: NSTableHeaderView {
    override func menu(for event: NSEvent) -> NSMenu? {
        (tableView as? CopyingTableView)?.menu(ofColumn: column(at: convert(event.locationInWindow, from: nil)))
    }
}
