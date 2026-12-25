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
    /// Of the file.
    let name: String
    let url: URL
    let hdus: [FITSHDU]
    /// Whether the file is not a FITS one, and has nothing but tables.
    let isConverted: Bool
    let problem: String?
    let reader: FileReader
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
    /// By HDU. Stay when going from one to another.
    @ObservationIgnored private var rowSelections: [Int: RowSelection] = [:]
    @ObservationIgnored private var plotWindows: [Int: PlotWindow] = [:]
    /// Adds a window to the document, to be closed together with it.
    @ObservationIgnored var addWindow: ((NSWindowController) -> Void)?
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

    var selection: Int? {
        didSet { if selection != oldValue { select() } }
    }

    var selected: FITSHDU? { selection.map { hdus[$0] } }

    /// Those to choose from.
    var listed: [FITSHDU] { isConverted ? Array(hdus.dropFirst()) : hdus }

    /// With the number, if it has one in the file.
    func title(of hdu: FITSHDU) -> String {
        isConverted ? self.name(of: hdu) : "\(hdu.index)  \(hdu.name ?? (hdu.isTable ? "Table" : ""))"
    }

    /// In a menu, under the name of the file.
    func menuTitle(of hdu: FITSHDU) -> String { isConverted && listed.count == 1 ? "Table" : title(of: hdu) }

    /// The only table of a file is known by the name of the file.
    func name(of hdu: FITSHDU) -> String {
        isConverted && listed.count == 1 ? name : hdu.name ?? "HDU \(hdu.index)"
    }

    init(file: FITSFile, name: String) {
        self.name = name
        url = file.url
        hdus = file.hdus
        isConverted = file.isConverted
        problem = file.problem
        reader = FileReader(file)
        // Property observers do not run in an initializer
        guard let first = hdus.firstIndex(where: \.hasData), !hdus[first].isImage else {
            selection = hdus.firstIndex(where: \.hasData) ?? listed.first?.index ?? 0
            select()
            return
        }
        isLoading = true
        Task { await selectFirst(startingAt: first) }
    }

    /// Selects the first image, spectrum or light curve, whichever is met first.
    private func selectFirst(startingAt first: Int) async {
        var found = first
        for hdu in hdus[first...] where hdu.hasData {
            let isShown: Bool
            if hdu.isImage { isShown = true } else { isShown = (try? await reader.read { $0.plot(for: hdu) != nil }) ?? false }
            if isShown {
                found = hdu.index
                break
            }
        }
        // Unless something was selected by hand meanwhile
        if selection == nil { selection = found }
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
        Task {
            // For images it takes the header only to tell that they are no spectra
            let plot = try? await reader.read { $0.plot(for: hdu) }
            guard hdu.index == selected?.index else { return }
            isLoading = false
            if let plot { spectrum = SpectrumModel(plot, marks: lineMarks) } else { openData() }
        }
    }

    private func openData() {
        guard image == nil, table == nil, let hdu = selected, hdu.hasData else { return }
        if let window = plotWindows[hdu.index] {
            image = window.image
            table = window.table
        } else if hdu.isImage {
            image = ImageModel(hdu: hdu, primary: hdus.first, reader: reader, display: display)
        } else if case .table(let rows, let columns) = hdu.content {
            table = TableModel(hdu: hdu, rowCount: rows, columns: columns, reader: reader, selection: rowSelection(of: hdu))
        }
    }

    func rowSelection(of hdu: FITSHDU) -> RowSelection {
        if let selection = rowSelections[hdu.index] { return selection }
        let selection = RowSelection()
        rowSelections[hdu.index] = selection
        return selection
    }

    /// As a table, even if it is a spectrum too.
    func show(table index: Int) {
        selection = index
        showsData = true
    }

    // MARK: Plot windows

    /// Closing the window by itself removes the plot, unless it is no longer marked as detached.
    func togglePlotWindow(of table: TableModel) {
        // The view that the pointer was over goes away without telling that it left
        table.plot?.hovered = nil
        if closePlotWindow(table.hdu) {
            table.isPlotDetached = false
            return
        }
        guard let plot = table.plot else { return }
        table.isPlotDetached = true
        table.onPlotRemoved = { [weak self, hdu = table.hdu] in self?.closePlotWindow(hdu) }
        let content = ColumnPlotPane(model: plot, isDetached: true) { [weak self, weak table] in
            if let table { self?.togglePlotWindow(of: table) }
        }
        openPlotWindow(table.hdu, content, table: table) { [weak table] in
            guard let table, table.isPlotDetached else { return }
            table.isPlotDetached = false
            if table.plot != nil { table.togglePlot() }
        }
    }

    func togglePlotWindow(of image: ImageModel) {
        image.marked = nil
        if closePlotWindow(image.hdu) {
            image.isPlotDetached = false
            return
        }
        guard image.cut != nil else { return }
        image.isPlotDetached = true
        image.onPlotRemoved = { [weak self, hdu = image.hdu] in self?.closePlotWindow(hdu) }
        openPlotWindow(image.hdu, ProfilePane(viewer: self, model: image), image: image) { [weak image] in
            guard let image, image.isPlotDetached else { return }
            image.isPlotDetached = false
            image.cut = nil
        }
    }

    private func openPlotWindow(_ hdu: FITSHDU, _ content: some View, image: ImageModel? = nil, table: TableModel? = nil,
                                onClose: @escaping () -> Void) {
        let controller = PlotWindowController(name(of: hdu), content) { [weak self] in
            // First, for removing the plot not to close the window once more
            self?.plotWindows[hdu.index] = nil
            onClose()
        }
        plotWindows[hdu.index] = PlotWindow(controller: controller, image: image, table: table)
        addWindow?(controller)
    }

    /// Whether there was one.
    @discardableResult
    private func closePlotWindow(_ hdu: FITSHDU) -> Bool {
        guard let controller = plotWindows[hdu.index]?.controller else { return false }
        // What closes it may be a button in it
        DispatchQueue.main.async { controller.close() }
        return true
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
