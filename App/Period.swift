import AppKit
import FITSKit
import Observation
import SwiftUI

/// The period of a light curve: what was looked for and found, and the one it is folded with.
@MainActor @Observable
final class PeriodModel {
    /// Where to look. Nil for what the times allow.
    var least: Double?
    var longest: Double?
    var harmonics = 1

    private(set) var periodogram: Periodogram? {
        didSet { (curve, expected) = (periodogram.map(Self.curve), nil) }
    }
    private(set) var isWorking = false
    private(set) var problem: String?
    /// The one chosen, whether by hand or not.
    private(set) var period: Double?
    /// When the phase is 0. Nil for the first point.
    var epoch: Double?
    var isFolded = false
    /// Whether the periodogram is seen under the light curve.
    var showsPlot = true
    /// Whether what the times of the points make of the period is seen there.
    var showsAliases = true
    var hovered: PlotPoint?

    /// Of the periodogram, and of the light curve when folded.
    @ObservationIgnored let zoom = PlotZoom()
    @ObservationIgnored let foldedZoom = PlotZoom()
    @ObservationIgnored private var worker: Task<Periodogram?, Never>?
    @ObservationIgnored private var asked = 0
    /// Of the periodogram, from the shortest period.
    @ObservationIgnored private var curve: (periods: [Double], power: [Double])?
    /// What is expected of a period alone, as in `curve`.
    @ObservationIgnored private var expected: (period: Double, power: [Double])?
    @ObservationIgnored private var usual: (range: ClosedRange<Double>?, epoch: Double?)?

    private static func curve(of periodogram: Periodogram) -> (periods: [Double], power: [Double]) {
        (periodogram.power.indices.reversed().map { 1 / periodogram.frequency($0) }, periodogram.power.reversed())
    }

    private func known(_ plot: Plot) -> (range: ClosedRange<Double>?, epoch: Double?) {
        if let usual { return usual }
        let times = plot.series.filter { !$0.isFlagged }.flatMap(\.x)
        let new = (Periodogram.usualRange(times: times, isDays: plot.timeUnit == "d"), times.lazy.filter(\.isFinite).min())
        usual = new
        return new
    }

    func usualRange(of plot: Plot) -> ClosedRange<Double>? { known(plot).range }
    func usualEpoch(of plot: Plot) -> Double { known(plot).epoch ?? 0 }

    func find(in plot: Plot) {
        cancel()
        problem = nil
        let usual = usualRange(of: plot), least = least ?? usual?.lowerBound ?? 0, longest = longest ?? usual?.upperBound ?? 0
        guard least > 0, longest > least else {
            problem = usual == nil && (self.least == nil || self.longest == nil) ? "There are too few points" : "The shortest period has to be above zero, and less than the longest one"
            return
        }
        var times: [Double] = [], values: [Double] = [], errors: [Double] = []
        for series in plot.series where !series.isFlagged {
            times += series.x
            values += series.y
            errors += series.error ?? [Double](repeating: .nan, count: series.x.count)
        }
        isWorking = true
        asked += 1
        let number = asked, harmonics = harmonics
        let worker = Task.detached(priority: .userInitiated) { [times, values, errors] in
            Periodogram(times: times, values: values, errors: errors, periods: least...longest, harmonics: harmonics)
        }
        self.worker = worker
        Task {
            let new = await worker.value
            guard number == asked, isWorking else { return }
            isWorking = false
            guard let new else {
                problem = "There are too few points, or they are all the same"
                return
            }
            hovered = nil
            (zoom.x, zoom.y) = (nil, nil)
            periodogram = new
            showsPlot = true
            choose(new.peaks.first?.period)
        }
    }

    func cancel() {
        worker?.cancel()
        isWorking = false
    }

    func choose(_ new: Double?) {
        guard let new else { return period = nil }
        if new.isFinite, new > 0 { period = new }
    }

    /// Takes the highest place next to that clicked, as peaks are often narrower than the pointer can tell.
    func choose(at point: PlotPoint) {
        guard let periodogram, let curve, curve.periods.indices.contains(point.index) else { return }
        let seen = zoom.x ?? zoom.full, reach = pow(seen.upperBound / max(seen.lowerBound, .leastNormalMagnitude), 0.006), clicked = curve.periods[point.index]
        var best = point.index
        for way in [-1, 1] {
            var i = point.index
            while curve.periods.indices.contains(i), max(curve.periods[i] / clicked, clicked / curve.periods[i]) <= reach {
                if curve.power[i] > curve.power[best] { best = i }
                i += way
            }
        }
        // More exactly, if it is one of those found
        choose(periodogram.peak(at: 1 / curve.periods[best])?.period ?? curve.periods[best])
    }

    func clear() {
        cancel()
        (periodogram, period, epoch, problem, hovered, isFolded) = (nil, nil, nil, nil, nil, false)
    }

    /// The periodogram, against the period.
    func data(unit: String?) -> PlotData {
        var data = PlotData(series: [], xLabel: Self.label("Period", unit), yLabel: "Power")
        guard let curve, let low = curve.periods.first, let high = curve.periods.last else { return data }
        data.series = [.init(x: curve.periods, y: curve.power)]
        (data.isLogarithmicX, data.xRange) = (true, low...high)
        guard let period else { return data }
        data.markers = [.init(x: period, label: Self.text(period))]
        guard showsAliases, let periodogram else { return data }
        if expected?.period != period { expected = (period, periodogram.expected(for: period).reversed()) }
        data.series.append(.init(x: curve.periods, y: expected!.power, colour: .systemOrange.withAlphaComponent(0.8), isReadable: false))
        if let day = Self.day(unit) {
            let k = periodogram.strongest(of: period), part = k == 1 ? "" : "P/\(k) "
            data.markers += periodogram.aliases(of: period / Double(k), day: day).map { .init(x: $0.period, label: part + Periodogram.name($0.shift, "d"), isDimmed: true) }
            data.markers += periodogram.sampling(day: day).map { .init(x: $0.period, label: $0.name, isDimmed: true) }
        }
        return data
    }

    /// In the units of the times. Nil if these are not known.
    private static func day(_ unit: String?) -> Double? { unit.flatMap { ["d": 1, "h": 24, "min": 1440, "s": 86400][$0] } }

    /// What a peak is to the period chosen, if there is anything between them.
    func relation(_ peak: Periodogram.Peak, unit: String?) -> String? {
        guard let period, let periodogram, peak.period != period else { return nil }
        return periodogram.relation(peak.period, to: period, day: Self.day(unit))
    }

    var readout: String {
        guard let hovered, let curve, curve.periods.indices.contains(hovered.index) else { return "" }
        return Self.text(curve.periods[hovered.index]) + String(format: "   power %.4f", curve.power[hovered.index])
    }

    static func label(_ name: String, _ unit: String?) -> String { name + (unit.map { ", " + $0 } ?? "") }
    static func text(_ period: Double) -> String { String(format: "%.7g", period) }
}

extension SpectrumModel {
    var period: PeriodModel { options.period }
    var isFolded: Bool { plot.isLightCurve && period.isFolded && period.period != nil }
    private var epoch: Double { period.epoch ?? period.usualEpoch(of: plot) }

    func phase(of time: Double) -> Double? { period.period.map { Periodogram.phases([time], period: $0, epoch: epoch)[0] } }

    /// What is plotted against the phase, twice for the shape to be seen wherever it begins, with the medians.
    func folded(_ data: PlotData) -> PlotData {
        guard let period = period.period else { return data }
        var data = data
        let own = data.series.prefix(plot.series.count).filter { !$0.isFlagged }
        for i in data.series.indices {
            var series = data.series[i]
            let phases = Periodogram.phases(series.x, period: period, epoch: epoch)
            series.x = phases + phases.map { $0 + 1 }
            series.y += series.y
            series.error = series.error.map { $0 + $0 }
            data.series[i] = series
        }
        let medians = Periodogram.medians(phases: Periodogram.phases(own.flatMap(\.x), period: period, epoch: epoch), values: own.flatMap(\.y))
        data.series.append(.init(x: medians.phases + medians.phases.map { $0 + 1 }, y: medians.values + medians.values, style: .points,
                                 error: medians.errors + medians.errors, pointSize: 5, colour: .labelColor, isReadable: false))
        (data.xRange, data.xLabel) = (-0.02...2.02, "Phase, with a period of " + PeriodModel.text(period) + (plot.timeUnit.map { " " + $0 } ?? ""))
        return data
    }
}

/// Under the light curve.
struct PeriodogramPane: View {
    let viewer: ViewerModel
    @Bindable var model: PeriodModel
    let unit: String?

    var body: some View {
        VStack(spacing: 0) {
            bar
            PlotPane(data: model.data(unit: unit), zoom: model.zoom, showsGrid: viewer.showsPlotGrid, tool: viewer.plotTool == .pan ? .pan : .zoom,
                     onClick: { model.choose(at: $0) }, onHover: { model.hovered = $0 })
                .help("Click a peak to take its period")
        }
    }

    private var bar: some View {
        HStack {
            Text("Periodogram")
            PeriodogramReadout(model: model)
            Spacer(minLength: 0)
            Toggle("Aliases", isOn: $model.showsAliases)
                .help("What the times of the points alone make of the period chosen: in orange, the power that there would be if there was nothing but it and its harmonics. Marked are the aliases of the strongest of these, a cycle or two per day from it, and the periods of the day and the year, where the points repeat with them")
            Button { model.showsPlot = false } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless).help("Hide the periodogram").accessibilityLabel("Hide")
        }
        .controlSize(.small)
        .padding(.horizontal, 8)
        .frame(height: 26)
    }
}

/// By itself, for moving the pointer not to update the plot.
private struct PeriodogramReadout: View {
    let model: PeriodModel

    var body: some View { Text(verbatim: model.readout).font(.callout.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1) }
}

/// Of a light curve, in the inspector.
struct PeriodView: View {
    let plot: Plot
    @Bindable var model: PeriodModel
    @AppStorage("showsPeriod") private var isExpanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                search
                if let problem = model.problem { warning(problem) }
                if let periodogram = model.periodogram { found(periodogram) }
                Divider()
                chosen
            }
            .inspectorControls()
        } label: {
            Text("Period").font(.headline)
        }
        .padding(8)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func field(_ title: String, _ value: Binding<Double?>, usual: Double?, digits: Int = 4) -> some View {
        TextField(title, value: value, format: .number.grouping(.never).precision(.significantDigits(1...(title == "Phase 0 at" ? 14 : 10))),
                  prompt: Text(usual?.formatted(.number.grouping(.never).precision(.significantDigits(1...digits))) ?? ""))
            .textFieldStyle(.roundedBorder).labelsHidden()
    }

    @ViewBuilder
    private var search: some View {
        let usual = model.usualRange(of: plot)
        InspectorRow(PeriodModel.label("From", plot.timeUnit)) {
            field("Shortest", $model.least, usual: usual?.lowerBound)
            Text("to")
            field("Longest", $model.longest, usual: usual?.upperBound)
        }
        .help("The periods to look for. If left empty, those that the times of the points allow")
        InspectorRow("Harmonics") {
            Picker("Harmonics", selection: $model.harmonics) { ForEach(1...Periodogram.maxHarmonics, id: \.self) { Text("\($0)") } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        .help("One is a sinusoid. More of them are for other shapes, as the sawtooth of a pulsating star or the two waves of a close binary")
        HStack {
            Button("Find") { model.find(in: plot) }.disabled(model.isWorking).help("Computes the periodogram (Lomb-Scargle), and takes its highest peak")
            if model.isWorking {
                ProgressView().controlSize(.small)
                Button("Cancel") { model.cancel() }
            }
            Spacer()
            if model.periodogram != nil { Toggle("Plot", isOn: $model.showsPlot).toggleStyle(.button).help("Show the periodogram under the light curve") }
            if model.periodogram != nil || model.period != nil { Button("Clear") { model.clear() }.help("Forget the period and the periodogram") }
        }
    }

    @ViewBuilder
    private func found(_ periodogram: Periodogram) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(periodogram.peaks, id: \.period) { peak in
                let isSelected = peak.period == model.period
                Button { model.choose(peak.period) } label: {
                    HStack(spacing: 6) {
                        Text(verbatim: PeriodModel.text(peak.period))
                        if let relation = model.relation(peak, unit: plot.timeUnit) {
                            Text(verbatim: relation).foregroundStyle(.secondary).help("What it is to the period chosen, P: its harmonic or multiple, or an alias of these, which differs by this many cycles per day or per year")
                        }
                        Spacer(minLength: 0)
                        Text(verbatim: String(format: "%.3f", peak.explained)).foregroundStyle(.secondary)
                        if let chance = peak.falseAlarm {
                            Text(verbatim: chance < 1e-99 ? "< 1e-99" : String(format: "%.1g", chance)).foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
                        }
                    }
                    .lineLimit(1)
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(isSelected ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .help("The highest peaks, with \(periodogram.fittedHarmonics) harmonics fitted to each. The best is the first: the part of the variance that the fit explains" + (periodogram.harmonics == 1 ? ", and the probability of a peak as high in white noise" : "") + ". Click one to take it. Some may be the same period seen through the gaps between the points")
        let ambiguous = periodogram.peaks.filter(\.isAmbiguous)
        if !ambiguous.isEmpty { warning("The points cannot tell " + ambiguous.map { PeriodModel.text($0.period) }.joined(separator: " and ") + " from the best one") }
        if periodogram.isCoarse { warning("There are too many periods to try, so some peaks may be missed. Look in a narrower range") }
    }

    @ViewBuilder
    private var chosen: some View {
        InspectorRow(PeriodModel.label("Period", plot.timeUnit)) {
            field("Period", Binding(get: { model.period }, set: { new in
                // Written with fewer digits than there are, when nothing was typed
                if let new, let old = model.period, abs(new / old - 1) < 1e-9 { return }
                model.choose(new)
            }), usual: nil)
            Button("½") { model.choose(model.period.map { $0 / 2 }) }.disabled(model.period == nil).help("Half of it")
            Button("×2") { model.choose(model.period.map { $0 * 2 }) }.disabled(model.period == nil).help("Twice as long, as for a binary with two eclipses in a cycle")
        }
        .help("Found, or typed here")
        if let peak = model.periodogram?.peaks.first(where: { $0.period == model.period }) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                InspectorValue(title: "Error", value: peak.error.map { "± " + String(format: "%.2g", $0) } ?? "not known")
                    .help("By the fit, and larger than for white noise if the residuals are not such")
                InspectorValue(title: "Power", value: String(format: "%.4f", peak.power)).help("Height of the peak in the periodogram")
            }
            .inspectorValues()
        }
        InspectorRow("Phase 0 at") { field("Phase 0 at", $model.epoch, usual: model.usualEpoch(of: plot), digits: 10) }.help("The time when the phase is 0. If left empty, it is that of the first point")
        Toggle("Fold", isOn: $model.isFolded).disabled(model.period == nil).help("Plot the light curve against the phase, two cycles of it, with the medians")
    }
}
