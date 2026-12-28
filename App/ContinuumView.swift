import FITSKit
import SwiftUI

/// How the continuum of a spectrum is found and shown.
struct ContinuumOptions: Equatable {
    enum Display: String, CaseIterable {
        case asIs, divided, subtracted

        var title: String {
            switch self {
            case .asIs: return "As is"
            case .divided: return "Divided"
            case .subtracted: return "Subtracted"
            }
        }
    }

    var isShown = false
    var options = Continuum.Options()
    var display = Display.asIs
}

/// The continuum of a spectrum, in the inspector.
struct ContinuumView: View {
    let viewer: ViewerModel
    let model: SpectrumModel
    @AppStorage("showsContinuum") private var isExpanded = true

    var body: some View {
        @Bindable var options = model.options
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Show continuum", isOn: Binding(get: { options.continuum.isShown }, set: { change(\.isShown, $0) }))
                    .help("Find the continuum of the spectrum, without the lines and the absorption bands of the atmosphere, and draw it")
                if options.continuum.isShown {
                    InspectorRow("Level") {
                        Picker("Level", selection: $options.continuum.options.level) {
                            Text("Middle").tag(Continuum.Options.Level.middle)
                            Text("Upper").tag(Continuum.Options.Level.upper)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    .help("Whether it goes where most of the points are, or over them, for stars with so many absorption lines that there is little else")
                    InspectorRow("Smoothness") {
                        Slider(value: $options.continuum.options.stiffness, in: -3...3).labelsHidden()
                        Button("Auto") { options.continuum.options.stiffness = 0 }.disabled(options.continuum.options.stiffness == 0)
                    }
                    .help("How long the details are that it does not follow. More of it is better for broad lines, less for bumps of the continuum itself")
                    InspectorRow("Spectrum") {
                        Picker("Spectrum", selection: Binding(get: { options.continuum.display }, set: { change(\.display, $0) })) {
                            ForEach(ContinuumOptions.Display.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    .help("Plot the spectrum as it is, divided by the continuum, or with it subtracted, and those plotted with it by their own. The values under the pointer and the lines fitted stay as in the file")
                    if model.hasNoContinuum { Text("There are too few points for it").foregroundStyle(.secondary) }
                }
            }
            .inspectorControls()
        } label: { Text("Continuum").font(.headline) }
        .padding(8)
    }

    private func change<T: Equatable>(_ path: WritableKeyPath<ContinuumOptions, T>, _ value: T) {
        let before = model.options.continuum
        model.options.continuum[keyPath: path] = value
        // The height chosen is of other values then
        let after = model.options.continuum
        if (before.isShown ? before.display : .asIs) != (after.isShown ? after.display : .asIs) { (model.plotZoom.y, viewer.overplotZoom.y) = (nil, nil) }
    }
}
