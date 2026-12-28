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

    enum Method: String, CaseIterable {
        case waves = "Lomb–Scargle", dips = "BLS"
    }

    /// What to look for.
    var method = Method.waves

    /// Whether slow changes are taken off before looking for the period.
    var removesTrend = false
    /// Whether the light curve is plotted without them, when folded and when not.
    private var plotsFlat = (folded: true, whole: false)
    /// As it is plotted now.
    var isFlat: Bool {
        get { removesTrend && (isFolded && period != nil ? plotsFlat.folded : plotsFlat.whole) }
        set { if isFolded && period != nil { plotsFlat.folded = newValue } else { plotsFlat.whole = newValue } }
    }
    /// How slow they are. Nil for the usual.
    var window: Double?

    /// Only one of these is there.
    private(set) var periodogram: Periodogram? {
        didSet { (curve, expected) = (periodogram.map(Self.curve), nil) }
    }
    private(set) var boxes: BoxSearch? {
        didSet { if let boxes { (curve, expected) = ((boxes.frequencies.reversed().map { 1 / $0 }, boxes.power.reversed()), nil) } }
    }
    var isFound: Bool { periodogram != nil || boxes != nil }
    private(set) var isWorking = false
    private(set) var problem: String?
    /// The one chosen, whether by hand or not.
    private(set) var period: Double?
    /// When the phase is 0. Nil for the usual.
    var epoch: Double?
    /// Whether that is when it is the faintest, and not the brightest.
    var startsAtMinimum = false
    var isFolded = false
    /// Whether the periodogram is seen under the light curve.
    var showsPlot = true
    /// Whether the aliases of the period are marked there.
    var showsAliases = true
    /// Whether what the times of the points make of the period is drawn there: a curve as long as the periodogram itself.
    var showsWindow = false
    var hovered: PlotPoint?

    /// Of the periodogram, and of the light curve when folded.
    @ObservationIgnored let zoom = PlotZoom()
    @ObservationIgnored let foldedZoom = PlotZoom()
    @ObservationIgnored private var worker: Task<(Periodogram?, BoxSearch?), Never>?
    @ObservationIgnored private var asked = 0
    /// Of the periodogram, from the shortest period.
    @ObservationIgnored private var curve: (periods: [Double], power: [Double])?
    /// What is expected of a period alone, as in `curve`.
    @ObservationIgnored private var expected: (period: Double, power: [Double])?
    /// Of the light curve with this fingerprint.
    @ObservationIgnored private var usual: (range: ClosedRange<Double>?, step: Double?, epoch: Double?, of: Int)?
    /// What the trends taken off depend on.
    struct Removal: Equatable {
        let window: Double
        let signal: Trend.Signal?
    }

    @ObservationIgnored private var trends: (trends: [Trend?], by: Removal, of: Int)?

    /// What the maximum or the minimum depends on.
    private struct Shape: Equatable {
        let period: Double, isBrightest: Bool, harmonics: Int, window: Double?, of: Int
    }

    @ObservationIgnored private var extremum: (time: Double?, by: Shape)?
    /// The one that the periodogram is of, and the window of the trends taken off it.
    private var searched: (of: Int, window: Double?)?

    private static func curve(of periodogram: Periodogram) -> (periods: [Double], power: [Double]) {
        (periodogram.power.indices.reversed().map { 1 / periodogram.frequency($0) }, periodogram.power.reversed())
    }

    private func known(_ curve: LightCurve) -> (range: ClosedRange<Double>?, step: Double?, epoch: Double?, of: Int) {
        if let usual, usual.of == curve.fingerprint { return usual }
        let times = curve.times
        let new = (Periodogram.usualRange(times: times, isDays: curve.timeUnit == "d"), Periodogram.equalStep(times), times.lazy.filter(\.isFinite).min(), curve.fingerprint)
        usual = new
        return new
    }

    func usualWindow(of curve: LightCurve) -> Double {
        let times = curve.times.filter(\.isFinite), span = (times.max() ?? 0) - (times.min() ?? 0)
        return min(LightCurve.day(curve.timeUnit) ?? .infinity, span / 10)
    }

    /// The window of the trends to be taken off. Nil if they stay.
    func trendWindow(of curve: LightCurve) -> Double? { removesTrend ? window ?? usualWindow(of: curve) : nil }

    /// Nil if the trends stay.
    func removal(of curve: LightCurve) -> Removal? { trendWindow(of: curve).map { Removal(window: $0, signal: dip.flatMap { Trend.Signal($0) } ?? period.flatMap { Trend.Signal(period: $0) }) } }

    /// The trends of the bands, found together with what repeats with the period, if it is known. Nil if they stay.
    func trends(of curve: LightCurve) -> [Trend?]? {
        guard let removal = removal(of: curve) else { return nil }
        if let trends, trends.of == curve.fingerprint, trends.by == removal { return trends.trends }
        let new = curve.withoutTrends(window: removal.window, signal: removal.signal).trends
        trends = (new, removal, curve.fingerprint)
        return new
    }

    /// Whether what was found is not much faster than the trend, which may have a part of it then.
    func isInTrend(of curve: LightCurve) -> Bool {
        guard let window = trendWindow(of: curve) else { return false }
        return dip.map { $0.duration > window / 3 } ?? period.map { $0 > window / 2 } ?? false
    }

    func usualRange(of curve: LightCurve) -> ClosedRange<Double>? {
        method == .waves ? known(curve).range : known(curve).range.flatMap { BoxSearch.usualRange($0, isDays: curve.timeUnit == "d", step: known(curve).step) }
    }
    /// The middle of a dip, if one was found with this period, or half or twice of it.
    var middle: Double? {
        period.flatMap { period in [1, 2, 0.5].lazy.compactMap { ratio in self.boxes?.peaks.first { abs($0.period * ratio / period - 1) < 1e-9 }?.middle }.first }
    }
    /// That, or the maximum or the minimum, or the first point if there is nothing else.
    func usualEpoch(of curve: LightCurve) -> Double { middle ?? extremum(of: curve) ?? known(curve).epoch ?? 0 }

    private func extremum(of curve: LightCurve) -> Double? {
        guard let period else { return nil }
        let shape = Shape(period: period, isBrightest: !startsAtMinimum, harmonics: periodogram?.fittedHarmonics ?? 3, window: trendWindow(of: curve), of: curve.fingerprint)
        if let extremum, extremum.by == shape { return extremum.time }
        let new = curve.extremum(period: period, isBrightest: shape.isBrightest, harmonics: shape.harmonics, trendWindow: shape.window)
        extremum = (new, shape)
        return new
    }
    /// That with the period chosen.
    var dip: BoxSearch.Peak? { boxes?.peaks.first { $0.period == period } }
    /// Whether the periodogram is of other points, as when there is another filter or band.
    func isOutdated(for curve: LightCurve) -> Bool { searched.map { isFound && $0 != (curve.fingerprint, trendWindow(of: curve)) } ?? false }

    func find(in curve: LightCurve) {
        cancel()
        problem = nil
        let usual = usualRange(of: curve), least = least ?? usual?.lowerBound ?? 0, longest = longest ?? usual?.upperBound ?? 0
        guard least > 0, longest > least else {
            problem = usual == nil && (self.least == nil || self.longest == nil) ? "There are too few points" : "The shortest period has to be above zero, and less than the longest one"
            return
        }
        let window = trendWindow(of: curve)
        isWorking = true
        asked += 1
        let number = asked, harmonics = harmonics, method = method
        let worker = Task.detached(priority: .userInitiated) { () -> (Periodogram?, BoxSearch?) in
            guard let window else { return method == .waves ? (Periodogram(curve, periods: least...longest, harmonics: harmonics), nil) : (nil, BoxSearch(curve, periods: least...longest)) }
            return method == .waves ? (Periodogram(curve.withoutTrends(window: window).curve, periods: least...longest, harmonics: harmonics, trendWindow: window), nil)
                : (nil, BoxSearch.search(curve, periods: least...longest, trendWindow: window))
        }
        self.worker = worker
        Task {
            let new = await worker.value
            guard number == asked, isWorking else { return }
            isWorking = false
            guard new.0 != nil || new.1 != nil else {
                problem = "There are too few points, or they are all the same"
                return
            }
            hovered = nil
            (zoom.x, zoom.y) = (nil, nil)
            (periodogram, boxes) = new
            searched = (curve.fingerprint, window)
            showsPlot = true
            choose(new.0?.peaks.first?.period ?? new.1?.peaks.first?.period)
            // To be seen at once, as that is what tells whether it is right
            isFolded = period != nil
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
        guard let curve, curve.periods.indices.contains(point.index) else { return }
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
        let frequency = 1 / curve.periods[best]
        choose(periodogram?.peak(at: frequency)?.period ?? boxes?.peak(at: frequency)?.period ?? curve.periods[best])
    }

    func clear() {
        cancel()
        (periodogram, boxes) = (nil, nil)
        (period, epoch, problem, hovered, isFolded) = (nil, nil, nil, nil, false)
    }

    func phase(of time: Double, in curve: LightCurve) -> Double? { period.map { Periodogram.phases([time], period: $0, epoch: epoch ?? usualEpoch(of: curve))[0] } }

    /// The phases plotted, with the whole cycle in the middle, as in lcserver, and what is at its ends seen on both sides.
    private static let phases = -0.6...1.6
    /// How many times each point is there, one cycle after another, though not all of them are in this range.
    static let copies = 3

    /// The same points in each of the cycles.
    private static func repeated(_ phases: [Double]) -> [Double] { (0..<copies).flatMap { cycle in phases.map { $0 + Double(cycle - 1) } } }
    private static func copied(_ values: [Double]) -> [Double] { (0..<copies).flatMap { _ in values } }

    /// What is plotted against the phase, with the medians of the series that are of the light curve.
    func folded(_ data: PlotData, _ curve: LightCurve, measured: [Int]) -> PlotData {
        guard let period else { return data }
        var data = data
        let epoch = epoch ?? usualEpoch(of: curve)
        for i in data.series.indices {
            var series = data.series[i]
            let phases = Periodogram.phases(series.x, period: period, epoch: epoch)
            if measured.contains(i) {
                let medians = Periodogram.medians(phases: phases, values: series.y)
                data.series.append(.init(x: Self.repeated(medians.phases), y: Self.copied(medians.values), style: .points,
                                         error: Self.copied(medians.errors), pointSize: 5, colour: .labelColor, isReadable: false))
            }
            series.x = Self.repeated(phases)
            series.y = Self.copied(series.y)
            series.error = series.error.map(Self.copied)
            data.series[i] = series
        }
        if let dip {
            let half = dip.duration / dip.period / 2, middle = Periodogram.phases([dip.middle], period: period, epoch: epoch)[0]
            for cycle in [-1.0, 0, 1] {
                let place = middle + cycle, dip = place - half...place + half
                guard dip.overlaps(Self.phases) else { continue }
                let seen = dip.clamped(to: Self.phases)
                data.markers.append(.init(x: seen.lowerBound, end: seen.upperBound, label: "", isDimmed: true))
            }
        }
        (data.xRange, data.xLabel) = (Self.phases, "Phase, with a period of " + Self.text(period) + (curve.timeUnit.map { " " + $0 } ?? ""))
        return data
    }

    /// The periodogram, against the period.
    func data(unit: String?) -> PlotData {
        var data = PlotData(series: [], xLabel: Self.label("Period", unit), yLabel: boxes == nil ? "Power" : "Detection efficiency")
        guard let curve, let low = curve.periods.first, let high = curve.periods.last else { return data }
        data.series = [.init(x: curve.periods, y: curve.power)]
        (data.isLogarithmicX, data.xRange) = (true, low...high)
        guard let period else { return data }
        data.markers = [.init(x: period, label: Self.text(period))]
        guard let periodogram else { return data }
        if showsWindow {
            if expected?.period != period { expected = (period, periodogram.expected(for: period).reversed()) }
            data.series.append(.init(x: curve.periods, y: expected!.power, colour: .systemOrange.withAlphaComponent(0.8), isReadable: false))
        }
        if showsAliases, let day = LightCurve.day(unit) {
            let k = periodogram.strongest(of: period), part = k == 1 ? "" : "P/\(k) "
            data.markers += periodogram.aliases(of: period / Double(k), day: day).map { .init(x: $0.period, label: part + $0.name, isDimmed: true) }
            data.markers += periodogram.sampling(day: day).map { .init(x: $0.period, label: $0.name, isDimmed: true) }
        }
        return data
    }

    /// What a peak is to the period chosen, if there is anything between them.
    func relation(_ peak: Periodogram.Peak, unit: String?) -> String? {
        guard let period, let periodogram, peak.period != period else { return nil }
        return periodogram.relation(peak.period, to: period, day: LightCurve.day(unit))
    }

    func relation(_ peak: BoxSearch.Peak) -> String? { period.flatMap { $0 == peak.period ? nil : boxes?.relation(peak, to: $0) } }

    var readout: String {
        guard let hovered, let curve, curve.periods.indices.contains(hovered.index) else { return "" }
        return Self.text(curve.periods[hovered.index]) + String(format: boxes == nil ? "   power %.4f" : "   efficiency %.1f", curve.power[hovered.index])
    }

    static func label(_ name: String, _ unit: String?) -> String { name + (unit.map { ", " + $0 } ?? "") }
    static func text(_ period: Double) -> String { String(format: "%.7g", period) }
}

extension SpectrumModel {
    var period: PeriodModel { options.period }
    var isFolded: Bool { plot.isLightCurve && period.isFolded && period.period != nil }
    /// Whether it is plotted without its trend.
    var isFlat: Bool { plot.isLightCurve && period.isFlat }
}

/// The names of the bands in their colours.
struct BandLegend: View {
    let bands: [String]

    var body: some View {
        ForEach(Array(bands.enumerated()), id: \.element) { i, band in
            HStack(spacing: 3) {
                Circle().fill(Color(nsColor: ColumnPlotModel.colour(of: band, i))).frame(width: 7, height: 7)
                Text(verbatim: band.isEmpty ? "none" : band).font(.callout)
            }
            .fixedSize()
        }
    }
}

struct DatesToggle: View {
    @Bindable var viewer: ViewerModel

    var body: some View { Toggle("Dates", isOn: $viewer.showsDates).help("Show the times as dates") }
}

extension PlotData {
    /// Lines over the points, once for each.
    mutating func addTrends(_ trends: [Trend?], _ change: (scale: Double, shift: Double) = (1, 0)) {
        var seen: Set<[Double]> = []
        for line in trends.lazy.compactMap({ $0?.line }) where seen.insert([line.x[0], line.y[0], Double(line.x.count)]).inserted {
            series.append(.init(x: line.x, y: line.y.map { $0 * change.scale + change.shift }, colour: .labelColor, isReadable: false))
        }
    }

    func with(_ dates: DateAxis?) -> PlotData {
        var data = self
        data.dates = dates
        return data
    }
}

struct FoldToggle: View {
    @Bindable var model: PeriodModel

    var body: some View {
        Toggle("Fold", isOn: $model.isFolded).disabled(model.period == nil)
            .help(model.period == nil ? "Find the period in the inspector first, or type it there" : "Plot the light curve against the phase, a whole cycle with parts of it repeated on both sides, with the medians")
    }
}

/// Above a plot. The switches go to a row of their own if there is no place for them.
struct SwitchBar<Controls: View, Switches: View>: View {
    @ViewBuilder let controls: Controls
    @ViewBuilder let switches: Switches

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                controls
                Spacer(minLength: 12)
                switches
            }
            VStack(spacing: 6) {
                HStack {
                    controls
                    Spacer(minLength: 0)
                }
                HStack {
                    Spacer(minLength: 0)
                    switches
                }
            }
        }
    }
}

/// Only there once a trend is to be removed.
struct DetrendToggle: View {
    @Bindable var model: PeriodModel

    var body: some View {
        if model.removesTrend { Toggle("Show detrended", isOn: $model.isFlat).help("Plot the light curve without its trend, and those plotted with it at the same level. This is chosen by itself for when it is folded, and for when it is not") }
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
            if model.periodogram != nil {
                Toggle("Aliases", isOn: $model.showsAliases)
                    .help("Mark the aliases of the period chosen, or of the strongest of its harmonics, a cycle or two per day from it, and of the year too where such are stronger, as for a sidereal day, and the periods of the day and the year, where the points repeat with them")
                Toggle("Spectral window", isOn: $model.showsWindow).disabled(model.period == nil)
                    .help("What the times of the points make of the period chosen: in orange, the power that there would be if there was nothing but it and its harmonics")
            }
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
struct PeriodView<Bands: View>: View {
    let curve: LightCurve
    @Bindable var model: PeriodModel
    /// To choose them, if that is possible.
    @ViewBuilder let bands: Bands
    @AppStorage("showsPeriod") private var isExpanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                bands
                search
                if let problem = model.problem { warning(problem) }
                if let periodogram = model.periodogram { found(periodogram) }
                if let boxes = model.boxes { found(boxes) }
                if model.isOutdated(for: curve) { warning("The points have changed since, or the trend. Find it again for these") }
                if model.isInTrend(of: curve) { warning(model.dip == nil ? "The period is not much shorter than the window of the trend, so it may be a wrong one, as twice the true one" : "The dip is not much shorter than the window of the trend, which may have taken a part of it") }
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
        TextField(title, value: value, format: .number.grouping(.never).precision(.significantDigits(1...(title == "Epoch" ? 14 : 10))),
                  prompt: Text(usual?.formatted(.number.grouping(.never).precision(.significantDigits(1...digits))) ?? ""))
            .textFieldStyle(.roundedBorder).labelsHidden()
    }

    @ViewBuilder
    private var search: some View {
        let usual = model.usualRange(of: curve)
        InspectorRow(PeriodModel.label("From", curve.timeUnit)) {
            field("Shortest", $model.least, usual: usual?.lowerBound)
            Text("to")
            field("Longest", $model.longest, usual: usual?.upperBound)
        }
        .help("The periods to look for. If left empty, those that the times of the points allow")
        InspectorRow("Method") {
            Picker("Method", selection: $model.method) { ForEach(PeriodModel.Method.allCases, id: \.self) { Text($0.rawValue) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        .help("The Lomb-Scargle periodogram is for stars that change all the time, and box least squares (BLS) for short eclipses and transits, which it may miss. The best dips that BLS finds are then fitted with smooth sides")
        if model.method == .waves {
            InspectorRow("Harmonics") {
                Picker("Harmonics", selection: $model.harmonics) { ForEach(1...Periodogram.maxHarmonics, id: \.self) { Text("\($0)") } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .help("One is a sinusoid. More of them are for other shapes, as the sawtooth of a pulsating star or the two waves of a close binary")
        }
        InspectorRow {
            if model.removesTrend {
                field("Window", Binding(get: { model.window }, set: { if $0.map({ $0 > 0 }) ?? true { model.window = $0 } }), usual: model.usualWindow(of: curve))
                Text(verbatim: curve.timeUnit ?? "")
            }
        } title: {
            Toggle("Detrend", isOn: $model.removesTrend)
        }
        .help("Takes slow changes off, as those of the star itself or of the instrument, before looking for the period, and from the plot by its switch Show detrended: a smooth curve with a knot every so often. This has to be several times longer than the period, or than a dip for BLS, not to take a part of them")
        HStack {
            Button("Find") { model.find(in: curve) }.disabled(model.isWorking).help((model.method == .waves ? "Computes the periodogram (Lomb-Scargle), and takes the best of its peaks" : "Looks for a dip that repeats, of any duration (box least squares), and takes the best of the periods") + (curve.bands.count > 1 && model.method == .waves ? ". The \(curve.bands.count) bands are taken together, each about its own level and with a shape of its own" : ""))
            if model.isWorking {
                ProgressView().controlSize(.small)
                Button("Cancel") { model.cancel() }
            }
            Spacer()
            if model.isFound { Toggle("Plot", isOn: $model.showsPlot).toggleStyle(.button).help("Show the periodogram under the light curve") }
            if model.isFound || model.period != nil { Button("Clear") { model.clear() }.help("Forget the period and the periodogram") }
        }
    }

    private func row(_ period: Double, relation: String?, @ViewBuilder values: () -> some View) -> some View {
        let isSelected = period == model.period
        return Button { model.choose(period) } label: {
            HStack(spacing: 6) {
                Text(verbatim: PeriodModel.text(period))
                if let relation {
                    Text(verbatim: relation).foregroundStyle(.secondary).help("What it is to the period chosen, P: its harmonic or multiple, or an alias of these, which differs by this many cycles per day and per year")
                }
                Spacer(minLength: 0)
                values().foregroundStyle(.secondary)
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

    @ViewBuilder
    private func found(_ boxes: BoxSearch) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(boxes.peaks, id: \.period) { peak in
                row(peak.period, relation: model.relation(peak)) {
                    Text(verbatim: String(format: "%.1f", peak.signalToNoise))
                    Text(verbatim: String(format: "%.1f", peak.power)).frame(width: 40, alignment: .trailing)
                }
            }
        }
        .help("The best periods, the signal to noise of the dip, and the detection efficiency: how much the period stands out of those around it. Click one to take it")
        let ambiguous = boxes.peaks.filter(\.isAmbiguous)
        if boxes.peaks[0].isDoubtful { warning("The dip is weak, and may be of noise alone") } else if !ambiguous.isEmpty {
            warning("The points cannot tell " + ambiguous.map { PeriodModel.text($0.period) }.joined(separator: " and ") + " from the best one")
        }
        if boxes.isCoarse { warning("There are too many periods to try, so short dips may be missed. Look in a narrower range") }
    }

    /// Of magnitudes as they are, and of fluxes as a part of the level, if there is one.
    private func depth(_ dip: BoxSearch.Peak) -> String {
        guard let level = model.boxes?.level else { return String(format: "%.4g ± %.2g", dip.depth, dip.depthError) + (curve.areMagnitudes ? " mag" : "") }
        return String(format: "%.4g ± %.2g %%", 100 * dip.depth / level, 100 * dip.depthError / level)
    }

    @ViewBuilder
    private func found(_ periodogram: Periodogram) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(periodogram.peaks, id: \.period) { peak in
                row(peak.period, relation: model.relation(peak, unit: curve.timeUnit)) {
                    Text(verbatim: String(format: "%.3f", peak.explained))
                    if let chance = peak.falseAlarm {
                        Text(verbatim: chance < 1e-99 ? "< 1e-99" : String(format: "%.1g", chance)).frame(width: 52, alignment: .trailing)
                    }
                }
            }
        }
        .help("The highest peaks, with \(periodogram.fittedHarmonics) harmonics fitted to each. The best is the first: the part of the variance that the fit explains" + (periodogram.harmonics == 1 ? ", and the probability of a peak as high in white noise" : "") + ". Click one to take it. Some may be the same period seen through the gaps between the points")
        let ambiguous = periodogram.peaks.filter(\.isAmbiguous)
        if !ambiguous.isEmpty { warning("The points cannot tell " + ambiguous.map { PeriodModel.text($0.period) }.joined(separator: " and ") + " from the best one") }
        if periodogram.isCoarse { warning("There are too many periods to try, so some peaks may be missed. Look in a narrower range") }
    }

    @ViewBuilder
    private var chosen: some View {
        InspectorRow(PeriodModel.label("Period", curve.timeUnit)) {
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
        if let dip = model.dip {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                InspectorValue(title: "Error", value: dip.error.map { "± " + String(format: "%.2g", $0) } ?? "not known").help("By the fit of a dip with smooth sides, for the scatter around it")
                InspectorValue(title: "Depth", value: depth(dip)).help("How much fainter it is in the middle of the dip, by a smooth curve: an eclipse with a sharp tip is somewhat deeper")
                InspectorValue(title: PeriodModel.label("Duration", curve.timeUnit), value: String(format: "%.4g", dip.duration) + String(format: " (%.2g %%)", 100 * dip.duration / dip.period)).help("At half of the depth, and as a part of the period")
                InspectorValue(title: "Transits observed", value: "\(dip.dips)").help("Dips, eclipses too, with points in them")
            }
            .inspectorValues()
            if dip.duration > 0.25 * dip.period { warning("This is too long for an eclipse, so the star may change all the time. Use Lomb–Scargle instead") }
            if dip.isAlternating { warning("Every other dip is deeper, so the period is likely to be twice as long") }
        }
        InspectorRow("Epoch") {
            field("Epoch", $model.epoch, usual: model.usualEpoch(of: curve), digits: 12)
            // The middle of a dip is known better
            if model.middle == nil {
                Picker("Epoch of the", selection: $model.startsAtMinimum) {
                    Text("Max").tag(false)
                    Text("Min").tag(true)
                }
                .labelsHidden().fixedSize().disabled(model.period == nil || model.epoch != nil)
            }
        }
        .help("The time when the phase is 0. If left empty, it is the middle of the dip, if one was found, or else the maximum or the minimum of light, by a smooth curve in the band with the most points")
        Toggle("Fold", isOn: $model.isFolded).disabled(model.period == nil).help("Plot the light curve against the phase, a whole cycle with parts of it repeated on both sides, with the medians")
    }
}
