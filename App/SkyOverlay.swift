import AppKit
import FITSKit

/// Lines of the coordinates on the sky over an image, and where north and east are.
final class SkyOverlay: NSView {
    private var sky: SkyCoordinates?
    private var showsGrid = false, showsCompass = false
    /// Of the strip at the top of the view that something else is over.
    var covered: CGFloat = 0 {
        didSet { if covered != oldValue { needsDisplay = true } }
    }
    /// Of the image in the view.
    private var outline: [CGPoint] = []
    private var position: (CGPoint) -> (longitude: Double, latitude: Double)? = { _ in nil }

    private static let colour = NSColor(srgbRed: 0.45, green: 0.8, blue: 1, alpha: 1)

    /// - Parameter position: On the sky, of a point of the view.
    func update(_ sky: SkyCoordinates?, showsGrid: Bool, showsCompass: Bool, outline: [CGPoint],
                position: @escaping (CGPoint) -> (longitude: Double, latitude: Double)?) {
        isHidden = sky == nil || !showsGrid && !showsCompass
        (self.sky, self.showsGrid, self.showsCompass, self.outline, self.position) = (sky, showsGrid, showsCompass, outline, position)
        if !isHidden { needsDisplay = true }
    }

    /// The image under it takes all the clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // The grid is found here, and not when the image moves, for that to be done once for a frame
    override func draw(_ dirtyRect: NSRect) {
        if let context = NSGraphicsContext.current?.cgContext { draw(in: context) }
    }

    /// The context is to be the current one, for the text.
    func draw(in context: CGContext) {
        guard !isHidden, let sky else { return }
        let outline = Self.clip(outline, to: bounds), xs = outline.map(\.x), ys = outline.map(\.y)
        guard outline.count > 2 else { return }
        let area = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        context.saveGState()
        var taken: [CGRect] = []
        if showsCompass { drawCompass(area, context, &taken) }
        if showsGrid { drawGrid(sky, outline, area, context, &taken) }
        context.restoreGState()
    }

    /// The part of a figure inside of a rectangle.
    private static func clip(_ figure: [CGPoint], to rect: CGRect) -> [CGPoint] {
        let sides: [(CGPoint) -> CGFloat] = [{ $0.x - rect.minX }, { rect.maxX - $0.x }, { $0.y - rect.minY }, { rect.maxY - $0.y }]
        return sides.reduce(figure) { figure, inside in
            zip(figure, figure.dropFirst() + figure.prefix(1)).flatMap { from, to in
                let a = inside(from), b = inside(to), t = a / (a - b)
                return (a >= 0 ? [from] : []) + ((a < 0) != (b < 0) ? [CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)] : [])
            }
        }
    }

    /// To be seen over anything.
    private func stroke(_ path: CGPath, _ context: CGContext, width: CGFloat, alpha: CGFloat) {
        for (colour, width) in [(NSColor.black.withAlphaComponent(0.35 * alpha), width + 1.5), (Self.colour.withAlphaComponent(alpha), width)] {
            context.addPath(path)
            context.setStrokeColor(colour.cgColor)
            context.setLineWidth(width)
            context.strokePath()
        }
    }

    private func write(_ text: String, size: CGFloat, _ context: CGContext, at origin: (CGSize) -> CGPoint, within area: CGRect, _ taken: inout [CGRect]) {
        let label = NSAttributedString(string: text, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium), .foregroundColor: Self.colour])
        let size = label.size(), wanted = origin(size)
        let frame = CGRect(x: max(min(wanted.x, area.maxX - size.width - 2), area.minX + 2), y: max(min(wanted.y, area.maxY - size.height - 1), area.minY + 1),
                           width: size.width, height: size.height)
        // Those that would overlap wait for a closer look
        guard !taken.contains(where: { $0.insetBy(dx: -4, dy: -1).intersects(frame) }) else { return }
        taken.append(frame)
        context.saveGState()
        context.setShadow(offset: .zero, blur: 2, color: .black)
        label.draw(at: frame.origin)
        context.restoreGState()
    }

    private func drawGrid(_ sky: SkyCoordinates, _ outline: [CGPoint], _ area: CGRect, _ context: CGContext, _ taken: inout [CGRect]) {
        let grid = SkyGrid(within: outline, spacing: 110, cell: 20, isEquatorial: sky.equatorial, position: position), path = CGMutablePath(), inside = CGMutablePath()
        inside.addLines(between: outline)
        inside.closeSubpath()
        for line in grid.lines {
            for segment in line.segments {
                path.move(to: segment.from)
                path.addLine(to: segment.to)
            }
        }
        context.setLineCap(.round)
        stroke(path, context, width: 0.75, alpha: 0.85)
        for line in grid.lines {
            let at = line.anchor.point
            write(line.label, size: 10, context, at: { size in
                // On either side of the line
                let starts: [CGPoint], inwards: CGVector
                let right = at.x + 3, left = at.x - size.width - 3, above = at.y + 1, below = at.y - size.height - 1
                switch line.anchor.edge {
                case .bottom: (starts, inwards) = ([right, left].map { CGPoint(x: $0, y: at.y + 2) }, CGVector(dx: 0, dy: 1))
                case .top: (starts, inwards) = ([right, left].map { CGPoint(x: $0, y: at.y - size.height - 2) }, CGVector(dx: 0, dy: -1))
                case .right: (starts, inwards) = ([above, below].map { CGPoint(x: left, y: $0) }, CGVector(dx: -1, dy: 0))
                case .left, .none: (starts, inwards) = ([above, below].map { CGPoint(x: right, y: $0) }, CGVector(dx: 1, dy: 0))
                }
                // Along the line until it is all over the image, whose side may be slanted
                for by in stride(from: 0.0, through: 80, by: 2) { for start in starts {
                    let frame = CGRect(origin: CGPoint(x: start.x + inwards.dx * by, y: start.y + inwards.dy * by), size: size)
                    if [CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.minY), CGPoint(x: frame.minX, y: frame.maxY), CGPoint(x: frame.maxX, y: frame.maxY)]
                        .allSatisfy({ inside.contains($0) }) { return frame.origin }
                } }
                return starts[0]
            }, within: area, &taken)
        }
    }

    /// In the corner across from the panner, for the middle of what is in sight.
    private func drawCompass(_ area: CGRect, _ context: CGContext, _ taken: inout [CGRect]) {
        let middle = CGPoint(x: area.midX, y: area.midY), length = 36.0
        guard area.width > 90, area.height > 90, let (north, east) = SkyCoordinates.directions(at: middle, step: 1, position) else { return }
        let tips = [north, east]
        // With the letters
        let reach = length + 16, xs = [0] + tips.map { $0.dx * reach }, ys = [0] + tips.map { $0.dy * reach }
        let origin = CGPoint(x: area.minX + 12 - xs.min()!, y: min(area.maxY - 12, bounds.maxY - covered) - ys.max()!)
        let path = CGMutablePath()
        for tip in tips {
            let end = CGPoint(x: origin.x + tip.dx * length, y: origin.y + tip.dy * length), angle = atan2(tip.dy, tip.dx)
            path.move(to: origin)
            path.addLine(to: end)
            for side in [-1.0, 1] {
                path.move(to: end)
                path.addLine(to: CGPoint(x: end.x - 8 * cos(angle + side * 0.4), y: end.y - 8 * sin(angle + side * 0.4)))
            }
        }
        context.setLineCap(.round)
        stroke(path, context, width: 1.5, alpha: 1)
        for (tip, letter) in zip(tips, ["N", "E"]) {
            write(letter, size: 12, context, at: { size in
                CGPoint(x: origin.x + tip.dx * (length + 9) - size.width / 2, y: origin.y + tip.dy * (length + 9) - size.height / 2)
            }, within: area, &taken)
        }
        taken.append(CGRect(x: origin.x + xs.min()!, y: origin.y + ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!))
    }
}
