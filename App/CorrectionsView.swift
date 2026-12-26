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
                Picker("Crop", selection: crop) {
                    Text("Off").tag(Corrections.Crop.none)
                    if Corrections.dataMargins(of: model.hdu) != nil { Text("DATASEC").tag(Corrections.Crop.dataSection) }
                    Text("Margins").tag(Corrections.Crop.margins)
                }
                .fixedSize()
                .help("Pixels outside are neither shown nor used. The others keep their positions")
                if model.corrections.crop == .margins {
                    Grid(alignment: .trailing, horizontalSpacing: 8, verticalSpacing: 4) {
                        GridRow { margin("Left", \.margins.left); margin("Right", \.margins.right) }
                        GridRow { margin("Bottom", \.margins.bottom); margin("Top", \.margins.top) }
                    }
                    .padding(.leading, 12)
                }
                HStack {
                    Toggle("Subtract background", isOn: choice(\.subtractsBackground)).fixedSize()
                    Picker("Cell", selection: choice(\.cell)) {
                        ForEach(Corrections.cells(width: model.width, height: model.height), id: \.self) { Text("\($0) px").tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(!model.corrections.subtractsBackground)
                    .help("Side of the cells the background is found in. Objects as large as that are taken for the background too")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
        } label: {
            HStack {
                Text("Corrections").font(.headline)
                if !model.corrections.isEmpty { Text(model.corrections.isOn ? "on" : "off").foregroundStyle(.secondary) }
            }
        }
        .padding(8)
    }

    private func margin(_ title: String, _ path: WritableKeyPath<Corrections, Int>) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            TextField(title, value: Binding(get: { model.corrections[keyPath: path] }, set: { choice(path).wrappedValue = max($0, 0) }), format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 56)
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
