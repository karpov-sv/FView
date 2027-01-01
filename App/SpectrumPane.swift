import FITSKit
import Observation
import SwiftUI

/// A line fitted, or where there was none to fit.
struct FittedLine: Identifiable {
    let id = UUID()
    /// Number of its series in the plot.
    let series: Int
    let range: ClosedRange<Double>
    let model: LineFit.Model
    /// The same for all those fitted together.
    let blend: UUID
    /// What it is, if told by hand. Otherwise it is the closest of those marked.
    var identified: SpectralLines.Line?
    var fit: LineFit?
    /// Whether it was found by itself, over the continuum of the spectrum.
    var isFound = false
}

/// A spectrum or a light curve, and what is marked on it.
@MainActor @Observable
final class SpectrumModel {
    let plot: Plot
    var plotZoom: PlotZoom { options.plotZoom }
    private(set) var overplot: Overplot?
    /// What is to be drawn, but for the fit and the lines.
    private struct Composition {
        var data: PlotData
        /// The series after its own: of what, and which there.
        var added: [(member: Overplot.Member, series: Int)] = []
        /// What its values are changed by to be plotted with the others.
        var change = (scale: 1.0, shift: 0.0)
        /// The same for all of them.
        var changes: [HDUReference: (scale: Double, shift: Double)] = [:]
        var shifts: [HDUReference: String] = [:]
    }
    /// For the linear and for the logarithmic scale, made when needed.
    @ObservationIgnored private var compositions: [Bool: Composition] = [:]
    /// The trends taken off in these.
    @ObservationIgnored private var composedRemoval: PeriodModel.Removal?
    @ObservationIgnored private var composedContinuum: ContinuumOptions?
    /// Of its own series, with the options they were found for.
    @ObservationIgnored private var knownContinua: (options: Continuum.Options, continua: [Continuum?])?
    /// Nil until it is asked for.
    @ObservationIgnored private var knownCurve: LightCurve??
    var hovered: PlotPoint?
    let marks: LineMarks
    let options: HDUOptions
    /// The lines fitted, in the order of their positions.
    private(set) var lines: [FittedLine] {
        didSet { options.fittedLines = lines }
    }
    private(set) var selectedLine: UUID? {
        didSet { options.selectedLine = selectedLine }
    }
    private var nextModel: LineFit.Model {
        didSet { options.lineModel = nextModel }
    }
    private var selectedIndex: Int? { lines.firstIndex { $0.id == selectedLine } }
    private var selected: FittedLine? { selectedIndex.map { lines[$0] } }
    var fit: LineFit? { selected?.fit }

    /// What to fit: for the line selected with those together with it, and for the next one.
    var model: LineFit.Model {
        get { selected?.model ?? nextModel }
        set {
            nextModel = newValue
            guard let selected, selected.model != newValue else { return }
            // Those found by themselves stay over the continuum
            let its = plot.series[selected.series], together = blend(selected)
            if selected.isFound, newValue.count == selected.model.count,
               let fits = LineFit.refitted(together.compactMap(\.fit), x: its.x, y: its.y, error: its.error, shape: newValue.shape), fits.count == together.count {
                for (line, fit) in zip(together, fits) {
                    guard let i = lines.firstIndex(where: { $0.id == line.id }) else { continue }
                    let blend = selected.blend, identified = line.identified
                    lines[i] = FittedLine(series: line.series, range: line.range, model: newValue, blend: blend, identified: identified, fit: fit, isFound: true)
                    if line.id == selected.id { selectedLine = lines[i].id }
                }
                return
            }
            put(fitted(selected.series, selected.range, newValue), insteadOf: [selected.blend], near: selected.fit?.center.value)
        }
    }

    /// All those fitted together with a line, and itself.
    private func blend(_ line: FittedLine) -> [FittedLine] { lines.filter { $0.blend == line.blend } }

    /// Nil if the header tells nothing about it.
    let earth: EarthMotion?
    var canCorrectMotion: Bool { earth?.velocity != nil && earth?.state != .applied }
    /// To be added to the velocities, in km/s.
    var motion: Double { options.correctsMotion && canCorrectMotion ? earth?.velocity ?? 0 : 0 }

    init(_ plot: Plot, marks: LineMarks, options: HDUOptions, earth: EarthMotion?) {
        self.plot = plot
        self.earth = earth
        self.options = options
        self.marks = marks
        // It may have been shown before
        (lines, selectedLine, nextModel) = (options.fittedLines, options.selectedLine, options.lineModel)
        options.period.given = plot.transit
    }

    /// What the selected line is, if told by hand.
    var identified: SpectralLines.Line? {
        get { selected?.identified }
        set { if let i = selectedIndex { lines[i].identified = newValue } }
    }

    var closest: SpectralLines.Line? { selected.flatMap(closest) }

    private func closest(to line: FittedLine) -> SpectralLines.Line? {
        let together = blend(line).filter { $0.fit != nil }
        guard let i = together.firstIndex(where: { $0.id == line.id }), let unit = plot.wavelengthUnit else { return nil }
        // By itself, whatever was told about it
        return marks.identify(together.compactMap(\.fit), known: together.map { $0.id == line.id ? nil : $0.identified }, unit: unit, isVacuum: plot.isVacuum, motion: motion)[i]
    }

    /// With the redshift that it has.
    var identity: (line: SpectralLines.Line, redshift: LineFit.Value)? { selected.flatMap(identity) }

    func identity(of fitted: FittedLine) -> (line: SpectralLines.Line, redshift: LineFit.Value)? {
        guard let fit = fitted.fit, let unit = plot.wavelengthUnit, let line = fitted.identified ?? closest(to: fitted) else { return nil }
        // The sky moves with the observer
        let factor = line.isSky ? 1 : 1 + motion / LineMarks.lightSpeed
        return line.redshift(at: fit.center, unit: unit, isVacuum: plot.isVacuum).map { (line, factor == 1 ? $0 : LineFit.Value(value: (1 + $0.value) * factor - 1, error: $0.error * factor)) }
    }

    /// All of them, to be copied or made into a table.
    var measured: FittedLines {
        FittedLines(items: lines.compactMap { line in
            let identity = identity(of: line)
            return line.fit.map { .init(fit: $0, line: identity?.line, redshift: identity?.redshift, series: line.series) }
        }, unit: plot.wavelengthUnit, isVacuum: plot.isVacuum, isSpectrum: plot.style == .line, motion: motion == 0 ? nil : motion)
    }

    /// Of the lines in the same spectrum as the selected one.
    var mean: (redshift: LineFit.Value, count: Int)? { selected.flatMap { measured.redshift(series: $0.series) }.map { ($0.mean, $0.count) } }

    /// In km/s, as that of the marks.
    static func velocity(_ redshift: LineFit.Value) -> LineFit.Value { LineFit.Value(value: redshift.value * LineMarks.lightSpeed, error: redshift.error * LineMarks.lightSpeed) }

    /// The points to look for the period in, with those of the others plotted together. Nil if this is not a light curve.
    var curve: LightCurve? {
        let overplot = overplot
        if knownCurve == nil {
            let others = overplot?.others.compactMap { member in member.plot.map { (name: member.name, plot: $0) } } ?? []
            knownCurve = .some(LightCurve([(name: overplot?.own?.name ?? "", plot: plot)] + others))
        }
        return knownCurve!
    }

    /// The bands that it is in, unless there are colours of the files.
    var bands: [String] { overplot?.others.isEmpty == false ? [] : plot.series.compactMap(\.band) }

    /// Nil for the spectrum to be alone.
    func show(_ new: Overplot?) {
        (compositions, knownCurve) = ([:], nil)
        overplot = new
    }

    private static func series(_ series: Plot.Series, of plot: Plot, _ change: (scale: Double, shift: Double)) -> PlotData.Series {
        let isChanged = change != (1, 0)
        return PlotData.Series(x: series.x, y: isChanged ? series.y.map { $0 * change.scale + change.shift } : series.y,
                               style: plot.style == .line ? .line : plot.style == .steps ? .steps : .points,
                               error: plot.style == .line ? isChanged ? series.error?.map { $0 * change.scale } : series.error : nil, isFlagged: series.isFlagged)
    }

    private func composition(isLogarithmic: Bool) -> Composition {
        // Asking for it is what makes the view follow it
        let overplot = overplot, removal = isFlat ? curve.flatMap { period.removal(of: $0) } : nil
        if removal != composedRemoval { (compositions, composedRemoval) = ([:], removal) }
        let continuum = options.continuum.isShown && options.continuum.display != .asIs && plot.hasContinuum ? options.continuum : nil
        if continuum != composedContinuum { (compositions, composedContinuum) = ([:], continuum) }
        if let known = compositions[isLogarithmic] { return known }
        let new = compose(overplot, isLogarithmic: isLogarithmic)
        compositions[isLogarithmic] = new
        return new
    }

    /// The trends of the series, of its own and of those plotted with it. Nil if they are to stay.
    private var trends: (own: [Trend?], others: [HDUReference: [Trend?]])? {
        guard let curve, let all = period.trends(of: curve) else { return nil }
        var next = 0
        let own = plot.trends(all, from: &next)
        var others: [HDUReference: [Trend?]] = [:]
        for member in overplot?.others ?? [] { others[member.id] = member.plot?.trends(all, from: &next) }
        return (own, others)
    }

    private func compose(_ overplot: Overplot?, isLogarithmic: Bool) -> Composition {
        let trends = composedRemoval == nil ? nil : trends
        var plot = trends.map { self.plot.without($0.own) } ?? self.plot
        var flat = trends.map { trends in Dictionary(uniqueKeysWithValues: (overplot?.others ?? []).compactMap { member in member.plot.map { (member.id, $0.without(trends.others[member.id] ?? [])) } }) }
        if let its = composedContinuum {
            let isRatio = its.display == .divided
            plot = plot.without(continua, isRatio: isRatio)
            // The others by their own, found in the same way
            flat = Dictionary(uniqueKeysWithValues: (overplot?.others ?? []).compactMap { member in member.plot.map { (member.id, $0.without($0.continua(its.options), isRatio: isRatio)) } })
            plot.yLabel = isRatio ? "Relative to the continuum" : plot.yLabel + ", without the continuum"
        }
        /// Of any of them, as it is to be plotted.
        func its(_ member: Overplot.Member) -> Plot? { flat == nil ? member.plot : member.id == overplot?.selected ? plot : flat?[member.id] ?? member.plot }
        let others = overplot?.others ?? [], isNormalized = overplot?.isNormalized == true && !others.isEmpty
        let common = isNormalized ? Plot.commonRange([plot] + others.compactMap(its)) : nil
        // From the top one to the bottom one
        let shown = others.isEmpty ? [] : overplot?.members.filter { $0.plot != nil } ?? []
        var changes = Dictionary(uniqueKeysWithValues: shown.map { ($0.id, isNormalized ? its($0)!.normalization(over: common) : (scale: 1, shift: 0)) })
        // Without the trends their own levels tell nothing either
        var isLeveled = false
        if let trends, !isNormalized {
            for member in others {
                guard let change = member.plot?.leveling(trends.others[member.id] ?? [], to: self.plot, trends.own) else { continue }
                (changes[member.id], isLeveled) = (change, true)
            }
        }
        var result = Composition(data: PlotData(series: [], xLabel: plot.xLabel, yLabel: plot.yLabel))
        if let overplot, overplot.isSpread, shown.count > 1 {
            let up = plot.invertedY ? -1.0 : 1.0
            let shifts = Spreading.shifts(shown.map { member in
                let trusted = its(member)!.series.filter { !$0.isFlagged }, change = changes[member.id]!
                return (trusted.flatMap(\.x), trusted.flatMap { $0.y.map { $0 * change.scale + change.shift } })
            }, over: overplot.range, isLogarithmic: isLogarithmic, isInverted: plot.invertedY)
            for (member, shift) in zip(shown, shifts) where shift != 0 {
                let change = changes[member.id]!, factor = isLogarithmic ? pow(10, up * shift) : 1, added = isLogarithmic ? 0 : up * shift
                changes[member.id] = (change.scale * factor, change.shift * factor + added)
                result.shifts[member.id] = isLogarithmic ? String(format: "× %.3g", factor) : String(format: added < 0 ? "− %.3g" : "+ %.3g", abs(added))
            }
        }
        result.change = overplot.flatMap { changes[$0.selected] } ?? (1, 0)
        result.changes = changes

        var data = result.data
        data.series = plot.series.map { Self.series($0, of: plot, result.change) }
        data.yRange = typicalRange(plot, result.change)
        if others.isEmpty, !bands.isEmpty {
            for (i, series) in plot.series.enumerated() {
                guard let band = series.band else { continue }
                (data.series[i].name, data.series[i].colour) = (band, ColumnPlotModel.colour(of: band, bands.firstIndex(of: band) ?? 0))
            }
            data.legend = bands.enumerated().map { ($1.isEmpty ? "none" : $1, ColumnPlotModel.colour(of: $1, $0)) }
        }
        if !others.isEmpty, let own = overplot?.own {
            var ranges = [data.yRange ?? wholeRange(data.series)], isTypical = data.yRange != nil
            for i in data.series.indices { (data.series[i].name, data.series[i].colour) = (own.name, own.colour) }
            for member in others {
                guard let plot = its(member), let change = changes[member.id] else { continue }
                let first = data.series.count
                for (i, series) in plot.series.enumerated() where !series.isFlagged {
                    var new = Self.series(series, of: plot, change)
                    (new.name, new.colour, new.error, new.isBehind) = (member.name, member.colour.withAlphaComponent(0.75), nil, true)
                    data.series.append(new)
                    result.added.append((member, i))
                }
                let typical = typicalRange(plot, change)
                isTypical = isTypical || typical != nil
                // For those without far values everything is to be seen
                ranges.append(typical ?? wholeRange(Array(data.series[first...])))
            }
            data.legend = shown.map { ($0.name + (result.shifts[$0.id].map { " " + $0 } ?? ""), $0.colour) }
            if isNormalized { data.yLabel = plot.invertedY ? "Difference from the median" : "Relative to the median" }
            if isLeveled { data.yLabel += ", at one level" }
            if !result.shifts.isEmpty { data.yLabel += isLogarithmic ? ", multiplied" : ", shifted" }
            let known = ranges.compactMap { $0 }
            data.yRange = isTypical ? known.map(\.lowerBound).min()!...known.map(\.upperBound).max()! : nil
        }
        data.isInverted = plot.invertedY
        if plot.style == .points {
            let xs = data.series.lazy.flatMap(\.x)
            if let low = xs.min(), let high = xs.max(), low < high {
                // For the points at the ends not to be on the frame
                data.xRange = (low - (high - low) * 0.02)...(high + (high - low) * 0.02)
            }
        }
        result.data = data
        return result
    }

    private func wholeRange(_ series: [PlotData.Series]) -> ClosedRange<Double>? {
        let ys = series.lazy.filter { !$0.isFlagged }.flatMap(\.y).filter(\.isFinite)
        return ys.min().flatMap { low in ys.max().map { low...$0 } }
    }

    private func typicalRange(_ plot: Plot, _ change: (scale: Double, shift: Double)) -> ClosedRange<Double>? {
        plot.typicalRange.map { $0.lowerBound * change.scale + change.shift...$0.upperBound * change.scale + change.shift }
    }

    // MARK: Continuum

    private var continua: [Continuum?] {
        let options = options.continuum.options
        if let knownContinua, knownContinua.options == options { return knownContinua.continua }
        let new = plot.continua(options)
        knownContinua = (options, new)
        return new
    }

    var hasNoContinuum: Bool { options.continuum.isShown && continua.allSatisfy { $0 == nil } }

    /// Values of a curve over one of its series as they are to be plotted.
    private func shown(_ ys: [Double], at xs: [Double], series: Int, _ change: (scale: Double, shift: Double)) -> [Double] {
        var ys = ys
        if let display = composedContinuum?.display, continua.indices.contains(series), let continuum = continua[series] {
            ys = zip(xs, ys).map { x, y in
                let level = continuum.value(at: x)
                return display == .divided ? level > 0 ? y / level : .nan : y - level
            }
        }
        return ys.map { $0 * change.scale + change.shift }
    }

    var hasLines: Bool { plot.wavelengthUnit.map(LineMarks.canMark) ?? false }

    // MARK: Fit

    func fit(_ range: ClosedRange<Double>) {
        func count(_ i: Int) -> Int { plot.series[i].isFlagged ? 0 : plot.series[i].x.lazy.filter(range.contains).count }
        // Of several spectra it is the one under the pointer, if it is there at all
        let series = hovered.map(\.series).flatMap { $0 < plot.series.count && count($0) > 0 ? $0 : nil }
            ?? plot.series.indices.max { count($0) < count($1) }
        guard let series else { return }
        let new = fitted(series, range, model)
        // The same line once more is instead of the one before, with those that were fitted together with it
        let same = lines.filter { old in old.series == series && new.contains { Self.isSame(old.fit, $0.fit) } }
        put(new, insteadOf: Set(same.map(\.blend)), near: nil)
    }

    /// Adds lines fitted, which are what those before them were.
    /// - Parameter place: Of the one to select. Otherwise it is the strongest.
    private func put(_ new: [FittedLine], insteadOf blends: Set<UUID>, near place: Double?) {
        var new = new, old = lines.filter { blends.contains($0.blend) }
        for i in new.indices {
            if let k = old.firstIndex(where: { $0.identified != nil && Self.isSame($0.fit, new[i].fit) }) { new[i].identified = old.remove(at: k).identified }
        }
        func position(_ line: FittedLine) -> Double { line.fit?.center.value ?? line.range.lowerBound }
        lines = (lines.filter { $0.fit != nil && !blends.contains($0.blend) } + new).sorted { position($0) < position($1) }
        selectedLine = (place.map { place in new.min { abs(position($0) - place) < abs(position($1) - place) } } ?? new.max { abs($0.fit?.flux.value ?? 0) < abs($1.fit?.flux.value ?? 0) })?.id
    }

    private static func isSame(_ a: LineFit?, _ b: LineFit?) -> Bool {
        guard let a, let b else { return false }
        return abs(a.center.value - b.center.value) < min(a.fwhm.value, b.fwhm.value) / 2
    }

    /// One without a fit, if there is nothing to be seen.
    private func fitted(_ series: Int, _ range: ClosedRange<Double>, _ model: LineFit.Model) -> [FittedLine] {
        let its = plot.series[series], blend = UUID()
        let fits = LineFit.lines(x: its.x, y: its.y, error: its.error, range: range, model: model)
        return (fits.isEmpty ? [nil] : fits.map(Optional.some)).map { FittedLine(series: series, range: range, model: model, blend: blend, fit: $0) }
    }

    func select(_ line: FittedLine) {
        // Where nothing was found is of no use any more
        lines.removeAll { $0.fit == nil && $0.id != line.id }
        selectedLine = line.id
    }

    /// Removes the selected one with those fitted together with it, and goes to that next to them.
    func removeFit() {
        guard let selected, let i = lines.firstIndex(where: { $0.blend == selected.blend }) else { return }
        lines.removeAll { $0.blend == selected.blend }
        selectedLine = lines.isEmpty ? nil : lines[min(i, lines.count - 1)].id
    }

    func removeAllFits() {
        lines = []
        selectedLine = nil
    }

    var hasFit: Bool { !lines.isEmpty }

    // MARK: Search

    private(set) var isFindingLines = false
    /// How many were found last time. Nil until then.
    private(set) var foundCount: Int?

    /// Finds lines over the continuum, instead of those found before. Those fitted by hand stay.
    func findLines() async {
        guard !isFindingLines, plot.hasContinuum else { return }
        isFindingLines = true
        defer { isFindingLines = false }
        // For it to be seen what they are measured from
        options.continuum.isShown = true
        let plot = plot, continuum = options.continuum.options, search = options.lineSearch, shape = nextModel.shape
        let known = Dictionary(grouping: lines.filter { !$0.isFound && $0.fit != nil }, by: \.series).mapValues { $0.compactMap(\.fit) }
        let found = await Task.detached { plot.lines(over: continuum, known: known, shape: shape, search: search) }.value
        let new = found.flatMap { series, fits -> [FittedLine] in
            let blend = UUID(), model = LineFit.Model(shape: shape, count: fits.count)
            return fits.map { FittedLine(series: series, range: $0.range, model: model, blend: blend, fit: $0, isFound: true) }
        }
        // What they were told to be is kept
        put(new, insteadOf: Set(lines.filter(\.isFound).map(\.blend)), near: nil)
        foundCount = new.count
    }

    func removeFoundLines() {
        lines.removeAll(where: \.isFound)
        foundCount = nil
        if selectedIndex == nil { selectedLine = lines.first?.id }
    }

    var hasFoundLines: Bool { lines.contains(where: \.isFound) }

    // MARK: Redshift

    private(set) var isSuggesting = false

    /// What the lines tell about the redshift, nil until it is asked for or if they are not the same any more.
    var redshifts: [RedshiftSearch.Match]? { options.redshifts.flatMap { $0.centers == centers ? $0.matches : nil } }
    private var centers: [Double] { lines.compactMap { $0.fit?.center.value } }

    /// Finds the lines first, if there are none.
    func suggestRedshifts() async {
        guard !isSuggesting else { return }
        isSuggesting = true
        defer { isSuggesting = false }
        if centers.isEmpty { await findLines() }
        let plot = plot, fits = lines.compactMap(\.fit)
        let matches = await Task.detached { plot.redshifts(of: fits) }.value
        options.redshifts = (fits.map(\.center.value), matches)
    }

    /// With the motion of the Earth, if that is added to the others.
    func redshift(of match: RedshiftSearch.Match) -> LineFit.Value {
        let factor = 1 + motion / LineMarks.lightSpeed
        return factor == 1 ? match.redshift : LineFit.Value(value: (1 + match.redshift.value) * factor - 1, error: match.redshift.error * factor)
    }

    func choose(_ match: RedshiftSearch.Match) { marks.move(match.groups, by: redshift(of: match).value) }

    func isChosen(_ match: RedshiftSearch.Match) -> Bool { marks.redshift == redshift(of: match).value && match.groups.isSubset(of: marks.lines) }

    var fitDescription: String {
        guard selected != nil else { return "Drag over a line to fit it" }
        guard let fit else { return "No line found there" }
        let unit = plot.wavelengthUnit
        var parts = [Self.text(fit.center, unit), "FWHM " + Self.text(fit.fwhm, unit)]
        if unit != nil { parts[1] += String(format: ", %.4g km/s", fit.fwhm.value / fit.center.value * LineMarks.lightSpeed) }
        if let identity { parts.insert(identity.line.label + " " + Self.text(Self.velocity(identity.redshift), "km/s"), at: 1) }
        if plot.style == .line, let width = fit.equivalentWidth { parts.append("EW " + Self.text(width, unit)) }
        parts.append((plot.style == .line ? "flux " : "area ") + Self.text(fit.flux))
        if fit.together < model.count { parts.insert("only \(fit.together) of \(model.count) lines seen", at: 0) }
        return parts.joined(separator: "   ")
    }

    static func text(_ value: LineFit.Value, _ unit: String? = nil) -> String {
        // Two digits of the uncertainty
        let digits = value.error > 0 ? Int(floor(log10(value.error))) - 1 : -6
        if value.error == 0 { return String(format: "%.5g", value.value) + (unit.map { " " + $0 } ?? "") }
        let isPlain = (-8...0).contains(digits) && abs(value.value) < 1e7
        let numbers = isPlain ? String(format: "%.\(-digits)f ± %.\(-digits)f", value.value, value.error)
            : value.error > 0 && value.value != 0 ? String(format: "%.\(min(max(Int(floor(log10(abs(value.value)))) - digits, 1), 9))e ± %.1e", value.value, value.error)
            : String(format: "%.4g ± %.2g", value.value, value.error)
        return numbers + (unit.map { " " + $0 } ?? "")
    }

    /// The same in the inspector, with what there is no place for over the plot.
    var fitRows: [MeasuredRow] {
        guard let fitted = selected else { return [] }
        let unit = plot.wavelengthUnit
        func text(_ x: Double) -> String { String(format: "%.7g", x) }
        let range = MeasuredRow(title: "Range", value: "\(text(fitted.range.lowerBound)) – \(text(fitted.range.upperBound))" + (unit.map { " " + $0 } ?? ""), help: fitted.isFound ? "Of the points that it was fitted in" : "As selected to fit in")
        guard let fit else { return [MeasuredRow(title: "Profile", value: "no line found"), range] }
        var rows = [MeasuredRow(title: "Centre", value: Self.text(fit.center, unit))]
        if let unit, let (line, redshift) = identity {
            rows.insert(MeasuredRow(title: "Line", value: line.label, help: identified == nil ? "The closest one marked in the range" : "As chosen"), at: 0)
            if let rest = line.position(unit: unit, isVacuum: plot.isVacuum) { rows.insert(MeasuredRow(title: "At rest", value: text(rest) + " " + unit, help: plot.isVacuum || line.wavelength < 2000 ? "In vacuum" : "In air"), at: 1) }
            let note = line.isSky ? "" : motion != 0 ? ". With the motion of the Earth added" : earth?.state == .applied ? ". The header says that the motion of the Earth is corrected for" : ". The motion of the Earth is not corrected for"
            rows.append(MeasuredRow(title: "Redshift", value: Self.text(redshift), help: "From the wavelengths in vacuum" + note))
            rows.append(MeasuredRow(title: "Velocity, km/s", value: Self.text(Self.velocity(redshift)), help: "The redshift times the speed of light" + note))
            if let text = motionText { rows.append(MeasuredRow(title: "Barycentric corr.", value: text, help: motionHelp)) }
        }
        rows.append(MeasuredRow(title: "FWHM", value: Self.text(fit.fwhm, unit)))
        if unit != nil {
            let scale = LineMarks.lightSpeed / fit.center.value
            rows.append(MeasuredRow(title: "FWHM, km/s", value: Self.text(LineFit.Value(value: fit.fwhm.value * scale, error: fit.fwhm.error * scale)), help: "As a difference of velocities"))
        }
        if plot.style == .line, let width = fit.equivalentWidth { rows.append(MeasuredRow(title: "Equiv. width", value: Self.text(width, unit), help: "Positive in absorption")) }
        rows.append(MeasuredRow(title: plot.style == .line ? "Flux" : "Area", value: Self.text(fit.flux), help: "Of the line without the continuum, negative in absorption" + (unit.map { ". In the units of the plot by \($0)" } ?? "")))
        rows.append(MeasuredRow(title: "Height", value: Self.text(fit.amplitude), help: "Over the continuum, negative in absorption"))
        rows.append(MeasuredRow(title: "Continuum", value: Self.text(fit.continuum), help: "In the middle of the line"))
        rows.append(MeasuredRow(title: "Profile", value: fit.shape.rawValue.capitalized))
        if fit.together > 1 || model.count > 1 {
            rows.append(MeasuredRow(title: "Blend", value: (fit.together < model.count ? "only \(fit.together) of \(model.count) lines seen" : "of \(fit.together) lines") + (model.sharesWidth && fit.together > 1 ? ", one width" : ""),
                                    help: "Lines fitted together over the same continuum"))
        }
        rows.append(range)
        // Of a file with several of them
        if plot.series.filter({ !$0.isFlagged }).count > 1 { rows.append(MeasuredRow(title: "Spectrum", value: "\(fitted.series + 1)")) }
        return rows
    }

    /// The motion of the Earth, and what is done about it.
    private var motionText: String? {
        guard let earth else { return nil }
        if earth.state == .applied { return "corrected in the file" }
        guard let velocity = earth.velocity else { return earth.given.map { "\($0) in the header" } }
        return String(format: earth.hasPlace ? "%+.2f km/s" : "%+.1f km/s", velocity) + (motion == 0 ? ", not added" : ", added")
    }

    var motionHelp: String {
        guard let earth else { return "" }
        var parts: [String] = []
        if earth.velocity != nil {
            parts.append("Of the observer towards the object, around the barycentre of the Solar System, by the time and the position in the header")
            if !earth.isMiddle { parts.append("The time may not be of the middle of the exposure") }
            if !earth.hasPlace { parts.append("The place of the observatory is not known, so it is for the centre of the Earth, to half a km/s") }
        }
        if let given = earth.given { parts.append("The header has \(given)") }
        switch earth.state {
        case .applied: parts.append("The header says that the wavelengths are corrected already")
        case .absent: parts.append("The header says that the wavelengths are not corrected")
        case .unknown: parts.append("The header does not say whether the wavelengths are corrected already: check it before adding this")
        }
        return parts.joined(separator: ".\n")
    }

    /// How the spectra are moved apart.
    func shifts(isLogarithmic: Bool) -> [HDUReference: String] { composition(isLogarithmic: isLogarithmic).shifts }

    private static func points(of fits: [LineFit]) -> [Double] {
        guard let fit = fits.first else { return [] }
        let low = fit.range.lowerBound, high = fit.range.upperBound
        // The line itself may take a small part of the range
        let coarse = (0...300).map { (i: Int) -> Double in low + (high - low) * Double(i) / 300 }
        let fine = fits.flatMap { fit in (-100...100).map { (i: Int) -> Double in fit.center.value + fit.fwhm.value * Double(i) / 40 } }
        return (coarse + fine).filter(fit.range.contains).sorted()
    }

    func markedData(isLogarithmic: Bool) -> PlotData {
        let composition = composition(isLogarithmic: isLogarithmic)
        var data = composition.data
        // The lines fitted are of the time
        func model(_ line: (x: [Double], y: [Double]), opacity: Double) -> PlotData.Series {
            .init(x: line.x, y: line.y.map { $0 * composition.change.scale + composition.change.shift }, colour: .systemRed.withAlphaComponent(opacity), isReadable: false)
        }
        if isFolded, let curve {
            var folded = period.folded(data, curve, measured: data.series.indices.filter { !data.series[$0].isFlagged })
            if let line = period.foldedModel(curve) { folded.series.append(model(line, opacity: 1)) }
            return folded
        }
        // The lines are fitted with the trend
        if isFlat { return data }
        // Many transits together would hide the points
        if let line = plot.transit?.model { data.series.append(model(line, opacity: 0.6)) }
        if let trends {
            let all = [(trends.own, composition.change)] + (overplot?.others ?? []).map { (trends.others[$0.id] ?? [], composition.changes[$0.id] ?? (1, 0)) }
            for (trends, change) in all { data.addTrends(trends, change) }
        }
        let together = selected.map(blend) ?? []
        if let fit {
            let low = fit.range.lowerBound, high = fit.range.upperBound
            let fits = together.compactMap(\.fit), xs = Self.points(of: fits)
            let change = composition.change, first = data.series.count, series = together[0].series
            // Straight only if nothing is taken off
            let ends = composedContinuum == nil ? [low, high] : xs
            data.series.append(.init(x: xs, y: shown(xs.map { LineFit.value(of: fits, at: $0) }, at: xs, series: series, change), isReadable: false))
            data.series.append(.init(x: ends, y: shown(ends.map(fit.continuum), at: ends, series: series, change), isReadable: false))
            // Not to be taken for one of the others
            if !composition.added.isEmpty { (data.series[first].colour, data.series[first + 1].colour) = (.labelColor, .secondaryLabelColor) }
            // Each of them, the selected one being clearer
            for line in together where together.count > 1 {
                guard let its = line.fit else { continue }
                data.series.append(.init(x: xs, y: shown(xs.map(its.value), at: xs, series: series, change), colour: NSColor.systemOrange.withAlphaComponent(line.id == selectedLine ? 0.9 : 0.4), isReadable: false))
            }
        }
        // After it, for the colours of the selected one to be the same with them and without
        for line in lines where line.blend != together.first?.blend {
            let blend = blend(line), fits = blend.compactMap(\.fit)
            // Once for all of them
            guard blend.first?.id == line.id, !fits.isEmpty else { continue }
            let xs = Self.points(of: fits), change = composition.change
            data.series.append(.init(x: xs, y: shown(xs.map { LineFit.value(of: fits, at: $0) }, at: xs, series: line.series, change), colour: .secondaryLabelColor, isReadable: false))
        }
        if options.continuum.isShown {
            for (i, continuum) in continua.enumerated() {
                guard let continuum, let low = plot.series[i].x.lazy.filter(\.isFinite).min(), let high = plot.series[i].x.lazy.filter(\.isFinite).max() else { continue }
                // Even along the axis, and along its logarithm
                let xs = Set((0...1000).flatMap { i -> [Double] in
                    let part = Double(i) / 1000
                    return [low + (high - low) * part] + (low > 0 ? [low * pow(high / low, part)] : [])
                }).sorted()
                data.series.append(.init(x: xs, y: shown(xs.map(continuum.value), at: xs, series: i, composition.change), colour: .systemPurple, isReadable: false))
            }
        }
        if let unit = plot.wavelengthUnit { data.markers = marks.markers(unit: unit, isVacuum: plot.isVacuum, motion: motion) }
        return data
    }

    func readout(showsDates: Bool) -> String {
        // The same ones for both scales
        let added = (compositions.values.first ?? composition(isLogarithmic: false)).added
        if let hovered, hovered.series >= plot.series.count, hovered.series - plot.series.count < added.count {
            let (member, i) = added[hovered.series - plot.series.count]
            guard let series = member.plot?.series[i], hovered.index < series.x.count * (isFolded ? PeriodModel.copies : 1) else { return "" }
            return value(of: series, at: hovered.index % series.x.count, showsDates) + "   " + member.name
        }
        guard var hovered, hovered.series < plot.series.count, hovered.index < plot.series[hovered.series].x.count * (isFolded ? PeriodModel.copies : 1) else {
            return ([plot.kind] + plot.notes + (plot.typicalRange == nil ? [] : ["far values are out of the range"])).joined(separator: "   ")
        }
        let series = plot.series[hovered.series]
        // Each of them is there a few times when folded
        hovered = PlotPoint(series: hovered.series, index: hovered.index % series.x.count)
        var text = value(of: series, at: hovered.index, showsDates)
        if let band = series.band { text += "   " + (band.isEmpty ? "no band" : band) }
        if isFolded, let curve, let phase = period.phase(of: series.x[hovered.index], in: curve) { text += String(format: "   phase %.4f", phase) }
        if series.isFlagged { text += "   flagged" }
        if plot.series.count > 1, !plot.series.contains(where: { $0.isFlagged || $0.band != nil }) { text += "   spectrum \(hovered.series + 1)" }
        if !added.isEmpty, let own = overplot?.own { text += "   " + own.name }
        return text
    }

    /// As it is in the file, even if plotted normalised.
    private func value(of series: Plot.Series, at i: Int, _ showsDates: Bool) -> String {
        let y = series.y[i]
        let date = showsDates ? plot.dates.map { $0.text(series.x[i]) + "   " } : nil
        let text = (date ?? "") + String(format: "%.10g", series.x[i]) + (plot.wavelengthUnit.map { " " + $0 } ?? "") + "   = " + (y.isFinite ? String(format: "%.7g", y) : "undefined")
        guard let error = series.error?[i], error.isFinite else { return text }
        return text + String(format: " ± %.3g", error)
    }
}

struct SpectrumPane: View {
    @Bindable var viewer: ViewerModel
    @Bindable var model: SpectrumModel
    @AppStorage("periodogramHeight") private var periodogramHeight = 200.0
    @AppStorage("correlationHeight") private var correlationHeight = 200.0

    var body: some View {
        @Bindable var options = model.options
        let period = model.period
        let isLogarithmic = options.isLogarithmic, isFolded = model.isFolded, canFit = !isFolded && !model.isFlat
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                SwitchBar {
                    PlotOrDataPicker(viewer: viewer)
                    Picker("Tool", selection: $viewer.plotTool) {
                        ForEach([PlotTool.pan, .zoom, .fit], id: \.self) { Label($0.title, systemImage: $0.symbol).help($0.title) }
                    }
                    .pickerStyle(.segmented)
                    .labelStyle(.iconOnly)
                    .labelsHidden()
                    .fixedSize()
                    if model.hasLines {
                        LineButtons(marks: model.marks, isVacuum: model.plot.isVacuum)
                    }
                } switches: {
                    if model.plot.isLightCurve {
                        CurveMenu(viewer: viewer, model: model)
                        FoldToggle(model: period)
                        DetrendToggle(model: period)
                    }
                    Toggle("Overplot", isOn: $viewer.isOverplotting).disabled(viewer.group.isEmpty)
                        .help("Plot the others of the group too. They have filled circles in the list on the left: click them to change that")
                    if model.plot.dates != nil { DatesToggle(viewer: viewer).disabled(isFolded) }
                    Toggle("Grid", isOn: $viewer.showsPlotGrid)
                    Toggle("Log", isOn: $options.isLogarithmic)
                }
                if model.hasLines, model.marks.isShiftable { ShiftControls(marks: model.marks) }
                if let overplot = model.overplot { OverplotBar(viewer: viewer, overplot: overplot, shifts: model.shifts(isLogarithmic: isLogarithmic)) }
                if canFit, viewer.plotTool == .fit || model.hasFit { FitControls(model: model) }
            }
            .controlSize(.small)
            .padding(8)
            Divider()
            PlotPane(data: model.markedData(isLogarithmic: isLogarithmic).with(viewer.showsDates && !isFolded ? model.plot.dates : nil), zoom: isFolded ? period.foldedZoom : model.overplot == nil ? model.plotZoom : viewer.overplotZoom, isLogarithmic: isLogarithmic, showsGrid: viewer.showsPlotGrid,
                     tool: !canFit && viewer.plotTool == .fit ? .zoom : viewer.plotTool,
                     onSelect: { model.fit($0) }, onHover: { model.hovered = $0 }, onRange: model.overplot == nil || isFolded ? nil : { viewer.spread(over: $0) })
            Divider()
            HStack {
                SpectrumReadout(model: model, showsDates: viewer.showsDates)
                BandLegend(bands: model.bands)
            }
            .padding(.trailing, model.bands.isEmpty ? 0 : 8)
            if model.plot.isLightCurve, period.showsPlots, let curve = model.curve {
                PaneDivider(height: $periodogramHeight, range: 120...600)
                PeriodPane(viewer: viewer, model: period, curve: curve, xLabel: model.plot.xLabel, dates: model.plot.dates).frame(maxHeight: periodogramHeight)
            }
            if model.correlation.showsPlot, model.correlation.found != nil {
                PaneDivider(height: $correlationHeight, range: 120...600)
                CorrelationPane(viewer: viewer, spectrum: model).frame(maxHeight: correlationHeight)
            }
        }
        .onChange(of: model.measured) { viewer.updateLinesTable(of: model) }
    }
}

/// By itself, for moving the pointer not to update the plot.
private struct SpectrumReadout: View {
    let model: SpectrumModel
    let showsDates: Bool

    var body: some View {
        Text(model.readout(showsDates: showsDates))
            .textSelection(.enabled)
            .font(.callout.monospacedDigit())
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .frame(height: 24)
    }
}

/// The profile to fit, and what came out.
private struct FitControls: View {
    @Bindable var model: SpectrumModel

    var body: some View {
        HStack {
            Picker("Profile", selection: $model.model.shape) {
                ForEach(LineFit.Shape.allCases, id: \.self) { Text($0.rawValue.capitalized) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Picker("Lines", selection: $model.model.count) {
                ForEach(1...3, id: \.self) { Text("\($0)") }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .help("How many lines to fit together over the same continuum, if they are blended. There will be fewer if no more are seen")
            if model.model.count > 1 {
                Toggle("Same width", isOn: $model.model.sharesWidth).help("All the lines fitted together have the same FWHM")
            }
            Text(model.fitDescription)
                .textSelection(.enabled)
                .font(.callout.monospacedDigit())
                .lineLimit(1)
                .help(model.hasFit ? MeasuredRow.text(model.fitRows) + "\n\nThe equivalent width is positive in absorption" : model.fitDescription)
            Spacer(minLength: 0)
            if model.hasFit {
                Button { model.removeFit() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help(model.lines.count > 1 ? "Remove the line selected, with those fitted together with it" : "Remove the fit")
            }
        }
    }
}

extension ViewerModel {
    /// Shows a line fitted with some of what is around it.
    func zoom(to line: FittedLine, of model: SpectrumModel) {
        guard let fit = line.fit, !model.isFolded else { return }
        let xs = model.plot.series[line.series].x.filter(\.isFinite)
        guard let low = xs.min(), let high = xs.max(), low < high else { return }
        // Not closer than a few points
        let reach = max(5 * fit.fwhm.value, 10 * (high - low) / Double(xs.count)), center = fit.center.value
        (model.overplot == nil ? model.plotZoom : overplotZoom).show(max(center - reach, low)...min(center + reach, high))
    }

    /// Goes to the table of the lines fitted in the spectrum shown, which is made if there is none.
    func showLinesTable(of model: SpectrumModel) {
        if let file = model.options.linesTable, let document = Document.of(file) { return document.showWindows() }
        if let file = makeLinesTable(of: model) { select(file) }
    }

    /// Keeps it the same as the lines are, if it is open.
    func updateLinesTable(of model: SpectrumModel) {
        guard let document = model.options.linesTable.flatMap(Document.of) else { return }
        if model.measured.items.isEmpty { document.leave() } else { makeLinesTable(of: model) }
    }

    @discardableResult
    private func makeLinesTable(of model: SpectrumModel) -> OpenFile? {
        guard spectrum === model, let hdu = selected else { return nil }
        let measured = model.measured, isOne = current.hdus.filter(\.hasData).count < 2
        let name = (current.name as NSString).deletingPathExtension + (isOne ? "" : " \(current.name(of: hdu))") + " lines"
        return replace(model.options.linesTable, name: name, origin: TableOrigin(file: current, hdu: hdu.index, title: "Lines"), by: { try measured.table(name: name) }) { model.options.linesTable = $0 }
    }
}

/// The lines fitted, to choose one of them, and their mean velocity.
private struct FittedLineList: View {
    let viewer: ViewerModel
    let model: SpectrumModel

    var body: some View {
        // A long one scrolls by itself
        let list = VStack(alignment: .leading, spacing: 0) {
            ForEach(model.lines) { line in
                let identity = model.identity(of: line), isSelected = line.id == model.selectedLine
                Button { model.select(line) } label: {
                    HStack(spacing: 6) {
                        Text(identity?.line.label ?? "–").frame(width: 52, alignment: .leading)
                        Text(line.fit.map { SpectrumModel.text($0.center) } ?? "no line found")
                        Spacer(minLength: 0)
                        if let identity { Text(SpectrumModel.text(SpectrumModel.velocity(identity.redshift))).foregroundStyle(isSelected ? .primary : .secondary) }
                    }
                    .lineLimit(1)
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(isSelected ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .simultaneousGesture(TapGesture(count: 2).onEnded { viewer.zoom(to: line, of: model) })
                .accessibilityAction(named: "Zoom to Line") { viewer.zoom(to: line, of: model) }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .help("The lines fitted: what they are, their centres, and velocities in km/s. Click one to see the rest of it, or double-click it to zoom the plot on it")
        if model.lines.count > 12 { ScrollView { list }.frame(height: 200) } else { list }
        if let mean = model.mean {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                InspectorValue(title: "Mean, km/s", value: SpectrumModel.text(SpectrumModel.velocity(mean.redshift)))
                InspectorValue(title: "Mean redshift", value: SpectrumModel.text(mean.redshift))
            }
            .inspectorValues()
            .help("Of the \(mean.count) lines identified in this spectrum, but for those of the sky, weighted by their errors. If they differ by more than these, the error is larger accordingly")
        }
        Divider()
    }
}

/// The lines fitted, in the inspector.
struct LineFitView: View {
    let viewer: ViewerModel
    @Bindable var model: SpectrumModel

    var body: some View {
        MeasuredSection(title: model.lines.count > 1 ? "Line Fits" : "Line Fit", rows: model.fitRows, copied: model.lines.count > 1 ? model.measured.text : nil,
                        isExpanded: AppStorage(wrappedValue: true, "showsLineFit"), top: { if model.lines.count > 1 { FittedLineList(viewer: viewer, model: model) } }) {
            if model.fit != nil, model.hasLines {
                InspectorRow("Identify as") { lines }
                if model.canCorrectMotion {
                    @Bindable var options = model.options
                    Toggle("Correct for the Earth’s motion", isOn: $options.correctsMotion).help(model.motionHelp)
                }
            }
            HStack {
                if model.fit != nil, model.hasLines {
                    let identity = model.identity
                    Button("Shift Marks") { if let identity { model.marks.move(identity.line, by: identity.redshift.value) } }
                        .disabled(identity.map { $0.line.isSky || $0.redshift.value == model.marks.redshift } ?? true)
                        .help("Move all the lines marked by the redshift of this one")
                }
                Button("Table") { viewer.showLinesTable(of: model) }.disabled(model.measured.items.isEmpty)
                    .help("Show all the lines fitted as a table, which can be saved. It follows them while it is open")
                Spacer()
                Button("Clear") { model.removeFit() }.help(model.lines.count > 1 ? "Remove the line selected, with those fitted together with it" : "Remove the fit")
                if model.lines.count > 1 { Button("Clear All") { model.removeAllFits() }.help("Remove all the lines fitted") }
            }
        }
    }

    private static func title(_ line: SpectralLines.Line) -> String { line.label + "  " + String(format: "%.7g", line.wavelength) }

    private var lines: some View {
        Picker("Identify as", selection: $model.identified) {
            Text(model.closest.map { "Auto – " + Self.title($0) } ?? "Auto – none marked there").tag(SpectralLines.Line?.none)
            // Of the own sets, which may be long, only those shown
            ForEach(AppSettings.shared.lineGroups.filter { group in
                SpectralLines.all.contains { $0.name == group.name } || model.marks.lines.contains(group.name) || model.identified?.group == group.name
            }, id: \.name) { group in
                Section(group.name) { ForEach(group.all, id: \.self) { Text(Self.title($0)).tag(Optional($0)) } }
            }
        }
        .labelsHidden()
        .help("The closest of the lines marked in the range of the fit, unless chosen here")
    }
}

/// For images and tables that are spectra as well.
struct PlotOrDataPicker: View {
    @Bindable var viewer: ViewerModel

    var body: some View {
        if viewer.spectrum != nil, let hdu = viewer.selected, hdu.isImage || hdu.isTable {
            Picker("Show as", selection: $viewer.showsData) {
                Text("Plot").tag(false)
                Text(hdu.isTable ? "Table" : "Image").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        } else if viewer.hasPixels {
            Picker("Show as", selection: Binding { viewer.showsData } set: { if $0 { viewer.showsData = true } else { viewer.showPixels() } }) {
                Text("Images").tag(false)
                Text("Table").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
    }
}

/// Which column a light curve is of, and which points are left out by their flags. Only there if there is something to choose.
private struct CurveMenu: View {
    let viewer: ViewerModel
    let model: SpectrumModel

    private static let titles: [FlagLevel: String] = [.all: "Any Flag", .severe: "Severe Flags", .none: "None"]

    var body: some View {
        let columns = viewer.brightnessColumns, levels = viewer.flagLevels
        if !columns.isEmpty || !levels.isEmpty {
            Menu(columns.first { $0.key == model.plot.brightness }?.name ?? (columns.isEmpty ? "Flags" : "Brightness")) {
                if !columns.isEmpty {
                    Picker("Brightness", selection: Binding { model.plot.brightness ?? "" } set: { viewer.choose(brightness: $0) }) {
                        ForEach(columns, id: \.key) { Text(verbatim: $0.name).tag($0.key) }
                    }
                    .pickerStyle(.inline)
                }
                if !levels.isEmpty {
                    Picker("Leave Out Points With", selection: Binding { model.plot.flagLevel ?? .all } set: { viewer.choose(flags: $0) }) {
                        ForEach(levels, id: \.self) { Text(Self.titles[$0]!).tag($0) }
                    }
                    .pickerStyle(.inline)
                }
            }
            .fixedSize()
            .help("The column that the light curve is of, and the points left out by their quality flags, for all of its group. Detrended fluxes, as PDCSAP_FLUX, KSPSAP_FLUX and DET_FLUX of TESS, are without the changes of the instrument, but for stars that vary a lot they may lack a part of these variations too: SAP_FLUX is as measured. Severe flags are those of the mission that make a point useless, and that of low precision in the files of QLP; the others, as those of stray light, may be harmless for bright stars")
        }
    }
}
