import AppKit
import FITSKit
import SwiftUI

/// Data to plot, whatever they are.
struct PlotData {
    enum Style { case line, steps, points, bars }

    struct Series {
        /// In increasing order, unless the style is points.
        var x: [Double]
        /// Not a number where undefined.
        var y: [Double]
        var style = Style.line
        /// Of bars, which stand on zero: one more than there are of them, in increasing order.
        var edges: [Double] = []
        /// Shown as a band around the line, or as a bar of each point.
        var error: [Double]?
        /// Of points: filled, open, arrows down from a limit, whatever way the axis goes, or a large ring around one that is selected.
        enum Symbol { case disc, circle, limit, ring }
        var symbol = Symbol.disc
        /// Of points. Nil for that of the plot.
        var pointSize: CGFloat?
        /// Of points, for those over each other to get darker. Nil for that of the plot.
        var opacity: CGFloat?
        /// Nil for one of those that series take in turn.
        var colour: NSColor?
        /// Dimmed, and not taken into account for the range.
        var isFlagged = false
        /// Where there are several, as the band.
        var name: String?
        /// Drawn before the others.
        var isBehind = false
        /// Whether the pointer finds the points of it.
        var isReadable = true
    }

    struct Marker {
        let x: Double
        /// Of a band, shaded from `x` to it.
        var end: Double?
        let label: String
        var isDimmed = false
    }

    /// Values over a plane, shown as cells of colours under the rest.
    struct Map {
        let columns, rows: Int
        /// By rows, from the bottom. Not a number where there are none.
        let values: [Double]
        /// What the cells cover, with the same scale along both axes.
        let x, y: ClosedRange<Double>
        /// Of the values, for the first and the last colour.
        let range: ClosedRange<Double>
        let colormap: Colormap
        let label: String
    }

    var series: [Series]
    var map: Map?
    /// Nil for that of the data.
    var xRange: ClosedRange<Double>?
    /// Of what is shown at first, on a linear scale. Nil for that of the data.
    var yRange: ClosedRange<Double>?
    /// Whether both axes are zoomed by gestures, and not only the horizontal one with the other following the points in sight.
    var isPlane = false
    var isInverted = false
    /// The same for the horizontal axis, and whether it is logarithmic.
    var isFlippedX = false
    var isLogarithmicX = false
    /// To have dates at the ticks of the horizontal axis instead of the values.
    var dates: DateAxis?
    /// To have names at 0, 1 and so on along the horizontal axis instead of the values.
    var names: [String] = []
    /// Whether to colour the points of the first series by their density, once there are too many to tell apart.
    var showsDensity = false
    var pointSize: CGFloat = 3
    /// Of points. Nil for the usual one, with those at the same place drawn once.
    var opacity: CGFloat?
    var markers: [Marker] = []
    /// What the colours are. Shown apart from the plot, and drawn only when it is saved.
    var legend: [(label: String, colour: NSColor)] = []
    var xLabel: String
    var yLabel: String
}

/// What dragging over a plot does.
enum PlotTool: String, CaseIterable {
    case pan, zoom, fit, filter

    /// Whether it takes a range, whatever the height is.
    var takesRange: Bool { self == .fit || self == .filter }

    var title: String {
        switch self {
        case .pan: return "Pan"
        case .zoom: return "Zoom"
        case .fit: return "Fit a Line"
        case .filter: return "Filter by a Range"
        }
    }

    var symbol: String {
        switch self {
        case .pan: return "hand.draw"
        case .zoom: return "plus.magnifyingglass"
        case .fit: return "waveform.path.ecg"
        case .filter: return "line.3.horizontal.decrease"
        }
    }
}

/// A point of the data, by its place in them.
struct PlotPoint: Equatable {
    let series, index: Int
}

/// The part of a plot in sight. Kept apart from the view, for it to stay when the plot moves to another window.
final class PlotZoom {
    /// Of all the data.
    var full = 0.0...1.0
    /// Nil for everything there is.
    var x: ClosedRange<Double>?
    /// Nil to follow the points in sight.
    var y: ClosedRange<Double>?
    /// Of the view that has it.
    fileprivate var onChange: (() -> Void)?

    /// Goes to a range from outside of the plot.
    func show(_ range: ClosedRange<Double>) {
        (x, y) = (range, nil)
        onChange?()
    }
}

struct PlotPane: NSViewRepresentable {
    let data: PlotData
    /// Nil for the view to have its own.
    var zoom: PlotZoom?
    var isLogarithmic = false
    var showsGrid = true
    var tool = PlotTool.zoom
    /// Takes the range selected for a fit or a filter.
    var onSelect: ((ClosedRange<Double>) -> Void)?
    /// Takes the point clicked.
    var onClick: ((PlotPoint) -> Void)?
    /// Takes the point under the pointer.
    let onHover: (PlotPoint?) -> Void
    /// Takes the horizontal range in sight, nil for all of it, unless only a part of the height is in sight too.
    var onRange: ((ClosedRange<Double>?) -> Void)?
    /// The same, whatever the height is.
    var onZoom: ((ClosedRange<Double>?) -> Void)?

    func makeNSView(context: Context) -> PlotView { PlotView() }

    func updateNSView(_ view: PlotView, context: Context) {
        view.onHover = onHover
        view.onRange = onRange
        view.onZoom = onZoom
        view.onSelect = onSelect
        view.onClick = onClick
        view.tool = tool
        view.showsGrid = showsGrid
        if let zoom { view.zoom = zoom }
        view.update(data, isLogarithmic: isLogarithmic)
    }
}

/// Draws a plot. Drag to zoom, sideways for a range or diagonally for a box, unless there is another tool; double-click to return.
final class PlotView: NSView {
    var onHover: ((PlotPoint?) -> Void)?
    var onRange: ((ClosedRange<Double>?) -> Void)?
    var onZoom: ((ClosedRange<Double>?) -> Void)?
    var onSelect: ((ClosedRange<Double>) -> Void)?
    var onClick: ((PlotPoint) -> Void)?
    var tool = PlotTool.zoom
    var showsGrid = true

    private var data = PlotData(series: [], xLabel: "", yLabel: "")
    private var isLogarithmic = false
    var zoom = PlotZoom() {
        didSet { zoom.onChange = { [weak self] in self?.layoutAxes() } }
    }
    private var fullX: ClosedRange<Double> { get { zoom.full } set { zoom.full = newValue } }
    private var zoomX: ClosedRange<Double>? { get { zoom.x } set { zoom.x = newValue } }
    private var zoomY: ClosedRange<Double>? { get { zoom.y } set { zoom.y = newValue } }
    /// Of what is seen without any zoom, and of everything, with what is far from the rest. Found when needed.
    private var heights: (usual: ClosedRange<Double>, whole: ClosedRange<Double>)?
    private var xAxis = PlotAxis(0...1), yAxis = PlotAxis(0...1)
    private var hovered: PlotPoint?
    /// Apart from the rest, for moving the pointer not to draw it all again.
    private let cursorLayer = CAShapeLayer(), dotLayer = CAShapeLayer()
    /// Points of the first series coloured by their density, kept while the axes are the same.
    private struct Shading {
        /// Nil if there is no need for it.
        let image: CGImage?
        let size: CGSize
        /// Count with the last colour, and whether there are higher ones.
        let highest: Int
        let isExceeded: Bool
    }
    private var shading: Shading?
    private var selection: (start: CGPoint, end: CGPoint)?
    /// Where the button was pressed.
    private var pressed = CGPoint.zero
    /// Where the pointer and the axes were when the plot was grabbed.
    private var grabbed: (point: CGPoint, x: PlotAxis, y: PlotAxis)?

    private var widestName: CGFloat = 0
    private static let longestName: CGFloat = 110

    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        wantsLayer = true
        cursorLayer.lineWidth = 0.5
        layer?.addSublayer(cursorLayer)
        layer?.addSublayer(dotLayer)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
        setAccessibilityLabel("Plot")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ new: PlotData, isLogarithmic: Bool) {
        data = new
        heights = nil
        widestName = new.names.map { ($0 as NSString).size(withAttributes: [.font: Self.font]).width }.max() ?? 0
        self.isLogarithmic = isLogarithmic
        // Still being read, maybe to be the same as before: the zoom is to stay
        guard var full = new.xRange ?? PlotAxis.range(of: new.series.map(\.x), isLogarithmic: new.isLogarithmicX) else {
            hovered = nil
            return layoutAxes()
        }
        if new.xRange == nil, full.lowerBound == full.upperBound { full = (full.lowerBound - 0.5)...(full.lowerBound + 0.5) }
        let tolerance = (full.upperBound - full.lowerBound) * 1e-6
        let isSame = abs(full.lowerBound - fullX.lowerBound) < tolerance && abs(full.upperBound - fullX.upperBound) < tolerance
        fullX = full
        if !isSame {
            // Other data: the zoom would make no sense
            zoomX = nil
            zoomY = nil
        }
        // Panned past zero on a linear scale
        if new.isLogarithmicX, let zoomed = zoomX, zoomed.lowerBound <= 0 { zoomX = nil }
        if isLogarithmic, let zoomed = zoomY, zoomed.lowerBound <= 0 { zoomY = nil }
        if let hovered, hovered.series >= new.series.count || hovered.index >= new.series[hovered.series].x.count { self.hovered = nil }
        layoutAxes()
    }

    private func layoutAxes() {
        let x = zoomX ?? fullX
        xAxis = PlotAxis(x, isLogarithmic: data.isLogarithmicX)
        if let zoomY {
            yAxis = PlotAxis(zoomY, isLogarithmic: isLogarithmic)
        } else {
            yAxis = automaticAxis(over: x, usual: zoomX == nil ? data.yRange : nil)
        }
        shading = nil
        needsDisplay = true
        placeCursor()
        // SwiftUI may be updating now, when its state is not to be changed
        if onRange != nil || onZoom != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                onZoom?(zoomX)
                if zoomY == nil { onRange?(zoomX) }
            }
        }
    }

    /// The vertical one, for the points in a horizontal range.
    private func automaticAxis(over x: ClosedRange<Double>, usual: ClosedRange<Double>?) -> PlotAxis {
        if !isLogarithmic, let usual { return PlotAxis(usual) }
        let bars = data.series.filter { $0.style == .bars }
        if !bars.isEmpty {
            var most = 1.0
            for one in bars { for i in one.y.indices where one.edges[i] < x.upperBound && one.edges[i + 1] > x.lowerBound { most = max(most, one.y[i]) } }
            return isLogarithmic ? PlotAxis(0.5...most * 1.5, isLogarithmic: true) : PlotAxis(0...most * 1.05)
        }
        var trusted = data.series.filter { !$0.isFlagged }
        // Bad points are better than none
        if !PlotAxis.hasPoints(trusted.map { ($0.x, $0.y) }, over: x) { trusted = data.series }
        if isLogarithmic {
            let visible = trusted.map { zip($0.x, $0.y).filter { x.contains($0.0) }.map(\.1) }
            if let range = PlotAxis.logarithmicRange(covering: visible, top: usual?.upperBound) { return PlotAxis(range, isLogarithmic: true) }
        }
        return PlotAxis(covering: trusted.map { ($0.x, $0.y) }, over: x)
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        shading = nil
        placeCursor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        shading = nil
        placeCursor()
    }

    // MARK: Geometry

    /// The area of the data, leaving place for the labels.
    private var plotArea: CGRect {
        var area = CGRect(x: 70, y: 32, width: max(bounds.width - 84, 1), height: max(bounds.height - 40, 1))
        if areNamesUpright(area.width) {
            let more = min(min(widestName, Self.longestName) - 8, area.height / 2)
            (area.origin.y, area.size.height) = (area.minY + more, area.height - more)
        }
        guard let map = data.map else { return area }
        // With the scale of the colours next to it
        let aspect = (map.x.upperBound - map.x.lowerBound) / (map.y.upperBound - map.y.lowerBound), width = max(area.width - Self.scaleWidth, 1)
        if area.height * aspect > width { area.size = CGSize(width: width, height: max(width / aspect, 1)) } else { area.size.width = max(area.height * aspect, 1) }
        return area
    }

    /// Whether the names have no place one next to another.
    private func areNamesUpright(_ width: CGFloat) -> Bool { !data.names.isEmpty && width / (xAxis.range.upperBound - xAxis.range.lowerBound) < widestName + 8 }

    private func drawNames(_ area: CGRect, _ attributes: [NSAttributedString.Key: Any], _ context: CGContext) {
        let isUpright = areNamesUpright(area.width), step = area.width / (xAxis.range.upperBound - xAxis.range.lowerBound), every = isUpright ? max(Int((12 / step).rounded(.up)), 1) : 1
        let style = NSMutableParagraphStyle()
        (style.alignment, style.lineBreakMode) = (.right, .byTruncatingTail)
        for (i, name) in data.names.enumerated() where i % every == 0 && xAxis.range.contains(Double(i)) {
            let x = area.minX + across(Double(i)) * area.width, size = (name as NSString).size(withAttributes: attributes)
            guard isUpright else {
                (name as NSString).draw(at: CGPoint(x: x - size.width / 2, y: area.minY - size.height - 2), withAttributes: attributes)
                continue
            }
            let length = area.minY - 20
            context.saveGState()
            context.translateBy(x: x - size.height / 2, y: area.minY - 4)
            context.rotate(by: .pi / 2)
            (name as NSString).draw(in: CGRect(x: -length, y: -size.height, width: length, height: size.height), withAttributes: attributes.merging([.paragraphStyle: style]) { $1 })
            context.restoreGState()
        }
    }

    private func place(_ x: Double, _ y: Double) -> CGPoint {
        let area = plotArea
        return CGPoint(x: area.minX + across(x) * area.width, y: area.minY + height(y) * area.height)
    }

    /// From 0 at the left to 1 at the right.
    private func across(_ x: Double) -> Double { data.isFlippedX ? 1 - xAxis.position(x) : xAxis.position(x) }

    private func value(across position: Double) -> Double { xAxis.value(at: data.isFlippedX ? 1 - position : position) }

    /// From 0 at the bottom to 1 at the top.
    private func height(_ y: Double) -> Double { data.isInverted ? 1 - yAxis.position(y) : yAxis.position(y) }

    private func value(atHeight height: Double) -> Double { yAxis.value(at: data.isInverted ? 1 - height : height) }

    // MARK: Events

    private func location(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func mouseMoved(with event: NSEvent) { hover(location(event)) }
    override func mouseExited(with event: NSEvent) { hover(nil) }

    private func hover(_ point: CGPoint?) {
        let new = point.flatMap { plotArea.insetBy(dx: -4, dy: 0).contains($0) ? nearest(to: $0) : nil }
        guard new != hovered else { return }
        hovered = new
        onHover?(new)
        placeCursor()
    }

    private func nearest(to point: CGPoint) -> PlotPoint? {
        var best: PlotPoint?, least = CGFloat.infinity
        let readable = data.series.indices.filter { data.series[$0].isReadable }
        for number in readable {
            let series = data.series[number]
            if series.style == .bars {
                let value = value(across: (point.x - plotArea.minX) / plotArea.width)
                if let i = series.y.indices.first(where: { series.edges[$0] <= value && value < series.edges[$0 + 1] }) { (best, least) = (PlotPoint(series: number, index: i), 0) }
            } else if series.style == .points {
                for i in series.x.indices {
                    let at = place(series.x[i], series.y[i]), distance = hypot(at.x - point.x, at.y - point.y)
                    if distance < least { (best, least) = (PlotPoint(series: number, index: i), distance) }
                }
            } else if let i = nearestIndex(series.x, to: value(across: (point.x - plotArea.minX) / plotArea.width)) {
                let at = place(series.x[i], series.y[i])
                // Along a curve what matters is the position along the axis, and the height only to choose between curves
                let distance = abs(at.x - point.x) + (readable.count > 1 ? (at.y.isFinite ? abs(at.y - point.y) : 1e4) * 0.05 : 0)
                if distance < least { (best, least) = (PlotPoint(series: number, index: i), distance) }
            }
        }
        return best
    }

    private func nearestIndex(_ x: [Double], to value: Double) -> Int? {
        guard let first = x.first, let last = x.last else { return nil }
        // Wavelengths may go down as well
        var low = 0, high = x.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if (x[middle] < value) == (first <= last) { low = middle } else { high = middle }
        }
        return abs(x[low] - value) < abs(x[high] - value) ? low : high
    }

    private func placeCursor() {
        let line = CGMutablePath(), dot = CGMutablePath(), area = plotArea
        if let hovered {
            let series = data.series[hovered.series], point = place(series.x[hovered.index], series.y[hovered.index])
            if point.x >= area.minX - 1, point.x <= area.maxX + 1 {
                line.move(to: CGPoint(x: point.x, y: area.minY))
                line.addLine(to: CGPoint(x: point.x, y: area.maxY))
                if point.y.isFinite, area.insetBy(dx: -1, dy: -1).contains(point) {
                    dot.addEllipse(in: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6))
                }
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cursorLayer.strokeColor = NSColor.secondaryLabelColor.cgColor
            dotLayer.fillColor = NSColor.systemRed.cgColor
        }
        cursorLayer.path = line
        dotLayer.path = dot
        CATransaction.commit()
    }

    override func scrollWheel(with event: NSEvent) {
        if event.hasPreciseScrollingDeltas, !event.modifierFlags.contains(.command) {
            move(by: CGSize(width: event.scrollingDeltaX, height: -event.scrollingDeltaY))
        } else {
            zoom(by: exp(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1)), around: location(event))
        }
        hover(location(event))
    }

    override func magnify(with event: NSEvent) {
        zoom(by: 1 + event.magnification, around: location(event))
        hover(location(event))
    }

    private func knownHeights() -> (usual: ClosedRange<Double>, whole: ClosedRange<Double>) {
        if let heights { return heights }
        let usual = automaticAxis(over: fullX, usual: data.yRange).range, all = automaticAxis(over: fullX, usual: nil).range
        let new = (usual, min(usual.lowerBound, all.lowerBound)...max(usual.upperBound, all.upperBound))
        heights = new
        return new
    }

    /// By the axis that the point is next to, or by those that this plot is zoomed by.
    func zoom(by factor: Double, around point: CGPoint) {
        guard factor > 0, factor != 1, grabbed == nil, selection == nil else { return }
        let area = plotArea, isLeft = point.x < area.minX, isBelow = point.y < area.minY, isMap = data.map != nil
        let isAcross = isMap || !isLeft || isBelow, isUp = isMap || (isLeft ? !isBelow : !isBelow && (data.isPlane || zoomY != nil))
        let x = min(max((point.x - area.minX) / area.width, 0), 1), y = min(max((point.y - area.minY) / area.height, 0), 1)
        if isAcross {
            let new = xAxis.zoomed(by: factor, around: data.isFlippedX ? 1 - x : x, within: fullX)
            zoomX = new == fullX ? nil : new
        }
        if isUp {
            let (usual, whole) = knownHeights(), isUsual = usual.lowerBound <= yAxis.range.lowerBound && yAxis.range.upperBound <= usual.upperBound
            // Next to the axis, and once some of it is seen, up to what is far from the rest too
            let limits = isAcross && isUsual ? usual : whole
            let new = yAxis.zoomed(by: factor, around: data.isInverted ? 1 - y : y, within: limits)
            zoomY = zoomX == nil && new == usual ? nil : new
        }
        layoutAxes()
    }

    /// Moves what is seen, but not past the data. The height follows the points unless it was chosen.
    func move(by shift: CGSize) {
        guard grabbed == nil, selection == nil, zoomX != nil || zoomY != nil else { return }
        let area = plotArea
        if zoomX != nil { zoomX = xAxis.moved(by: shift.width / area.width * (data.isFlippedX ? -1 : 1), within: fullX) }
        if zoomY != nil { zoomY = yAxis.moved(by: shift.height / area.height * (data.isInverted ? -1 : 1), within: knownHeights().whole) }
        layoutAxes()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            zoomX = nil
            zoomY = nil
            layoutAxes()
        }
        let point = location(event)
        pressed = point
        if tool == .pan { grabbed = (point, xAxis, yAxis) } else { selection = (point, point) }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = location(event)
        if grabbed != nil { pan(to: point) }
        selection?.end = point
        hover(point)
        needsDisplay = true
    }

    private func pan(to point: CGPoint) {
        guard let grabbed else { return }
        let area = plotArea
        func moved(_ axis: PlotAxis, by shift: Double) -> ClosedRange<Double> { axis.value(at: -shift)...axis.value(at: 1 - shift) }
        // The middle stays inside of the data
        let low = grabbed.x.position(fullX.lowerBound), high = grabbed.x.position(fullX.upperBound)
        zoomX = moved(grabbed.x, by: min(max((point.x - grabbed.point.x) / area.width * (data.isFlippedX ? -1 : 1), 0.5 - high), 0.5 - low))
        zoomY = moved(grabbed.y, by: (point.y - grabbed.point.y) / area.height * (data.isInverted ? -1 : 1))
        layoutAxes()
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            grabbed = nil
            selection = nil
            needsDisplay = true
        }
        let point = location(event)
        if event.clickCount == 1, hypot(point.x - pressed.x, point.y - pressed.y) < 3, let onClick, let nearest = nearest(to: point) {
            let series = data.series[nearest.series], at = place(series.x[nearest.index], series.y[nearest.index])
            // A curve is under the pointer at any height, and so is a bar, over all of its width
            if series.style == .bars || hypot(at.x - point.x, series.style == .points ? at.y - point.y : 0) < 10 { onClick(nearest) }
            return
        }
        guard let area = selectedArea, area.width > 4 else { return }
        let frame = plotArea
        let sides = [area.minX, area.maxX].map { value(across: ($0 - frame.minX) / frame.width) }
        let x = min(sides[0], sides[1])...max(sides[0], sides[1]), full = PlotAxis(fullX, isLogarithmic: data.isLogarithmicX)
        // Not closer than the points can be told apart
        guard full.position(x.upperBound) - full.position(x.lowerBound) > 1e-6 else { return }
        if tool.takesRange {
            onSelect?(x)
            return
        }
        if area.height < frame.height {
            let ends = [area.minY, area.maxY].map { value(atHeight: ($0 - frame.minY) / frame.height) }
            zoomY = min(ends[0], ends[1])...max(ends[0], ends[1])
        }
        zoomX = x
        layoutAxes()
    }

    /// What is being selected: the whole height, unless the drag goes clearly up or down.
    private var selectedArea: CGRect? {
        guard let selection else { return nil }
        let area = plotArea, a = selection.start, b = selection.end
        var rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        if rect.height < 15 || tool.takesRange { (rect.origin.y, rect.size.height) = (area.minY, area.height) }
        rect = rect.intersection(area)
        return rect.isNull ? nil : rect
    }

    // MARK: Saving

    /// All the points as a table of text, whatever the zoom is, without the curves fitted to them.
    var values: String {
        if let bars = data.series.first(where: { $0.style == .bars }) {
            let all = data.series.filter { $0.style == .bars }.sorted { $0.isReadable && !$1.isReadable }
            let hasNames = !data.names.isEmpty
            var rows: [[String]] = [(hasNames ? [data.xLabel] : ["\(data.xLabel) from", "to"]) + all.map { $0.name ?? data.yLabel }]
            for i in bars.y.indices {
                let place: [String] = hasNames ? [data.names[i]] : [CSV.text(bars.edges[i]), CSV.text(bars.edges[i + 1])]
                rows.append(place + all.map { String(Int($0.y[i])) })
            }
            return CSV.text(rows)
        }
        let series = data.series.filter(\.isReadable), isFlagged = series.contains(where: \.isFlagged), hasErrors = series.contains { $0.error != nil }
        let isNamed = series.contains { $0.name?.isEmpty == false } || series.filter { !$0.isFlagged }.count > 1
        let hasKinds = series.contains { $0.symbol != .disc }
        var rows = [(isNamed ? ["series"] : []) + (hasKinds ? ["kind"] : []) + [data.xLabel, data.yLabel]
            + (hasErrors ? ["error"] : []) + (isFlagged ? ["flagged"] : [])]
        for (i, one) in series.enumerated() {
            let kind = one.symbol == .disc ? "detection" : one.symbol == .circle ? "forced" : "limit"
            let start = (isNamed ? [one.name ?? "\(i + 1)"] : []) + (hasKinds ? [kind] : []), end = isFlagged ? ["\(one.isFlagged)"] : []
            for k in one.x.indices {
                rows.append(start + [CSV.text(one.x[k]), CSV.text(one.y[k])] + (hasErrors ? [CSV.text(one.error?[k] ?? .nan)] : []) + end)
            }
        }
        return CSV.text(rows)
    }

    /// The plot as it is shown, in light colours whatever those of the screen are.
    func picture(isPDF: Bool) -> Data? {
        let copy = PlotView(frame: bounds)
        copy.appearance = NSAppearance(named: .aqua)
        // Not the same one, for nothing to change on the screen
        (copy.zoom.full, copy.zoom.x, copy.zoom.y) = (zoom.full, zoom.x, zoom.y)
        copy.showsGrid = showsGrid
        copy.update(data, isLogarithmic: isLogarithmic)
        let result = NSMutableData()
        var frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height + (data.legend.isEmpty ? 0 : 16))
        func draw(in context: CGContext) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            copy.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSColor.textBackgroundColor.setFill()
                frame.fill()
                copy.draw(copy.bounds)
                copy.drawLegend(top: frame.maxY, context)
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        if isPDF {
            guard let consumer = CGDataConsumer(data: result), let context = CGContext(consumer: consumer, mediaBox: &frame, nil) else { return nil }
            context.beginPDFPage(nil)
            draw(in: context)
            context.endPDFPage()
            context.closePDF()
            return result as Data
        }
        let scale = 3.0
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(frame.width * scale), height: Int(frame.height * scale), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        draw(in: context)
        guard let image = context.makeImage() else { return nil }
        let bitmap = NSBitmapImageRep(cgImage: image)
        // In points, for the resolution to be known
        bitmap.size = frame.size
        return bitmap.representation(using: .png, properties: [:])
    }

    /// Along the top, ending where the axes do.
    private func drawLegend(top: CGFloat, _ context: CGContext) {
        var x = plotArea.maxX
        for (label, colour) in data.legend.reversed() {
            let text = NSAttributedString(string: label, attributes: [.font: Self.font, .foregroundColor: NSColor.labelColor]), size = text.size()
            x -= size.width
            text.draw(at: CGPoint(x: x, y: top - 4 - size.height))
            context.setFillColor(colour.cgColor)
            context.fillEllipse(in: CGRect(x: x - 9, y: top - 4 - size.height / 2 - 3, width: 6, height: 6))
            x -= 20
        }
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        let area = plotArea
        if data.showsDensity, shading == nil, let series = data.series.first { shading = shade(series, area) }
        drawMap(area, context)
        drawAxes(area, context)
        drawScale(area, context)

        context.saveGState()
        context.clip(to: area)
        for band in bands(area) {
            context.setFillColor(NSColor.secondaryLabelColor.withAlphaComponent(0.15).cgColor)
            context.fill(CGRect(x: band.low, y: area.minY, width: band.high - band.low, height: area.height))
        }
        let colours: [NSColor] = [.controlAccentColor, .systemOrange, .systemGreen, .systemPurple]
        for series in data.series where series.isFlagged { draw(series, .tertiaryLabelColor, area, context) }
        let trusted = Array(data.series.filter { !$0.isFlagged }.enumerated())
        for (i, series) in trusted.filter(\.element.isBehind) + trusted.filter({ !$0.element.isBehind }) {
            if i == 0, let shading, let image = shading.image {
                context.interpolationQuality = .none
                context.draw(image, in: CGRect(origin: area.origin, size: shading.size))
            } else {
                draw(series, series.colour ?? colours[i % colours.count], area, context)
            }
        }
        drawMarkers(area, context)
        if let selected = selectedArea, selected.width > 2 {
            context.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor)
            context.fill(selected)
        }
        context.restoreGState()
    }

    /// Side of the cells to count the points in.
    private static let cellSize = 2.0

    /// Colours for the density: those next to the background would not be seen.
    private var densityColours: [UInt8] {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let table = Colormap.viridis.table, first = isDark ? 70 : 0, last = isDark ? 255 : 240
        return (0..<256).flatMap { i -> ArraySlice<UInt8> in
            let k = first + (last - first) * i / 255
            return table[(k * 4)..<(k * 4 + 4)]
        }
    }

    private static func image(_ pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    private func shade(_ series: PlotData.Series, _ area: CGRect) -> Shading {
        let density = PointDensity(x: series.x, y: series.y, xAxis: xAxis, yAxis: yAxis, isFlippedX: data.isFlippedX, isFlippedY: data.isInverted,
                                   columns: max(1, Int(area.width / Self.cellSize)), rows: max(1, Int(area.height / Self.cellSize)))
        guard density.isCrowded else { return Shading(image: nil, size: .zero, highest: 0, isExceeded: false) }
        let highest = max(density.typicalHighest, 2), scale = 255 / log(Double(highest)), colours = densityColours
        var pixels = [UInt8](repeating: 0, count: density.counts.count * 4)
        for row in 0..<density.rows {
            for column in 0..<density.columns {
                let count = density.counts[row * density.columns + column]
                guard count > 0 else { continue }
                // Rows of an image go from the top
                let to = ((density.rows - 1 - row) * density.columns + column) * 4, colour = min(Int(log(Double(count)) * scale), 255) * 4
                for i in 0..<4 { pixels[to + i] = colours[colour + i] }
            }
        }
        return Shading(image: Self.image(pixels, width: density.columns, height: density.rows), size: area.size, highest: highest,
                       isExceeded: (density.counts.max() ?? 0) > highest)
    }

    /// For the colours of a map and the labels of them.
    private static let scaleWidth = 90.0

    private func drawMap(_ area: CGRect, _ context: CGContext) {
        guard let map = data.map else { return }
        let colours = map.colormap.table, span = map.range.upperBound - map.range.lowerBound
        func fill(_ part: Double, _ rect: CGRect) {
            let i = min(max(Int(part * 255), 0), 255) * 4
            context.setFillColor(CGColor(srgbRed: Double(colours[i]) / 255, green: Double(colours[i + 1]) / 255, blue: Double(colours[i + 2]) / 255, alpha: 1))
            context.fill(rect)
        }
        context.saveGState()
        context.clip(to: area)
        // Without seams between them
        context.setShouldAntialias(false)
        let width = (map.x.upperBound - map.x.lowerBound) / Double(map.columns), height = (map.y.upperBound - map.y.lowerBound) / Double(map.rows)
        for (i, value) in map.values.enumerated() where value.isFinite {
            let x = map.x.lowerBound + Double(i % map.columns) * width, y = map.y.lowerBound + Double(i / map.columns) * height
            let from = place(x, y), to = place(x + width, y + height)
            fill(span > 0 ? (value - map.range.lowerBound) / span : 0.5, CGRect(x: from.x, y: from.y, width: to.x - from.x, height: to.y - from.y))
        }
        context.restoreGState()

        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: NSColor.secondaryLabelColor]
        let bar = CGRect(x: area.maxX + 14, y: area.minY, width: 10, height: area.height), steps = 64
        context.saveGState()
        context.setShouldAntialias(false)
        for i in 0..<steps { fill((Double(i) + 0.5) / Double(steps), CGRect(x: bar.minX, y: bar.minY + bar.height * Double(i) / Double(steps), width: bar.width, height: bar.height / Double(steps) + 1)) }
        context.restoreGState()
        let axis = PlotAxis(map.range)
        for tick in axis.ticks(count: max(2, Int(area.height / 27))) {
            let y = bar.minY + axis.position(tick.value) * bar.height, size = (tick.label as NSString).size(withAttributes: attributes)
            (tick.label as NSString).draw(at: CGPoint(x: bar.maxX + 4, y: y - size.height / 2), withAttributes: attributes)
        }
        let label = NSAttributedString(string: map.label + (axis.exponent == 0 ? "" : " × 1e\(axis.exponent)"), attributes: attributes)
        label.draw(at: CGPoint(x: bar.minX, y: 2))
    }

    /// What the colours of the density mean, next to the title of the horizontal axis.
    private func drawScale(_ area: CGRect, _ context: CGContext) {
        guard let shading, shading.image != nil, let bar = Self.image(densityColours, width: 256, height: 1) else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: NSColor.secondaryLabelColor]
        let last = NSAttributedString(string: "\(shading.highest)\(shading.isExceeded ? "+" : "") points", attributes: attributes)
        let first = NSAttributedString(string: "1", attributes: attributes)
        let end = area.maxX - last.size().width
        last.draw(at: CGPoint(x: end, y: 2))
        context.draw(bar, in: CGRect(x: end - 64, y: 5, width: 60, height: 6))
        first.draw(at: CGPoint(x: end - 68 - first.size().width, y: 2))
    }

    private func drawHistogram(_ series: PlotData.Series, _ colour: NSColor, _ area: CGRect, _ context: CGContext) {
        // Zero has no place on a logarithmic axis
        let zero = height(0), bottom = area.minY + (zero.isFinite ? zero : data.isInverted ? 1 : 0) * area.height
        // For those next to each other to have nothing between them
        func side(_ edge: Double) -> CGFloat {
            let part = across(edge)
            return area.minX + ((part.isFinite ? min(max(part, -1), 2) : data.isFlippedX ? 2 : -1) * area.width * 2).rounded() / 2
        }
        context.setFillColor(colour.withAlphaComponent(series.opacity ?? 0.6).cgColor)
        context.setStrokeColor(colour.cgColor)
        context.setLineWidth(0.5)
        for (i, value) in series.y.enumerated() where value > 0 {
            let a = side(series.edges[i]), b = side(series.edges[i + 1])
            guard max(a, b) >= area.minX, min(a, b) <= area.maxX else { continue }
            let length = area.minY + height(value) * area.height - bottom
            // A few rows are to be seen next to millions of them, and those selected best of all
            let seen = max(abs(length), series.isReadable || series.isBehind ? 1 : 3) * (data.isInverted ? -1 : 1)
            let bar = CGRect(x: min(a, b), y: bottom, width: max(abs(b - a), 0.5), height: seen).standardized
            context.fill(bar)
            if bar.width >= 4 { context.stroke(bar) }
        }
    }

    private func draw(_ series: PlotData.Series, _ colour: NSColor, _ area: CGRect, _ context: CGContext) {
        if series.style == .bars { return drawHistogram(series, colour, area, context) }
        let points = zip(series.x, series.y).map { CGPoint(x: area.minX + across($0) * area.width, y: area.minY + height($1) * area.height) }
        if series.style == .points {
            if let error = series.error { drawBars(series, error, colour, area, context) }
            let given = series.opacity ?? data.opacity, opacity = given ?? 0.6
            context.setFillColor((series.isFlagged ? colour : colour.withAlphaComponent(opacity)).cgColor)
            context.setStrokeColor(colour.withAlphaComponent(opacity).cgColor)
            context.setLineWidth(1)
            // Those falling on the same place are drawn once, as there may be millions
            let visible = area.insetBy(dx: -2, dy: -2), columns = Int(visible.width * 2) + 1
            var isTaken = [Bool](repeating: false, count: columns * (Int(visible.height * 2) + 1))
            if series.symbol == .disc, !series.isFlagged, points.count > Self.mostDrawn {
                return stamp(points, isOnce: given == nil, size: series.pointSize ?? data.pointSize, colour, opacity, area, context)
            }
            for point in points where visible.contains(point) {
                let place = Int((point.y - visible.minY) * 2) * columns + Int((point.x - visible.minX) * 2)
                if isTaken[place], given == nil { continue }
                isTaken[place] = true
                let size = series.pointSize ?? data.pointSize
                switch series.symbol {
                case .disc: context.fillEllipse(in: CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size))
                case .circle: context.strokeEllipse(in: CGRect(x: point.x - size / 2 - 1, y: point.y - size / 2 - 1, width: size + 2, height: size + 2))
                case .ring:
                    context.setStrokeColor(colour.cgColor)
                    context.setLineWidth(2)
                    context.strokeEllipse(in: CGRect(x: point.x - 6, y: point.y - 6, width: 12, height: 12))
                case .limit:
                    let x = point.x, y = point.y
                    context.addLines(between: [CGPoint(x: x - 3, y: y), CGPoint(x: x + 3, y: y)])
                    context.addLines(between: [CGPoint(x: x, y: y), CGPoint(x: x, y: y - 8)])
                    context.addLines(between: [CGPoint(x: x - 2.5, y: y - 5), CGPoint(x: x, y: y - 8), CGPoint(x: x + 2.5, y: y - 5)])
                    context.strokePath()
                }
            }
            return
        }
        if let error = series.error { drawBand(series, error, colour, area, context) }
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

    /// More points than this are put into an image, as drawing them one by one would take long.
    private static let mostDrawn = 20_000

    private func stamp(_ points: [CGPoint], isOnce: Bool, size: CGFloat, _ colour: NSColor, _ opacity: CGFloat, _ area: CGRect, _ context: CGContext) {
        guard let colour = colour.usingColorSpace(.sRGB) else { return }
        // In pixels of a usual screen, two for a point
        let radius = size, reach = Int(radius.rounded(.up)), side = 2 * reach + 1
        let width = Int(area.width * 2) + 2 * side, height = Int(area.height * 2) + 2 * side
        let disc: [Float] = (0..<side * side).map { i in
            let distance = hypot(Double(i % side - reach), Double(i / side - reach))
            return Float(min(max(radius + 0.5 - distance, 0), 1) * opacity)
        }
        // What is still seen through them
        var clear = [Float](repeating: 1, count: width * height), isTaken = [Bool](repeating: false, count: isOnce ? width * height : 0)
        for point in points {
            let x = (point.x - area.minX) * 2, y = (point.y - area.minY) * 2
            guard x > -Double(reach), y > -Double(reach), x < area.width * 2 + Double(reach), y < area.height * 2 + Double(reach) else { continue }
            let left = Int(x.rounded()) + side - reach, bottom = Int(y.rounded()) + side - reach
            if isOnce {
                if isTaken[bottom * width + left] { continue }
                isTaken[bottom * width + left] = true
            }
            for row in 0..<side {
                let to = (bottom + row) * width + left, from = row * side
                for i in 0..<side { clear[to + i] *= 1 - disc[from + i] }
            }
        }
        let parts = [colour.redComponent, colour.greenComponent, colour.blueComponent, 1].map { Float($0 * 255) }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0..<height {
            for column in 0..<width {
                let covered = 1 - clear[row * width + column]
                guard covered > 0 else { continue }
                // Rows of an image go from the top
                let to = ((height - 1 - row) * width + column) * 4
                for i in 0..<4 { pixels[to + i] = UInt8(parts[i] * covered) }
            }
        }
        guard let image = Self.image(pixels, width: width, height: height) else { return }
        let edge = CGFloat(side) / 2
        context.draw(image, in: CGRect(x: area.minX - edge, y: area.minY - edge, width: CGFloat(width) / 2, height: CGFloat(height) / 2))
    }

    private func drawBars(_ series: PlotData.Series, _ error: [Double], _ colour: NSColor, _ area: CGRect, _ context: CGContext) {
        context.setStrokeColor(colour.withAlphaComponent(0.5).cgColor)
        context.setLineWidth(1)
        for i in series.x.indices where error[i].isFinite {
            let high = place(series.x[i], series.y[i] + error[i]), low = place(series.x[i], series.y[i] - error[i])
            guard high.y.isFinite, high.x >= area.minX, high.x <= area.maxX else { continue }
            // On a logarithmic scale the lower limit may have no place
            context.strokeLineSegments(between: [high, CGPoint(x: high.x, y: low.y.isFinite ? low.y : (data.isInverted ? area.maxY : area.minY))])
        }
    }

    /// Mean errors around the mean values, by the columns of the screen.
    private func drawBand(_ series: PlotData.Series, _ error: [Double], _ colour: NSColor, _ area: CGRect, _ context: CGContext) {
        var upper: [CGPoint] = [], lower: [CGPoint] = []
        func finish() {
            if upper.count > 1 {
                context.addLines(between: upper + lower.reversed())
                context.closePath()
                context.fillPath()
            }
            (upper, lower) = ([], [])
        }
        context.setFillColor(colour.withAlphaComponent(0.2).cgColor)
        var i = 0
        while i < series.x.count {
            let column = place(series.x[i], 0).x.rounded(.down)
            var x = 0.0, y = 0.0, e = 0.0, count = 0.0
            repeat {
                if series.y[i].isFinite, error[i].isFinite { x += series.x[i]; y += series.y[i]; e += error[i]; count += 1 }
                i += 1
            } while i < series.x.count && place(series.x[i], 0).x.rounded(.down) == column
            guard count > 0, column >= area.minX - 50, column <= area.maxX + 50 else {
                if count == 0 { finish() }
                continue
            }
            let high = place(x / count, (y + e) / count), low = place(x / count, (y - e) / count)
            // On a logarithmic scale the lower limit may have no place
            guard high.y.isFinite else { continue }
            upper.append(high)
            lower.append(CGPoint(x: high.x, y: low.y.isFinite ? low.y : (data.isInverted ? area.maxY : area.minY)))
        }
        finish()
    }

    /// The parts in sight of the markers that are bands.
    private func bands(_ area: CGRect) -> [(low: CGFloat, high: CGFloat, marker: PlotData.Marker)] {
        data.markers.compactMap { marker in
            guard let end = marker.end else { return nil }
            let ends = [marker.x, end].map { area.minX + across($0) * area.width }
            let low = max(min(ends[0], ends[1]), area.minX), high = min(max(ends[0], ends[1]), area.maxX)
            return low < high ? (low, high, marker) : nil
        }
    }

    private func drawMarkers(_ area: CGRect, _ context: CGContext) {
        var labelled: [CGFloat] = []
        let lines = data.markers.filter { $0.end == nil }.map { (x: area.minX + across($0.x) * area.width, marker: $0) }
        // Names of the bands are inside, at the left
        let names = bands(area).map { (x: min($0.low + 14, ($0.low + $0.high) / 2 + 7), marker: $0.marker) }
        // Those dimmed have their labels where the others leave place
        for (x, marker) in (lines + names).sorted(by: { ($0.marker.isDimmed ? 1 : 0, $0.x) < ($1.marker.isDimmed ? 1 : 0, $1.x) }) {
            guard x >= area.minX, x <= area.maxX else { continue }
            let colour = marker.isDimmed ? NSColor.secondaryLabelColor : NSColor.systemRed
            if marker.end == nil {
                context.setStrokeColor(colour.withAlphaComponent(0.6).cgColor)
                context.setLineWidth(0.75)
                context.setLineDash(phase: 0, lengths: [4, 3])
                context.strokeLineSegments(between: [CGPoint(x: x, y: area.minY), CGPoint(x: x, y: area.maxY)])
                context.setLineDash(phase: 0, lengths: [])
            }
            // Labels that would overlap wait for a closer look
            guard labelled.allSatisfy({ abs(x - $0) >= 12 }) else { continue }
            labelled.append(x)
            let label = NSAttributedString(string: marker.label, attributes: [.font: Self.font, .foregroundColor: colour])
            context.saveGState()
            context.translateBy(x: x - 1, y: area.maxY - label.size().width - 3)
            context.rotate(by: .pi / 2)
            label.draw(at: .zero)
            context.restoreGState()
        }
    }

    private func drawAxes(_ area: CGRect, _ context: CGContext) {
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: NSColor.secondaryLabelColor]
        context.setLineWidth(0.5)
        context.setStrokeColor(NSColor.labelColor.withAlphaComponent(showsGrid ? 0.12 : 0.5).cgColor)
        let count = max(2, Int(area.width / 90)), dates = data.isLogarithmicX ? nil : data.dates?.ticks(xAxis.range, count: count)
        drawNames(area, attributes, context)
        for tick in data.names.isEmpty ? dates?.ticks ?? xAxis.ticks(count: count) : [] {
            let x = area.minX + across(tick.value) * area.width
            context.strokeLineSegments(between: [CGPoint(x: x, y: area.minY), CGPoint(x: x, y: showsGrid ? area.maxY : area.minY + 5)])
            let size = (tick.label as NSString).size(withAttributes: attributes)
            (tick.label as NSString).draw(at: CGPoint(x: min(x - size.width / 2, bounds.maxX - size.width - 2), y: area.minY - size.height - 2),
                                          withAttributes: attributes)
        }
        for tick in yAxis.ticks(count: max(2, Int(area.height / 27))) {
            let y = area.minY + height(tick.value) * area.height
            context.strokeLineSegments(between: [CGPoint(x: area.minX, y: y), CGPoint(x: showsGrid ? area.maxX : area.minX + 5, y: y)])
            let size = (tick.label as NSString).size(withAttributes: attributes)
            (tick.label as NSString).draw(at: CGPoint(x: area.minX - size.width - 4, y: y - size.height / 2), withAttributes: attributes)
        }
        context.setStrokeColor(NSColor.tertiaryLabelColor.cgColor)
        context.stroke(area)

        func title(_ text: String, _ axis: PlotAxis) -> NSAttributedString {
            NSAttributedString(string: axis.exponent == 0 ? text : "\(text) × 1e\(axis.exponent)", attributes: attributes)
        }
        let x = dates.map { NSAttributedString(string: ($0.day.map { $0 + "   " } ?? "") + (data.dates?.title ?? ""), attributes: attributes) } ?? title(data.xLabel, xAxis), y = title(data.yLabel, yAxis)
        x.draw(at: CGPoint(x: area.midX - x.size().width / 2, y: 2))
        context.saveGState()
        context.translateBy(x: 4, y: area.midY - y.size().width / 2)
        context.rotate(by: .pi / 2)
        y.draw(at: CGPoint(x: 0, y: -y.size().height))
        context.restoreGState()
    }
}
