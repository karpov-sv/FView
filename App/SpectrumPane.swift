import FITSKit
import Observation
import SwiftUI

/// A spectrum or a light curve, and what is marked on it.
@MainActor @Observable
final class SpectrumModel {
    enum Shift: String, CaseIterable { case velocity, redshift }

    static let lightSpeed = 299_792.458

    let plot: Plot
    private let data: PlotData
    var hovered: PlotPoint?
    /// Names of the groups of lines shown.
    var lines: Set<String> = []
    var redshift = 0.0
    var shift = Shift.velocity
    /// Of the line to fit, with the number of its series.
    private var fitted: (series: Int, range: ClosedRange<Double>)?
    private(set) var fit: LineFit?
    var shape = LineFit.Shape.gaussian {
        didSet { refit() }
    }

    init(_ plot: Plot) {
        self.plot = plot
        var data = PlotData(series: plot.series.map { series in
            PlotData.Series(x: series.x, y: series.y, style: plot.style == .line ? .line : plot.style == .steps ? .steps : .points,
                            error: plot.style == .line ? series.error : nil, isFlagged: series.isFlagged)
        }, xLabel: plot.xLabel, yLabel: plot.yLabel)
        data.yRange = plot.typicalRange
        data.isInverted = plot.invertedY
        if plot.style == .points {
            let xs = plot.series.lazy.flatMap(\.x)
            if let low = xs.min(), let high = xs.max(), low < high {
                // For the points at the ends not to be on the frame
                data.xRange = (low - (high - low) * 0.02)...(high + (high - low) * 0.02)
            }
        }
        self.data = data
    }

    var hasLines: Bool { plot.wavelengthUnit.flatMap { SpectralLines.all[0].positions(unit: $0, isVacuum: false, redshift: 0) } != nil }
    /// Whether there are lines that move with the object.
    var isShiftable: Bool { AppSettings.shared.lineGroups.contains { lines.contains($0.name) && !$0.isSky } }

    var showsAllLines: Bool {
        get { AppSettings.shared.lineGroups.allSatisfy { lines.contains($0.name) } }
        set { lines = newValue ? Set(AppSettings.shared.lineGroups.map(\.name)) : [] }
    }

    // MARK: Fit

    func fit(_ range: ClosedRange<Double>) {
        func count(_ i: Int) -> Int { plot.series[i].isFlagged ? 0 : plot.series[i].x.lazy.filter(range.contains).count }
        // Of several spectra it is the one under the pointer, if it is there at all
        let series = hovered.map(\.series).flatMap { $0 < plot.series.count && count($0) > 0 ? $0 : nil }
            ?? plot.series.indices.max { count($0) < count($1) }
        fitted = series.map { ($0, range) }
        refit()
    }

    func removeFit() {
        fitted = nil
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
        func text(_ value: LineFit.Value, unit: String?) -> String {
            // Two digits of the uncertainty
            let digits = value.error > 0 ? Int(floor(log10(value.error))) - 1 : -6
            let isPlain = (-8...0).contains(digits) && abs(value.value) < 1e7
            let numbers = isPlain ? String(format: "%.\(-digits)f ± %.\(-digits)f", value.value, value.error)
                : String(format: "%.4g ± %.2g", value.value, value.error)
            return numbers + (unit.map { " " + $0 } ?? "")
        }
        let unit = plot.wavelengthUnit
        var parts = [text(fit.center, unit: unit), "FWHM " + text(fit.fwhm, unit: unit)]
        if unit != nil { parts[1] += String(format: ", %.4g km/s", fit.fwhm.value / fit.center.value * Self.lightSpeed) }
        if plot.style == .line, let width = fit.equivalentWidth { parts.append("EW " + text(width, unit: unit)) }
        parts.append((plot.style == .line ? "flux " : "area ") + text(fit.flux, unit: nil))
        return parts.joined(separator: "   ")
    }

    var markedData: PlotData {
        var data = data
        if let fit {
            let low = fit.range.lowerBound, high = fit.range.upperBound
            // The line itself may take a small part of the range
            let coarse = (0...300).map { (i: Int) -> Double in low + (high - low) * Double(i) / 300 }
            let fine = (-100...100).map { (i: Int) -> Double in fit.center.value + fit.fwhm.value * Double(i) / 40 }
            let xs = (coarse + fine).filter(fit.range.contains).sorted()
            data.series.append(.init(x: xs, y: xs.map(fit.value), isReadable: false))
            data.series.append(.init(x: [low, high], y: [low, high].map(fit.continuum), isReadable: false))
        }
        if let unit = plot.wavelengthUnit {
            data.markers = AppSettings.shared.lineGroups.filter { lines.contains($0.name) }.flatMap { group in
                (group.positions(unit: unit, isVacuum: plot.isVacuum, redshift: redshift) ?? []).map {
                    PlotData.Marker(x: $0.position, label: $0.label, isDimmed: group.isSky)
                }
            }
        }
        return data
    }

    var readout: String {
        guard let hovered, hovered.series < plot.series.count, hovered.index < plot.series[hovered.series].x.count else {
            return ([plot.kind] + plot.notes + (data.yRange == nil ? [] : ["far values are out of the range"])).joined(separator: "   ")
        }
        let series = plot.series[hovered.series], x = series.x[hovered.index], y = series.y[hovered.index]
        var text = String(format: "%.10g", x) + (plot.wavelengthUnit.map { " " + $0 } ?? "")
            + "   = " + (y.isFinite ? String(format: "%.7g", y) : "undefined")
        if let error = series.error?[hovered.index], error.isFinite { text += String(format: " ± %.3g", error) }
        if series.isFlagged { text += "   flagged" }
        if plot.series.count > 1, !plot.series.contains(where: \.isFlagged) { text += "   spectrum \(hovered.series + 1)" }
        return text
    }
}

struct SpectrumPane: View {
    @Bindable var viewer: ViewerModel
    @Bindable var model: SpectrumModel
    @AppStorage("logarithmicSpectrum") private var isLogarithmic = false
    @AppStorage("showsPlotGrid") private var showsGrid = true

    var body: some View {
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
                        Text("Lines")
                        Toggle("All", isOn: $model.showsAllLines).toggleStyle(.button)
                        ForEach(AppSettings.shared.lineGroups, id: \.name) { group in
                            Toggle(group.name, isOn: Binding(get: { model.lines.contains(group.name) }, set: { isOn in
                                if isOn { model.lines.insert(group.name) } else { model.lines.remove(group.name) }
                            }))
                            .toggleStyle(.button)
                        }
                        .help("Laboratory wavelengths in \(model.plot.isVacuum ? "vacuum" : "air")")
                    }
                    Spacer(minLength: 0)
                    Toggle("Grid", isOn: $showsGrid)
                    Toggle("Log", isOn: $isLogarithmic)
                }
                if model.isShiftable { ShiftControls(model: model) }
                if viewer.plotTool == .fit || model.hasFit { FitControls(model: model) }
            }
            .controlSize(.small)
            .padding(8)
            Divider()
            PlotPane(data: model.markedData, isLogarithmic: isLogarithmic, showsGrid: showsGrid, tool: viewer.plotTool,
                     onSelect: { model.fit($0) }, onHover: { model.hovered = $0 })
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
                .help(model.fitDescription + "\n\nThe equivalent width is positive in absorption")
            Spacer(minLength: 0)
            if model.hasFit {
                Button { model.removeFit() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Remove the fit")
            }
        }
    }
}

/// Moves the lines of the object, by a velocity or by a redshift.
private struct ShiftControls: View {
    @Bindable var model: SpectrumModel

    var body: some View {
        HStack {
            Picker("Shift", selection: $model.shift) {
                Text("Velocity").tag(SpectrumModel.Shift.velocity)
                Text("Redshift").tag(SpectrumModel.Shift.redshift)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if model.shift == .velocity {
                let velocity = Binding(get: { model.redshift * SpectrumModel.lightSpeed }, set: { model.redshift = $0 / SpectrumModel.lightSpeed })
                Slider(value: Binding(get: { min(max(velocity.wrappedValue, -3000), 3000) }, set: { velocity.wrappedValue = $0 }), in: -3000...3000)
                TextField("Velocity", value: velocity, format: .number.precision(.fractionLength(0)).grouping(.never))
                    .labelsHidden().frame(width: 70)
                Stepper("Velocity", value: velocity, step: 10).labelsHidden()
                Text("km/s")
            } else {
                // The square root makes room for small redshifts
                Slider(value: Binding(get: { max(model.redshift, 0).squareRoot() }, set: { model.redshift = $0 * $0 }), in: 0...(7.0.squareRoot()))
                TextField("Redshift", value: $model.redshift, format: DecimalStyle(digits: 6))
                    .labelsHidden().frame(width: 70)
                Stepper("Redshift", value: $model.redshift, step: 0.0005).labelsHidden()
            }
            Button("Reset") { model.redshift = 0 }.disabled(model.redshift == 0)
        }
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
