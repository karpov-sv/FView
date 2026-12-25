import AppKit
import FITSKit

/// Lines of the coordinates on the sky over an image, and where north and east are.
final class SkyOverlay: NSView {
    private var sky: SkyCoordinates?
    private var showsGrid = false, showsCompass = false
    /// The part of the image in sight, in its pixels.
    private var part = CGRect.zero
    /// Points of the view for a pixel.
    private var scale: CGFloat = 1
    private var place: (CGPoint) -> CGPoint = { $0 }

    private static let colour = NSColor(srgbRed: 0.45, green: 0.8, blue: 1, alpha: 1)

    /// - Parameter place: Takes a point of the image to the view.
    func update(_ sky: SkyCoordinates?, showsGrid: Bool, showsCompass: Bool, part: CGRect, scale: CGFloat, place: @escaping (CGPoint) -> CGPoint) {
        isHidden = sky == nil || !showsGrid && !showsCompass
        (self.sky, self.showsGrid, self.showsCompass, self.part, self.scale, self.place) = (sky, showsGrid, showsCompass, part, scale, place)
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
        guard !isHidden, let sky, !part.isEmpty, scale > 0 else { return }
        let low = place(part.origin), high = place(CGPoint(x: part.maxX, y: part.maxY))
        let area = CGRect(x: min(low.x, high.x), y: min(low.y, high.y), width: abs(high.x - low.x), height: abs(high.y - low.y))
        context.saveGState()
        context.clip(to: area)
        var taken: [CGRect] = []
        if showsCompass { drawCompass(sky, area, context, &taken) }
        if showsGrid { drawGrid(sky, area, context, &taken) }
        context.restoreGState()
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

    private func drawGrid(_ sky: SkyCoordinates, _ area: CGRect, _ context: CGContext, _ taken: inout [CGRect]) {
        let grid = SkyGrid(sky, area: part, spacing: 110 / scale, cell: 20 / scale), path = CGMutablePath()
        for line in grid.lines {
            for segment in line.segments {
                path.move(to: place(segment.from))
                path.addLine(to: place(segment.to))
            }
        }
        context.setLineCap(.round)
        stroke(path, context, width: 0.75, alpha: 0.85)
        for line in grid.lines {
            let at = place(line.anchor.point)
            write(line.label, size: 10, context, at: { size in
                switch line.anchor.edge {
                case .bottom: return CGPoint(x: at.x + 3, y: at.y + 2)
                case .top: return CGPoint(x: at.x + 3, y: at.y - size.height - 2)
                case .right: return CGPoint(x: at.x - size.width - 3, y: at.y + 1)
                case .left, .none: return CGPoint(x: at.x + 3, y: at.y + 1)
                }
            }, within: area, &taken)
        }
    }

    /// In the corner across from the panner, for the middle of what is in sight.
    private func drawCompass(_ sky: SkyCoordinates, _ area: CGRect, _ context: CGContext, _ taken: inout [CGRect]) {
        let middle = CGPoint(x: part.midX, y: part.midY), length = 36.0
        guard area.width > 90, area.height > 90, let (north, east) = sky.directions(at: middle) else { return }
        let start = place(middle)
        let tips = [north, east].map { direction in
            let end = place(CGPoint(x: middle.x + direction.dx, y: middle.y + direction.dy)), dx = end.x - start.x, dy = end.y - start.y
            return CGVector(dx: dx / hypot(dx, dy), dy: dy / hypot(dx, dy))
        }
        // With the letters
        let reach = length + 16, xs = [0] + tips.map { $0.dx * reach }, ys = [0] + tips.map { $0.dy * reach }
        let origin = CGPoint(x: area.minX + 12 - xs.min()!, y: area.maxY - 12 - ys.max()!)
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
