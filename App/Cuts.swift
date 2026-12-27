import FITSKit
import SwiftUI

/// What dragging over the image does.
enum ImageTool: String, CaseIterable {
    case pan, zoom, line, radial

    var title: String {
        switch self {
        case .pan: return "Pan"
        case .zoom: return "Zoom"
        case .line: return "Line Cut"
        case .radial: return "Radial Profile"
        }
    }

    var symbol: String {
        switch self {
        case .pan: return "hand.draw"
        case .zoom: return "plus.magnifyingglass"
        case .line: return "line.diagonal"
        case .radial: return "scope"
        }
    }
}

/// A line over an image, in pixels from its corner.
struct LineCut: Equatable {
    static let widths = 1...501

    var from, to: CGPoint
    /// Of the band to average over, in pixels.
    var width = 1

    var length: Double { hypot(to.x - from.x, to.y - from.y) }
}

/// A circle to have a radial profile in.
struct Aperture: Equatable {
    static let radii = 2.0...500.0

    /// As pointed at, and not as centred on the source.
    var center: CGPoint
    var radius: Double
    var isCentering: Bool
    /// How far from the centre the source may be.
    var reach: Double
}

/// What the values under the image are taken along: there is one at a time.
enum Cut: Equatable {
    case line(LineCut), radial(Aperture)

    var line: LineCut? { if case .line(let line) = self { return line } else { return nil } }
    var aperture: Aperture? { if case .radial(let aperture) = self { return aperture } else { return nil } }
}

/// The values, with the cut as it was when they were read.
enum CutProfile {
    case line(LineCut, distances: [Double], values: [Double])
    case radial(Aperture, RadialProfile)

    /// Where a point of the plot is in the image, and its value.
    func point(_ index: Int) -> (position: CGPoint, distance: Double, value: Double)? {
        switch self {
        case .line(let line, let distances, let values):
            guard index < values.count else { return nil }
            let t = line.length > 0 ? distances[index] / line.length : 0
            return (CGPoint(x: line.from.x + t * (line.to.x - line.from.x), y: line.from.y + t * (line.to.y - line.from.y)),
                    distances[index], values[index])
        case .radial(_, let profile):
            guard index < profile.values.count else { return nil }
            return (profile.pixels[index], profile.radii[index], profile.values[index])
        }
    }

    /// What to add to the values, and to multiply them by then: for the median to be 1, or a source to go from 0 to 1.
    var normalization: (scale: Double, shift: Double) {
        switch self {
        case .line(_, _, let values):
            let sorted = values.filter(\.isFinite).sorted()
            guard !sorted.isEmpty, sorted[sorted.count / 2] != 0 else { return (1, 0) }
            return (1 / abs(sorted[sorted.count / 2]), 0)
        case .radial(_, let profile):
            if let fit = profile.fit, fit.amplitude != 0 { return (1 / fit.amplitude, -fit.background) }
            let known = profile.medians.filter(\.isFinite)
            guard let low = known.min(), let high = known.max(), low < high else { return (1, 0) }
            return (1 / (high - low), -low)
        }
    }
}

/// The plot under the image.
struct ProfilePane: View {
    @Bindable var viewer: ViewerModel
    let model: ImageModel

    var body: some View {
        @Bindable var options = model.options
        VStack(spacing: 0) {
            HStack {
                Text(description).textSelection(.enabled)
                    .help(model.cut?.aperture == nil ? description : CircleView.text(model.circleRows))
                Spacer()
                if let line = model.cut?.line {
                    let width = Binding(get: { line.width }, set: { width in
                        var new = line
                        new.width = min(max(width, LineCut.widths.lowerBound), LineCut.widths.upperBound)
                        options.lineWidth = new.width
                        model.cut = .line(new)
                    })
                    Text("Width")
                    TextField("Width", value: width, format: .number).labelsHidden().frame(width: 40)
                    Stepper("Width", value: width, in: LineCut.widths).labelsHidden()
                        .help("Average over a band this many pixels wide")
                }
                if let aperture = model.cut?.aperture {
                    Toggle("Centre on source", isOn: Binding(get: { aperture.isCentering }, set: { isOn in
                        viewer.isCentering = isOn
                        var new = aperture
                        new.isCentering = isOn
                        model.cut = .radial(new)
                    }))
                    .help("Option-click the image to take a single point as it is")
                }
                if viewer.isTiledTogether, !model.isPlotDetached {
                    Toggle("Overplot", isOn: $viewer.isOverplottingProfiles)
                        .help("Plot the profiles of the other images side by side too, at the same place. Their colours are by the names of the images")
                    if viewer.isOverplottingProfiles {
                        Toggle("Normalise", isOn: $viewer.isNormalizingProfiles)
                            .help(model.cut?.aperture == nil ? "Divide each one by its median" : "Subtract the background of each one, and divide it by its peak")
                    }
                }
                Toggle("Log", isOn: $options.isProfileLogarithmic)
                Toggle("Grid", isOn: $viewer.showsPlotGrid)
                PlotWindowButton(isDetached: model.isPlotDetached) { viewer.togglePlotWindow(of: model) }
                Button { viewer.removeCut(of: model) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help(model.cut?.aperture == nil ? "Remove the line and its plot" : "Remove the circle and its plot. To hide only the plot, use Plot in the inspector")
            }
            .font(.callout.monospacedDigit())
            .lineLimit(1)
            .controlSize(.small)
            .padding(.horizontal, 8)
            .frame(height: 24)
            PlotPane(data: data, zoom: model.plotZoom, isLogarithmic: options.isProfileLogarithmic, showsGrid: viewer.showsPlotGrid) { model.marked = $0?.index }
        }
        // The one shown is measured by its pane, and this may be the window of another
        .task(id: viewer.image === model ? nil : model.measured) { if viewer.image !== model { await model.measure() } }
    }

    private var data: PlotData {
        let shown = viewer.overplotted, isTogether = shown.count > 1 && shown.contains { $0.model === model }
        let isNormalized = isTogether && viewer.isNormalizingProfiles, own = isTogether ? shown.first { $0.model === model }?.colour : nil
        var data = PlotData(series: [], xLabel: "Distance, pixels", yLabel: isNormalized ? "Relative" : model.unit ?? "Value")
        guard let profile = model.profile else { return data }
        let change = isNormalized ? profile.normalization : (1, 0)
        func changed(_ values: [Double], _ change: (scale: Double, shift: Double)) -> [Double] { isNormalized ? values.map { ($0 + change.shift) * change.scale } : values }
        switch profile {
        case .line(let line, let distances, let values):
            data.series = [.init(x: distances, y: changed(values, change), colour: own)]
            if let axis = model.spectral?.axis, let wavelengths = model.wavelengths(along: line, at: distances) {
                data.xLabel = axis.title
                data.series[0].x = wavelengths
                data.markers = model.markers(viewer.lineMarks)
            }
        case .radial(let aperture, let profile):
            data.xLabel = "Radius, pixels"
            data.xRange = 0...aperture.radius
            data.series = [.init(x: profile.radii, y: changed(profile.values, change), style: .points, colour: own?.withAlphaComponent(0.5))]
            // Half of the width is where the profile is at a half of its height
            if let fit = profile.fit { data.markers.append(.init(x: fit.fwhm / 2, label: "FWHM / 2", isDimmed: true)) }
            if model.measured != nil, let light = model.light { data.markers.append(.init(x: light.radius, label: "Aperture")) }
            // Of several images, each has a single line
            if own == nil || profile.fit == nil { data.series.append(.init(x: profile.medianRadii, y: changed(profile.medians, change), colour: own, isReadable: false)) }
            if let fit = profile.fit {
                let radii = (0...200).map { Double($0) / 200 * aperture.radius }
                data.series.append(.init(x: radii, y: changed(radii.map(fit.value), change), colour: own, isReadable: false))
            }
        }
        guard isTogether else { return data }
        data.series[0].name = shown.first { $0.model === model }?.name
        for (name, colour, other) in shown where other !== model {
            guard let its = other.sharedProfile else { continue }
            let change = isNormalized ? its.normalization : (1, 0)
            // Along the same way, in the pixels of the selected one
            switch (profile, its) {
            case (.line(let line, _, _), .line(let itsLine, let distances, let values)):
                guard itsLine.length > 0 else { continue }
                var x = distances.map { $0 / itsLine.length * line.length }
                if model.spectral != nil, let wavelengths = model.wavelengths(along: line, at: x) {
                    let isSame = other.spectral?.axis.wavelengthUnit != nil && other.spectral?.axis.wavelengthUnit == model.spectral?.axis.wavelengthUnit
                    x = isSame ? other.wavelengths(along: itsLine, at: distances) ?? wavelengths : wavelengths
                }
                data.series.append(.init(x: x, y: changed(values, change), colour: colour.withAlphaComponent(0.75), name: name, isBehind: true, isReadable: false))
            case (.radial, .radial(let aperture, let profile)):
                let size = viewer.layout(of: other).pixelSize / viewer.layout(of: model).pixelSize
                data.series.append(.init(x: profile.medianRadii.map { $0 * size }, y: changed(profile.medians, change), style: profile.fit == nil ? .line : .points,
                                         colour: colour, name: name, isReadable: false))
                if let fit = profile.fit {
                    let radii = (0...200).map { Double($0) / 200 * aperture.radius }
                    data.series.append(.init(x: radii.map { $0 * size }, y: changed(radii.map(fit.value), change), colour: colour, name: name + " fit", isReadable: false))
                }
            default: continue
            }
        }
        data.legend = shown.map { ($0.name, $0.colour) }
        return data
    }

    /// The point under the pointer, or the results.
    private var description: String {
        if let i = model.marked, let point = model.profile?.point(i) {
            var wavelength = ""
            if case .line(let line, _, _)? = model.profile, let value = model.wavelengths(along: line, at: [point.distance])?.first {
                wavelength = String(format: "   %.7g", value) + (model.spectral?.axis.unitName.map { " " + $0 } ?? "")
            }
            return String(format: "%.1f px   ", point.distance) + Self.text(point.position, digits: 1) + wavelength
                + "   = " + (point.value.isFinite ? String(format: "%.7g", point.value) : "undefined")
        }
        switch model.profile {
        case .line(let line, _, _):
            return String(format: "Length %.1f px", line.length)
                + (model.sky?.separation(from: line.from, to: line.to).map { ", " + Self.text(angle: $0) } ?? "")
        case .radial(let aperture, let profile):
            // Only what matters most, the rest being in the inspector
            var parts: [String] = []
            if aperture.isCentering, !profile.isCentered { parts.append("no source found, centred as clicked") }
            if let fit = profile.fit {
                parts.append(String(format: "FWHM %.2f px", fit.fwhm) + (model.pixelScale(at: profile.center).map { ", " + Self.text(angle: $0 * fit.fwhm) } ?? ""))
            } else {
                parts.append("no fit")
            }
            if let magnitude = model.magnitude, model.measured != nil { parts.append(magnitude) }
            return parts.joined(separator: "   ")
        case nil: return ""
        }
    }

    /// FITS has the centre of the first pixel at 1.
    fileprivate static func text(_ position: CGPoint, digits: Int) -> String {
        String(format: "x %.\(digits)f  y %.\(digits)f", position.x + 0.5, position.y + 0.5)
    }

    static func text(angle: Double) -> String {
        angle < 1 / 60 ? String(format: "%.2f″", angle * 3600) : angle < 1 ? String(format: "%.2f′", angle * 60) : String(format: "%.3f°", angle)
    }
}

extension ImageModel {
    struct CircleRow {
        let title, value: String
        var help = ""
    }

    /// With two digits of the error at least, and all those before the point.
    private static func text(_ value: Double, error: Double) -> String {
        guard error > 0 else { return String(format: "%.6g", value) }
        let digits = min(max(1 - Int(log10(error).rounded(.down)), 0), 12)
        return String(format: "%.\(digits)f ± %.\(digits)f", value, error)
    }

    /// What is measured in the circle over it.
    var circleRows: [CircleRow] {
        guard case .radial(let aperture, let profile)? = profile else { return [] }
        let center = profile.center
        var rows = [CircleRow(title: "Centre", value: ProfilePane.text(center, digits: 2), help: aperture.isCentering && profile.isCentered ? "Of the source" : "As clicked")]
        if let text = sky?.text(x: center.x + 0.5, y: center.y + 0.5) { rows.append(CircleRow(title: "Sky", value: text)) }
        rows.append(CircleRow(title: "Radius", value: String(format: "%.4g px", aperture.radius)))
        if let fit = profile.fit {
            rows.append(CircleRow(title: "FWHM", value: String(format: "%.2f px", fit.fwhm) + (pixelScale(at: center).map { ", " + ProfilePane.text(angle: $0 * fit.fwhm) } ?? "")))
            rows.append(CircleRow(title: "Profile", value: fit.beta.isFinite ? String(format: "Moffat, β %.2f", fit.beta) : "Gaussian", help: "β is that of the Moffat profile: the smaller, the stronger the wings"))
            rows.append(CircleRow(title: "Peak", value: String(format: "%.5g", fit.amplitude), help: "Of the fit, over the background"))
            rows.append(CircleRow(title: "Background", value: String(format: "%.5g", fit.background)))
        } else {
            rows.append(CircleRow(title: "Profile", value: aperture.isCentering && !profile.isCentered ? "no source found" : "no fit"))
        }
        if measured != nil, let light {
            rows.append(CircleRow(title: "Aperture", value: text(length: light.radius, at: center), help: "Radius of the circle that the flux is measured in. It is that of the calibration, and not of the circle shown"))
            rows.append(CircleRow(title: "Flux", value: Self.text(light.photometry.flux, error: light.photometry.error),
                                  help: "In the aperture, without the background around"))
            if let magnitude { rows.append(CircleRow(title: "Magnitude", value: magnitude, help: "Of this flux, by the calibration without its colour term")) }
        }
        return rows
    }
}

/// What is in the circle over the image, in the inspector.
struct CircleView: View {
    let viewer: ViewerModel
    let model: ImageModel
    @AppStorage("showsCircle") private var isExpanded = true

    static func text(_ rows: [ImageModel.CircleRow]) -> String { rows.map { "\($0.title)\t\($0.value)" }.joined(separator: "\n") }

    var body: some View {
        let rows = model.circleRows
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                    ForEach(rows, id: \.title) { InspectorValue(title: $0.title, value: $0.value).help($0.help) }
                }
                .inspectorValues()
                HStack {
                    Toggle("Plot", isOn: Binding(get: { viewer.isSeen(.profile, of: model) }, set: { viewer.showCirclePlot($0, of: model) })).toggleStyle(.button)
                        .help("Show the radial profile. The circle and what is measured in it stay without it")
                    Spacer()
                    Button("Clear") { viewer.removeCut(of: model) }.help("Remove the circle and its plot")
                }
            }
            .inspectorControls()
        } label: {
            HStack {
                Text("Circle").font(.headline)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.text(rows), forType: .string)
                } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .help("Copy all of it")
                    .accessibilityLabel("Copy")
            }
        }
        .padding(8)
    }
}
