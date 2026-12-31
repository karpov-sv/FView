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
    /// That which the file has.
    @ObservationIgnored var given: Transit?
    /// Whether the period is that of the file.
    private var isGiven: Bool { change == nil && given.map { given in period.map { abs($0 / given.period - 1) < 1e-6 } ?? false } ?? false }
    /// Whether that is when it is the faintest, and not the brightest.
    var startsAtMinimum = false
    var isFolded = false

    /// How the period is let to change: the order of the frequency as a polynomial of the time, or 0 if it is constant.
    var changeOrder = 0 {
        didSet { if changeOrder == 0 { forgetChange() } }
    }
    /// Whether the light curves of all the surveys and filters are of the same shape.
    var sharesShape = false
    /// Of the shapes. Nil for as many as they need.
    var changeHarmonics: Int?
    /// Whether eclipses are timed one by one, and not the whole light curve fitted.
    var timesMinima = false
    /// The length of the segments that O-C and the period are found in, once it is fitted. Nil for the usual.
    var segment: Double? {
        didSet { if segment != oldValue { measure() } }
    }
    @ObservationIgnored private var measuring: Task<PeriodChange?, Never>?
    /// The one that the light curve is folded with, if there is one.
    private(set) var change: PeriodChange?
    private(set) var isFittingChange = false
    private(set) var changeProblem: String?
    /// What it was fitted to.
    private var changed: Fit?
    private struct Fit: Equatable { let of: Int, window: Double?, sharesShape: Bool, harmonics: Int?, timesMinima: Bool }
    @ObservationIgnored private var fitting: Task<PeriodChange?, Never>?
    /// Whether the periodogram is seen under the light curve.
    var showsPlot = true

    enum View: String {
        case periodogram = "Periodogram", delays = "O−C", periods = "Period"
    }
    /// What there is to be seen there, one at a time.
    var views: [View] { (isFound ? [.periodogram] : []) + (change == nil ? [] : [.delays, .periods]) }
    private var chosenView = View.periodogram
    var view: View {
        get { views.contains(chosenView) ? chosenView : views.first ?? .periodogram }
        set { (chosenView, hovered) = (newValue, nil) }
    }
    /// Whether O-C is seen without the change fitted, for what is left of it.
    var showsResiduals = false {
        didSet { if let zoom = changeZooms[.delays] { zoom.y = nil } }
    }
    /// That of O-C, if it was made, and what it has.
    @ObservationIgnored weak var table: OpenFile?
    @ObservationIgnored var tabulated: Tabulated?
    struct Tabulated: Equatable { let change: PeriodChange, epoch: Double }
    func tabulated(of curve: LightCurve) -> Tabulated? { change.map { Tabulated(change: $0, epoch: epoch ?? usualEpoch(of: curve)) } }

    var showsPlots: Bool { showsPlot && !views.isEmpty }
    /// Whether the aliases of the period are marked there.
    var showsAliases = true
    /// Whether what the times of the points make of the period is drawn there: a curve as long as the periodogram itself.
    var showsWindow = false
    var hovered: PlotPoint?

    /// Of the periodogram, and of the light curve when folded.
    @ObservationIgnored let zoom = PlotZoom()
    @ObservationIgnored let foldedZoom = PlotZoom()
    @ObservationIgnored let changeZooms = [View.delays: PlotZoom(), .periods: PlotZoom()]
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
    func removal(of curve: LightCurve) -> Removal? { trendWindow(of: curve).map { window in
        if let change { return Removal(window: window, signal: Trend.Signal(period: change.period(at: change.middle).value, change: change)) }
        return Removal(window: window, signal: dip.flatMap { Trend.Signal($0) } ?? period.flatMap { Trend.Signal(period: $0) })
    } }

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
    func usualEpoch(of curve: LightCurve) -> Double { change?.extremum(isHighest: startsAtMinimum == curve.areMagnitudes) ?? middle ?? (isGiven ? given?.epoch : nil) ?? extremum(of: curve) ?? known(curve).epoch ?? 0 }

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
            view = .periodogram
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
        if let new { guard new.isFinite, new > 0 else { return } }
        // Starting from another one it may be another too
        if new != period { forgetChange() }
        period = new
    }

    private func forgetChange() {
        fitting?.cancel()
        measuring?.cancel()
        (change, changed, changeProblem, isFittingChange) = (nil, nil, nil, false)
        if chosenView != .periodogram { hovered = nil }
    }

    private func fit(of curve: LightCurve) -> Fit { Fit(of: curve.fingerprint, window: trendWindow(of: curve), sharesShape: !timesMinima && sharesShape, harmonics: timesMinima ? nil : changeHarmonics, timesMinima: timesMinima) }

    /// Whether the points or how they are fitted have changed since.
    func isChangeOutdated(for curve: LightCurve) -> Bool { changed.map { $0 != fit(of: curve) } ?? false }

    /// O-C and the periods anew, with the same fit.
    private func measure() {
        measuring?.cancel()
        guard let change else { return }
        let segment = segment, worker = Task.detached(priority: .userInitiated) { () -> PeriodChange? in
            let new = change.measured(segment: segment)
            return Task.isCancelled ? nil : new
        }
        measuring = worker
        Task {
            guard let new = await worker.value, measuring == worker, !worker.isCancelled else { return }
            (self.change, hovered) = (new, nil)
            for zoom in changeZooms.values { zoom.y = nil }
        }
    }

    func usualSegment(of curve: LightCurve) -> Double? {
        guard let period, let first = curve.bands.compactMap({ $0.times.min() }).min(), let last = curve.bands.compactMap({ $0.times.max() }).max() else { return nil }
        return PeriodChange.usualWindow(span: last - first, period: period, day: LightCurve.day(curve.timeUnit))
    }

    /// Starting from the period chosen.
    func fitChange(of curve: LightCurve) {
        guard let period, changeOrder > 0 else { return }
        forgetChange()
        isFittingChange = true
        let order = changeOrder, fit = fit(of: curve)
        let worker = Task.detached(priority: .userInitiated) { fit.timesMinima ? PeriodChange(minimaOf: curve, period: period, order: order, trendWindow: fit.window) : PeriodChange(curve, period: period, order: order, trendWindow: fit.window, isShared: fit.sharesShape, harmonics: fit.harmonics) }
        fitting = worker
        Task {
            let new = await worker.value
            guard fitting == worker, !worker.isCancelled else { return }
            isFittingChange = false
            guard let new else { return changeProblem = fit.timesMinima ? "There are too few eclipses to time. Each has to have points on both of its sides and at the bottom" : "There are too few points for this, or they are over less than three periods" }
            // As the middle of the dip was before
            if middle != nil { startsAtMinimum = true }
            (change, changed, isFolded, showsPlot, hovered) = (new, fit, true, true, nil)
            if segment != nil { measure() }
            for zoom in changeZooms.values { (zoom.x, zoom.y) = (nil, nil) }
            if view != .periods { view = .delays }
        }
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
        forgetChange()
        (periodogram, boxes) = (nil, nil)
        (period, epoch, problem, hovered, isFolded) = (nil, nil, nil, nil, false)
    }

    func phase(of time: Double, in curve: LightCurve) -> Double? { period.map { phases([time], period: $0, epoch: epoch ?? usualEpoch(of: curve))[0] } }

    /// From 0 to 1, also if the period changes.
    private func phases(_ times: [Double], period: Double, epoch: Double) -> [Double] {
        guard let change else { return Periodogram.phases(times, period: period, epoch: epoch) }
        let start = change.phase(epoch)
        return Periodogram.phases(times.map { change.phase($0) - start }, period: 1, epoch: 0)
    }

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
            let phases = phases(series.x, period: period, epoch: epoch)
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
        if change == nil, let dip {
            let half = dip.duration / dip.period / 2, middle = Periodogram.phases([dip.middle], period: period, epoch: epoch)[0]
            for cycle in [-1.0, 0, 1] {
                let place = middle + cycle, dip = place - half...place + half
                guard dip.overlaps(Self.phases) else { continue }
                let seen = dip.clamped(to: Self.phases)
                data.markers.append(.init(x: seen.lowerBound, end: seen.upperBound, label: "", isDimmed: true))
            }
        }
        let unit = curve.timeUnit.map { " " + $0 } ?? ""
        (data.xRange, data.xLabel) = (Self.phases, "Phase, with a period of " + Self.text(change.map { $0.period(at: $0.middle).value } ?? period) + unit + (change == nil ? "" : " that changes"))
        return data
    }

    /// The model of the transits of the file, folded as the points are.
    func foldedModel(_ curve: LightCurve) -> (x: [Double], y: [Double])? {
        guard isGiven, let given, let period else { return nil }
        return given.folded(middle: Periodogram.phases([given.epoch], period: period, epoch: epoch ?? usualEpoch(of: curve))[0], over: Self.phases)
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

    /// O-C or the period, against the time: of the stretches, and of the fit with its error.
    func changeData(of curve: LightCurve, xLabel: String) -> PlotData {
        let isDelay = view == .delays
        var data = PlotData(series: [], xLabel: xLabel, yLabel: Self.label(isDelay ? showsResiduals ? "O−C residuals" : "O−C" : "Period", curve.timeUnit))
        guard let change else { return data }
        let epoch = epoch ?? usualEpoch(of: curve), times = (0...500).map { change.start + (change.end - change.start) * Double($0) / 500 }
        let measured = measured(change, epoch), fitted = times.map { time -> LineFit.Value in
            guard isDelay else { return change.period(at: time) }
            let delay = change.delay(at: time, epoch: epoch)
            return showsResiduals ? LineFit.Value(value: 0, error: delay.error) : delay
        }
        data.series = measured.map { .init(x: $0.points.map(\.time), y: $0.points.map(\.value.value), style: .points, error: $0.points.map(\.value.error), symbol: $0.isUsed ? .disc : .circle, pointSize: change.minima == nil || !isDelay ? 5 : 4, colour: $0.colour) }
            + [.init(x: times, y: fitted.map(\.value), error: fitted.map(\.error), colour: .systemOrange, isBehind: true, isReadable: false)]
        data.xRange = change.start...change.end
        if isDelay, let doubt = change.doubt { data.markers = [.init(x: doubt.from, end: doubt.to, label: "cycles?", isDimmed: true)] }
        return data
    }

    private typealias Measured = (time: Double, first: Double, last: Double, value: LineFit.Value)
    static let minimumColours: [(name: String, colour: NSColor)] = [("Primary", .systemBlue), ("Secondary", .systemGreen)]

    /// What is plotted as series of their own: primary and secondary minima, and those left out of the fit.
    private func measured(_ change: PeriodChange, _ epoch: Double) -> [(name: String, colour: NSColor, isUsed: Bool, points: [Measured])] {
        guard view == .delays else { return [("", .systemBlue, true, change.locals.map { ($0.time, $0.first, $0.last, $0.period) })] }
        let delay = { [showsResiduals] (shift: PeriodChange.Shift) in showsResiduals ? change.residual(of: shift) : change.delay(of: shift, epoch: epoch) }
        guard change.minima != nil else { return [("", .systemBlue, true, change.shifts.map { ($0.time, $0.first, $0.last, delay($0)) })] }
        var result: [(name: String, colour: NSColor, isUsed: Bool, points: [Measured])] = []
        for isUsed in [true, false] {
            for (k, kind) in Self.minimumColours.enumerated() {
                let its = change.shifts.filter { $0.isUsed == isUsed && $0.isSecondary == (k == 1) }
                if !its.isEmpty { result.append((kind.name, kind.colour, isUsed, its.map { ($0.time, $0.first, $0.last, delay($0)) })) }
            }
        }
        return result
    }

    /// Of a stretch.
    func changeReadout(of curve: LightCurve, dates: DateAxis?) -> String {
        guard let hovered, let change else { return "" }
        let all = measured(change, epoch ?? usualEpoch(of: curve))
        guard all.indices.contains(hovered.series), all[hovered.series].points.indices.contains(hovered.index) else { return "" }
        let series = all[hovered.series], its = series.points[hovered.index], unit = curve.timeUnit.map { " " + $0 } ?? ""
        func text(_ time: Double) -> String { dates.map { String($0.text(time).prefix(10)) } ?? String(format: "%.8g", time) }
        if !series.name.isEmpty {
            // The time is what these are for
            let time = String(format: "%.6f ± %.6f", its.time, its.value.error) + (dates.map { "   " + $0.text(its.time) } ?? "")
            return series.name + (series.isUsed ? "   " : ", clipped   ") + time + String(format: "   O−C %.4g", its.value.value) + unit
        }
        return text(its.first) + " – " + text(its.last) + String(format: view == .delays ? "   O−C %.4g ± %.2g" : "   %.7g ± %.2g", its.value.value, its.value.error) + unit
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

/// Under the light curve: the periodogram, or how the period changes.
struct PeriodPane: View {
    let viewer: ViewerModel
    @Bindable var model: PeriodModel
    let curve: LightCurve
    /// Of the times.
    let xLabel: String
    let dates: DateAxis?
    private var shownDates: DateAxis? { viewer.showsDates ? dates : nil }

    var body: some View {
        VStack(spacing: 0) {
            bar
            if model.view == .periodogram { periodogram } else {
                PlotPane(data: model.changeData(of: curve, xLabel: xLabel).with(shownDates), zoom: model.changeZooms[model.view], showsGrid: viewer.showsPlotGrid, tool: viewer.plotTool == .pan ? .pan : .zoom,
                         onHover: { model.hovered = $0 })
                    // For it not to be taken for the periodogram
                    .id(model.view)
            }
        }
    }

    private var isOutdated: Bool { model.view == .periodogram ? model.isOutdated(for: curve) : model.isChangeOutdated(for: curve) }

    private var periodogram: some View {
        PlotPane(data: model.data(unit: curve.timeUnit), zoom: model.zoom, showsGrid: viewer.showsPlotGrid, tool: viewer.plotTool == .pan ? .pan : .zoom,
                 onClick: { model.choose(at: $0) }, onHover: { model.hovered = $0 })
            .help("Click a peak to take its period")
    }

    private var bar: some View {
        HStack {
            if model.views.count > 1 {
                Picker("Plot", selection: $model.view) { ForEach(model.views, id: \.self) { Text($0.rawValue) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .help("The periodogram; O−C, how much later each segment of the light curve is than with a constant period, that in the middle; or the period of each segment by itself. The line is the change fitted, with its error")
            } else {
                Text("Periodogram")
            }
            if isOutdated {
                Label("Out of date", systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize()
                    .help("This is of other points than those plotted now, or with other options. Press \(model.view == .periodogram ? "Find" : "Fit") in the inspector to update it")
            }
            PeriodReadout(model: model, curve: curve, dates: shownDates)
            Spacer(minLength: 0)
            if model.view == .delays, model.change?.minima != nil {
                ForEach(PeriodModel.minimumColours, id: \.name) { kind in
                    HStack(spacing: 3) {
                        Circle().fill(Color(nsColor: kind.colour)).frame(width: 7, height: 7)
                        Text(kind.name).font(.callout)
                    }
                    .fixedSize()
                }
            }
            if model.view == .delays { Toggle("Residuals", isOn: $model.showsResiduals).help("Show O−C from the fit with the period change, and not from a constant period") }
            if model.view == .periodogram, model.periodogram != nil {
                Toggle("Aliases", isOn: $model.showsAliases)
                    .help("Mark the aliases of the period chosen, or of the strongest of its harmonics, a cycle or two per day from it, and of the year too where such are stronger, as for a sidereal day, and the periods of the day and the year, where the points repeat with them")
                Toggle("Spectral window", isOn: $model.showsWindow).disabled(model.period == nil)
                    .help("What the times of the points make of the period chosen: in orange, the power that there would be if there was nothing but it and its harmonics")
            }
            Button { model.showsPlot = false } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless).help("Hide the plot").accessibilityLabel("Hide")
        }
        .controlSize(.small)
        .padding(.horizontal, 8)
        .frame(height: 26)
    }
}

/// By itself, for moving the pointer not to update the plot.
private struct PeriodReadout: View {
    let model: PeriodModel
    let curve: LightCurve
    let dates: DateAxis?

    var body: some View { Text(verbatim: model.view == .periodogram ? model.readout : model.changeReadout(of: curve, dates: dates)).font(.callout.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1) }
}

extension ViewerModel {
    /// Goes to the table of O-C, which is made if there is none.
    func showDelayTable(of model: PeriodModel, _ curve: LightCurve) {
        if let document = model.table.flatMap(Document.of) { return document.showWindows() }
        if let file = makeDelayTable(of: model, curve) { select(file) }
    }

    /// Keeps it the same as the fit is, if it is open.
    func updateDelayTable(of model: PeriodModel, _ curve: LightCurve) {
        // While it is fitted anew there is none, but the table is to be replaced and not closed
        guard !model.isFittingChange, let document = model.table.flatMap(Document.of), model.tabulated != model.tabulated(of: curve) else { return }
        if model.change?.shifts.isEmpty ?? true { document.leave() } else { makeDelayTable(of: model, curve) }
    }

    @discardableResult
    private func makeDelayTable(of model: PeriodModel, _ curve: LightCurve) -> OpenFile? {
        guard let its = model.tabulated(of: curve), let hdu = selected else { return nil }
        let title = its.change.minima == nil ? "O−C" : "Minima", isOne = current.hdus.filter(\.hasData).count < 2
        let name = (current.name as NSString).deletingPathExtension + (isOne ? "" : " \(current.name(of: hdu))") + " " + title
        return replace(model.table, name: name, origin: TableOrigin(file: current, hdu: hdu.index, title: title), by: { try its.change.table(name: name, epoch: its.epoch, unit: curve.timeUnit) }) { (model.table, model.tabulated) = ($0, its) }
    }
}

/// Of a light curve, in the inspector.
struct PeriodView<Bands: View>: View {
    let viewer: ViewerModel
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
                if let given = model.given {
                    InspectorRow("In the file") {
                        Button(PeriodModel.text(given.period)) {
                            model.choose(given.period)
                            (model.epoch, model.isFolded) = (nil, true)
                        }
                    }
                    .help("The period of the transits that the pipeline has found. Click to fold the light curve with it")
                }
                chosen
            }
            .inspectorControls()
        } label: {
            Text("Period").font(.headline)
        }
        .padding(8)
        .onChange(of: model.tabulated(of: curve), initial: true) { viewer.updateDelayTable(of: model, curve) }
        // If nothing was found, too
        .onChange(of: model.isFittingChange) { viewer.updateDelayTable(of: model, curve) }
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
            if !model.views.isEmpty { Toggle("Plot", isOn: $model.showsPlot).toggleStyle(.button).help("Show the periodogram, or how the period changes, under the light curve") }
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
        change
        InspectorRow("Epoch") {
            field("Epoch", $model.epoch, usual: model.usualEpoch(of: curve), digits: 12)
            // The middle of a dip is known better
            if model.change.map({ $0.minima == nil }) ?? (model.middle == nil) {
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

    @ViewBuilder
    private var change: some View {
        InspectorRow("Period change") {
            Picker("Period change", selection: $model.changeOrder) {
                ForEach(0...PeriodChange.maxOrder, id: \.self) { Text(Self.orderName($0)).tag($0) }
            }
            .labelsHidden().fixedSize()
            if model.changeOrder > 0 {
                Button("Fit") { model.fitChange(of: curve) }.disabled(model.period == nil || model.isFittingChange)
                    .help("Fits the period and its change to the light curve, starting from the period above, and folds it with what is found")
                if model.isFittingChange { ProgressView().controlSize(.small) }
            }
        }
        .help("How the period changes with time: linear is at a constant rate, so O−C is a parabola, and the others are polynomials of higher orders")
        if model.changeOrder > 0 {
            InspectorRow("Fit to") {
                Picker("Fit to", selection: $model.timesMinima) {
                    Text("Light curve").tag(false)
                    Text("Minima").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .help("The whole light curve, with a shape that repeats; or the times of the eclipses, each measured by itself from its two sides, whatever its shape. These need points along each eclipse, as from TESS")
        }
        if model.changeOrder > 0, !model.timesMinima {
            InspectorRow("Shape") {
                Picker("Shape", selection: $model.changeHarmonics) {
                    Text("Auto").tag(Int?.none)
                    ForEach(PeriodChange.harmonics, id: \.self) { Text($0 == 1 ? "1 harmonic" : "\($0) harmonics").tag(Int?.some($0)) }
                }
                .labelsHidden().fixedSize()
            }
            .help("How detailed the shape of the light curve is: as much as the points ask for, or this many harmonics. A few are enough for a star that pulsates, but short eclipses need a dozen or more")
        }
        if model.changeOrder > 0, !model.timesMinima, Set(curve.bands.map(\.group)).count > 1 {
            InspectorRow { Toggle("Same shape for all", isOn: $model.sharesShape) } title: { Text("") }
                .help("Fit the light curves of all the surveys and filters with the same shape, and not only those of the same survey in the same filter. This links their phases, but is only right if they do look the same")
        }
        if model.changeOrder > 0 {
            InspectorRow(PeriodModel.label("Segments", curve.timeUnit)) {
                field("Segments", Binding { model.segment } set: { if $0 ?? 1 > 0 { model.segment = $0 } }, usual: model.usualSegment(of: curve))
            }
            .help("How long the segments are that O−C and the period are found in for the plots, at least one period. Shorter ones show faster changes, but with larger errors, and the period of a segment needs three cycles in it. The fit stays the same" + (model.timesMinima ? ". Minima are timed one by one, so this is only for the plot of the period" : ""))
        }
        if let problem = model.changeProblem { warning(problem) }
        if let change = model.change {
            let period = change.period(at: change.middle), rate = change.rate, best = change.preferredOrder
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                InspectorValue(title: PeriodModel.label("Period", curve.timeUnit), value: Self.text(period)).help("In the middle of the light curve, at " + String(format: "%.8g", change.middle))
                InspectorValue(title: "dP/dt", value: Self.text(rate, digits: 3)).help("How much the period changes in a unit of time, in the same units, in the middle of the light curve")
                if LightCurve.day(curve.timeUnit) != nil {
                    let yearly = 365.25 * 86400.0
                    InspectorValue(title: "dP/dt, s/yr", value: Self.text(.init(value: rate.value * yearly, error: rate.error * yearly), digits: 3)).help("The same, in seconds per year")
                }
                InspectorValue(title: "Period range", value: PeriodModel.text(change.period(at: change.start).value) + ", " + PeriodModel.text(change.period(at: change.end).value)).help("The period at the first point and at the last one")
                if let minima = change.minima {
                    InspectorValue(title: "Minima", value: "\(minima.primary) + \(minima.secondary)" + (minima.leftOut > 0 ? ", \(minima.leftOut) clipped" : "")).help("Primary and secondary minima timed. Those too far from the others are clipped, and are open circles in the plot")
                    if let phase = minima.secondaryPhase {
                        InspectorValue(title: "Min II phase", value: String(format: "%.5f ± %.1g", phase.value, phase.error)).help("The phase of the secondary minimum. For eclipses, it is a half if the orbit is circular, and differs from it by about 2/π · e cos ω if it is eccentric")
                    }
                } else {
                    InspectorValue(title: "Harmonics", value: "\(change.harmonics)").help("How many of them the shape of the light curve was fitted with")
                }
                InspectorValue(title: "χ² ratio", value: String(format: "%.3g", change.reduced[0] / change.reduced[change.order])).help("How many times worse the best constant period fits")
            }
            .inspectorValues()
            Button(change.minima == nil ? "O−C Table" : "Minima Table") { viewer.showDelayTable(of: model, curve) }.disabled(change.shifts.isEmpty)
                .help("Show O−C as a table, which can be saved. It follows the fit while it is open")
            if best < change.order { warning(best == 0 ? "The period change is not significant: a constant period is enough" : "The higher orders are not significant: a \(best < 4 ? Self.orderName(best).lowercased() + " change" : "change of order \(best)") is enough") }
            if let doubt = change.doubt {
                warning(String(format: "The cycle count between %.6g and %.6g is ambiguous: %.0f, or ", doubt.from, doubt.to, doubt.cycles) + doubt.others.map { abs($0) == 1 ? ($0 > 0 ? "one more" : "one less") : "\(abs($0)) " + ($0 > 0 ? "more" : "less") }.joined(separator: " or "))
            }
            let missed = change.shifts.filter { $0.isUsed && abs($0.shift) > 0.25 }.count
            if missed > 0 {
                warning("\(missed) of the \(change.shifts.count) \(change.minima == nil ? "segments" : "minima") \(missed == 1 ? "is" : "are") more than a quarter of a cycle away from the fit, so the cycle count there is ambiguous")
            } else if change.scatter > 4 {
                warning(String(format: "O−C scatters %.1f times more than its errors: there is a phase jitter, as from spots, or the change is not as simple as this", change.scatter.squareRoot()))
            }
            if model.isChangeOutdated(for: curve) { warning("The points have changed since, or the trend or the shape. Fit it again for these") }
        }
    }

    private static func orderName(_ order: Int) -> String { order < 4 ? ["Constant", "Linear", "Quadratic", "Cubic"][order] : "Order \(order)" }

    private static func text(_ value: LineFit.Value, digits: Int = 8) -> String { String(format: "%.\(digits)g ± %.2g", value.value, value.error) }
}
