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

/// Finds the lines of a spectrum, in the inspector.
struct LineSearchView: View {
    let model: SpectrumModel
    @AppStorage("showsLineSearch") private var isExpanded = true

    var body: some View {
        @Bindable var options = model.options
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                InspectorRow("Lines") {
                    Picker("Lines", selection: $options.lineSearch.kind) {
                        ForEach(LineSearch.Options.Kind.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                InspectorRow("Threshold") {
                    Picker("Threshold", selection: $options.lineSearch.threshold) {
                        ForEach([3.0, 4, 5, 7, 10, 20, 50], id: \.self) { Text("\($0.formatted()) σ").tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .help("How much a line has to stand out from the continuum and from what is around it, in the deviations of the noise, or of the other lines where these are everywhere")
                HStack {
                    Button("Find") { Task { await model.findLines() } }.disabled(model.isFindingLines)
                        .help("Find the lines over the continuum and fit them, those that overlap together. They are instead of those found before; the lines fitted by hand stay")
                    if model.isFindingLines { ProgressView().controlSize(.small) } else if let count = model.foundCount {
                        Text(count == 0 ? "none found" : "\(count) found").foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.hasFoundLines { Button("Clear") { model.removeFoundLines() }.help("Remove the lines found, but not those fitted by hand") }
                }
            }
            .inspectorControls()
        } label: { Text("Find Lines").font(.headline) }
        .padding(8)
    }
}

/// Suggests redshifts by the lines of a spectrum, in the inspector.
struct RedshiftView: View {
    let model: SpectrumModel
    @AppStorage("showsRedshifts") private var isExpanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button("Suggest") { Task { await model.suggestRedshifts() } }.disabled(model.isSuggesting || model.isFindingLines)
                        .help("Compare the lines, found or fitted by hand, with those that stars, galaxies and quasars usually have. They are found first if there are none")
                    if model.isSuggesting { ProgressView().controlSize(.small) } else if let matches = model.redshifts, let best = matches.first {
                        if best.count < 2 || matches.count > 1 && best.score - matches[1].score < 1.5 { Text("uncertain").foregroundStyle(.secondary) }
                    } else if model.redshifts != nil {
                        Text("none fits the lines").foregroundStyle(.secondary)
                    }
                }
                if let matches = model.redshifts, !matches.isEmpty {
                    VStack(spacing: 0) { ForEach(matches, id: \.redshift.value) { row($0) } }
                        .help("The most likely first, with how many of the strongest lines each explains. Click one to move the lines marked there, and to name those found by them")
                }
            }
            .inspectorControls()
        } label: { Text("Redshift").font(.headline) }
        .padding(8)
    }

    private func row(_ match: RedshiftSearch.Match) -> some View {
        let isChosen = model.isChosen(match)
        return Button { model.choose(match) } label: {
            HStack(spacing: 6) {
                Text(SpectrumModel.text(model.redshift(of: match)))
                Spacer(minLength: 0)
                Text(match.kind.rawValue).foregroundStyle(isChosen ? .primary : .secondary)
                Text("\(match.count) of \(match.total)").foregroundStyle(isChosen ? .primary : .secondary).frame(width: 52, alignment: .trailing)
            }
            .lineLimit(1)
            .font(.caption.monospacedDigit())
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(isChosen ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}
