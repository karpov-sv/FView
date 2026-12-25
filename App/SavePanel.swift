import AppKit
import FITSKit
import SwiftUI
import UniformTypeIdentifiers

/// Asks where to save a table or a plot, and in which format.
@MainActor
enum SavePanel {
    @Observable
    final class Options {
        var format: String
        var isSelectionOnly = false
        @ObservationIgnored var onFormat: ((String) -> Void)?

        init(format: String) { self.format = format }
    }

    static func save(_ table: TableModel, name: String, over window: NSWindow) {
        ask("\(plain(name)) table", formats: TableFormat.allCases.map(\.rawValue), key: "tableFormat", selected: table.selection.rows.count, shown: table.shownCount, over: window) { url, options in
            Task {
                do { try await table.save(to: url, as: TableFormat(rawValue: options.format) ?? .fits, isSelectionOnly: options.isSelectionOnly) } catch {
                    window.presentError(error, modalFor: window, delegate: nil, didPresent: nil, contextInfo: nil)
                }
            }
        }
    }

    static func save(_ plot: PlotView, name: String, over window: NSWindow) {
        ask("\(plain(name)) plot", formats: ["pdf", "png"], key: "plotFormat", over: window) { url, options in
            do {
                guard let data = plot.picture(isPDF: options.format == "pdf") else { throw CocoaError(.fileWriteUnknown) }
                try data.write(to: url, options: .atomic)
            } catch {
                window.presentError(error, modalFor: window, delegate: nil, didPresent: nil, contextInfo: nil)
            }
        }
    }

    private static func plain(_ name: String) -> String { (name as NSString).deletingPathExtension }

    private static func ask(_ name: String, formats: [String], key: String, selected: Int = 0, shown: Int = 0, over window: NSWindow,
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
        let accessory = NSHostingView(rootView: SaveOptions(options: options, formats: formats, selected: selected, shown: shown))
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
    let selected, shown: Int

    var body: some View {
        Form {
            Picker("Format:", selection: $options.format) {
                ForEach(formats, id: \.self) { Text($0.uppercased()) }
            }
            .onChange(of: options.format) { options.onFormat?(options.format) }
            if selected > 0 {
                Picker("Rows:", selection: $options.isSelectionOnly) {
                    Text("All shown (\(shown))").tag(false)
                    Text("Selected (\(selected))").tag(true)
                }
            }
        }
        .pickerStyle(.radioGroup)
        .horizontalRadioGroupLayout()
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
