import AppKit
import FITSKit
import Observation
import SwiftUI

/// The velocity of a spectrum by its cross-correlation with another one, or with a list of lines: what to compare it with, and what came out.
@MainActor @Observable
final class CorrelationModel {
    enum Template: Hashable {
        case spectrum(HDUReference)
        /// By the name of the group.
        case lines(String)
    }

    enum Reach: String, CaseIterable {
        case narrow = "±100 km/s", usual = "±500 km/s", wide = "±2000 km/s", near = "z up to 1", far = "z up to 6"

        var redshifts: ClosedRange<Double> {
            func velocity(_ v: Double) -> ClosedRange<Double> { -v / SpectralLines.lightSpeed...v / SpectralLines.lightSpeed }
            switch self {
            case .narrow: return velocity(100)
            case .usual: return velocity(500)
            case .wide: return velocity(2000)
            case .near: return -0.01...1
            case .far: return -0.01...6
            }
        }
        var isRedshift: Bool { self == .near || self == .far }
    }

    /// What was found, with all that it depends on.
    struct Found {
        let correlation: CrossCorrelation
        let name: String
        /// Of the lines, to be shown with the marks.
        let groups: Set<String>
        let isRedshift: Bool
        /// The motion of the Earth that is in the template, in km/s, zero if it is not known.
        let templateMotion: Double
    }

    /// Nil for the first spectrum there is, or the metals.
    var template: Template?
    var reach = Reach.usual
    /// Whether only the part in sight is compared.
    var isInSight = false
    /// Of the template itself, in km/s.
    var templateVelocity = 0.0
    private(set) var found: Found?
    private(set) var chosen = 0
    private(set) var isWorking = false
    private(set) var problem: String?
    var showsPlot = true
    var hovered: PlotPoint?
    @ObservationIgnored let zoom = PlotZoom()

    var peaks: [CrossCorrelation.Peak] { found?.correlation.peaks ?? [] }
    var peak: CrossCorrelation.Peak? { peaks.indices.contains(chosen) ? peaks[chosen] : nil }
    /// Whether another one may be the right one as well.
    var isUncertain: Bool { peaks.first.map { $0.significance < 5 || peaks.count > 1 && peaks[1].height > 0.8 * $0.height } ?? false }

    func find(in plot: Plot, _ options: Continuum.Options, with template: CrossCorrelation.Template, name: String, groups: Set<String>, motion: Double, region: ClosedRange<Double>?) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        problem = nil
        let reach = reach
        let new = await Task.detached(priority: .userInitiated) { CrossCorrelation(plot, options, template: template, range: reach.redshifts, region: region) }.value
        (hovered, chosen, zoom.x, zoom.y) = (nil, 0, nil, nil)
        found = new.map { Found(correlation: $0, name: name, groups: groups, isRedshift: reach.isRedshift, templateMotion: motion) }
        if new == nil { problem = "They have too little in common" } else if peaks.isEmpty { problem = "There is no peak in this range" }
        showsPlot = true
    }

    func fail(_ text: String) { (found, problem) = (nil, text) }
    func clear() { (found, problem, hovered, chosen) = (nil, nil, nil, 0) }
    func choose(_ i: Int) { chosen = i }

    /// Takes the peak that is the closest to the place clicked.
    func choose(at point: PlotPoint) {
        guard let its = found?.correlation, its.redshifts.indices.contains(point.index) else { return }
        let z = its.redshifts[point.index]
        if let i = peaks.indices.min(by: { abs(peaks[$0].redshift.value - z) < abs(peaks[$1].redshift.value - z) }) { chosen = i }
    }

    /// What 1 + z is multiplied by for the velocity of the template, and the motion of the Earth.
    /// - Parameter motion: Of the spectrum. Nil if its velocities are not to be corrected.
    func factor(_ motion: Double?) -> Double {
        let own = 1 + templateVelocity / LineMarks.lightSpeed
        guard let motion, let found else { return own }
        return own * (1 + motion / LineMarks.lightSpeed) / (1 + found.templateMotion / LineMarks.lightSpeed)
    }

    func redshift(of peak: CrossCorrelation.Peak, _ factor: Double) -> LineFit.Value {
        LineFit.Value(value: (1 + peak.redshift.value) * factor - 1, error: peak.redshift.error * factor)
    }

    /// As a velocity, unless it was looked for as a redshift.
    func text(_ redshift: LineFit.Value) -> String {
        found?.isRedshift == true ? SpectrumModel.text(redshift) : SpectrumModel.text(SpectrumModel.velocity(redshift), "km/s")
    }

    func data(_ factor: Double) -> PlotData {
        guard let found else { return PlotData(series: [], xLabel: "", yLabel: "") }
        let scale = found.isRedshift ? 1 : LineMarks.lightSpeed, its = found.correlation
        func place(_ z: Double) -> Double { ((1 + z) * factor - 1) * scale }
        var data = PlotData(series: [.init(x: its.redshifts.map(place), y: its.values)], xLabel: found.isRedshift ? "Redshift" : "Velocity, km/s", yLabel: "Correlation")
        for (i, peak) in peaks.enumerated() {
            let z = place(peak.redshift.value)
            data.markers.append(.init(x: z, label: String(format: found.isRedshift ? "%.4f" : "%.1f", z), isDimmed: i != chosen))
        }
        return data
    }

    func readout(_ factor: Double) -> String {
        guard let hovered, let found, found.correlation.redshifts.indices.contains(hovered.index) else { return "" }
        let z = (1 + found.correlation.redshifts[hovered.index]) * factor - 1, value = found.correlation.values[hovered.index]
        return (found.isRedshift ? String(format: "%.5f", z) : String(format: "%.1f km/s", z * LineMarks.lightSpeed)) + String(format: "   %.3f", value)
    }
}

extension SpectrumModel {
    var correlation: CorrelationModel { options.correlation }
    /// Whether its velocities are for the barycentre, by its header or as it is asked for.
    private var frame: Double? { earth?.state == .applied ? 0 : motion != 0 ? motion : nil }
    var correlationFactor: Double { correlation.factor(frame) }

    /// The one to use, as those before it may be closed by now.
    func template(_ sources: [(title: String, reference: HDUReference)]) -> CorrelationModel.Template {
        switch correlation.template {
        case .spectrum(let its)? where sources.contains { $0.reference == its }: return .spectrum(its)
        case .lines(let name)? where AppSettings.shared.lineGroups.contains { $0.name == name }: return .lines(name)
        default: return sources.first.map { .spectrum($0.reference) } ?? .lines("Metals")
        }
    }

    func correlate(with template: CorrelationModel.Template, of viewer: ViewerModel) async {
        let model = correlation, region = model.isInSight ? (overplot == nil ? plotZoom : viewer.overplotZoom).x : nil, own = options.continuum.options
        switch template {
        case .lines(let name):
            guard let group = AppSettings.shared.lineGroups.first(where: { $0.name == name }) else { return }
            await model.find(in: plot, own, with: .lines([group]), name: name, groups: [name], motion: 0, region: region)
        case .spectrum(let reference):
            guard let file = viewer.files.first(where: { $0.id == reference.file }) else { return }
            let hdu = file.hdus[reference.index]
            guard let other = await file.plot(of: hdu), other.canCorrelate else { return model.fail("The template has no wavelengths") }
            let earth = EarthMotion([hdu.header, file.hdus[0].header])
            await model.find(in: plot, own, with: .spectrum(other, file.options(of: hdu).continuum.options), name: file.listed.count == 1 ? file.name : file.name + " – " + file.title(of: hdu), groups: [],
                             motion: earth?.state == .applied ? 0 : earth?.velocity ?? 0, region: region)
        }
    }

    func shiftMarks(to peak: CrossCorrelation.Peak) { marks.move(correlation.found?.groups ?? [], by: correlation.redshift(of: peak, correlationFactor).value) }
}

/// Under the spectrum.
struct CorrelationPane: View {
    let viewer: ViewerModel
    let spectrum: SpectrumModel

    var body: some View {
        let model = spectrum.correlation
        VStack(spacing: 0) {
            HStack {
                Text("Cross-correlation").fixedSize()
                if let found = model.found { Text(verbatim: "with " + found.name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                CorrelationReadout(spectrum: spectrum)
                Spacer(minLength: 0)
                Button { model.showsPlot = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("Hide the cross-correlation").accessibilityLabel("Hide")
            }
            .controlSize(.small)
            .padding(.horizontal, 8)
            .frame(height: 26)
            PlotPane(data: model.data(spectrum.correlationFactor), zoom: model.zoom, showsGrid: viewer.showsPlotGrid, tool: viewer.plotTool == .pan ? .pan : .zoom,
                     onClick: { model.choose(at: $0) }, onHover: { model.hovered = $0 })
                .help("Click a peak to take it")
        }
    }
}

/// By itself, for moving the pointer not to update the plot.
private struct CorrelationReadout: View {
    let spectrum: SpectrumModel

    var body: some View {
        Text(verbatim: spectrum.correlation.readout(spectrum.correlationFactor)).font(.callout.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
    }
}

/// Of a spectrum, in the inspector.
struct CorrelationView: View {
    let viewer: ViewerModel
    let spectrum: SpectrumModel
    @AppStorage("showsCorrelation") private var isExpanded = true

    /// The other spectra of the window.
    private var sources: [(title: String, reference: HDUReference)] {
        viewer.files.flatMap { file in
            file.hdus.filter { file.graphs[$0.index] == .wavelength && file.reference($0.index) != viewer.selection }
                .map { (file.listed.count == 1 ? file.name : file.name + " – " + file.title(of: $0), file.reference($0.index)) }
        }
    }

    var body: some View {
        @Bindable var model = spectrum.correlation
        @Bindable var options = spectrum.options
        let sources = sources, template = spectrum.template(sources)
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                InspectorRow("Template") {
                    Picker("Template", selection: Binding(get: { template }, set: { model.template = $0 })) {
                        if !sources.isEmpty { Section("Spectra") { ForEach(sources, id: \.reference) { Text(verbatim: $0.title).tag(CorrelationModel.Template.spectrum($0.reference)) } } }
                        Section("Lines") { ForEach(AppSettings.shared.lineGroups.filter { !$0.isSky }, id: \.name) { Text(verbatim: $0.name).tag(CorrelationModel.Template.lines($0.name)) } }
                    }
                    .labelsHidden()
                }
                .help("What the spectrum is compared with: another one of this window, best of a similar star or galaxy, or a list of lines of the same strength")
                InspectorRow("Range") {
                    Picker("Range", selection: $model.reach) { ForEach(CorrelationModel.Reach.allCases, id: \.self) { Text($0.rawValue) } }.labelsHidden().fixedSize()
                }
                .help("Where to look for the shift from the template")
                InspectorRow("Region") {
                    Picker("Region", selection: $model.isInSight) {
                        Text("Whole").tag(false)
                        Text("In sight").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                .help("Compare all that both have, or only the part of the spectrum in sight now. The absorption bands of the atmosphere and its strongest lines are always left out")
                if case .spectrum = template {
                    InspectorRow("Template v") {
                        TextField("Velocity of the template", value: $model.templateVelocity, format: .number.grouping(.never)).textFieldStyle(.roundedBorder).labelsHidden().frame(width: 70)
                        Text("km/s")
                    }
                    .help("The velocity of the template itself, if it is known, to be added")
                }
                if spectrum.canCorrectMotion { Toggle("Correct for the Earth’s motion", isOn: $options.correctsMotion).help(spectrum.motionHelp) }
                HStack {
                    Button("Find") { Task { await spectrum.correlate(with: template, of: viewer) } }.disabled(model.isWorking)
                        .help("Compute the cross-correlation of the two, both divided by their continua, and fit its highest peaks")
                    if model.isWorking { ProgressView().controlSize(.small) } else if model.isUncertain { Text("uncertain").foregroundStyle(.secondary).help("The peak hardly stands out, or another one is nearly as high") }
                    Spacer()
                    if model.found != nil {
                        Toggle("Plot", isOn: $model.showsPlot).toggleStyle(.button).help("Show the cross-correlation under the spectrum")
                        Button("Clear") { model.clear() }.help("Forget the cross-correlation")
                    }
                }
                if let problem = model.problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                if let peak = model.peak { found(peak) }
            }
            .inspectorControls()
        } label: { Text("Cross-Correlation").font(.headline) }
        .padding(8)
    }

    @ViewBuilder
    private func found(_ peak: CrossCorrelation.Peak) -> some View {
        let model = spectrum.correlation, factor = spectrum.correlationFactor
        VStack(spacing: 0) { ForEach(Array(model.peaks.enumerated()), id: \.offset) { row($1, $0, factor) } }
            .help("The highest peaks, with their heights, one being the most there may be, and how many times they are over the scatter around. The error is that of the fit: a template of another kind may be off by more")
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 2) {
            InspectorValue(title: "FWHM", value: String(format: "%.4g km/s", peak.width / (1 + peak.redshift.value) * LineMarks.lightSpeed))
            if model.found?.groups.isEmpty == false { InspectorValue(title: "Lines", value: model.found?.correlation.isInverted == true ? "in absorption" : "in emission") }
        }
        .inspectorValues()
        Button("Shift Marks") { spectrum.shiftMarks(to: peak) }.help("Move the lines marked by this velocity")
    }

    private func row(_ peak: CrossCorrelation.Peak, _ i: Int, _ factor: Double) -> some View {
        let model = spectrum.correlation, isChosen = model.chosen == i
        return Button { model.choose(i) } label: {
            HStack(spacing: 6) {
                Text(verbatim: model.text(model.redshift(of: peak, factor)))
                Spacer(minLength: 0)
                Text(verbatim: String(format: "%.2f", peak.height)).foregroundStyle(isChosen ? .primary : .secondary)
                Text(verbatim: String(format: "%.0f σ", peak.significance)).foregroundStyle(isChosen ? .primary : .secondary).frame(width: 40, alignment: .trailing)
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
