import AppKit

/// Spectral lines over an image, across its rows or its columns.
final class LineOverlay: NSView {
    struct Line {
        /// Along the axis of wavelengths, in the view.
        let position: CGFloat
        /// Of a band.
        let end: CGFloat?
        let label: String
        let isDimmed: Bool
    }

    private var lines: [Line] = []
    /// Of the image.
    private var area = CGRect.zero
    private var isHorizontal = true

    func update(_ lines: [Line], over area: CGRect, isHorizontal: Bool) {
        guard !(lines.isEmpty && self.lines.isEmpty) else { return }
        self.lines = lines.sorted { $0.position < $1.position }
        self.area = area
        self.isHorizontal = isHorizontal
        needsDisplay = true
    }

    /// The image under it takes all the clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        if let context = NSGraphicsContext.current?.cgContext { draw(in: context) }
    }

    /// The context is to be the current one, for the text.
    func draw(in context: CGContext) {
        let area = area.intersection(bounds)
        guard !area.isEmpty else { return }
        context.saveGState()
        let first = isHorizontal ? area.minX : area.minY, final = isHorizontal ? area.maxX : area.maxY
        // The parts of the bands in sight: shaded lightly, for the image to be seen
        let bands = lines.compactMap { line -> (low: CGFloat, high: CGFloat, line: Line)? in
            guard let end = line.end else { return nil }
            let low = max(min(line.position, end), first), high = min(max(line.position, end), final)
            return low < high ? (low, high, line) : nil
        }
        context.setFillColor(NSColor.lightGray.withAlphaComponent(0.15).cgColor)
        for band in bands {
            context.fill(isHorizontal ? CGRect(x: band.low, y: area.minY, width: band.high - band.low, height: area.height)
                : CGRect(x: area.minX, y: band.low, width: area.width, height: band.high - band.low))
        }
        // Names are inside: at the left, or at the bottom
        let names = bands.map { (at: isHorizontal ? min($0.low + 14, ($0.low + $0.high) / 2 + 7) : min($0.low + 2, ($0.low + $0.high) / 2 - 7), line: $0.line) }
        let marks = (lines.filter { $0.end == nil }.map { (at: $0.position, line: $0) } + names).sorted { $0.at < $1.at }
        // To be seen over anything
        context.setShadow(offset: .zero, blur: 2, color: .black)
        context.setLineWidth(1)
        var last = -CGFloat.infinity
        for (at, line) in marks {
            guard at >= first, at <= final else { continue }
            let colour = line.isDimmed ? NSColor.lightGray : NSColor(srgbRed: 1, green: 0.45, blue: 0.4, alpha: 1)
            context.setStrokeColor(colour.cgColor)
            context.setLineDash(phase: 0, lengths: [4, 3])
            for position in line.end.map({ [line.position, $0] }) ?? [line.position] where position >= first && position <= final {
                context.strokeLineSegments(between: isHorizontal ? [CGPoint(x: position, y: area.minY), CGPoint(x: position, y: area.maxY)]
                    : [CGPoint(x: area.minX, y: position), CGPoint(x: area.maxX, y: position)])
            }
            // Labels that would overlap wait for a closer look
            guard at - last >= 12 else { continue }
            last = at
            let label = NSAttributedString(string: line.label, attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: colour])
            context.saveGState()
            if isHorizontal {
                context.translateBy(x: at - 1, y: area.maxY - label.size().width - 3)
                context.rotate(by: .pi / 2)
            } else {
                context.translateBy(x: area.minX + 3, y: at + 1)
            }
            label.draw(at: .zero)
            context.restoreGState()
        }
        context.restoreGState()
    }
}
