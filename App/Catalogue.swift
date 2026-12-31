import AppKit
import FITSKit
import Observation
import SwiftUI

/// The rows selected in a table, shared by all that shows it.
@MainActor @Observable
final class RowSelection {
    /// Rows of the file, from 0.
    var rows = IndexSet()
}

/// Positions from a table, marked over an image.
@MainActor @Observable
final class CatalogueModel {
    let id = UUID()
    let name: String
    let hdu: FITSHDU
    /// Of the file with the table.
    let url: URL
    /// Of the table, wherever it is shown.
    var selection: RowSelection
    let columns: [FITSColumn]
    let rowCount: Int
    /// If they were made from an image, and not taken from a file, and what is chosen for that one: its model may be made anew.
    var made: (any MadeTable)?
    @ObservationIgnored weak var detectedIn: HDUOptions?
    var kind: PositionKind {
        didSet {
            guard kind != oldValue else { return }
            if let found = kind.columns(in: columns, isEquatorial: isEquatorial) {
                // Each would read them by itself
                generation += 1
                (x, y) = (found.x, found.y)
            }
            load()
        }
    }
    /// Indices in `columns`. Nil until chosen, if there are none with the usual names.
    var x: Int? { didSet { if x != oldValue { load() } } }
    var y: Int? { didSet { if y != oldValue { load() } } }
    /// The filter as applied. Empty for none.
    private(set) var filter = ""
    private(set) var marks: CatalogueMarks?
    private(set) var isLoading = false
    private(set) var problem: String?
    /// What is in the row of the mark under the pointer.
    private(set) var readout = ""
    /// The same for the selected one.
    private(set) var selectedReadout = ""

    @ObservationIgnored let reader: FileReader
    /// Of the image they are over.
    @ObservationIgnored private var sky: SkyCoordinates?
    @ObservationIgnored private var size = (width: 0, height: 0)
    /// What was read: a column, and whether for being text it was taken as right ascensions.
    private struct Source: Hashable {
        let column: Int
        let isRightAscension: Bool
    }
    @ObservationIgnored private var values: [Source: [Double]] = [:]
    @ObservationIgnored private var passing: [Bool]?
    @ObservationIgnored private var generation = 0
    /// Those for the images seen before, to go from one to another and back.
    private var known: [UUID: CatalogueMarks] = [:]
    /// Images seen together with the one they are over, to be marked too.
    @ObservationIgnored var alongside: [ImageModel] = [] {
        didSet { markOthers() }
    }
    @ObservationIgnored private var image: UUID
    @ObservationIgnored private var hoveredRow: Int?
    /// What is to be told of the row of the mark under the pointer.
    @ObservationIgnored private var onDescribe: ((Int, [Detail]) -> Void)?

    /// The value of a column in a row.
    struct Detail {
        let name, value: String
        let unit: String?
    }

    private var isEquatorial: Bool { sky?.equatorial ?? true }

    init?(name: String, hdu: FITSHDU, url: URL, reader: FileReader, selection: RowSelection, image: ImageModel) {
        guard case .table(let rows, let columns) = hdu.content else { return nil }
        self.name = name
        self.hdu = hdu
        self.url = url
        self.selection = selection
        self.reader = reader
        self.columns = columns
        rowCount = rows
        sky = image.sky
        self.image = image.id
        size = (image.width, image.height)
        let isEquatorial = image.sky?.equatorial ?? true
        let kinds = PositionKind.allCases.filter { ($0 != .sky || image.sky != nil) && $0.columns(in: columns, isEquatorial: isEquatorial) != nil }
        kind = kinds.first ?? (image.sky != nil ? .sky : .pixels)
        let found = kinds.first?.columns(in: columns, isEquatorial: isEquatorial)
        x = found?.x
        y = found?.y
        load()
    }

    func show(on image: ImageModel) {
        guard image.id != self.image else { return }
        let old = self.image, before = isLoading ? nil : marks
        sky = image.sky
        self.image = image.id
        size = (image.width, image.height)
        // Reading anything anew forgets them
        var kept = known.count < 32 || !alongside.isEmpty ? known : [:]
        kept[old] = before
        if let marks = kept[image.id] {
            generation += 1
            hover(at: nil, within: 0)
            self.marks = marks
            isLoading = false
        } else {
            self.marks = nil
            load()
        }
        known = kept
        markOthers()
    }

    func marks(on image: ImageModel) -> CatalogueMarks? { image.id == self.image ? marks : known[image.id] }

    /// By the same positions, once these are read.
    private func markOthers() {
        guard !isLoading, marks != nil, let x, let y, let xs = values[source(x: x)], let ys = values[Source(column: y, isRightAscension: false)] else { return }
        let asked = generation, kind = kind, passing = passing, units = units(x, y), isEquatorial = isEquatorial
        for other in alongside where other.id != image && known[other.id] == nil {
            guard kind != .sky || other.sky?.equatorial == isEquatorial else { continue }
            let id = other.id, sky = other.sky, width = other.width, height = other.height
            Task {
                let found = await Task.detached {
                    CatalogueMarks(x: xs, y: ys, units: units, kind: kind, passing: passing, sky: sky, width: width, height: height)
                }.value
                // Read anew meanwhile, or not, for the selected one to be another one is no matter
                if asked == generation || (known[id] == nil && kind == self.kind && passing == self.passing && x == self.x && y == self.y) { known[id] = found }
            }
        }
    }

    private func source(x: Int) -> Source { Source(column: x, isRightAscension: columns[x].isText && isEquatorial) }

    private func units(_ x: Int, _ y: Int) -> (String?, String?) { (columns[x].isText ? nil : columns[x].unit, columns[y].isText ? nil : columns[y].unit) }

    /// Leaves the rows satisfying an expression, or all of them if it is empty.
    func filter(_ expression: String) {
        load(filter: expression.trimmingCharacters(in: .whitespaces))
    }

    private func load(filter new: String? = nil) {
        generation += 1
        known = [:]
        hover(at: nil, within: 0)
        guard let x, let y else {
            marks = nil
            problem = "Choose the columns with the positions"
            return
        }
        guard kind != .sky || sky != nil else {
            marks = nil
            problem = "The image has no coordinates on the sky"
            return
        }
        let asked = generation, hdu = hdu, kind = kind, sky = sky, size = size, units = units(x, y)
        let sources = (x: source(x: x), y: Source(column: y, isRightAscension: false))
        isLoading = true
        Task {
            var failure: String?
            do {
                if let new, new != filter {
                    let rows = new.isEmpty ? nil : try await reader.read { try $0.rows(of: hdu, matching: new) }
                    guard asked == generation else { return }
                    passing = rows
                    filter = new
                }
            } catch {
                // With a mistake in it, what was shown before stays
                failure = error.localizedDescription
            }
            do {
                values = values.filter { $0.key == sources.x || $0.key == sources.y }
                for source in Set([sources.x, sources.y]) where values[source] == nil {
                    let column = columns[source.column]
                    let read = try await reader.read {
                        try column.isText ? $0.readAngles(column, of: hdu, isRightAscension: source.isRightAscension) : $0.readValues(column, of: hdu)
                    }
                    guard asked == generation else { return }
                    values[source] = read
                    if column.isText, !read.contains(where: \.isFinite) { failure = "There are no angles in \(column.name)" }
                }
            } catch {
                failure = "The positions cannot be read"
            }
            guard asked == generation else { return }
            var found: CatalogueMarks?
            if let xs = values[sources.x], let ys = values[sources.y] {
                let passing = passing
                found = await Task.detached {
                    CatalogueMarks(x: xs, y: ys, units: units, kind: kind, passing: passing, sky: sky, width: size.width, height: size.height)
                }.value
                guard asked == generation else { return }
            }
            isLoading = false
            marks = found
            problem = failure ?? (kind == .sky && sky?.isB1950 == true ? "The image is in B1950: positions in J2000 are shifted" : nil)
            markOthers()
        }
    }

    /// Finds the mark at a point of the image, and gives where it is.
    /// - Parameter tell: Called a bit later with what is in its row, if it is another one than before.
    @discardableResult
    func hover(at point: CGPoint?, within reach: Double, tell: ((Int, [Detail]) -> Void)? = nil) -> CGPoint? {
        guard let marks, let point, let i = marks.nearest(to: point, within: reach) else {
            hoveredRow = nil
            if !readout.isEmpty { readout = "" }
            return nil
        }
        let row = marks.rows[i]
        if row != hoveredRow {
            (hoveredRow, onDescribe) = (row, tell)
            readout = "row \(row + 1)"
            describe(row)
        }
        return CGPoint(x: Double(marks.points[i].x), y: Double(marks.points[i].y))
    }

    private func describe(_ row: Int) {
        Task {
            // Passing over many of them, only the last one is worth reading
            try? await Task.sleep(for: .milliseconds(50))
            guard row == hoveredRow, let details = await details(of: row), row == hoveredRow else { return }
            readout = line(row, details)
            onDescribe?(row, details)
        }
    }

    private func details(of row: Int) async -> [Detail]? {
        // The positions are seen as they are
        let known = [x, y].compactMap { $0.map { columns[$0].index } }, hdu = hdu
        let shown = Array(PositionKind.descriptive(columns.filter { !known.contains($0.index) }).prefix(40))
        guard let texts = try? await reader.read({ try $0.readText(hdu, columns: shown, rows: [row]) }) else { return nil }
        return Array(zip(shown, texts).filter { !$1[0].isEmpty && $1[0].lowercased() != "nan" }.map { Detail(name: $0.name, value: $1[0], unit: $0.unit) }.prefix(12))
    }

    private func line(_ row: Int, _ details: [Detail]) -> String { (["row \(row + 1)"] + details.prefix(8).map { "\($0.name) = \($0.value)" }).joined(separator: "   ") }

    // MARK: Selection

    func hasMark(at point: CGPoint, within reach: Double) -> Bool { marks?.nearest(to: point, within: reach) != nil }

    /// Selects the row of the mark at a point of the image, or none if there is no mark.
    ///
    /// - Parameter isExtending: Whether to add it to those selected, or to take it from them.
    func select(at point: CGPoint, within reach: Double, isExtending: Bool) {
        guard let marks, let i = marks.nearest(to: point, within: reach) else {
            if !isExtending, !selection.rows.isEmpty { selection.rows = [] }
            return
        }
        let row = marks.rows[i]
        if !isExtending { selection.rows = [row] } else if selection.rows.contains(row) { selection.rows.remove(row) } else { selection.rows.insert(row) }
    }

    func describeSelection() async {
        let rows = selection.rows
        guard rows.count == 1, let row = rows.first else {
            selectedReadout = rows.isEmpty ? "" : "\(rows.count) rows selected"
            return
        }
        let details = await details(of: row)
        if rows == selection.rows { selectedReadout = details.map { line(row, $0) } ?? "" }
    }
}

extension ViewerModel {
    private struct NoTable: LocalizedError {
        let errorDescription: String? = "There are no tables in this file."
    }

    private struct ClosedTable: LocalizedError {
        let errorDescription: String? = "The table was closed, and it is not in a file."
    }

    /// The open files with tables: this one first, then the others of the window.
    var catalogueSources: [(title: String, file: OpenFile)] {
        let here = [current] + files.filter { $0 !== current }
        return (here + OpenFiles.shared.files.filter { file in !here.contains { $0 === file } }).filter { !$0.catalogues.isEmpty }
            .map { ($0 === current ? "This File" : $0.name, $0) }
    }

    func mark(_ hdu: FITSHDU, of file: OpenFile) {
        guard let image else { return }
        let table = file.name(of: hdu)
        catalogue = CatalogueModel(name: file === current || table == file.name ? table : "\(file.name) – \(table)",
                                   hdu: hdu, url: file.url, reader: file.reader, selection: file.rowSelection(of: hdu), image: image)
    }

    /// Goes to the table that the marks are of, opening its file if needed.
    func showCatalogueTable() {
        guard let catalogue else { return }
        if let file = files.first(where: { $0.reader === catalogue.reader }) {
            show(table: catalogue.hdu.index, of: file)
            return
        }
        // In another window
        if let document = NSDocumentController.shared.documents.lazy.compactMap({ $0 as? Document }).first(where: { $0.file?.reader === catalogue.reader }), let file = document.file {
            document.showWindows()
            document.viewer?.show(table: catalogue.hdu.index, of: file)
            return
        }
        if let made = catalogue.made, let image, let file = publish(made, of: image, marks: true) { return show(table: catalogue.hdu.index, of: file) }
        guard FileManager.default.fileExists(atPath: catalogue.url.path) else {
            NSApp.presentError(ClosedTable())
            return
        }
        NSDocumentController.shared.openDocument(withContentsOf: catalogue.url, display: true) { document, _, error in
            if let error { NSApp.presentError(error) }
            guard let document = document as? Document, let file = document.file, let viewer = document.viewer,
                  file.hdus.indices.contains(catalogue.hdu.index) else { return }
            let hdu = file.hdus[catalogue.hdu.index], selection = file.rowSelection(of: hdu)
            guard hdu.isTable else { return }
            if selection !== catalogue.selection {
                // It was marked without opening the file
                selection.rows = catalogue.selection.rows
                catalogue.selection = selection
            }
            viewer.show(table: hdu.index, of: file)
        }
    }

    /// Takes a catalogue from a file without showing the file itself.
    func markFromFile() {
        let panel = NSOpenPanel()
        panel.message = "Choose a file with a table of positions"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do {
                    let (reader, hdus) = try await Task.detached {
                        let file = try FITSFile(url: url)
                        return (FileReader(file), file.hdus)
                    }.value
                    guard let self, let image = self.image else { return }
                    let tables = hdus.filter { $0.isTable && $0.hasData }.compactMap {
                        CatalogueModel(name: url.lastPathComponent, hdu: $0, url: url, reader: reader, selection: RowSelection(), image: image)
                    }
                    guard let first = tables.first(where: { $0.x != nil }) ?? tables.first else { throw NoTable() }
                    self.catalogue = first
                } catch {
                    NSApp.presentError(error)
                }
            }
        }
    }
}

struct CatalogueMenu: View {
    let viewer: ViewerModel

    var body: some View {
        Menu {
            ForEach(viewer.catalogueSources, id: \.file.id) { source in
                Section(source.title) {
                    ForEach(source.file.catalogues, id: \.index) { hdu in
                        Button(source.file.menuTitle(of: hdu)) { viewer.mark(hdu, of: source.file) }
                    }
                }
            }
            Divider()
            Button("Other File…") { viewer.markFromFile() }
            Button("Online Data…") { OnlineDataWindowController.shared.showWindow(nil) }
            Button("Objects in the Image") { viewer.detectObjects() }.disabled(viewer.image?.isDetecting != false)
            Divider()
            Button("Position…") { viewer.positions.ask() }
            if !viewer.positions.all.isEmpty { Button("Remove Marked Positions") { viewer.positions.removeAll() } }
        } label: {
            Label("Mark a Catalogue", systemImage: "mappin.and.ellipse").labelStyle(.iconOnly)
        }
        .fixedSize()
        .help("Mark the positions from a table over the image, or one given by hand")
        .popover(isPresented: Binding(get: { viewer.positions.isShown }, set: { viewer.positions.isShown = $0 }), arrowEdge: .bottom) { PositionsView(viewer: viewer, model: viewer.positions) }
    }
}

struct CatalogueBar: View {
    @Bindable var viewer: ViewerModel
    @Bindable var model: CatalogueModel
    @State private var filter: String

    init(viewer: ViewerModel, model: CatalogueModel) {
        self.viewer = viewer
        self.model = model
        // It may have been over another image before
        _filter = State(initialValue: model.filter)
    }

    var body: some View {
        HStack {
            Image(systemName: "circle").foregroundStyle(.cyan).fontWeight(.bold)
            Text(model.name).lineLimit(1).truncationMode(.middle).help(model.name).frame(minWidth: 40, maxWidth: 160, alignment: .leading).fixedSize(horizontal: true, vertical: false)
            Picker("Positions", selection: $model.kind) {
                Text("Sky").tag(PositionKind.sky)
                Text("Pixels").tag(PositionKind.pixels)
                Text("Pixels from 0").tag(PositionKind.pixelsFromZero)
            }
            .labelsHidden()
            .fixedSize()
            .help("What the positions are. Pixels count from 1 in FITS, and from 0 in Python")
            column("X", $model.x)
            column("Y", $model.y)
            TextField("Filter", text: $filter)
                .textFieldStyle(.roundedBorder)
                .monospaced()
                .onSubmit { model.filter(filter) }
                .help(TablePane.filterHelp)
                .frame(minWidth: 60)
            if model.isLoading { ProgressView().controlSize(.mini) }
            if let problem = model.problem {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(problem).lineLimit(1).help(problem)
            } else if let marks = model.marks {
                Text(verbatim: "\(marks.rows.count) of \(model.rowCount)").monospacedDigit().foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    .help("Rows with positions in the image, of all in the table")
            }
            Toggle(isOn: $viewer.showsMarkDetails) { Image(systemName: "text.bubble") }
                .toggleStyle(.button)
                .buttonStyle(.borderless)
                .help("Show what is in the row of a mark next to the pointer")
                .accessibilityLabel("Details at the Pointer")
            Button { viewer.showCatalogueTable() } label: { Image(systemName: "tablecells") }
                .buttonStyle(.borderless)
                .help("Go to the table. Clicking a mark selects its row there, double-clicking it goes to that row, and the rows selected there are highlighted here")
                .accessibilityLabel("Show Table")
            Button { viewer.catalogue = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Remove the marks")
                .accessibilityLabel("Remove Catalogue")
        }
        .font(.callout)
    }

    private func column(_ title: String, _ selection: Binding<Int?>) -> some View {
        Picker(title, selection: selection) {
            if selection.wrappedValue == nil { Text("–").tag(Int?.none) }
            ForEach(model.columns.indices.filter { model.columns[$0].isNumber || model.kind == .sky && model.columns[$0].isText }, id: \.self) { Text(model.columns[$0].name).tag(Int?.some($0)) }
        }
        .frame(minWidth: 60, maxWidth: 140)
    }
}

/// By itself, for moving the pointer not to update the rest.
struct CatalogueReadout: View {
    let model: CatalogueModel
    /// Whether that of the mark under the pointer is seen next to it already.
    let isSelectedOnly: Bool

    var body: some View {
        let text = isSelectedOnly || model.readout.isEmpty ? model.selectedReadout : model.readout
        Text(text).help(text).truncationMode(.tail)
            .task(id: model.selection.rows) { await model.describeSelection() }
    }
}
