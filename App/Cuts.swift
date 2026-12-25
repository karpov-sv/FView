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
}

/// The plot under the image.
struct ProfilePane: View {
    @Bindable var viewer: ViewerModel
    let model: ImageModel
    @AppStorage("logarithmicProfile") private var isLogarithmic = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(description).textSelection(.enabled)
                    .help(model.cut?.aperture == nil ? description : description + "\n\nβ is that of the Moffat profile: the smaller, the stronger the wings")
                Spacer()
                if let line = model.cut?.line {
                    let width = Binding(get: { line.width }, set: { width in
                        var new = line
                        new.width = min(max(width, LineCut.widths.lowerBound), LineCut.widths.upperBound)
                        viewer.lineWidth = new.width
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
                Toggle("Log", isOn: $isLogarithmic)
                PlotWindowButton(isDetached: model.isPlotDetached) { viewer.togglePlotWindow(of: model) }
                Button { model.cut = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Close the plot")
            }
            .font(.callout.monospacedDigit())
            .lineLimit(1)
            .controlSize(.small)
            .padding(.horizontal, 8)
            .frame(height: 24)
            PlotPane(data: data, zoom: model.plotZoom, isLogarithmic: isLogarithmic) { model.marked = $0?.index }
        }
    }

    private var data: PlotData {
        var data = PlotData(series: [], xLabel: "Distance, pixels", yLabel: model.unit ?? "Value")
        switch model.profile {
        case .line(let line, let distances, let values):
            data.series = [.init(x: distances, y: values)]
            if let axis = model.spectral?.axis, let wavelengths = model.wavelengths(along: line, at: distances) {
                data.xLabel = axis.title
                data.series[0].x = wavelengths
                data.markers = model.markers(viewer.lineMarks)
            }
        case .radial(let aperture, let profile):
            data.xLabel = "Radius, pixels"
            data.xRange = 0...aperture.radius
            data.series = [.init(x: profile.radii, y: profile.values, style: .points), .init(x: profile.medianRadii, y: profile.medians, isReadable: false)]
            if let fit = profile.fit {
                let radii = (0...200).map { Double($0) / 200 * aperture.radius }
                data.series.append(.init(x: radii, y: radii.map(fit.value), isReadable: false))
            }
        case nil: break
        }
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
            var parts = [Self.text(profile.center, digits: 2)]
            if aperture.isCentering, !profile.isCentered { parts.append("no source found, centred as clicked") }
            if let fit = profile.fit {
                let scale = model.pixelScale(at: profile.center)
                parts.append(String(format: "FWHM %.2f px", fit.fwhm) + (scale.map { ", " + Self.text(angle: $0 * fit.fwhm) } ?? ""))
                parts.append(fit.beta.isFinite ? String(format: "β %.2f", fit.beta) : "Gaussian")
                parts.append(String(format: "peak %.4g", fit.amplitude))
                parts.append(String(format: "bkg %.4g", fit.background))
            } else {
                parts.append("no fit")
            }
            return parts.joined(separator: "   ")
        case nil: return ""
        }
    }

    /// FITS has the centre of the first pixel at 1.
    private static func text(_ position: CGPoint, digits: Int) -> String {
        String(format: "x %.\(digits)f  y %.\(digits)f", position.x + 0.5, position.y + 0.5)
    }

    private static func text(angle: Double) -> String {
        angle < 1 / 60 ? String(format: "%.2f″", angle * 3600) : angle < 1 ? String(format: "%.2f′", angle * 60) : String(format: "%.3f°", angle)
    }
}
