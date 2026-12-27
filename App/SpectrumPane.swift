import FITSKit
import Observation
import SwiftUI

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
        var shifts: [HDUReference: String] = [:]
    }
    /// For the linear and for the logarithmic scale, made when needed.
    @ObservationIgnored private var compositions: [Bool: Composition] = [:]
    var hovered: PlotPoint?
    let marks: LineMarks
    let options: HDUOptions
    /// Of the line to fit, with the number of its series.
    private var fitted: (series: Int, range: ClosedRange<Double>)? {
        didSet { options.fitted = fitted }
    }
    private(set) var fit: LineFit?
    var shape = LineFit.Shape.gaussian {
        didSet {
            options.lineShape = shape
            refit()
        }
    }

    init(_ plot: Plot, marks: LineMarks, options: HDUOptions) {
        self.plot = plot
        self.options = options
        self.marks = marks
        // It may have been shown before
        let known = (options.fitted, options.lineShape, options.identified)
        (fitted, shape, identified) = known
        refit()
    }

    /// What the line fitted is, if told by hand. Otherwise it is the closest of those marked.
    var identified: SpectralLines.Line? {
        didSet { options.identified = identified }
    }

    var closest: SpectralLines.Line? {
        guard let fit, let unit = plot.wavelengthUnit else { return nil }
        return marks.closest(to: fit.center.value, in: fit.range, unit: unit, isVacuum: plot.isVacuum)
    }

    /// With the redshift that it has.
    var identity: (line: SpectralLines.Line, redshift: LineFit.Value)? {
        guard let fit, let unit = plot.wavelengthUnit, let line = identified ?? closest else { return nil }
        return line.redshift(at: fit.center, unit: unit, isVacuum: plot.isVacuum).map { (line, $0) }
    }

    /// In km/s, as that of the marks.
    private static func velocity(_ redshift: LineFit.Value) -> LineFit.Value { LineFit.Value(value: redshift.value * LineMarks.lightSpeed, error: redshift.error * LineMarks.lightSpeed) }

    /// Nil for the spectrum to be alone.
    func show(_ new: Overplot?) {
        compositions = [:]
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
        let overplot = overplot
        if let known = compositions[isLogarithmic] { return known }
        let new = compose(overplot, isLogarithmic: isLogarithmic)
        compositions[isLogarithmic] = new
        return new
    }

    private func compose(_ overplot: Overplot?, isLogarithmic: Bool) -> Composition {
        let others = overplot?.others ?? [], isNormalized = overplot?.isNormalized == true && !others.isEmpty
        let common = isNormalized ? Plot.commonRange([plot] + others.compactMap(\.plot)) : nil
        // From the top one to the bottom one
        let shown = others.isEmpty ? [] : overplot?.members.filter { $0.plot != nil } ?? []
        var changes = Dictionary(uniqueKeysWithValues: shown.map { ($0.id, isNormalized ? $0.plot!.normalization(over: common) : (scale: 1, shift: 0)) })
        var result = Composition(data: PlotData(series: [], xLabel: plot.xLabel, yLabel: plot.yLabel))
        if let overplot, overplot.isSpread, shown.count > 1 {
            let up = plot.invertedY ? -1.0 : 1.0
            let shifts = Spreading.shifts(shown.map { member in
                let trusted = member.plot!.series.filter { !$0.isFlagged }, change = changes[member.id]!
                return (trusted.flatMap(\.x), trusted.flatMap { $0.y.map { $0 * change.scale + change.shift } })
            }, over: overplot.range, isLogarithmic: isLogarithmic, isInverted: plot.invertedY)
            for (member, shift) in zip(shown, shifts) where shift != 0 {
                let change = changes[member.id]!, factor = isLogarithmic ? pow(10, up * shift) : 1, added = isLogarithmic ? 0 : up * shift
                changes[member.id] = (change.scale * factor, change.shift * factor + added)
                result.shifts[member.id] = isLogarithmic ? String(format: "× %.3g", factor) : String(format: added < 0 ? "− %.3g" : "+ %.3g", abs(added))
            }
        }
        result.change = overplot.flatMap { changes[$0.selected] } ?? (1, 0)

        var data = result.data
        data.series = plot.series.map { Self.series($0, of: plot, result.change) }
        data.yRange = typicalRange(plot, result.change)
        if !others.isEmpty, let own = overplot?.own {
            var ranges = [data.yRange ?? wholeRange(data.series)], isTypical = data.yRange != nil
            for i in data.series.indices { (data.series[i].name, data.series[i].colour) = (own.name, own.colour) }
            for member in others {
                guard let plot = member.plot, let change = changes[member.id] else { continue }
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

    var hasLines: Bool { plot.wavelengthUnit.map(LineMarks.canMark) ?? false }

    // MARK: Fit

    func fit(_ range: ClosedRange<Double>) {
        func count(_ i: Int) -> Int { plot.series[i].isFlagged ? 0 : plot.series[i].x.lazy.filter(range.contains).count }
        // Of several spectra it is the one under the pointer, if it is there at all
        let series = hovered.map(\.series).flatMap { $0 < plot.series.count && count($0) > 0 ? $0 : nil }
            ?? plot.series.indices.max { count($0) < count($1) }
        fitted = series.map { ($0, range) }
        // It is another line
        identified = nil
        refit()
    }

    func removeFit() {
        fitted = nil
        identified = nil
        fit = nil
    }

    private func refit() {
        fit = fitted.flatMap { series, range in
            let series = plot.series[series]
            return LineFit(x: series.x, y: series.y, error: series.error, range: range, shape: shape)
        }
    }

    var hasFit: Bool { fitted != nil }

    var fitDescription: String {
        guard fitted != nil else { return "Drag over a line to fit it" }
        guard let fit else { return "No line found there" }
        let unit = plot.wavelengthUnit
        var parts = [Self.text(fit.center, unit), "FWHM " + Self.text(fit.fwhm, unit)]
        if unit != nil { parts[1] += String(format: ", %.4g km/s", fit.fwhm.value / fit.center.value * LineMarks.lightSpeed) }
        if let identity { parts.insert(identity.line.label + " " + Self.text(Self.velocity(identity.redshift), "km/s"), at: 1) }
        if plot.style == .line, let width = fit.equivalentWidth { parts.append("EW " + Self.text(width, unit)) }
        parts.append((plot.style == .line ? "flux " : "area ") + Self.text(fit.flux))
        return parts.joined(separator: "   ")
    }

    private static func text(_ value: LineFit.Value, _ unit: String? = nil) -> String {
        // Two digits of the uncertainty
        let digits = value.error > 0 ? Int(floor(log10(value.error))) - 1 : -6
        let isPlain = (-8...0).contains(digits) && abs(value.value) < 1e7
        let numbers = isPlain ? String(format: "%.\(-digits)f ± %.\(-digits)f", value.value, value.error)
            : value.error > 0 && value.value != 0 ? String(format: "%.\(min(max(Int(floor(log10(abs(value.value)))) - digits, 1), 9))e ± %.1e", value.value, value.error)
            : String(format: "%.4g ± %.2g", value.value, value.error)
        return numbers + (unit.map { " " + $0 } ?? "")
    }

    /// The same in the inspector, with what there is no place for over the plot.
    var fitRows: [MeasuredRow] {
        guard let fitted else { return [] }
        let unit = plot.wavelengthUnit
        func text(_ x: Double) -> String { String(format: "%.7g", x) }
        let range = MeasuredRow(title: "Range", value: "\(text(fitted.range.lowerBound)) – \(text(fitted.range.upperBound))" + (unit.map { " " + $0 } ?? ""), help: "As selected to fit in")
        guard let fit else { return [MeasuredRow(title: "Profile", value: "no line found"), range] }
        var rows = [MeasuredRow(title: "Centre", value: Self.text(fit.center, unit))]
        if let unit, let (line, redshift) = identity {
            rows.insert(MeasuredRow(title: "Line", value: line.label, help: identified == nil ? "The closest one marked in the range" : "As chosen"), at: 0)
            if let rest = line.position(unit: unit, isVacuum: plot.isVacuum) { rows.insert(MeasuredRow(title: "At rest", value: text(rest) + " " + unit, help: plot.isVacuum || line.wavelength < 2000 ? "In vacuum" : "In air"), at: 1) }
            rows.append(MeasuredRow(title: "Redshift", value: Self.text(redshift), help: "From the wavelengths in vacuum. The motion of the Earth is not corrected for"))
            rows.append(MeasuredRow(title: "Velocity, km/s", value: Self.text(Self.velocity(redshift)), help: "The redshift times the speed of light. The motion of the Earth is not corrected for"))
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
        rows.append(range)
        // Of a file with several of them
        if plot.series.filter({ !$0.isFlagged }).count > 1 { rows.append(MeasuredRow(title: "Spectrum", value: "\(fitted.series + 1)")) }
        return rows
    }

    /// How the spectra are moved apart.
    func shifts(isLogarithmic: Bool) -> [HDUReference: String] { composition(isLogarithmic: isLogarithmic).shifts }

    func markedData(isLogarithmic: Bool) -> PlotData {
        let composition = composition(isLogarithmic: isLogarithmic)
        var data = composition.data
        if let fit {
            let low = fit.range.lowerBound, high = fit.range.upperBound
            // The line itself may take a small part of the range
            let coarse = (0...300).map { (i: Int) -> Double in low + (high - low) * Double(i) / 300 }
            let fine = (-100...100).map { (i: Int) -> Double in fit.center.value + fit.fwhm.value * Double(i) / 40 }
            let xs = (coarse + fine).filter(fit.range.contains).sorted()
            let change = composition.change, first = data.series.count
            data.series.append(.init(x: xs, y: xs.map { fit.value(at: $0) * change.scale + change.shift }, isReadable: false))
            data.series.append(.init(x: [low, high], y: [low, high].map { fit.continuum(at: $0) * change.scale + change.shift }, isReadable: false))
            // Not to be taken for one of the others
            if !composition.added.isEmpty { (data.series[first].colour, data.series[first + 1].colour) = (.labelColor, .secondaryLabelColor) }
        }
        if let unit = plot.wavelengthUnit { data.markers = marks.markers(unit: unit, isVacuum: plot.isVacuum) }
        return data
    }

    var readout: String {
        // The same ones for both scales
        let added = (compositions.values.first ?? composition(isLogarithmic: false)).added
        if let hovered, hovered.series >= plot.series.count, hovered.series - plot.series.count < added.count {
            let (member, i) = added[hovered.series - plot.series.count]
            guard let series = member.plot?.series[i], hovered.index < series.x.count else { return "" }
            return value(of: series, at: hovered.index) + "   " + member.name
        }
        guard let hovered, hovered.series < plot.series.count, hovered.index < plot.series[hovered.series].x.count else {
            return ([plot.kind] + plot.notes + (plot.typicalRange == nil ? [] : ["far values are out of the range"])).joined(separator: "   ")
        }
        let series = plot.series[hovered.series]
        var text = value(of: series, at: hovered.index)
        if series.isFlagged { text += "   flagged" }
        if plot.series.count > 1, !plot.series.contains(where: \.isFlagged) { text += "   spectrum \(hovered.series + 1)" }
        if !added.isEmpty, let own = overplot?.own { text += "   " + own.name }
        return text
    }

    /// As it is in the file, even if plotted normalised.
    private func value(of series: Plot.Series, at i: Int) -> String {
        let y = series.y[i]
        let text = String(format: "%.10g", series.x[i]) + (plot.wavelengthUnit.map { " " + $0 } ?? "") + "   = " + (y.isFinite ? String(format: "%.7g", y) : "undefined")
        guard let error = series.error?[i], error.isFinite else { return text }
        return text + String(format: " ± %.3g", error)
    }
}

struct SpectrumPane: View {
    @Bindable var viewer: ViewerModel
    @Bindable var model: SpectrumModel

    var body: some View {
        @Bindable var options = model.options
        let isLogarithmic = options.isLogarithmic
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                HStack {
                    PlotOrDataPicker(viewer: viewer)
                    Picker("Tool", selection: $viewer.plotTool) {
                        ForEach(PlotTool.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).help($0.title) }
                    }
                    .pickerStyle(.segmented)
                    .labelStyle(.iconOnly)
                    .labelsHidden()
                    .fixedSize()
                    if model.hasLines {
                        LineButtons(marks: model.marks, isVacuum: model.plot.isVacuum)
                    }
                    Spacer(minLength: 0)
                    Toggle("Overplot", isOn: $viewer.isOverplotting).disabled(viewer.group.isEmpty)
                        .help("Plot the others of the group too. They have filled circles in the list on the left: click them to change that")
                    Toggle("Grid", isOn: $viewer.showsPlotGrid)
                    Toggle("Log", isOn: $options.isLogarithmic)
                }
                if model.hasLines, model.marks.isShiftable { ShiftControls(marks: model.marks) }
                if let overplot = model.overplot { OverplotBar(viewer: viewer, overplot: overplot, shifts: model.shifts(isLogarithmic: isLogarithmic)) }
                if viewer.plotTool == .fit || model.hasFit { FitControls(model: model) }
            }
            .controlSize(.small)
            .padding(8)
            Divider()
            PlotPane(data: model.markedData(isLogarithmic: isLogarithmic), zoom: model.overplot == nil ? model.plotZoom : viewer.overplotZoom, isLogarithmic: isLogarithmic, showsGrid: viewer.showsPlotGrid, tool: viewer.plotTool,
                     onSelect: { model.fit($0) }, onHover: { model.hovered = $0 }, onRange: model.overplot == nil ? nil : { viewer.spread(over: $0) })
            Divider()
            SpectrumReadout(model: model)
        }
    }
}

/// By itself, for moving the pointer not to update the plot.
private struct SpectrumReadout: View {
    let model: SpectrumModel

    var body: some View {
        Text(model.readout)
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
            Picker("Profile", selection: $model.shape) {
                ForEach(LineFit.Shape.allCases, id: \.self) { Text($0.rawValue.capitalized) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Text(model.fitDescription)
                .textSelection(.enabled)
                .font(.callout.monospacedDigit())
                .lineLimit(1)
                .help(model.hasFit ? MeasuredRow.text(model.fitRows) + "\n\nThe equivalent width is positive in absorption" : model.fitDescription)
            Spacer(minLength: 0)
            if model.hasFit {
                Button { model.removeFit() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Remove the fit")
            }
        }
    }
}

/// The line fitted, in the inspector.
struct LineFitView: View {
    @Bindable var model: SpectrumModel

    var body: some View {
        MeasuredSection(title: "Line Fit", rows: model.fitRows, isExpanded: AppStorage(wrappedValue: true, "showsLineFit")) {
            if model.fit != nil, model.hasLines { InspectorRow("Identify as") { lines } }
            HStack {
                if model.fit != nil, model.hasLines {
                    let identity = model.identity
                    Button("Shift Marks") { if let identity { model.marks.move(identity.line, by: identity.redshift.value) } }
                        .disabled(identity.map { $0.line.isSky || $0.redshift.value == model.marks.redshift } ?? true)
                        .help("Move all the lines marked by the redshift of this one")
                }
                Spacer()
                Button("Clear") { model.removeFit() }.help("Remove the fit")
            }
        }
    }

    private static func title(_ line: SpectralLines.Line) -> String { line.label + "  " + String(format: "%.7g", line.wavelength) }

    private var lines: some View {
        Picker("Identify as", selection: $model.identified) {
            Text(model.closest.map { "Auto – " + Self.title($0) } ?? "Auto – none marked there").tag(SpectralLines.Line?.none)
            ForEach(AppSettings.shared.lineGroups, id: \.name) { group in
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
        }
    }
}
