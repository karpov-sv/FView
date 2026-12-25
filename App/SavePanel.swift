import AppKit
import FITSKit
import SwiftUI
import UniformTypeIdentifiers

/// Asks where to save a table, a plot or an image, and in which format.
@MainActor
enum SavePanel {
    @Observable
    final class Options {
        var format: String
        /// Whether to take the second of the two choices.
        var isSecond = false
        @ObservationIgnored var onFormat: ((String) -> Void)?

        init(format: String) { self.format = format }
    }

    static func save(_ table: TableModel, name: String, over window: NSWindow) {
        ask("\(plain(name)) table", formats: TableFormat.allCases.map(\.rawValue), key: "tableFormat",
            choice: table.selection.rows.isEmpty ? nil : ("Rows:", "All shown (\(table.shownCount))", "Selected (\(table.selection.rows.count))"), over: window) { url, options in
            Task {
                do { try await table.save(to: url, as: TableFormat(rawValue: options.format) ?? .fits, isSelectionOnly: options.isSecond) } catch {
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

    static func save(_ image: ImageModel, from canvas: ImageCanvas, name: String, over window: NSWindow) {
        let size = ImagePicture.size(width: image.width, height: image.height)
        let whole = "Whole image, \(size.width) × \(size.height) pixels" + (size.binning > 1 ? ", reduced \(size.binning) times" : "")
        ask("\(plain(name)) image", formats: ["png"], key: "imageFormat", choice: ("Save:", "As in the window, with the marks", whole), over: window) { url, options in
            Task {
                do { try await image.save(to: url, from: options.isSecond ? nil : canvas) } catch {
                    window.presentError(error, modalFor: window, delegate: nil, didPresent: nil, contextInfo: nil)
                }
            }
        }
    }

    private static func plain(_ name: String) -> String { (name as NSString).deletingPathExtension }

    private static func ask(_ name: String, formats: [String], key: String, choice: (label: String, first: String, second: String)? = nil, over window: NSWindow,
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
        let accessory = NSHostingView(rootView: SaveOptions(options: options, formats: formats, choice: choice))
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
    let choice: (label: String, first: String, second: String)?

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
                Picker(choice.label, selection: $options.isSecond) {
                    Text(choice.first).tag(false)
                    Text(choice.second).tag(true)
                }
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
