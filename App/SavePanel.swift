import AppKit
import FITSKit
import SwiftUI
import UniformTypeIdentifiers

/// Asks where to save a file, a table, a plot or an image, and in which format.
@MainActor
enum SavePanel {
    @Observable
    final class Options {
        var format: String
        /// Which of the choices is taken.
        var choice = 0
        /// Whether to leave out the hidden columns.
        var isVisibleOnly = false
        @ObservationIgnored var onFormat: ((String) -> Void)?

        init(format: String) { self.format = format }
    }

    /// The whole of it, whatever is shown.
    static func save(_ file: OpenFile, over window: NSWindow) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName(file)
        panel.allowedContentTypes = UTType(filenameExtension: "fits").map { [$0] } ?? []
        // As .fit and .fts, which may be of other types
        (panel.allowsOtherFileTypes, panel.isExtensionHidden) = (true, false)
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do {
                    try await file.reader.read { try $0.save(to: url) }
                    NSDocumentController.shared.noteNewRecentDocumentURL(url)
                } catch {
                    window.presentError(error, modalFor: window, delegate: nil, didPresent: nil, contextInfo: nil)
                }
            }
        }
    }

    /// Of a FITS file that it is saved to.
    private static func fileName(_ file: OpenFile) -> String {
        var name = file.name
        for packed in ["gz", "fz", "z", "bz2"] where (name as NSString).pathExtension.lowercased() == packed { name = plain(name) }
        if !["fits", "fit", "fts"].contains((name as NSString).pathExtension.lowercased()) { name = (file.isConverted ? plain(name) : name) + ".fits" }
        return name.replacing("/", with: "_")
    }

    /// All the files of a window, into a folder.
    static func saveAll(_ files: [OpenFile], over window: NSWindow) {
        let unsaved = files.filter { Document.of($0)?.fileURL == nil }, options = Options(format: "fits")
        let panel = NSOpenPanel()
        (panel.canChooseFiles, panel.canChooseDirectories, panel.canCreateDirectories) = (false, true, true)
        (panel.prompt, panel.message) = ("Save", "Choose a folder for the files of this window. Nothing there is replaced")
        // Nothing to choose from if it is the same
        if !unsaved.isEmpty, unsaved.count < files.count {
            let accessory = NSHostingView(rootView: SaveOptions(options: options, formats: ["fits"], choice: ("Files:", ["Only those not on the disk yet (\(unsaved.count))", "All (\(files.count))"]), columns: nil))
            accessory.frame.size = accessory.fittingSize
            (panel.accessoryView, panel.isAccessoryViewDisclosed) = (accessory, true)
        } else { options.choice = 1 }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let folder = panel.url else { return }
            let chosen = options.choice == 1 ? files : unsaved
            Task {
                let failures = await save(chosen, into: folder)
                guard !failures.isEmpty else { return }
                let alert = NSAlert()
                alert.messageText = "\(failures.count) of \(chosen.count) files could not be saved"
                alert.informativeText = failures.joined(separator: "\n")
                await alert.beginSheetModal(for: window)
            }
        }
    }

    /// Returns what went wrong, for each file that was not saved.
    static func save(_ files: [OpenFile], into folder: URL) async -> [String] {
        let names = FileNames.free(files.map(fileName)) { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
        var failures: [String] = []
        for (file, name) in zip(files, names) {
            do { try await file.reader.read { try $0.save(to: folder.appendingPathComponent(name)) } } catch { failures.append("\(name): \(error.localizedDescription)") }
        }
        return failures
    }

    static func save(_ table: TableModel, name: String, over window: NSWindow) {
        ask("\(plain(name)) table", formats: TableFormat.allCases.map(\.rawValue), key: "tableFormat",
            choice: table.selection.rows.isEmpty ? nil : ("Rows:", ["All shown (\(table.shownCount))", "Selected (\(table.selection.rows.count))"]),
            columns: table.hidden.isEmpty || table.visible.isEmpty ? nil : (table.columns.count, table.visible.count), over: window) { url, options in
            Task {
                do { try await table.save(to: url, as: TableFormat(rawValue: options.format) ?? .fits, isSelectionOnly: options.choice == 1, isVisibleOnly: options.isVisibleOnly) } catch {
                    window.presentError(error, modalFor: window, delegate: nil, didPresent: nil, contextInfo: nil)
                }
            }
        }
    }

    static func save(_ plot: PlotView, name: String, over window: NSWindow) {
        ask("\(plain(name)) plot", formats: ["pdf", "png", "csv"], key: "plotFormat", over: window) { url, options in
            do {
                guard let data = options.format == "csv" ? Data(plot.values.utf8) : plot.picture(isPDF: options.format == "pdf") else { throw CocoaError(.fileWriteUnknown) }
                try data.write(to: url, options: .atomic)
            } catch {
                window.presentError(error, modalFor: window, delegate: nil, didPresent: nil, contextInfo: nil)
            }
        }
    }

    static func save(_ image: ImageModel, of viewer: ViewerModel, from canvas: ImageCanvas, name: String, over window: NSWindow) {
        let size = ImagePicture.size(width: image.width, height: image.height)
        let whole = "Whole image, \(size.width) × \(size.height) pixels" + (size.binning > 1 ? ", reduced \(size.binning) times" : "")
        let isTiled = !viewer.tiles.isEmpty, combined = viewer.combined
        let choices = isTiled ? ["All side by side, with the marks", "The selected one as in the window, with the marks", "The selected one whole" + whole.dropFirst("Whole image".count)]
            // Of a colour one, the pixels are the same in all or there are none to speak of
            : combined.isEmpty || viewer.isCombinedAligned ? ["As in the window, with the marks", whole] : ["As in the window, with the marks"]
        ask("\(plain(name)) image", formats: image.correction == nil || !combined.isEmpty ? ["png"] : ["png", "fits"], key: "imageFormat", choice: ("Save:", choices), over: window) { url, options in
            Task {
                do {
                    if options.format == "fits" { return try await image.saveCorrected(to: url) }
                    let choice = options.choice - (isTiled ? 1 : 0)
                    try await image.save(to: url) { choice < 0 ? await viewer.tilesPicture() : choice == 0 ? await canvas.picture() : try await ImagePicture.whole(combined.isEmpty ? [(nil, image)] : combined.map { ($0, $1) }, joint: viewer.jointStretch) }
                } catch {
                    window.presentError(error, modalFor: window, delegate: nil, didPresent: nil, contextInfo: nil)
                }
            }
        }
    }

    private static func plain(_ name: String) -> String { (name as NSString).deletingPathExtension }

    private static func ask(_ name: String, formats: [String], key: String, choice: (label: String, titles: [String])? = nil, columns: (all: Int, visible: Int)? = nil, over window: NSWindow,
                            _ save: @escaping (URL, Options) -> Void) {
        let panel = NSSavePanel(), last = UserDefaults.standard.string(forKey: key) ?? ""
        let options = Options(format: formats.contains(last) ? last : formats[0])
        func use(_ format: String) { panel.allowedContentTypes = UTType(filenameExtension: format).map { [$0] } ?? [] }
        panel.nameFieldStringValue = "\(name).\(options.format)"
        use(options.format)
        options.onFormat = { [weak panel] format in
            UserDefaults.standard.set(format, forKey: key)
            guard let panel else { return }
            let name = plain(panel.nameFieldStringValue)
            panel.allowedContentTypes = UTType(filenameExtension: format).map { [$0] } ?? []
            panel.nameFieldStringValue = "\(name).\(format)"
        }
        let accessory = NSHostingView(rootView: SaveOptions(options: options, formats: formats, choice: choice, columns: columns))
        accessory.frame.size = accessory.fittingSize
        panel.accessoryView = accessory
        panel.beginSheetModal(for: window) { response in
            if response == .OK, let url = panel.url { save(url, options) }
        }
    }
}

private struct SaveOptions: View {
    @Bindable var options: SavePanel.Options
    let formats: [String]
    let choice: (label: String, titles: [String])?
    let columns: (all: Int, visible: Int)?

    var body: some View {
        Form {
            if formats.count > 1 {
                Picker("Format:", selection: $options.format) {
                    ForEach(formats, id: \.self) { Text($0.uppercased()) }
                }
                .horizontalRadioGroupLayout()
                .onChange(of: options.format) { options.onFormat?(options.format) }
            }
            if let choice {
                Picker(choice.label, selection: $options.choice) {
                    ForEach(Array(choice.titles.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) }
                }
                // There is no choice for the pixels themselves
                .disabled(formats.contains("png") && options.format == "fits")
            }
            if let columns {
                Picker("Columns:", selection: $options.isVisibleOnly) {
                    Text("All (\(columns.all))").tag(false)
                    Text("Visible (\(columns.visible))").tag(true)
                }
            }
            if formats.contains("png"), formats.contains("fits") {
                Text("FITS has the values of the pixels after the corrections, without what is cropped").font(.caption).foregroundStyle(.secondary)
            }
        }
        .pickerStyle(.radioGroup)
        .padding(12)
        .fixedSize()
    }
}

extension PlotView {
    /// The one in a window, there being one at most.
    static func first(in window: NSWindow) -> PlotView? {
        func find(_ view: NSView) -> PlotView? {
            if let plot = view as? PlotView { return plot }
            for inner in view.subviews { if let plot = find(inner) { return plot } }
            return nil
        }
        return window.contentView.flatMap(find)
    }
}
