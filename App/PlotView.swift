import AppKit
import FITSKit
import SwiftUI

/// Data to plot, whatever they are.
struct PlotData {
    enum Style { case line, steps, points }

    struct Series {
        /// In increasing order, unless the style is points.
        var x: [Double]
        /// Not a number where undefined.
        var y: [Double]
        var style = Style.line
    }

    var series: [Series]
    /// Nil for that of the data.
    var xRange: ClosedRange<Double>?
    var xLabel: String
    var yLabel: String
}

struct PlotPane: NSViewRepresentable {
    let data: PlotData
    var isLogarithmic = false
    /// Takes the index of the point of the first series under the pointer.
    let onHover: (Int?) -> Void

    func makeNSView(context: Context) -> PlotView { PlotView() }

    func updateNSView(_ view: PlotView, context: Context) {
        view.onHover = onHover
        view.update(data, isLogarithmic: isLogarithmic)
    }
}

/// Draws a plot. Drag to zoom, sideways for a range or diagonally for a box; double-click to return.
final class PlotView: NSView {
    var onHover: ((Int?) -> Void)?

    private var data = PlotData(series: [], xLabel: "", yLabel: "")
    private var isLogarithmic = false
    /// Of all the data.
    private var fullX = 0.0...1.0
    /// Nil for everything there is.
    private var zoomX: ClosedRange<Double>?
    /// Nil to follow the points in sight.
    private var zoomY: ClosedRange<Double>?
    private var xAxis = PlotAxis(0...1), yAxis = PlotAxis(0...1)
    private var hovered: Int?
    private var selection: (start: CGPoint, end: CGPoint)?

    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
        setAccessibilityLabel("Plot")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ new: PlotData, isLogarithmic: Bool) {
        data = new
        self.isLogarithmic = isLogarithmic
        let xs = new.series.lazy.flatMap(\.x).filter(\.isFinite)
        let low = xs.min() ?? 0, high = xs.max() ?? 1
        let full = new.xRange ?? (low < high ? low...high : (low - 0.5)...(low + 0.5))
        let tolerance = (full.upperBound - full.lowerBound) * 1e-6
        let isSame = abs(full.lowerBound - fullX.lowerBound) < tolerance && abs(full.upperBound - fullX.upperBound) < tolerance
        fullX = full
        if !isSame {
            // Other data: the zoom would make no sense
            zoomX = nil
            zoomY = nil
        }
        if let hovered, hovered >= new.series.first?.x.count ?? 0 { self.hovered = nil }
        layoutAxes()
    }

    private func layoutAxes() {
        let x = zoomX ?? fullX
        xAxis = PlotAxis(x)
        if let zoomY {
            yAxis = PlotAxis(zoomY, isLogarithmic: isLogarithmic)
        } else {
            let visible = data.series.lazy.flatMap { zip($0.x, $0.y) }.filter { x.contains($0.0) }.map(\.1)
            yAxis = PlotAxis(covering: visible, isLogarithmic: isLogarithmic)
        }
        needsDisplay = true
    }

    // MARK: Geometry

    /// The area of the data, leaving place for the labels.
    private var plotArea: CGRect {
        CGRect(x: 70, y: 32, width: max(bounds.width - 84, 1), height: max(bounds.height - 40, 1))
    }

    private func place(_ x: Double, _ y: Double) -> CGPoint {
        let area = plotArea
        return CGPoint(x: area.minX + xAxis.position(x) * area.width, y: area.minY + yAxis.position(y) * area.height)
    }

    // MARK: Events

    private func location(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func mouseMoved(with event: NSEvent) { hover(location(event)) }
    override func mouseExited(with event: NSEvent) { hover(nil) }

    private func hover(_ point: CGPoint?) {
        var new: Int?
        if let point, let series = data.series.first, !series.x.isEmpty, plotArea.insetBy(dx: -4, dy: 0).contains(point) {
            func distance(_ i: Int) -> CGFloat {
                let at = place(series.x[i], series.y[i])
                // Scattered points need both coordinates to tell which one it is
                return series.style == .points ? hypot(at.x - point.x, at.y.isFinite ? at.y - point.y : .infinity) : abs(at.x - point.x)
            }
            new = series.x.indices.min { distance($0) < distance($1) }
        }
        guard new != hovered else { return }
        hovered = new
        onHover?(new)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            zoomX = nil
            zoomY = nil
            layoutAxes()
        }
        let point = location(event)
        selection = (point, point)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = location(event)
        selection?.end = point
        hover(point)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            selection = nil
            needsDisplay = true
        }
        guard let area = selectedArea, area.width > 4 else { return }
        let frame = plotArea
        let x = xAxis.value(at: (area.minX - frame.minX) / frame.width)...xAxis.value(at: (area.maxX - frame.minX) / frame.width)
        // Not closer than the points can be told apart
        guard x.upperBound - x.lowerBound > (fullX.upperBound - fullX.lowerBound) * 1e-6 else { return }
        if area.height < frame.height {
            zoomY = yAxis.value(at: (area.minY - frame.minY) / frame.height)...yAxis.value(at: (area.maxY - frame.minY) / frame.height)
        }
        zoomX = x
        layoutAxes()
    }

    /// What is being selected: the whole height, unless the drag goes clearly up or down.
    private var selectedArea: CGRect? {
        guard let selection else { return nil }
        let area = plotArea, a = selection.start, b = selection.end
        var rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        if rect.height < 15 { (rect.origin.y, rect.size.height) = (area.minY, area.height) }
        rect = rect.intersection(area)
        return rect.isNull ? nil : rect
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        let area = plotArea
        drawAxes(area, context)

        context.saveGState()
        context.clip(to: area)
        let colours: [NSColor] = [.controlAccentColor, .systemOrange, .systemGreen, .systemPurple]
        for (i, series) in data.series.enumerated() { draw(series, colours[i % colours.count], area, context) }
        if let hovered, let series = data.series.first {
            let point = place(series.x[hovered], series.y[hovered])
            context.setStrokeColor(NSColor.secondaryLabelColor.cgColor)
            context.setLineWidth(0.5)
            context.strokeLineSegments(between: [CGPoint(x: point.x, y: area.minY), CGPoint(x: point.x, y: area.maxY)])
            if point.y.isFinite {
                context.setFillColor(NSColor.systemRed.cgColor)
                context.fillEllipse(in: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6))
            }
        }
        if let selected = selectedArea, selected.width > 2 {
            context.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor)
            context.fill(selected)
        }
        context.restoreGState()
    }

    private func draw(_ series: PlotData.Series, _ colour: NSColor, _ area: CGRect, _ context: CGContext) {
        let points = zip(series.x, series.y).map { place($0, $1) }
        if series.style == .points {
            context.setFillColor(colour.withAlphaComponent(0.6).cgColor)
            for point in points where area.insetBy(dx: -2, dy: -2).contains(point) {
                context.fillEllipse(in: CGRect(x: point.x - 1.5, y: point.y - 1.5, width: 3, height: 3))
            }
            return
        }
        context.setStrokeColor(colour.cgColor)
        context.setLineWidth(1)
        context.setLineJoin(.round)
        for run in reducedRuns(points) {
            // A lone point between undefined ones has no line to be on
            guard run.count > 1 else {
                context.setFillColor(colour.cgColor)
                context.fillEllipse(in: CGRect(x: run[0].x - 1.5, y: run[0].y - 1.5, width: 3, height: 3))
                continue
            }
            context.move(to: run[0])
            for (last, point) in zip(run, run.dropFirst()) {
                if series.style == .steps {
                    let middle = (last.x + point.x) / 2
                    context.addLine(to: CGPoint(x: middle, y: last.y))
                    context.addLine(to: CGPoint(x: middle, y: point.y))
                }
                context.addLine(to: point)
            }
            context.strokePath()
        }
    }

    private func drawAxes(_ area: CGRect, _ context: CGContext) {
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: NSColor.secondaryLabelColor]
        context.setLineWidth(0.5)
        context.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.12).cgColor)
        for tick in xAxis.ticks(count: max(2, Int(area.width / 90))) {
            let x = area.minX + xAxis.position(tick.value) * area.width
            context.strokeLineSegments(between: [CGPoint(x: x, y: area.minY), CGPoint(x: x, y: area.maxY)])
            let size = (tick.label as NSString).size(withAttributes: attributes)
            (tick.label as NSString).draw(at: CGPoint(x: min(x - size.width / 2, bounds.maxX - size.width - 2), y: area.minY - size.height - 2),
                                          withAttributes: attributes)
        }
        for tick in yAxis.ticks(count: max(2, Int(area.height / 27))) {
            let y = area.minY + yAxis.position(tick.value) * area.height
            context.strokeLineSegments(between: [CGPoint(x: area.minX, y: y), CGPoint(x: area.maxX, y: y)])
            let size = (tick.label as NSString).size(withAttributes: attributes)
            (tick.label as NSString).draw(at: CGPoint(x: area.minX - size.width - 4, y: y - size.height / 2), withAttributes: attributes)
        }
        context.setStrokeColor(NSColor.tertiaryLabelColor.cgColor)
        context.stroke(area)

        func title(_ text: String, _ axis: PlotAxis) -> NSAttributedString {
            NSAttributedString(string: axis.exponent == 0 ? text : "\(text) × 1e\(axis.exponent)", attributes: attributes)
        }
        let x = title(data.xLabel, xAxis), y = title(data.yLabel, yAxis)
        x.draw(at: CGPoint(x: area.midX - x.size().width / 2, y: 2))
        context.saveGState()
        context.translateBy(x: 4, y: area.midY - y.size().width / 2)
        context.rotate(by: .pi / 2)
        y.draw(at: CGPoint(x: 0, y: -y.size().height))
        context.restoreGState()
    }
}
