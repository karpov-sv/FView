import FITSKit
import MetalKit
import SwiftUI

struct ImageCanvasView: NSViewRepresentable {
    let viewer: ViewerModel
    let model: ImageModel

    func makeNSView(context: Context) -> ImageCanvas {
        let canvas = ImageCanvas(viewer: viewer, model: model)
        viewer.canvas = canvas
        return canvas
    }

    func updateNSView(_ canvas: ImageCanvas, context: Context) {
        // Reading them here is what makes SwiftUI call this when they change
        canvas.update(overview: model.overview, cuts: model.cuts, display: model.display, showsPanner: viewer.showsPanner)
        canvas.update(lines: model.markers(viewer.lineMarks))
        canvas.update(orientation: viewer.isNorthUp ? model.northUp ?? .identity : .identity)
        canvas.update(showsGrid: viewer.showsGrid, showsCompass: viewer.showsCompass)
        canvas.update(marks: viewer.catalogue?.marks, selected: viewer.catalogue?.selection.rows ?? [])
        canvas.update(tool: viewer.tool, line: model.cut?.line, aperture: model.centeredAperture,
                      marked: model.marked.flatMap { model.profile?.point($0)?.position })
    }
}

/// Shows an image, to be zoomed and moved.
///
/// The reduced image is always drawn, with tiles of the resolution that the zoom needs over it as they get read.
final class ImageCanvas: MTKView {
    private struct Tile: Hashable {
        /// Indices of the tile among those of the same binning.
        let x, y, binning: Int
    }

    private static let tileSize = 512
    /// Of a megabyte each.
    private static let tilesKept = 256

    private let viewer: ViewerModel
    private let model: ImageModel
    private let renderer = ImageRenderer.shared
    private var cuts: (low: Double, high: Double) = (0, 1)
    private var settings = DisplaySettings()
    private var showsPanner = true
    private lazy var panner = PannerView(imageSize: CGSize(width: model.width, height: model.height)) { [weak self] point in
        self?.move(to: point)
    }

    private var tool = ImageTool.pan
    /// The cuts as drawn: those of the model, or one being drawn for the first time.
    private var line: LineCut?
    private var aperture: Aperture?
    private var marked: CGPoint?
    /// Of the catalogue, and how far apart they are on average, in pixels.
    private var marks: (id: UUID, buffer: MTLBuffer, count: Int, spacing: Double)?
    /// Rows of the catalogue, and the rings around their marks.
    private var selectedRows = IndexSet()
    private var selected: (buffer: MTLBuffer, count: Int)?
    /// Where the button was pressed, while it may still be a click.
    private var pressed: CGPoint?
    /// The mark under the pointer.
    private var hoveredMark: CGPoint?
    private var lineDrag: LineDrag?
    private var circleDrag: CircleDrag?
    /// The box to zoom into, in the view.
    private var zoomDrag: (start: CGPoint, end: CGPoint)?
    /// Spectral ones, by the pixel along the spectrum.
    private var spectralLines: [(pixel: CGFloat, marker: PlotData.Marker)] = []
    private let lineOverlay = LineOverlay()
    private let skyOverlay = SkyOverlay()
    private var showsGrid = false, showsCompass = false
    private let lineLayer = CAShapeLayer(), markLayer = CAShapeLayer()

    private enum LineDrag {
        /// Not a line yet, for a mere click not to replace the old one.
        case new, from, to
        /// From where the line and the pointer were.
        case whole(LineCut, CGPoint)
    }

    private struct CircleDrag {
        enum Part {
            /// Around the point pressed, as far as the drag goes.
            case new
            case radius(Aperture)
            /// From where the circle was.
            case whole(Aperture)
        }

        let part: Part
        /// Where the pointer was, in the image.
        let start: CGPoint
        /// Whether to leave the centre where it is pointed at.
        let isExact: Bool
        /// Without it this is a click, which always makes a new circle.
        var hasMoved = false
    }

    private var overview: MTLTexture?
    private var overviewBinning = 1
    private var plane = 0
    /// Nil for tiles that could not be read.
    private var tiles: [Tile: MTLTexture?] = [:]
    private var lastUse: [Tile: Int] = [:]
    private var frameNumber = 0
    private var wanted: [Tile] = []
    private var isReading = false

    /// The point of the image in the middle of the view, in pixels from its corner.
    private var center: CGPoint
    /// Points of the screen for a pixel.
    private var scale: CGFloat = 1
    private var orientation = Orientation.identity
    /// The point of the image where a drag began.
    private var grabbed = CGPoint.zero
    /// Whether to keep the whole image visible when the size changes.
    private var isFitted = true

    init(viewer: ViewerModel, model: ImageModel) {
        self.viewer = viewer
        self.model = model
        center = CGPoint(x: Double(model.width) / 2, y: Double(model.height) / 2)
        super.init(frame: .zero, device: renderer?.device)
        colorPixelFormat = .bgra8Unorm
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        // Draws only when something changes
        isPaused = true
        enableSetNeedsDisplay = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
        wantsLayer = true
        for (sublayer, colour) in [(lineLayer, NSColor.systemGreen), (markLayer, .systemRed)] {
            sublayer.strokeColor = colour.cgColor
            sublayer.fillColor = nil
            sublayer.lineWidth = 1.5
            // To be seen over anything
            sublayer.shadowColor = .black
            sublayer.shadowOpacity = 0.8
            sublayer.shadowRadius = 1
            sublayer.shadowOffset = .zero
            layer?.addSublayer(sublayer)
        }
        for overlay in [skyOverlay, lineOverlay] {
            overlay.autoresizingMask = [.width, .height]
            addSubview(overlay)
        }
        panner.isHidden = true
        addSubview(panner)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    func update(overview new: FITSPlane?, cuts: (low: Double, high: Double), display: DisplaySettings, showsPanner: Bool) {
        self.showsPanner = showsPanner
        self.cuts = cuts
        settings = display
        if let new {
            if overview == nil || new.planeIndex != plane {
                overview = renderer?.texture(new.pixels, width: new.width, height: new.height)
                overviewBinning = new.binning
                plane = new.planeIndex
                tiles = [:]
                lastUse = [:]
            }
        } else {
            overview = nil
        }
        panner.update(texture: overview, binning: overviewBinning, cuts: cuts, display: display)
        placePanner()
        needsDisplay = true
    }

    /// Around the middle of the view.
    func update(orientation new: Orientation) {
        guard new != orientation else { return }
        orientation = new
        // SwiftUI is updating now, when its state is not to be changed
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if isFitted { fit() } else { moved() }
        }
    }

    func update(showsGrid: Bool, showsCompass: Bool) {
        guard showsGrid != self.showsGrid || showsCompass != self.showsCompass else { return }
        (self.showsGrid, self.showsCompass) = (showsGrid, showsCompass)
        placeSky()
    }

    private func placeSky() {
        skyOverlay.update(model.sky, showsGrid: showsGrid, showsCompass: showsCompass, corners: corners, scale: scale) { [unowned self] in imagePoint($0) }
    }

    func update(lines: [PlotData.Marker]) {
        guard let axis = model.spectral?.axis else { return }
        spectralLines = lines.map { (axis.pixel(value: $0.x) - 0.5, $0) }.filter { $0.0.isFinite }
        placeLines()
    }

    private func placeLines() {
        guard let isHorizontal = model.spectral?.isHorizontal else { return }
        let low = viewPoint(.zero), high = viewPoint(CGPoint(x: model.width, y: model.height))
        lineOverlay.update(spectralLines.map { pixel, marker in
            let at = viewPoint(CGPoint(x: pixel, y: pixel))
            return .init(position: isHorizontal ? at.x : at.y, label: marker.label, isDimmed: marker.isDimmed)
        }, over: CGRect(x: low.x, y: low.y, width: high.x - low.x, height: high.y - low.y), isHorizontal: isHorizontal)
    }

    func update(tool: ImageTool, line: LineCut?, aperture: Aperture?, marked: CGPoint?) {
        if tool != self.tool {
            self.tool = tool
            window?.invalidateCursorRects(for: self)
        }
        if lineDrag == nil { self.line = line }
        if circleDrag == nil { self.aperture = aperture }
        self.marked = marked
        placeCuts()
    }

    func update(marks new: CatalogueMarks?, selected rows: IndexSet) {
        let isSame = new?.id == marks?.id, isSelected = rows == selectedRows
        guard !isSame || !isSelected else { return }
        if !isSame {
            marks = new.flatMap { new in
                guard let buffer = renderer?.buffer(new.points) else { return nil }
                return (new.id, buffer, new.points.count, (Double(model.width) * Double(model.height) / Double(new.points.count)).squareRoot())
            }
            hoveredMark = nil
            placeCuts()
        }
        selectedRows = rows
        let points = new.map { new in new.indices(of: rows).map { new.points[$0] } } ?? []
        selected = renderer?.buffer(points).map { ($0, points.count) }
        // Selected in the table, and out of sight here
        if !isSelected, !isFitted, let first = points.first {
            let isSeen = points.contains { bounds.contains(viewPoint(CGPoint(x: Double($0.x), y: Double($0.y)))) }
            // SwiftUI is updating now, when its state is not to be changed
            if !isSeen { DispatchQueue.main.async { [weak self] in self?.move(to: CGPoint(x: Double(first.x), y: Double(first.y))) } }
        }
        needsDisplay = true
    }

    /// Selects the row of the mark, if this was a click and not a drag.
    private func endClick(_ event: NSEvent) {
        guard pressed != nil else { return }
        pressed = nil
        let isExtending = !event.modifierFlags.isDisjoint(with: [.command, .shift])
        viewer.catalogue?.select(at: imagePoint(location(event)), within: (markRadius + 3) / scale, isExtending: isExtending)
    }

    /// Smaller where there would be no place for them.
    private var markRadius: CGFloat { min(6, max(1.5, 0.35 * scale * (marks?.spacing ?? 0))) }

    // MARK: Cuts

    private func viewPoint(_ point: CGPoint) -> CGPoint {
        let from = orientation.applied(CGVector(dx: point.x - center.x, dy: point.y - center.y))
        return CGPoint(x: bounds.midX + from.dx * scale, y: bounds.midY + from.dy * scale)
    }

    /// Of the image in the view, around it.
    private var corners: [CGPoint] {
        let width = CGFloat(model.width), height = CGFloat(model.height)
        return [CGPoint.zero, CGPoint(x: width, y: 0), CGPoint(x: width, y: height), CGPoint(x: 0, y: height)].map(viewPoint)
    }

    private func placeCuts() {
        let path = CGMutablePath(), mark = CGMutablePath()
        if let line {
            let from = viewPoint(line.from), to = viewPoint(line.to), radius = 4.0
            let length = hypot(to.x - from.x, to.y - from.y)
            for end in [from, to] {
                path.addEllipse(in: CGRect(x: end.x - radius, y: end.y - radius, width: 2 * radius, height: 2 * radius))
            }
            if length > 2 * radius {
                let dx = (to.x - from.x) / length, dy = (to.y - from.y) / length
                let tip = CGPoint(x: to.x - dx * radius, y: to.y - dy * radius)
                path.move(to: CGPoint(x: from.x + dx * radius, y: from.y + dy * radius))
                path.addLine(to: tip)
                // The band averaged over, if it can be told from the line
                let half = CGFloat(line.width) / 2 * scale
                if line.width > 1, half > 2 {
                    for side in [-half, half] {
                        path.move(to: CGPoint(x: from.x - dy * side, y: from.y + dx * side))
                        path.addLine(to: CGPoint(x: to.x - dy * side, y: to.y + dx * side))
                    }
                }
                // An arrow, as the profile has a direction
                if length > 30 {
                    path.move(to: CGPoint(x: tip.x - 9 * dx - 4 * dy, y: tip.y - 9 * dy + 4 * dx))
                    path.addLine(to: tip)
                    path.addLine(to: CGPoint(x: tip.x - 9 * dx + 4 * dy, y: tip.y - 9 * dy - 4 * dx))
                }
            }
        }
        if let aperture {
            let center = viewPoint(aperture.center), radius = aperture.radius * scale
            path.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
            // The centre, unless there is no room for it
            if radius > 12 {
                for (dx, dy) in [(4.0, 0.0), (0.0, 4.0)] {
                    path.move(to: CGPoint(x: center.x - dx, y: center.y - dy))
                    path.addLine(to: CGPoint(x: center.x + dx, y: center.y + dy))
                }
            }
        }
        if let zoomBox { path.addRect(zoomBox) }
        if let marked {
            let at = viewPoint(marked)
            mark.addEllipse(in: CGRect(x: at.x - 5, y: at.y - 5, width: 10, height: 10))
        }
        if let hoveredMark {
            let at = viewPoint(hoveredMark), radius = markRadius + 3
            mark.addEllipse(in: CGRect(x: at.x - radius, y: at.y - radius, width: 2 * radius, height: 2 * radius))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lineLayer.path = path
        markLayer.path = mark
        CATransaction.commit()
    }

    private var zoomBox: CGRect? {
        guard let drag = zoomDrag else { return nil }
        let box = CGRect(x: min(drag.start.x, drag.end.x), y: min(drag.start.y, drag.end.y),
                         width: abs(drag.end.x - drag.start.x), height: abs(drag.end.y - drag.start.y)).intersection(bounds)
        // Anything smaller is a click
        return max(box.width, box.height) > 5 ? box : nil
    }

    private func endZoomDrag() {
        guard zoomDrag != nil else { return }
        let box = zoomBox
        zoomDrag = nil
        placeCuts()
        guard let box else { return }
        let middle = imagePoint(CGPoint(x: box.midX, y: box.midY))
        setScale(scale * min(bounds.width / max(box.width, 1), bounds.height / max(box.height, 1)), around: CGPoint(x: box.midX, y: box.midY))
        move(to: middle)
    }

    private func beginLineDrag(_ at: CGPoint) {
        grabbed = imagePoint(at)
        lineDrag = .new
        guard let line else { return }
        let from = viewPoint(line.from), to = viewPoint(line.to), reach = 9.0
        if hypot(at.x - to.x, at.y - to.y) < reach {
            lineDrag = .to
        } else if hypot(at.x - from.x, at.y - from.y) < reach {
            lineDrag = .from
        } else {
            let dx = to.x - from.x, dy = to.y - from.y, square = max(dx * dx + dy * dy, 1)
            let t = min(max(((at.x - from.x) * dx + (at.y - from.y) * dy) / square, 0), 1)
            if hypot(at.x - from.x - t * dx, at.y - from.y - t * dy) < reach { lineDrag = .whole(line, grabbed) }
        }
    }

    private func continueLineDrag(_ event: NSEvent) {
        guard let lineDrag else { return }
        let width = CGFloat(model.width), height = CGFloat(model.height)
        func inside(_ point: CGPoint) -> CGPoint { CGPoint(x: min(max(point.x, 0), width), y: min(max(point.y, 0), height)) }
        let at = imagePoint(location(event))
        /// With Shift, only at multiples of 45 degrees from the other end.
        func end(_ other: CGPoint) -> CGPoint {
            guard event.modifierFlags.contains(.shift) else { return inside(at) }
            // As they are on the screen
            let from = orientation.applied(CGVector(dx: at.x - other.x, dy: at.y - other.y))
            let angle = (atan2(from.dy, from.dx) / (.pi / 4)).rounded() * .pi / 4
            let along = from.dx * cos(angle) + from.dy * sin(angle)
            let to = orientation.reversed(CGVector(dx: along * cos(angle), dy: along * sin(angle)))
            return inside(CGPoint(x: other.x + to.dx, y: other.y + to.dy))
        }
        switch lineDrag {
        case .new:
            guard hypot(at.x - grabbed.x, at.y - grabbed.y) * scale > 3 else { return }
            let from = inside(grabbed)
            line = LineCut(from: from, to: end(from), width: viewer.lineWidth)
            self.lineDrag = .to
        case .to: if let from = line?.from { line?.to = end(from) }
        case .from: if let to = line?.to { line?.from = end(to) }
        case .whole(let old, let start):
            // The whole of it stays in the image
            let dx = min(max(at.x - start.x, -min(old.from.x, old.to.x)), width - max(old.from.x, old.to.x))
            let dy = min(max(at.y - start.y, -min(old.from.y, old.to.y)), height - max(old.from.y, old.to.y))
            line = LineCut(from: CGPoint(x: old.from.x + dx, y: old.from.y + dy), to: CGPoint(x: old.to.x + dx, y: old.to.y + dy),
                           width: old.width)
        }
        placeCuts()
        // The first line appears in the model only when done, as the plot then takes a part of this view
        if model.cut != nil { model.cut = line.map(Cut.line) }
    }

    private func beginCircleDrag(_ event: NSEvent) {
        let at = location(event)
        var part = CircleDrag.Part.new
        if let aperture {
            let center = viewPoint(aperture.center), distance = hypot(at.x - center.x, at.y - center.y), radius = aperture.radius * scale
            if abs(distance - radius) < min(7, max(3, radius / 2)) {
                part = .radius(aperture)
            } else if distance < radius {
                part = .whole(aperture)
            }
        }
        circleDrag = CircleDrag(part: part, start: imagePoint(at), isExact: event.modifierFlags.contains(.option))
    }

    private func continueCircleDrag(_ event: NSEvent) {
        guard var drag = circleDrag else { return }
        let at = imagePoint(location(event)), dx = at.x - drag.start.x, dy = at.y - drag.start.y
        if !drag.hasMoved, hypot(dx, dy) * scale < 3 { return }
        drag.hasMoved = true
        circleDrag = drag
        func limited(_ radius: Double) -> Double { min(max(radius, Aperture.radii.lowerBound), Aperture.radii.upperBound) }
        var new: Aperture
        switch drag.part {
        case .new:
            guard isInside(drag.start) else { return }
            new = newAperture(at: drag.start, isExact: drag.isExact, radius: limited(hypot(dx, dy)))
        case .radius(let old):
            new = old
            new.radius = limited(hypot(at.x - old.center.x, at.y - old.center.y))
        case .whole(let old):
            new = old
            new.center = CGPoint(x: min(max(old.center.x + dx, 0), CGFloat(model.width) - 0.001),
                                 y: min(max(old.center.y + dy, 0), CGFloat(model.height) - 0.001))
        }
        new.reach = reach(new.radius)
        viewer.apertureRadius = new.radius
        aperture = new
        placeCuts()
        if model.cut != nil { model.cut = .radial(new) }
    }

    private func endCircleDrag() {
        guard let drag = circleDrag else { return }
        circleDrag = nil
        if !drag.hasMoved, isInside(drag.start) {
            aperture = newAperture(at: drag.start, isExact: drag.isExact, radius: viewer.apertureRadius)
        }
        if let aperture { model.cut = .radial(aperture) }
        // The model may have it centred already
        aperture = model.centeredAperture
        placeCuts()
    }

    private func newAperture(at point: CGPoint, isExact: Bool, radius: Double) -> Aperture {
        Aperture(center: point, radius: radius, isCentering: viewer.isCentering && !isExact, reach: reach(radius))
    }

    /// Far enough for a source to be found when pointing at it is not precise, the image being reduced.
    private func reach(_ radius: Double) -> Double { min(max(min(radius / 2, 10), 6 / scale), 100) }

    private func isInside(_ point: CGPoint) -> Bool {
        point.x >= 0 && point.y >= 0 && point.x < CGFloat(model.width) && point.y < CGFloat(model.height)
    }

    override func mouseUp(with event: NSEvent) {
        endClick(event)
        endZoomDrag()
        endCircleDrag()
        guard lineDrag != nil else { return }
        lineDrag = nil
        if let line { model.cut = .line(line) }
    }

    override func keyDown(with event: NSEvent) {
        // Escape and both kinds of Delete
        if [53, 51, 117].contains(event.keyCode), model.cut != nil { model.cut = nil }
        else if event.keyCode == 53, let selection = viewer.catalogue?.selection, !selection.rows.isEmpty { selection.rows = [] }
        else { super.keyDown(with: event) }
    }

    override func resetCursorRects() {
        if tool != .pan { addCursorRect(bounds, cursor: .crosshair) }
    }

    // MARK: Geometry

    private var backing: CGFloat { window?.backingScaleFactor ?? 2 }
    private var fittingScale: CGFloat {
        let extent = orientation.extent(CGSize(width: model.width, height: model.height))
        return min(bounds.width / extent.width, bounds.height / extent.height)
    }

    private func imagePoint(_ point: CGPoint) -> CGPoint {
        let from = orientation.reversed(CGVector(dx: (point.x - bounds.midX) / scale, dy: (point.y - bounds.midY) / scale))
        return CGPoint(x: center.x + from.dx, y: center.y + from.dy)
    }

    /// The part of the image around all that is in sight, and maybe past its sides.
    private var sight: CGRect {
        let ends = [CGPoint.zero, CGPoint(x: bounds.maxX, y: 0), CGPoint(x: 0, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.maxY)].map(imagePoint)
        let xs = ends.map(\.x), ys = ends.map(\.y)
        return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    }

    /// Changes the scale, with the given point of the view staying where it is.
    private func setScale(_ new: CGFloat, around point: CGPoint) {
        guard fittingScale > 0 else { return }
        let fixed = imagePoint(point)
        scale = min(max(new, min(fittingScale, 1 / backing) / 2), 64)
        let now = imagePoint(point)
        center = CGPoint(x: center.x + fixed.x - now.x, y: center.y + fixed.y - now.y)
        isFitted = false
        moved()
    }

    private func moved() {
        center.x = min(max(center.x, 0), CGFloat(model.width))
        center.y = min(max(center.y, 0), CGFloat(model.height))
        let zoom = Double(scale * backing)
        if model.zoom != zoom { model.zoom = zoom }
        let sight = sight
        if model.sight != sight { model.sight = sight }
        func range(_ low: CGFloat, _ high: CGFloat, _ length: Int) -> Range<Int> {
            let first = min(max(Int(low.rounded(.down)), 0), length - 1)
            return first..<min(max(Int(high.rounded(.up)), first + 1), length)
        }
        if !bounds.isEmpty { model.visible = .init(x: range(sight.minX, sight.maxX, model.width), y: range(sight.minY, sight.maxY, model.height)) }
        placePanner()
        placeCuts()
        placeLines()
        placeSky()
        needsDisplay = true
    }

    private func move(to point: CGPoint) {
        center = point
        isFitted = false
        moved()
    }

    /// The panner is only there when some of the image is out of sight.
    private func placePanner() {
        let isWhole = corners.allSatisfy(bounds.insetBy(dx: -1, dy: -1).contains)
        panner.isHidden = !showsPanner || overview == nil || isWhole
        if !panner.isHidden {
            panner.place(in: bounds, center: center, sight: CGSize(width: bounds.width / scale, height: bounds.height / scale), orientation: orientation)
        }
    }

    private func fit() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        scale = fittingScale
        center = CGPoint(x: CGFloat(model.width) / 2, y: CGFloat(model.height) / 2)
        moved()
    }

    func zoomToFit() {
        isFitted = true
        fit()
    }

    func zoom(by factor: CGFloat) { setScale(scale * factor, around: CGPoint(x: bounds.midX, y: bounds.midY)) }
    func zoomToActualPixels() { setScale(1 / backing, around: CGPoint(x: bounds.midX, y: bounds.midY)) }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        // SwiftUI may be laying out, when its state is not to be changed
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if isFitted { fit() } else { moved() }
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        DispatchQueue.main.async { [weak self] in self?.moved() }
    }

    // MARK: Events

    private func location(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    private func isOverPanner(_ event: NSEvent) -> Bool { !panner.isHidden && panner.frame.contains(location(event)) }

    /// What to zoom around: the pointer, unless it is over the panner.
    private func anchor(_ event: NSEvent) -> CGPoint {
        isOverPanner(event) ? CGPoint(x: bounds.midX, y: bounds.midY) : location(event)
    }

    override func scrollWheel(with event: NSEvent) {
        if event.hasPreciseScrollingDeltas && !event.modifierFlags.contains(.command) {
            let by = orientation.reversed(CGVector(dx: event.scrollingDeltaX / scale, dy: -event.scrollingDeltaY / scale))
            center.x -= by.dx
            center.y -= by.dy
            isFitted = false
            moved()
        } else {
            let step = event.hasPreciseScrollingDeltas ? 0.01 : 0.1
            setScale(scale * exp(event.scrollingDeltaY * step), around: anchor(event))
        }
        point(event)
    }

    override func magnify(with event: NSEvent) { setScale(scale * (1 + event.magnification), around: anchor(event)) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 { zoomToFit() }
        // With the tool for circles a click makes one
        pressed = event.clickCount == 1 && tool != .radial ? location(event) : nil
        switch tool {
        case .pan: grabbed = imagePoint(location(event))
        case .zoom: zoomDrag = (location(event), location(event))
        case .line: beginLineDrag(location(event))
        case .radial: beginCircleDrag(event)
        }
    }

    /// Keeps the grabbed point under the pointer.
    override func mouseDragged(with event: NSEvent) {
        if let start = pressed, hypot(location(event).x - start.x, location(event).y - start.y) > 3 { pressed = nil }
        if zoomDrag != nil {
            zoomDrag?.end = location(event)
            placeCuts()
            point(event)
            return
        }
        if lineDrag != nil || circleDrag != nil {
            continueLineDrag(event)
            continueCircleDrag(event)
            point(event)
            return
        }
        let now = imagePoint(location(event))
        center.x += grabbed.x - now.x
        center.y += grabbed.y - now.y
        isFitted = false
        moved()
        point(event)
    }

    /// Sideways for the brightness, up and down for the contrast, as in ds9.
    override func rightMouseDragged(with event: NSEvent) {
        let width = cuts.high - cuts.low
        let middle = (cuts.low + cuts.high) / 2 + event.deltaX / max(bounds.width, 1) * width
        let half = width / 2 * exp(event.deltaY / 200)
        model.setCuts(low: middle - half, high: middle + half)
        // Not to lose movements until SwiftUI passes them back
        cuts = model.cuts
    }

    override func mouseMoved(with event: NSEvent) { point(event) }
    override func mouseExited(with event: NSEvent) {
        model.point(at: nil)
        hoverMark(at: nil)
    }

    private func hoverMark(at point: CGPoint?) {
        let new = viewer.catalogue?.hover(at: point, within: (markRadius + 3) / scale)
        guard new != hoveredMark else { return }
        hoveredMark = new
        placeCuts()
    }

    private func point(_ event: NSEvent) {
        let at = isOverPanner(event) ? panner.imagePoint(panner.convert(event.locationInWindow, from: nil)) : imagePoint(location(event))
        model.point(at: (Double(at.x), Double(at.y)))
        hoverMark(at: isOverPanner(event) ? nil : at)
    }

    // MARK: Drawing

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let renderer, let pass = currentRenderPassDescriptor, let drawable = currentDrawable else { return }
        let (quads, marks) = parts()
        renderer.draw(quads, marks: marks, cuts: cuts, display: settings, backdrop: Backdrop(for: self), pass: pass, drawable: drawable)
    }

    /// What there is to be seen of the image, in the pixels of the screen, with the marks and the cuts.
    func picture() async -> CGImage? {
        // The tiles of it may still be on their way
        for _ in 0..<200 where !wanted.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
        let width = Int(bounds.width * backing), height = Int(bounds.height * backing), (quads, marks) = parts()
        guard let renderer, overview != nil, width > 0, height > 0, let data = NSMutableData(length: width * height * 4),
              renderer.draw(quads, marks: marks, cuts: cuts, display: settings, backdrop: Backdrop(for: self), width: width, height: height, into: data.mutableBytes),
              let image = ImagePicture.image(data, width: width, height: height),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: image.colorSpace!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: backing, y: backing)
        // Without what is around the image, which is not a rectangle if turned
        context.saveGState()
        context.addLines(between: corners)
        context.clip()
        context.draw(image, in: bounds)
        context.restoreGState()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        skyOverlay.draw(in: context)
        lineOverlay.draw(in: context)
        NSGraphicsContext.restoreGraphicsState()
        if let path = lineLayer.path, let colour = lineLayer.strokeColor {
            context.setShadow(offset: .zero, blur: 2 * backing, color: NSColor.black.withAlphaComponent(0.8).cgColor)
            context.setStrokeColor(colour)
            context.setLineWidth(lineLayer.lineWidth)
            context.addPath(path)
            context.strokePath()
        }
        // Rows of a picture go from the top
        let xs = corners.map(\.x), ys = corners.map(\.y), low = CGPoint(x: xs.min()!, y: ys.min()!), high = CGPoint(x: xs.max()!, y: ys.max()!)
        let part = CGRect(x: low.x * backing, y: CGFloat(height) - high.y * backing, width: (high.x - low.x) * backing, height: (high.y - low.y) * backing)
        return context.makeImage()?.cropping(to: part.intersection(CGRect(x: 0, y: 0, width: width, height: height)).integral)
    }

    private func parts() -> ([ImageRenderer.Quad], [ImageRenderer.Marks]) {
        var quads: [ImageRenderer.Quad] = []
        if let overview {
            quads.append(quad(overview, x: 0, y: 0, binning: overviewBinning))
            for tile in visibleTiles() {
                if let texture = tiles[tile] ?? nil {
                    quads.append(quad(texture, x: tile.x * Self.tileSize * tile.binning, y: tile.y * Self.tileSize * tile.binning, binning: tile.binning))
                }
            }
        }
        func rings(_ buffer: MTLBuffer, _ count: Int, radius: CGFloat, width: CGFloat, _ colour: SIMD4<Float>) -> ImageRenderer.Marks {
            ImageRenderer.Marks(buffer: buffer, count: count, center: [Float(center.x), Float(center.y)],
                                scale: [Float(scale / bounds.width * 2), Float(scale / bounds.height * 2)],
                                pixel: [Float(2 / (bounds.width * backing)), Float(2 / (bounds.height * backing))],
                                radius: Float(radius * backing), width: Float(width * backing), colour: colour,
                                axes: [Float(orientation.xx), Float(orientation.xy), Float(orientation.yx), Float(orientation.yy)])
        }
        var drawn = marks.map { [rings($0.buffer, $0.count, radius: markRadius, width: min(1.25, markRadius * 0.6), [0.2, 0.85, 1, 1])] } ?? []
        if let selected { drawn.append(rings(selected.buffer, selected.count, radius: markRadius + 2, width: 2.5, [1, 0.75, 0, 1])) }
        return (quads, drawn)
    }

    private func quad(_ texture: MTLTexture, x: Int, y: Int, binning: Int) -> ImageRenderer.Quad {
        // The last pixels of a reduced image may be only partly in it
        let right = min(x + texture.width * binning, model.width), top = min(y + texture.height * binning, model.height)
        func place(_ x: Int, _ y: Int) -> SIMD2<Float> {
            let at = viewPoint(CGPoint(x: x, y: y))
            return [Float((at.x - bounds.midX) / bounds.width * 2), Float((at.y - bounds.midY) / bounds.height * 2)]
        }
        let origin = place(x, y)
        return .init(texture: texture, origin: origin, right: place(right, y) - origin, up: place(x, top) - origin,
                     span: [Float(right - x) / Float(binning), Float(top - y) / Float(binning)],
                     footprint: Float(1 / (scale * backing * CGFloat(binning))))
    }

    /// Tiles for the present zoom, from the middle outwards. Asks for those not read yet.
    private func visibleTiles() -> [Tile] {
        let perPixel = 1 / (scale * backing)
        let binning = 1 << max(0, Int(log2(perPixel).rounded(.down)))
        guard binning < overviewBinning else {
            wanted = []
            return []
        }
        let size = CGFloat(Self.tileSize * binning)
        let sight = sight
        func range(_ low: CGFloat, _ high: CGFloat, _ length: Int) -> ClosedRange<Int>? {
            let first = max(0, Int((low / size).rounded(.down)))
            let last = min((length - 1) / Int(size), Int((high / size).rounded(.down)))
            return first <= last ? first...last : nil
        }
        guard let columns = range(sight.minX, sight.maxX, model.width), let rows = range(sight.minY, sight.maxY, model.height) else { return [] }
        func distance(_ tile: Tile) -> CGFloat {
            hypot((CGFloat(tile.x) + 0.5) * size - center.x, (CGFloat(tile.y) + 0.5) * size - center.y)
        }
        // Some of those around a turned view are not in it
        let reach = orientation.extent(CGSize(width: size * scale, height: size * scale))
        func isInSight(_ tile: Tile) -> Bool {
            let at = viewPoint(CGPoint(x: (CGFloat(tile.x) + 0.5) * size, y: (CGFloat(tile.y) + 0.5) * size))
            return bounds.insetBy(dx: -reach.width / 2, dy: -reach.height / 2).contains(at)
        }
        let visible = rows.flatMap { y in columns.map { Tile(x: $0, y: y, binning: binning) } }.filter(isInSight).sorted { distance($0) < distance($1) }

        frameNumber += 1
        for tile in visible where tiles[tile] != nil { lastUse[tile] = frameNumber }
        wanted = visible.filter { tiles[$0] == nil }
        if !wanted.isEmpty { readTiles() }
        return visible
    }

    /// Reads the wanted tiles one by one, the list being replaced as the view moves.
    private func readTiles() {
        guard !isReading else { return }
        isReading = true
        Task { [weak self] in
            while let self, let tile = self.wanted.first {
                let hdu = self.model.hdu, plane = self.plane
                let size = Self.tileSize, x = tile.x * size * tile.binning, y = tile.y * size * tile.binning
                let width = min(size, (self.model.width - x + tile.binning - 1) / tile.binning)
                let height = min(size, (self.model.height - y + tile.binning - 1) / tile.binning)
                let pixels = try? await self.model.reader.read {
                    try $0.readTile(hdu, plane: plane, x: x, y: y, width: width, height: height, binning: tile.binning)
                }
                guard plane == self.plane else { continue }
                self.tiles.updateValue(pixels.flatMap { self.renderer?.texture($0, width: width, height: height) }, forKey: tile)
                self.lastUse[tile] = self.frameNumber
                self.wanted.removeAll { $0 == tile }
                self.dropOldTiles()
                self.needsDisplay = true
            }
            self?.isReading = false
        }
    }

    private func dropOldTiles() {
        guard tiles.count > Self.tilesKept else { return }
        // Those on the screen are never dropped, or they would be read again at once
        let old = lastUse.filter { $0.value < frameNumber }.sorted { $0.value < $1.value }.prefix(tiles.count - Self.tilesKept)
        for (tile, _) in old {
            tiles.removeValue(forKey: tile)
            lastUse.removeValue(forKey: tile)
        }
    }
}
