import FITSKit
import SwiftUI

/// The wavelengths along a side of an image, for what is in sight of it.
struct WavelengthAxis: View {
    let model: ImageModel
    let axis: SpectralAxis
    let isVertical: Bool

    /// Across the axis.
    static let height = 34.0, width = 56.0

    var body: some View {
        Canvas { context, size in
            let length = isVertical ? size.height : size.width, count = Double(isVertical ? model.height : model.width)
            let low = isVertical ? model.sight.minY : model.sight.minX, extent = isVertical ? model.sight.height : model.sight.width
            guard length > 0, extent > 0 else { return }
            // Along the side of the view, from a position in the image
            func place(_ pixel: Double) -> CGFloat { (pixel - low) / extent * length }
            func point(_ along: CGFloat, _ across: CGFloat) -> CGPoint {
                isVertical ? CGPoint(x: size.width - across, y: size.height - along) : CGPoint(x: along, y: across)
            }
            let first = max(low, 0), last = min(low + extent, count)
            // FITS has the centre of the first pixel at 1
            let ends = [axis.value(pixel: first + 0.5), axis.value(pixel: last + 0.5)]
            guard first < last, ends.allSatisfy(\.isFinite), ends[0] != ends[1] else { return }

            let scale = PlotAxis(ends.min()!...ends.max()!)
            var lines = Path()
            lines.addLines([point(place(first), 0.5), point(place(last), 0.5)])
            for tick in scale.ticks(count: max(2, Int((place(last) - place(first)) / (isVertical ? 40 : 90)))) {
                let along = place(axis.pixel(value: tick.value) - 0.5)
                guard along.isFinite else { continue }
                lines.addLines([point(along, 0), point(along, 5)])
                let label = context.resolve(Text(tick.label).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary))
                let half = label.measure(in: size)
                // Those at the very ends would be cut
                guard along > (isVertical ? half.height : half.width) / 2, along < length - (isVertical ? half.height : half.width) / 2 else { continue }
                context.draw(label, at: point(along, 7), anchor: isVertical ? .trailing : .top)
            }
            context.stroke(lines, with: .color(.secondary), lineWidth: 0.75)

            let title = axis.title + (scale.exponent == 0 ? "" : " × 1e\(scale.exponent)")
            let text = Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            if isVertical {
                context.translateBy(x: 1, y: size.height / 2)
                context.rotate(by: .degrees(-90))
                context.draw(text, at: .zero, anchor: .top)
            } else {
                context.draw(text, at: CGPoint(x: size.width / 2, y: size.height - 1), anchor: .bottom)
            }
        }
        .frame(width: isVertical ? Self.width : nil, height: isVertical ? nil : Self.height)
        .accessibilityLabel(axis.title)
    }
}
