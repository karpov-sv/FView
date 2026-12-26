import AppKit

/// What is in the row of the mark under the pointer, next to it.
final class MarkTip: NSView {
    private var names = NSAttributedString(), values = NSAttributedString()
    private static let margin = CGSize(width: 7, height: 5), gap: CGFloat = 8

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The image under it takes all the clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(row: Int, _ details: [CatalogueModel.Detail]) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byClipping
        func text(_ lines: [String], _ colour: NSColor) -> NSAttributedString {
            NSAttributedString(string: lines.joined(separator: "\n"),
                               attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular), .foregroundColor: colour, .paragraphStyle: style])
        }
        // A long text would cover the image, and is in the table
        func short(_ text: String) -> String { text.count > 32 ? text.prefix(31) + "…" : text }
        names = text(["row"] + details.map(\.name), .secondaryLabelColor)
        values = text(["\(row + 1)"] + details.map { short($0.value) + ($0.unit.map { " " + $0 } ?? "") }, .labelColor)
        let left = names.size(), right = values.size()
        setFrameSize(NSSize(width: ceil(left.width) + Self.gap + ceil(right.width) + 2 * Self.margin.width, height: ceil(max(left.height, right.height)) + 2 * Self.margin.height))
        needsDisplay = true
    }

    /// To the right of a point and below it, or on another side if there is no place.
    func place(at point: CGPoint, distance: CGFloat, in area: CGRect) {
        let right = point.x + distance, below = point.y - distance - frame.height
        let x = right + frame.width <= area.maxX ? right : point.x - distance - frame.width
        let y = below >= area.minY ? below : point.y + distance
        setFrameOrigin(NSPoint(x: max(x, area.minX).rounded(), y: min(max(y, area.minY), max(area.maxY - frame.height, area.minY)).rounded()))
        isHidden = false
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
        NSColor.windowBackgroundColor.withAlphaComponent(0.92).setFill()
        shape.fill()
        NSColor.separatorColor.setStroke()
        shape.stroke()
        let inside = bounds.insetBy(dx: Self.margin.width, dy: Self.margin.height), left = ceil(names.size().width)
        names.draw(in: CGRect(x: inside.minX, y: inside.minY, width: left, height: inside.height))
        values.draw(in: CGRect(x: inside.minX + left + Self.gap, y: inside.minY, width: inside.width - left - Self.gap, height: inside.height))
    }
}
