import AppKit
import FITSKit
import SwiftUI

/// What is done to the pixels of an image before they are shown, in this order.
struct CorrectionsView: View {
    static let expansionKey = "showsCorrections"

    @Bindable var model: ImageModel
    @AppStorage(expansionKey) private var isExpanded = false

    /// Choosing something turns them on.
    private func choice<Value>(_ path: WritableKeyPath<Corrections, Value>) -> Binding<Value> {
        Binding(get: { model.corrections[keyPath: path] }, set: { value in
            var new = model.corrections
            new[keyPath: path] = value
            new.isOn = true
            model.corrections = new
        })
    }

    private var crop: Binding<Corrections.Crop> {
        Binding(get: { model.corrections.crop }, set: { crop in
            var new = model.corrections
            new.crop = crop
            new.isOn = true
            // To begin with
            if crop == .margins, new.margins == Corrections.Margins(), let known = Corrections.dataMargins(of: model.hdu) { new.margins = known }
            model.corrections = new
        })
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                InspectorRow("Crop") {
                    Picker("Crop", selection: crop) {
                        Text("Off").tag(Corrections.Crop.none)
                        if Corrections.dataMargins(of: model.hdu) != nil { Text("DATASEC").tag(Corrections.Crop.dataSection) }
                        Text("Margins").tag(Corrections.Crop.margins)
                    }
                    .labelsHidden()
                }
                .help("Pixels outside are neither shown nor used. The others keep their positions")
                if model.corrections.crop == .margins {
                    InspectorRow("Left, right") { margin("Left", \.margins.left); margin("Right", \.margins.right) }
                    InspectorRow("Bottom, top") { margin("Bottom", \.margins.bottom); margin("Top", \.margins.top) }
                }
                FrameChoice(title: "Dark or bias", noun: "dark or a bias", isOn: choice(\.subtractsDark), url: choice(\.dark), problem: model.correction?.darkProblem)
                    .help("Subtract a dark or a bias. It is taken as it is, whatever the exposures")
                FrameChoice(title: "Flat", noun: "flat", isOn: choice(\.dividesByFlat), url: choice(\.flat), problem: model.correction?.flatProblem)
                    .help("Divide by a flat. It is divided by its median first, and bias is to be subtracted from it already")
                InspectorRow {
                    Picker("Cell", selection: choice(\.cell)) {
                        ForEach(Corrections.cells(width: model.width, height: model.height), id: \.self) { Text("Cells of \($0) px").tag($0) }
                    }
                    .labelsHidden()
                    .disabled(!model.corrections.subtractsBackground)
                    .help("Side of the cells the background is found in. Objects as large as that are taken for the background too")
                } title: {
                    Toggle("Background", isOn: choice(\.subtractsBackground)).help("Subtract the background")
                }
                InspectorRow("Smooth or bin") {
                    Picker("Smooth or bin", selection: choice(\.smoothing)) {
                        Text("Off").tag(Smoothing.none)
                        Section("Gaussian") {
                            ForEach([1, 1.5, 2, 3, 5], id: \.self) { Text("σ \($0.formatted()) px").tag(Smoothing.gaussian($0)) }
                        }
                        Section("Bins") {
                            ForEach([2, 3, 4, 8], id: \.self) { Text("\($0) × \($0)").tag(Smoothing.blocks($0)) }
                        }
                    }
                    .labelsHidden()
                }
                .help("Makes faint objects easier to see. Bins have the mean of their pixels, and the coordinates stay the same")
            }
            .inspectorControls()
        } label: {
            HStack {
                Text("Corrections").font(.headline)
                if !model.corrections.isEmpty { Text(model.corrections.isOn ? "on" : "off").foregroundStyle(.secondary) }
            }
        }
        .padding(8)
    }

    private func margin(_ title: String, _ path: WritableKeyPath<Corrections, Int>) -> some View {
        TextField(title, value: Binding(get: { model.corrections[keyPath: path] }, set: { choice(path).wrappedValue = max($0, 0) }), format: .number.grouping(.never))
            .textFieldStyle(.roundedBorder).labelsHidden().frame(maxWidth: 72).help(title)
    }
}

/// A file to correct the image by.
private struct FrameChoice: View {
    let title, noun: String
    @Binding var isOn: Bool
    @Binding var url: URL?
    let problem: String?

    /// Those open with images in them, which are files and not only in the memory.
    private var files: [OpenFile] {
        OpenFiles.shared.files.filter { file in !file.isConverted && file.hdus.contains { $0.isImage && $0.hasData } && FileManager.default.fileExists(atPath: file.url.path) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            InspectorRow {
                Menu {
                    Section("Open Files") { ForEach(files) { file in Button(file.name) { use(file.url) } } }
                    Divider()
                    Button("Other File…") { choose() }
                } label: {
                    Text(url?.lastPathComponent ?? "Choose…").lineLimit(1).truncationMode(.middle)
                }
                .help(url?.path ?? "Choose a \(noun)")
            } title: {
                Toggle(title, isOn: Binding(get: { isOn && url != nil }, set: { if $0, url == nil { choose() } else { isOn = $0 } }))
            }
            if isOn, let problem { Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private func use(_ new: URL) {
        url = new
        isOn = true
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.message = "Choose a \(noun) for the image"
        panel.begin { response in
            if response == .OK, let new = panel.url { MainActor.assumeIsolated { use(new) } }
        }
    }
}

/// Turns the corrections off and on, to compare. Without any, shows where to choose them.
struct CorrectionsButton: View {
    let viewer: ViewerModel
    @Bindable var model: ImageModel
    @AppStorage(CorrectionsView.expansionKey) private var isExpanded = false

    var body: some View {
        Toggle(isOn: Binding(get: { model.corrections.isOn && !model.corrections.isEmpty }, set: { isOn in
            if model.corrections.isEmpty {
                isExpanded = true
                DocumentWindowController.all.first { $0.viewer === viewer }?.showInspector()
            } else {
                model.corrections.isOn = isOn
            }
        })) { Image(systemName: "camera.filters") }
            .toggleStyle(.button)
            .help(model.corrections.isEmpty ? "Choose the corrections of the image, in the inspector" : "Show the image with the corrections chosen in the inspector")
            .accessibilityLabel("Corrections")
    }
}
