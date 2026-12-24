import FITSKit
import SwiftUI

/// What dragging over the image does.
enum ImageTool: String, CaseIterable {
    case pan, line

    var title: String { self == .pan ? "Pan" : "Line Cut" }
    var symbol: String { self == .pan ? "hand.draw" : "line.diagonal" }
}

/// A line over an image, in pixels from its corner.
struct LineCut: Equatable {
    var from, to: CGPoint

    var length: Double { hypot(to.x - from.x, to.y - from.y) }
}

/// Values along a line, with the line as it was when they were read.
struct LineProfile {
    let line: LineCut
    let distances, values: [Double]

    func point(_ index: Int) -> CGPoint {
        let t = line.length > 0 ? distances[index] / line.length : 0
        return CGPoint(x: line.from.x + t * (line.to.x - line.from.x), y: line.from.y + t * (line.to.y - line.from.y))
    }
}

/// The plot under the image.
struct ProfilePane: View {
    @Bindable var model: ImageModel
    @AppStorage("logarithmicProfile") private var isLogarithmic = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(description)
                Spacer()
                Toggle("Log", isOn: $isLogarithmic)
                Button { model.line = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Remove the line")
            }
            .font(.callout.monospacedDigit())
            .lineLimit(1)
            .controlSize(.small)
            .padding(.horizontal, 8)
            .frame(height: 24)
            PlotPane(data: data, isLogarithmic: isLogarithmic) { model.marked = $0 }
        }
    }

    private var data: PlotData {
        PlotData(series: model.profile.map { [.init(x: $0.distances, y: $0.values)] } ?? [],
                 xLabel: "Distance, pixels", yLabel: model.unit ?? "Value")
    }

    /// The point under the pointer, or the line itself.
    private var description: String {
        if let profile = model.profile, let i = model.marked, i < profile.values.count {
            let at = profile.point(i), value = profile.values[i]
            // FITS has the centre of the first pixel at 1
            return String(format: "%.1f px   x %.1f  y %.1f", profile.distances[i], at.x + 0.5, at.y + 0.5)
                + "   = " + (value.isFinite ? String(format: "%.7g", value) : "undefined")
        }
        guard let line = model.line else { return "" }
        var text = String(format: "Length %.1f px", line.length)
        if let angle = model.sky?.separation(from: line.from, to: line.to) {
            text += angle < 1 / 60 ? String(format: ", %.2f″", angle * 3600)
                : angle < 1 ? String(format: ", %.2f′", angle * 60) : String(format: ", %.3f°", angle)
        }
        return text
    }
}
