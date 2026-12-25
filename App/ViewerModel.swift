import AppKit
import FITSKit
import Observation
import SwiftUI

/// Gives access to a file from a thread of its own, as CFITSIO needs, one request after another.
final class FileReader: @unchecked Sendable {
    private let file: FITSFile
    private let queue = DispatchQueue(label: "FITS reading", qos: .userInitiated)

    init(_ file: FITSFile) { self.file = file }

    func read<T: Sendable>(_ body: @escaping @Sendable (FITSFile) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body(self.file) }) }
        }
    }
}

/// What a window shows.
@MainActor @Observable
final class ViewerModel: Identifiable {
    private(set) var files: [OpenFile]
    /// The one with the selected HDU.
    private(set) var current: OpenFile {
        didSet { if current !== oldValue { onFileChange?() } }
    }
    /// The selected HDU as an image, if it is one and is not shown as a spectrum.
    private(set) var image: ImageModel? {
        didSet { if let image { catalogue?.show(on: image) } }
    }
    /// Marked over the images. Stays when going from one to another.
    var catalogue: CatalogueModel?
    /// The selected HDU as a spectrum or a light curve, if it is one.
    private(set) var spectrum: SpectrumModel?
    /// The selected HDU as a table, if it is one and is not shown as a spectrum.
    private(set) var table: TableModel?
    /// Whether it is not known yet what the selected HDU is.
    private(set) var isLoading = false
    /// Whether to show the image or the table, when it is a spectrum too.
    var showsData = false {
        didSet { if showsData { openData() } }
    }
    @ObservationIgnored private var display = AppSettings.shared.display
    /// Plots in windows of their own by HDU, with the models they are of, for these to stay when another HDU is selected.
    private struct PlotWindow {
        let controller: PlotWindowController
        let image: ImageModel?
        let table: TableModel?
    }
    @ObservationIgnored private var plotWindows: [HDUReference: PlotWindow] = [:]
    /// For the window to be of the current file.
    @ObservationIgnored var onFileChange: (() -> Void)?
    /// What the list of the files asks of the window.
    @ObservationIgnored var openHere: (([URL]) -> Void)?
    @ObservationIgnored var close: ((OpenFile) -> Void)?
    /// With the point of the screen for its corner, if any.
    @ObservationIgnored var moveToNewWindow: ((OpenFile, NSPoint?) -> Void)?
    /// From wherever it is to a place in this list, as counted with the file still in it.
    @ObservationIgnored var moveHere: ((OpenFile, Int) -> Void)?
    /// The view of the image, for the menu commands to act on.
    @ObservationIgnored weak var canvas: ImageCanvas?

    /// Whether the pane on the right is open.
    var showsInspector = false
    let lineMarks = LineMarks()
    var tool = ImageTool.pan
    var plotTool = PlotTool.zoom
    /// Of the next line: the last one used.
    @ObservationIgnored var lineWidth = 1
    /// Of the next circle: the last one used.
    @ObservationIgnored var apertureRadius = 20.0
    /// Whether new circles are to be centred on the source.
    @ObservationIgnored var isCentering = UserDefaults.standard.object(forKey: "centersOnSource") as? Bool ?? true {
        didSet { UserDefaults.standard.set(isCentering, forKey: "centersOnSource") }
    }

    /// Whether images are turned for the north to be up.
    var isNorthUp = false
    /// Of the coordinates on the sky.
    var showsGrid = AppSettings.shared.showsGrid
    /// Where north and east are.
    var showsCompass = AppSettings.shared.showsCompass
    /// Remembered for the windows opened later.
    var showsPanner = UserDefaults.standard.object(forKey: "showsPanner") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showsPanner, forKey: "showsPanner") }
    }

    var selection: HDUReference? {
        didSet {
            guard selection != oldValue else { return }
            if let selection, let file = files.first(where: { $0.id == selection.file }) {
                file.selection = selection.index
                current = file
            }
            select()
        }
    }

    var selected: FITSHDU? { selection.map { current.hdus[$0.index] } }

    init(file: OpenFile) {
        files = [file]
        current = file
        select(file)
    }

    // MARK: Files

    func add(_ file: OpenFile) {
        files.append(file)
        select(file)
    }

    /// There has to be another one left.
    func remove(_ file: OpenFile) {
        guard files.count > 1, let i = files.firstIndex(where: { $0 === file }) else { return }
        closePlotWindows(of: file)
        files.remove(at: i)
        if file === current { select(files[min(i, files.count - 1)]) }
    }

    /// With the folder, if there is another one of the same name.
    func title(of file: OpenFile) -> String {
        files.contains { $0 !== file && $0.name == file.name } ? "\(file.name) – \(file.url.deletingLastPathComponent().lastPathComponent)" : file.name
    }

    /// From an HDU to the name of a file by the arrow keys, which is not to stop there.
    func step(to file: OpenFile) {
        guard let i = files.firstIndex(where: { $0 === file }), let before = files.firstIndex(where: { $0 === current }) else { return }
        if before < i, file.isExpanded, let first = file.listed.first {
            selection = file.reference(first.index)
        } else if before > i || !file.isExpanded {
            select(file)
        } else if i > 0 {
            let previous = files[i - 1]
            if previous.isExpanded, let last = previous.listed.last { selection = previous.reference(last.index) } else { select(previous) }
        }
    }

    /// Puts the same files in another order.
    func arrange(_ new: [OpenFile]) { files = new }

    /// Goes to what was shown of it last, or to what is worth showing first.
    func select(_ file: OpenFile) {
        guard file !== current || selection == nil else { return }
        if let known = file.selection {
            selection = file.reference(known)
            return
        }
        let first = file.hdus.firstIndex(where: \.hasData)
        guard let first, !file.hdus[first].isImage else {
            selection = file.reference(first ?? file.listed.first?.index ?? 0)
            return
        }
        selection = nil
        current = file
        isLoading = true
        Task { await selectFirst(of: file, startingAt: first) }
    }

    /// Selects the first image, spectrum or light curve, whichever is met first.
    private func selectFirst(of file: OpenFile, startingAt first: Int) async {
        var found = first
        for hdu in file.hdus[first...] where hdu.hasData {
            let isShown: Bool
            if hdu.isImage { isShown = true } else { isShown = (try? await file.reader.read { $0.plot(for: hdu) != nil }) ?? false }
            if isShown {
                found = hdu.index
                break
            }
        }
        // Unless something was selected by hand meanwhile
        if selection == nil, current === file { selection = file.reference(found) }
    }

    private func select() {
        // Kept for the next image
        if let image { display = image.display }
        image = nil
        spectrum = nil
        table = nil
        showsData = false
        isLoading = false
        guard let hdu = selected, hdu.hasData else { return }
        isLoading = true
        let asked = selection, reader = current.reader
        Task {
            // For images it takes the header only to tell that they are no spectra
            let plot = try? await reader.read { $0.plot(for: hdu) }
            guard asked == selection else { return }
            isLoading = false
            if let plot { spectrum = SpectrumModel(plot, marks: lineMarks) } else { openData() }
        }
    }

    private func openData() {
        guard image == nil, table == nil, let selection, let hdu = selected, hdu.hasData else { return }
        if let window = plotWindows[selection] {
            image = window.image
            table = window.table
        } else if hdu.isImage {
            image = ImageModel(hdu: hdu, primary: current.hdus.first, reader: current.reader, display: display)
        } else if case .table(let rows, let columns) = hdu.content {
            table = TableModel(hdu: hdu, rowCount: rows, columns: columns, reader: current.reader, selection: current.rowSelection(of: hdu))
        }
    }

    /// As a table, even if it is a spectrum too.
    func show(table index: Int, of file: OpenFile) {
        selection = file.reference(index)
        showsData = true
    }

    // MARK: Plot windows

    /// Closing the window by itself removes the plot, unless it is no longer marked as detached.
    func togglePlotWindow(of table: TableModel) {
        // The view that the pointer was over goes away without telling that it left
        table.plot?.hovered = nil
        let of = reference(of: table.reader, table.hdu)
        if closePlotWindow(of) {
            table.isPlotDetached = false
            return
        }
        guard let plot = table.plot else { return }
        table.isPlotDetached = true
        table.onPlotRemoved = { [weak self] in self?.closePlotWindow(of) }
        let content = ColumnPlotPane(model: plot, isDetached: true) { [weak self, weak table] in
            if let table { self?.togglePlotWindow(of: table) }
        }
        openPlotWindow(of, content, table: table) { [weak table] in
            guard let table, table.isPlotDetached else { return }
            table.isPlotDetached = false
            if table.plot != nil { table.togglePlot() }
        }
    }

    func togglePlotWindow(of image: ImageModel) {
        image.marked = nil
        let of = reference(of: image.reader, image.hdu)
        if closePlotWindow(of) {
            image.isPlotDetached = false
            return
        }
        guard image.cut != nil else { return }
        image.isPlotDetached = true
        image.onPlotRemoved = { [weak self] in self?.closePlotWindow(of) }
        openPlotWindow(of, ProfilePane(viewer: self, model: image), image: image) { [weak image] in
            guard let image, image.isPlotDetached else { return }
            image.isPlotDetached = false
            image.cut = nil
        }
    }

    /// The reader is what a model knows its file by.
    private func reference(of reader: FileReader, _ hdu: FITSHDU) -> HDUReference {
        (files.first { $0.reader === reader } ?? current).reference(hdu.index)
    }

    private func openPlotWindow(_ of: HDUReference, _ content: some View, image: ImageModel? = nil, table: TableModel? = nil,
                                onClose: @escaping () -> Void) {
        guard let file = files.first(where: { $0.id == of.file }) else { return }
        let controller = PlotWindowController(viewer: self, fileName: file.name, name: file.name(of: file.hdus[of.index]), content) { [weak self] in
            // First, for removing the plot not to close the window once more
            self?.plotWindows[of] = nil
            onClose()
        }
        plotWindows[of] = PlotWindow(controller: controller, image: image, table: table)
        controller.showWindow(nil)
    }

    /// Whether there was one.
    @discardableResult
    private func closePlotWindow(_ of: HDUReference) -> Bool {
        guard let controller = plotWindows[of]?.controller else { return false }
        // What closes it may be a button in it
        DispatchQueue.main.async { controller.close() }
        return true
    }

    func closePlotWindows(of file: OpenFile) {
        for (of, window) in plotWindows where of.file == file.id { window.controller.close() }
    }
}

extension FITSHDU {
    /// Whether there is something with two dimensions to show.
    var isImage: Bool {
        if case .image(let axes, _) = content { return axes.count >= 2 && hasData }
        return false
    }

    var isTable: Bool { if case .table = content { return true } else { return false } }

    var summary: String {
        switch content {
        case .image(let axes, let bitpix):
            guard hasData else { return "No data" }
            return axes.map(String.init).joined(separator: " × ") + (bitpix < 0 ? ", float\(-bitpix)" : ", int\(bitpix)")
        case .table(let rows, let columns):
            return "\(rows) row\(rows == 1 ? "" : "s") × \(columns.count) column\(columns.count == 1 ? "" : "s")"
        }
    }

    var symbol: String {
        switch content {
        case .image: return isImage ? "photo" : hasData ? "waveform.path.ecg" : "doc.plaintext"
        case .table: return "tablecells"
        }
    }
}

extension FITSColumn {
    /// Of a column in a table that was converted, which has only these.
    var typeName: String {
        if isBinary { return "binary" }
        let type = format.prefix { $0 != "(" }.suffix(1), isList = format.contains("Q")
        let name = ["J": "int32", "K": "int64", "E": "float32", "D": "float64", "L": "logical", "A": "text"][type] ?? format
        return isList ? "\(name) list" : isText || repeatCount == 1 ? name : "\(name) × \(repeatCount)"
    }
}
