import AppKit

/// Spectral lines over an image, across its rows or its columns.
final class LineOverlay: NSView {
    struct Line {
        /// Along the axis of wavelengths, in the view.
        let position: CGFloat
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
        // To be seen over anything
        context.setShadow(offset: .zero, blur: 2, color: .black)
        context.setLineWidth(1)
        var last = -CGFloat.infinity
        for line in lines {
            guard line.position >= (isHorizontal ? area.minX : area.minY), line.position <= (isHorizontal ? area.maxX : area.maxY) else { continue }
            let colour = line.isDimmed ? NSColor.lightGray : NSColor(srgbRed: 1, green: 0.45, blue: 0.4, alpha: 1)
            context.setStrokeColor(colour.cgColor)
            context.setLineDash(phase: 0, lengths: [4, 3])
            context.strokeLineSegments(between: isHorizontal ? [CGPoint(x: line.position, y: area.minY), CGPoint(x: line.position, y: area.maxY)]
                : [CGPoint(x: area.minX, y: line.position), CGPoint(x: area.maxX, y: line.position)])
            // Labels that would overlap wait for a closer look
            guard line.position - last >= 12 else { continue }
            last = line.position
            let label = NSAttributedString(string: line.label, attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: colour])
            context.saveGState()
            if isHorizontal {
                context.translateBy(x: line.position - 1, y: area.maxY - label.size().width - 3)
                context.rotate(by: .pi / 2)
            } else {
                context.translateBy(x: area.minX + 3, y: line.position + 1)
            }
            label.draw(at: .zero)
            context.restoreGState()
        }
        context.restoreGState()
    }
}
