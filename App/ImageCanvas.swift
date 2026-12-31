import FITSKit
import MetalKit
import SwiftUI

struct ImageCanvasView: NSViewRepresentable {
    let viewer: ViewerModel
    let model: ImageModel

    func makeNSView(context: Context) -> ImageCanvas {
        let canvas = ImageCanvas(viewer: viewer, model: model)
        viewer.canvases.add(canvas)
        return canvas
    }

    func updateNSView(_ canvas: ImageCanvas, context: Context) {
        let isTiled = !viewer.tiles.isEmpty, isSelected = model === viewer.image, cut = viewer.shownCut(on: model)
        if isSelected { viewer.canvas = canvas }
        // Reading them here is what makes SwiftUI call this when they change
        canvas.show(model, layout: viewer.layout(of: model))
        // The panner would come and go with the images blinked
        canvas.combine(isSelected ? viewer.combined.map { ($0, $1, viewer.layout(of: $1)) } : [], joint: viewer.jointStretch)
        canvas.update(overview: model.overview, cuts: model.cuts, display: model.display, showsPanner: viewer.showsPanner && !viewer.isBlinking && (isSelected || !isTiled))
        canvas.update(lines: model.markers(viewer.lineMarks))
        canvas.update(positions: viewer.positions.all.compactMap { mark in mark.point(in: model).map { (mark.id, $0, mark.label) } })
        // Under the name of the image
        canvas.update(showsGrid: viewer.showsGrid, showsCompass: viewer.showsCompass, covered: isTiled ? 30 : 0)
        canvas.update(marks: viewer.catalogue?.marks(on: model), selected: viewer.catalogue?.selection.rows ?? [])
        canvas.update(pixels: model.options.pixels?.mask ?? [], sky: model.options.pixels.flatMap { $0.choosesSky && viewer.tool == .pixels ? $0.sky : nil } ?? [], target: model.options.pixels.flatMap { $0.file.isTargetKnown ? CGPoint(x: $0.file.target.x, y: $0.file.target.y) : nil })
        canvas.update(tool: viewer.tool == .pixels && model.options.pixels == nil ? .pan : viewer.tool, line: cut.line, aperture: cut.aperture,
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
    /// Of a megabyte each, for all the images.
    private static let tilesKept = 256

    /// What is in memory of an image. Kept for the others of its group too, to go from one to another at once.
    private final class Content {
        let model: ImageModel
        var overview: MTLTexture?
        var overviewBinning = 1
        var plane = 0
        /// Which corrections of the model it is with.
        var correction = 0
        /// Nil for tiles that could not be read.
        var tiles: [Tile: MTLTexture?] = [:]
        var lastUse: [Tile: Int] = [:]
        var wanted: [Tile] = []
        var isReading = false
        var layout: ImageLayout {
            didSet {
                guard layout !== oldValue else { return }
                overviewMesh = nil
                meshes = [:]
            }
        }
        /// What the parts of the image are drawn by, in this layout.
        var overviewMesh: ImageRenderer.Mesh?
        var meshes: [Tile: ImageRenderer.Mesh] = [:]

        init(_ model: ImageModel, layout: ImageLayout) { (self.model, self.layout) = (model, layout) }
    }

    /// One of the images that make a colour one.
    private struct Channel {
        /// The red, the green or the blue.
        let number: Int
        let content: Content
        let cuts: (low: Double, high: Double)
        let display: DisplaySettings
    }

    private let viewer: ViewerModel
    private var content: Content
    private var contents: [UUID: Content] = [:]
    /// Empty when the image is seen by itself.
    private var channels: [Channel] = []
    /// The stretch of all of them together, if any.
    private var joint: DisplayStretch?
    private var shownContents: [Content] { channels.isEmpty ? [content] : channels.map(\.content) }
    private var model: ImageModel { content.model }
    private var layout: ImageLayout { content.layout }
    private let renderer = ImageRenderer.shared
    private var cuts: (low: Double, high: Double) = (0, 1)
    private var settings = DisplaySettings()
    private var showsPanner = true
    private lazy var panner = PannerView(layout: layout) { [weak self] point in
        self?.move(center: point)
    }

    private var tool = ImageTool.pan
    /// The cuts as drawn: those of the model, or one being drawn for the first time.
    private var line: LineCut?
    private var aperture: Aperture?
    private var marked: CGPoint?
    /// Of the catalogue, and how far apart they are on average, in pixels.
    private var marks: (id: UUID, points: [SIMD2<Float>], buffer: MTLBuffer, spacing: Double)?
    /// Rows of the catalogue, and the rings around their marks.
    private var selectedRows = IndexSet()
    private var selected: (points: [SIMD2<Float>], buffer: MTLBuffer)?
    /// Where the button was pressed, while it may still be a click.
    private var pressed: CGPoint?
    /// Whether the button was pressed for the second time on a mark, to go to its row.
    private var isOpeningMark = false
    /// Whether there are rows selected since the image was last seen.
    private var isSeeking = false
    /// Where the pointer is in another of the images side by side, in the layout.
    private var pointer: CGPoint?
    /// The mark under the pointer.
    private var hoveredMark: CGPoint? {
        didSet { if hoveredMark != oldValue { isDescribed = false } }
    }
    /// What is known of it, once it is read.
    private let tip = MarkTip()
    private var isDescribed = false
    private var lineDrag: LineDrag?
    private var circleDrag: CircleDrag?
    /// The box to zoom into, in the view.
    private var zoomDrag: (start: CGPoint, end: CGPoint)?
    /// Spectral ones, by the pixel along the spectrum.
    private var spectralLines: [(pixel: CGFloat, end: CGFloat?, marker: PlotData.Marker)] = []
    private let lineOverlay = LineOverlay()
    private let skyOverlay = SkyOverlay()
    /// Those marked by hand, that are in the image.
    private var positions: [(id: UUID, at: CGPoint, label: String)] = []
    private let positionOverlay = PositionOverlay()
    /// The one being dragged, from where it and the pointer were.
    private var positionDrag: (id: UUID, from: CGPoint, start: CGPoint, hasMoved: Bool)?
    /// Where the right button was pressed, while it may still be a click.
    private var pressedRight: CGPoint?
    private var showsGrid = false, showsCompass = false
    private let lineLayer = CAShapeLayer(), markLayer = CAShapeLayer(), pixelLayer = CAShapeLayer(), targetLayer = CAShapeLayer(), skyLayer = CAShapeLayer()
    /// Those that the light curve is of, and whether those dragged over are added to them.
    private var pixels: [Bool] = []
    /// Those of the background, while they are chosen.
    private var skyPixels: [Bool] = []
    /// Where the star of a pixel file is by its coordinates.
    private var target: CGPoint?
    private var isAddingPixels: Bool?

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

    private var frameNumber = 0
    /// The point of the layout in the middle of the view.
    private var center: CGPoint
    /// Points of the screen for a unit of the layout.
    private var scale: CGFloat = 1
    /// Points of the screen for a pixel of the image, at least in the middle.
    private var pixelScale: CGFloat { scale * layout.pixelSize }
    /// Where a drag began: the points of the image and of the layout.
    private var grabbed = CGPoint.zero, held = CGPoint.zero
    /// Whether to keep the whole image visible when the size changes.
    private var isFitted = true

    init(viewer: ViewerModel, model: ImageModel) {
        self.viewer = viewer
        let layout = viewer.layout(of: model)
        content = Content(model, layout: layout)
        contents = [model.id: content]
        center = CGPoint(x: layout.extent.midX, y: layout.extent.midY)
        // As the others of its group, if they were seen
        let view = viewer.matching == .off ? nil : viewer.groupView
        if let view { (center, scale, isFitted) = (view.center, view.scale, view.fitted == model.id) }
        super.init(frame: .zero, device: renderer?.device)
        if view == nil { restoreView() }
        colorPixelFormat = .bgra8Unorm
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        // Draws only when something changes
        isPaused = true
        enableSetNeedsDisplay = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
        wantsLayer = true
        for (sublayer, colour) in [(skyLayer, NSColor.systemBlue), (pixelLayer, .systemOrange), (targetLayer, .systemCyan), (lineLayer, .systemGreen), (markLayer, .systemRed)] {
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
        (skyLayer.fillColor, skyLayer.lineWidth, skyLayer.shadowOpacity) = (NSColor.systemBlue.withAlphaComponent(0.3).cgColor, 0.5, 0)
        for overlay in [skyOverlay, lineOverlay, positionOverlay] {
            overlay.autoresizingMask = [.width, .height]
            addSubview(overlay)
        }
        panner.isHidden = true
        addSubview(panner)
        addSubview(tip)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    func update(overview new: FITSPlane?, cuts: (low: Double, high: Double), display: DisplaySettings, showsPanner: Bool) {
        self.showsPanner = showsPanner
        self.cuts = cuts
        settings = display
        load(new, into: content)
        panner.update(shown.compactMap { content, cuts, display, channel in
            guard let texture = content.overview, let mesh = overviewMesh(content) else { return nil }
            return .init(texture: texture, binning: content.overviewBinning, layout: content.layout, mesh: mesh, cuts: cuts, display: display, channel: channel)
        }, joint: joint)
        placePanner()
        needsDisplay = true
    }

    private func load(_ new: FITSPlane?, into content: Content) {
        guard let new else {
            content.overview = nil
            return
        }
        guard content.overview == nil || new.planeIndex != content.plane || content.model.correctionNumber != content.correction else { return }
        content.overview = renderer?.texture(new.pixels, width: new.width, height: new.height)
        content.overviewBinning = new.binning
        content.plane = new.planeIndex
        content.correction = content.model.correctionNumber
        content.tiles = [:]
        content.lastUse = [:]
    }

    /// Takes the images that are to make a colour one, or none for the selected one to be seen as it is.
    func combine(_ images: [(channel: Int, model: ImageModel, layout: ImageLayout)], joint: DisplayStretch?) {
        self.joint = joint
        let old = shownContents
        channels = images.map { channel, model, layout in
            let its = model === self.model ? content : contents[model.id] ?? Content(model, layout: layout)
            contents[model.id] = its
            its.layout = layout
            load(model.overview, into: its)
            return Channel(number: channel, content: its, cuts: model.cuts, display: model.display)
        }
        for content in old where !shownContents.contains(where: { $0 === content }) { content.wanted = [] }
        // For those that follow what is in sight
        if channels.count != 0 { DispatchQueue.main.async { [weak self] in self?.reportChannels() } }
    }

    /// What is drawn, with the cuts of the selected one as they are at the moment.
    private var shown: [(content: Content, cuts: (low: Double, high: Double), display: DisplaySettings, channel: Int?)] {
        channels.isEmpty ? [(content, cuts, settings, nil)]
            : channels.map { $0.content === content ? (content, cuts, settings, $0.number) : ($0.content, $0.cuts, $0.display, $0.number) }
    }

    /// Another image of the group stays as the one before it was, unlike one with nothing to do with it.
    func show(_ new: ImageModel, layout: ImageLayout) {
        guard new !== model else { return update(layout: layout) }
        let old = self.layout, wasFitted = isFitted
        content.wanted = []
        rememberView()
        contents = contents.filter { viewer.imagesKept.contains($0.key) }
        content = contents[new.id] ?? Content(new, layout: layout)
        content.layout = layout
        contents[new.id] = content
        (lineDrag, circleDrag, pressed, hoveredMark, positionDrag) = (nil, nil, nil, nil, nil)
        (marks, selected, selectedRows, spectralLines) = (nil, nil, [], [])
        isSeeking = false
        if viewer.matching != .off, let view = viewer.groupView { isFitted = view.fitted == new.id || wasFitted && layout.extent == old.extent } else { restoreView() }
        settle()
    }

    /// By the pixels of the image, as it may have another layout next time.
    private func rememberView() {
        // Also when it is another one of the group that is seen whole
        let isWhole = isFitted || viewer.matching != .off && viewer.groupView?.fitted != nil
        model.options.view = isWhole ? nil : (layout.imagePoint(center), pixelScale)
    }

    private func restoreView() {
        isFitted = model.options.view == nil
        if let seen = model.options.view { (center, scale) = (layout.place(seen.middle), seen.scale / layout.pixelSize) }
    }

    /// Around the middle of the view.
    private func update(layout new: ImageLayout) {
        guard new !== layout else { return }
        let middle = layout.imagePoint(center), size = layout.pixelSize
        content.layout = new
        center = new.place(middle)
        scale *= size / new.pixelSize
        // The one that they follow tells its own then
        if isFollowing, let view = viewer.groupView { (center, scale) = (view.center, view.scale) }
        marks = marks.flatMap { old in markBuffer(old.points).map { (old.id, old.points, $0, old.spacing) } }
        selected = selected.flatMap { old in markBuffer(old.points).map { (old.points, $0) } }
        settle()
    }

    /// Puts everything in its place at once, for nothing to be seen where it was before.
    private func settle() {
        guard !bounds.isEmpty else { return }
        if isFitted { placeWhole() }
        place()
        // SwiftUI is updating or laying out now, when its state is not to be changed
        DispatchQueue.main.async { [weak self] in
            self?.tell()
            self?.seek()
        }
    }

    func update(showsGrid: Bool, showsCompass: Bool, covered: CGFloat) {
        skyOverlay.covered = covered
        guard showsGrid != self.showsGrid || showsCompass != self.showsCompass else { return }
        (self.showsGrid, self.showsCompass) = (showsGrid, showsCompass)
        placeSky()
    }

    private func placeSky() {
        skyOverlay.update(model.sky, showsGrid: showsGrid, showsCompass: showsCompass, outline: outline) { [unowned self] in layout.position(layoutPoint($0)) }
    }

    func update(lines: [PlotData.Marker]) {
        guard let axis = model.spectral?.axis else { return }
        spectralLines = lines.map { (axis.pixel(value: $0.x) - 0.5, $0.end.map { axis.pixel(value: $0) - 0.5 }, $0) }.filter { $0.0.isFinite && ($0.1 ?? 0).isFinite }
        placeLines()
    }

    private func placeLines() {
        guard let isHorizontal = model.spectral?.isHorizontal else { return }
        let low = viewPoint(.zero), high = viewPoint(CGPoint(x: model.width, y: model.height))
        func place(_ pixel: CGFloat) -> CGFloat {
            let at = viewPoint(CGPoint(x: pixel, y: pixel))
            return isHorizontal ? at.x : at.y
        }
        lineOverlay.update(spectralLines.map { pixel, end, marker in
            .init(position: place(pixel), end: end.map(place), label: marker.label, isDimmed: marker.isDimmed)
        }, over: CGRect(x: low.x, y: low.y, width: high.x - low.x, height: high.y - low.y), isHorizontal: isHorizontal)
    }

    func update(positions new: [(id: UUID, at: CGPoint, label: String)]) {
        guard new.map(\.id) != positions.map(\.id) || !zip(new, positions).allSatisfy({ $0.at == $1.at && $0.label == $1.label }) else { return }
        positions = new
        placePositions()
    }

    private func placePositions() { positionOverlay.update(positions.map { (viewPoint($0.at), $0.label) }) }

    private func position(near point: CGPoint) -> (id: UUID, at: CGPoint, label: String)? {
        func distance(_ at: CGPoint) -> CGFloat { hypot(viewPoint(at).x - point.x, viewPoint(at).y - point.y) }
        return positions.min { distance($0.at) < distance($1.at) }.flatMap { distance($0.at) < 14 ? $0 : nil }
    }

    /// Whether there is a mark under the pointer to be dragged, instead of the image.
    private func beginPositionDrag(_ event: NSEvent) -> Bool {
        guard event.clickCount == 1, let mark = position(near: location(event)) else { return false }
        positionDrag = (mark.id, mark.at, imagePoint(location(event)), false)
        return true
    }

    private func continuePositionDrag(_ event: NSEvent) {
        guard let drag = positionDrag else { return }
        let at = imagePoint(location(event)), new = CGPoint(x: drag.from.x + at.x - drag.start.x, y: drag.from.y + at.y - drag.start.y)
        if !drag.hasMoved, hypot(at.x - drag.start.x, at.y - drag.start.y) * pixelScale < 3 { return }
        positionDrag?.hasMoved = true
        // Not at the very side, as it may be found out of the image when coming back from the sky
        let inside = CGPoint(x: min(max(new.x, 0.001), CGFloat(model.width) - 0.001), y: min(max(new.y, 0.001), CGFloat(model.height) - 0.001))
        viewer.positions.move(drag.id, to: inside, of: model)
    }

    /// Moves to a point of the image if it is out of sight.
    func reveal(_ point: CGPoint) {
        if !bounds.insetBy(dx: 10, dy: 10).contains(viewPoint(point)) { move(to: point) }
    }

    func update(pixels new: [Bool], sky: [Bool], target: CGPoint?) {
        guard new != pixels || sky != skyPixels || target != self.target else { return }
        (pixels, skyPixels, self.target) = (new, sky, target)
        placeCuts()
    }

    /// Around the pixels chosen, along the sides that they have in common with the others.
    private var pixelOutline: CGPath {
        let path = CGMutablePath(), width = model.width
        guard pixels.count == width * model.height else { return path }
        func has(_ x: Int, _ y: Int) -> Bool { x >= 0 && y >= 0 && x < width && y < model.height && pixels[y * width + x] }
        for i in pixels.indices where pixels[i] {
            let x = i % width, y = i / width
            for (dx, dy, from, to) in [(-1, 0, (0, 0), (0, 1)), (1, 0, (1, 0), (1, 1)), (0, -1, (0, 0), (1, 0)), (0, 1, (0, 1), (1, 1))] where !has(x + dx, y + dy) {
                path.addLines(between: trace(CGPoint(x: x + from.0, y: y + from.1), CGPoint(x: x + to.0, y: y + to.1)))
            }
        }
        return path
    }

    private var skySquares: CGPath {
        let path = CGMutablePath(), width = model.width
        guard skyPixels.count == width * model.height, pixels.count == skyPixels.count else { return path }
        for i in skyPixels.indices where skyPixels[i] && !pixels[i] {
            let x = i % width, y = i / width
            path.addLines(between: [(0, 0), (1, 0), (1, 1), (0, 1)].map { viewPoint(CGPoint(x: x + $0.0, y: y + $0.1)) })
            path.closeSubpath()
        }
        return path
    }

    private var targetCross: CGPath {
        let path = CGMutablePath()
        guard let target else { return path }
        let at = viewPoint(target)
        for (dx, dy) in [(7.0, 0.0), (0.0, 7.0)] {
            path.move(to: CGPoint(x: at.x - dx, y: at.y - dy))
            path.addLine(to: CGPoint(x: at.x + dx, y: at.y + dy))
        }
        return path
    }

    /// Adds the pixel under the pointer to those chosen or takes it away, as was done with the first one of the drag.
    private func paint(_ event: NSEvent) {
        let at = imagePoint(location(event))
        guard isInside(at), let its = model.options.pixels, its.mask.count == model.width * model.height else { return }
        let i = Int(at.y) * model.width + Int(at.x)
        if its.choosesSky {
            guard !its.mask[i] else { return }
            let isAdding = isAddingPixels ?? !its.sky[i]
            isAddingPixels = isAdding
            if its.sky[i] != isAdding { its.chooseSky(i, isAdding) }
            return
        }
        let isAdding = isAddingPixels ?? !its.mask[i]
        isAddingPixels = isAdding
        if its.mask[i] != isAdding { its.choose(i, isAdding) }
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
                guard let buffer = markBuffer(new.points) else { return nil }
                return (new.id, new.points, buffer, (Double(model.width) * Double(model.height) / Double(new.points.count)).squareRoot())
            }
            hoveredMark = nil
            placeCuts()
        }
        selectedRows = rows
        let points = new.map { new in new.indices(of: rows).map { new.points[$0] } } ?? []
        selected = markBuffer(points).map { (points, $0) }
        // And not only seen again
        if new != nil, rows != model.options.seenRows {
            model.options.seenRows = rows
            isSeeking = true
            // SwiftUI is updating now, when its state is not to be changed
            DispatchQueue.main.async { [weak self] in self?.seek() }
        }
        needsDisplay = true
    }

    /// Goes to what was selected in the table, if it is out of sight here.
    private func seek() {
        guard isSeeking, !bounds.isEmpty, let points = selected?.points, let first = points.first else { return }
        isSeeking = false
        guard !isFitted, !isFollowing, !points.contains(where: { bounds.contains(viewPoint(CGPoint(x: Double($0.x), y: Double($0.y)))) }) else { return }
        move(to: CGPoint(x: Double(first.x), y: Double(first.y)))
    }

    /// Of points of the image, where they are in the layout.
    private func markBuffer(_ points: [SIMD2<Float>]) -> MTLBuffer? { renderer?.buffer(layout.approximate(points)) }

    /// Selects the row of the mark, if this was a click and not a drag.
    private func endClick(_ event: NSEvent) {
        guard pressed != nil else { return }
        pressed = nil
        let isExtending = !event.modifierFlags.isDisjoint(with: [.command, .shift])
        viewer.catalogue?.select(at: imagePoint(location(event)), within: markReach, isExtending: isExtending)
    }

    private var markReach: CGFloat { (markRadius + 3) / pixelScale }

    /// Smaller where there would be no place for them.
    private var markRadius: CGFloat { min(6, max(1.5, 0.35 * pixelScale * (marks?.spacing ?? 0))) }

    // MARK: Cuts

    private func viewPoint(_ point: CGPoint) -> CGPoint { viewPoint(layout: layout.place(point)) }

    private func viewPoint(layout point: CGPoint) -> CGPoint {
        CGPoint(x: bounds.midX + (point.x - center.x) * scale, y: bounds.midY + (point.y - center.y) * scale)
    }

    /// Of the image in the view, around it.
    private var outline: [CGPoint] { layout.outline.map { viewPoint(layout: $0) } }

    /// A straight line of the image in the view, where it may be curved.
    private func trace(_ from: CGPoint, _ to: CGPoint) -> [CGPoint] {
        let steps = layout.isStraight ? 1 : 32
        return (0...steps).map {
            let t = Double($0) / Double(steps)
            return viewPoint(CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
        }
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
                let dx = line.to.x - line.from.x, dy = line.to.y - line.from.y, gap = radius / length
                let points = trace(CGPoint(x: line.from.x + dx * gap, y: line.from.y + dy * gap), CGPoint(x: line.to.x - dx * gap, y: line.to.y - dy * gap))
                path.addLines(between: points)
                // The band averaged over, if it can be told from the line
                let half = CGFloat(line.width) / 2
                if line.width > 1, half * pixelScale > 2 {
                    for side in [-half / hypot(dx, dy), half / hypot(dx, dy)] {
                        path.addLines(between: trace(CGPoint(x: line.from.x - dy * side, y: line.from.y + dx * side), CGPoint(x: line.to.x - dy * side, y: line.to.y + dx * side)))
                    }
                }
                // An arrow, as the profile has a direction
                if length > 30, let tip = points.last {
                    let along = hypot(to.x - tip.x, to.y - tip.y), dx = (to.x - tip.x) / along, dy = (to.y - tip.y) / along
                    path.move(to: CGPoint(x: tip.x - 9 * dx - 4 * dy, y: tip.y - 9 * dy + 4 * dx))
                    path.addLine(to: tip)
                    path.addLine(to: CGPoint(x: tip.x - 9 * dx + 4 * dy, y: tip.y - 9 * dy - 4 * dx))
                }
            }
        }
        if let aperture {
            let center = viewPoint(aperture.center), radius = aperture.radius * pixelScale
            if layout.isStraight {
                path.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
            } else {
                path.addLines(between: (0..<90).map {
                    let angle = Double($0) * .pi / 45
                    return viewPoint(CGPoint(x: aperture.center.x + aperture.radius * cos(angle), y: aperture.center.y + aperture.radius * sin(angle)))
                })
                path.closeSubpath()
            }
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
        if let pointer {
            let at = viewPoint(layout: pointer)
            for (dx, dy) in [(1.0, 0.0), (-1, 0), (0, 1), (0, -1)] {
                mark.move(to: CGPoint(x: at.x + 4 * dx, y: at.y + 4 * dy))
                mark.addLine(to: CGPoint(x: at.x + 11 * dx, y: at.y + 11 * dy))
            }
        }
        if let hoveredMark {
            let at = viewPoint(hoveredMark), radius = markRadius + 3
            mark.addEllipse(in: CGRect(x: at.x - radius, y: at.y - radius, width: 2 * radius, height: 2 * radius))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lineLayer.path = path
        pixelLayer.path = pixelOutline
        targetLayer.path = targetCross
        skyLayer.path = skySquares
        markLayer.path = mark
        CATransaction.commit()
        placeTip()
    }

    private func placeTip() {
        guard isDescribed, viewer.showsMarkDetails, let hoveredMark else { return tip.isHidden = true }
        tip.place(at: viewPoint(hoveredMark), distance: markRadius + 8, in: bounds.insetBy(dx: 4, dy: 4))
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
            let points = trace(line.from, line.to)
            let isNear = zip(points, points.dropFirst()).contains { from, to in
                let dx = to.x - from.x, dy = to.y - from.y, square = max(dx * dx + dy * dy, 1)
                let t = min(max(((at.x - from.x) * dx + (at.y - from.y) * dy) / square, 0), 1)
                return hypot(at.x - from.x - t * dx, at.y - from.y - t * dy) < reach
            }
            if isNear { lineDrag = .whole(line, grabbed) }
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
            let start = viewPoint(other), now = location(event), dx = now.x - start.x, dy = now.y - start.y
            let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * .pi / 4, along = dx * cos(angle) + dy * sin(angle)
            return inside(imagePoint(CGPoint(x: start.x + along * cos(angle), y: start.y + along * sin(angle))))
        }
        switch lineDrag {
        case .new:
            guard hypot(at.x - grabbed.x, at.y - grabbed.y) * pixelScale > 3 else { return }
            let from = inside(grabbed)
            line = LineCut(from: from, to: end(from), width: model.options.lineWidth)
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
        if model.cut != nil { show(line.map(Cut.line)) }
    }

    private func beginCircleDrag(_ event: NSEvent) {
        let at = location(event)
        var part = CircleDrag.Part.new
        if let aperture {
            // By the pixels of the image, where it is a circle
            let from = imagePoint(at), distance = hypot(from.x - aperture.center.x, from.y - aperture.center.y) * pixelScale, radius = aperture.radius * pixelScale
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
        if !drag.hasMoved, hypot(dx, dy) * pixelScale < 3 { return }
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
        model.options.apertureRadius = new.radius
        aperture = new
        placeCuts()
        if model.cut != nil { show(.radial(new)) }
    }

    private func show(_ cut: Cut?) {
        // Its plot stays behind if it only goes to another source, or is moved
        if cut != nil, (model.cut?.aperture == nil) != (cut?.aperture == nil) || model.cut == nil { viewer.frontPlot = .profile }
        model.cut = cut
    }

    private func endCircleDrag() {
        guard let drag = circleDrag else { return }
        circleDrag = nil
        if !drag.hasMoved, isInside(drag.start) {
            aperture = newAperture(at: drag.start, isExact: drag.isExact, radius: model.options.apertureRadius)
        }
        if let aperture { show(.radial(aperture)) }
        // The model may have it centred already
        aperture = model.centeredAperture
        placeCuts()
    }

    private func newAperture(at point: CGPoint, isExact: Bool, radius: Double) -> Aperture {
        Aperture(center: point, radius: radius, isCentering: viewer.isCentering && !isExact, reach: reach(radius))
    }

    /// Far enough for a source to be found when pointing at it is not precise, the image being reduced.
    private func reach(_ radius: Double) -> Double { min(max(min(radius / 2, 10), 6 / pixelScale), 100) }

    private func isInside(_ point: CGPoint) -> Bool {
        point.x >= 0 && point.y >= 0 && point.x < CGFloat(model.width) && point.y < CGFloat(model.height)
    }

    override func mouseUp(with event: NSEvent) {
        if isOpeningMark {
            isOpeningMark = false
            viewer.catalogue?.select(at: imagePoint(location(event)), within: markReach, isExtending: false)
            return viewer.showCatalogueTable()
        }
        endClick(event)
        positionDrag = nil
        isAddingPixels = nil
        endZoomDrag()
        endCircleDrag()
        guard lineDrag != nil else { return }
        lineDrag = nil
        if let line { show(.line(line)) }
    }

    override func keyDown(with event: NSEvent) {
        // Escape and both kinds of Delete
        if [53, 51, 117].contains(event.keyCode), model.cut != nil { viewer.removeCut(of: model) }
        else if event.keyCode == 53, let selection = viewer.catalogue?.selection, !selection.rows.isEmpty { selection.rows = [] }
        else { super.keyDown(with: event) }
    }

    override func resetCursorRects() {
        if tool != .pan { addCursorRect(bounds, cursor: .crosshair) }
    }

    // MARK: Geometry

    private var backing: CGFloat { window?.backingScaleFactor ?? 2 }
    private var fittingScale: CGFloat {
        min(bounds.width / layout.extent.width, bounds.height / layout.extent.height)
    }

    private func imagePoint(_ point: CGPoint) -> CGPoint { layout.imagePoint(layoutPoint(point)) }

    private func layoutPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: center.x + (point.x - bounds.midX) / scale, y: center.y + (point.y - bounds.midY) / scale)
    }

    /// The part of the image around all that is in sight, and maybe past its sides.
    private var sight: CGRect { sight(layout) }

    private func sight(_ layout: ImageLayout) -> CGRect {
        // Along the sides of the view too, as these may be curved in the image
        let steps = layout.isStraight ? 1 : 8
        let ends = (0..<steps).flatMap { n in
            let x = bounds.width * Double(n) / Double(steps), y = bounds.height * Double(n) / Double(steps)
            return [CGPoint(x: x, y: 0), CGPoint(x: bounds.width, y: y), CGPoint(x: bounds.width - x, y: bounds.height), CGPoint(x: 0, y: bounds.height - y)]
        }.map { layout.imagePoint(layoutPoint($0)) }
        let xs = ends.map(\.x), ys = ends.map(\.y)
        return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    }

    /// Changes the scale, with the given point of the view staying where it is.
    private func setScale(_ new: CGFloat, around point: CGPoint) {
        guard fittingScale > 0 else { return }
        let fixed = layoutPoint(point)
        // The others of the group may be larger, or have smaller pixels
        let least = min(fittingScale, 1 / backing / layout.pixelSize) / 2, most = 64 / layout.pixelSize
        scale = min(max(new, min(least, scale)), max(most, scale))
        center = CGPoint(x: fixed.x - (point.x - bounds.midX) / scale, y: fixed.y - (point.y - bounds.midY) / scale)
        movedByHand()
    }

    private func movedByHand() {
        isFitted = false
        viewer.groupView?.fitted = nil
        // Some of the image is always in the middle, or of the one that the group is seen by
        func nearest(_ layout: ImageLayout) -> CGPoint? {
            let middle = layout.imagePoint(center), inside = CGPoint(x: min(max(middle.x, 0), CGFloat(layout.width)), y: min(max(middle.y, 0), CGFloat(layout.height)))
            return inside == middle ? nil : layout.place(inside)
        }
        if let inside = nearest(layout), (viewer.matching == .off ? nil : viewer.frame).map({ nearest(viewer.layout(of: $0)) != nil }) ?? true { center = inside }
        moved()
    }

    private func moved() {
        place()
        tell(isMoved: true)
    }

    // MARK: Side by side

    private var view: GroupView { GroupView(center: center, scale: scale, fitted: isFitted ? model.id : nil) }

    var tile: HDUReference? { viewer.reference(of: model) }

    func shows(_ image: ImageModel?) -> Bool { model === image }

    /// Whether another one tells how this one is seen.
    private var isFollowing: Bool { viewer.isTiledTogether && !isFitted && !(model === viewer.image && viewer.groupView?.fitted == nil) }

    /// Has the others of the group seen the same.
    func lead() {
        viewer.groupView = view
        guard viewer.isTiledTogether else { return }
        for other in viewer.canvases.allObjects where other !== self { other.follow(view) }
    }

    private func follow(_ view: GroupView) {
        guard isFitted || center != view.center || scale != view.scale else { return }
        (center, scale, isFitted) = (view.center, view.scale, false)
        place()
        report()
    }

    /// The same place in the others, to see what is there.
    private func share(pointer at: CGPoint?) {
        for channel in channels where channel.content !== content {
            channel.content.model.point(at: at.map(channel.content.layout.imagePoint).map { (Double($0.x), Double($0.y)) })
        }
        guard viewer.isTiledTogether else { return }
        for other in viewer.canvases.allObjects where other !== self {
            other.pointer = at
            let point = at.map(other.layout.imagePoint)
            other.model.point(at: point.map { (Double($0.x), Double($0.y)) })
            other.placeCuts()
        }
    }

    /// For the controls to be for this one.
    private func select() {
        guard model !== viewer.image, !viewer.tiles.isEmpty, let hdu = viewer.reference(of: model) else { return }
        viewer.selection = hdu
    }

    private func place() {
        guard !bounds.isEmpty else { return }
        placePanner()
        placeCuts()
        placeLines()
        placeSky()
        placePositions()
        needsDisplay = true
    }

    /// The model, and with it the panes around.
    private func tell(isMoved: Bool = false) {
        // It may be about to go away
        guard !bounds.isEmpty, viewer.image === model || !viewer.tiles.isEmpty else { return }
        if viewer.isTiledTogether {
            if isMoved || !isFollowing { lead() } else if let view = viewer.groupView { follow(view) }
        } else if viewer.image === model {
            viewer.groupView = GroupView(center: center, scale: scale, fitted: isFitted ? model.id : viewer.groupView?.fitted)
        }
        report()
    }

    private func report() {
        guard !bounds.isEmpty else { return }
        rememberView()
        let zoom = Double(pixelScale * backing)
        if model.zoom != zoom { model.zoom = zoom }
        let sight = sight
        if model.sight != sight { model.sight = sight }
        tell(sight, to: model)
        reportChannels()
    }

    private func reportChannels() {
        guard !bounds.isEmpty else { return }
        for channel in channels where channel.content !== content { tell(sight(channel.content.layout), to: channel.content.model) }
    }

    private func tell(_ sight: CGRect, to model: ImageModel) {
        func range(_ low: CGFloat, _ high: CGFloat, _ length: Int) -> Range<Int> {
            let first = min(max(Int(low.rounded(.down)), 0), length - 1)
            return first..<min(max(Int(high.rounded(.up)), first + 1), length)
        }
        model.visible = .init(x: range(sight.minX, sight.maxX, model.width), y: range(sight.minY, sight.maxY, model.height))
    }

    /// To a point of the image.
    private func move(to point: CGPoint) { move(center: layout.place(point)) }

    private func move(center point: CGPoint) {
        center = point
        movedByHand()
    }

    /// The panner is only there when some of the image is out of sight.
    private func placePanner() {
        let isWhole = outline.allSatisfy(bounds.insetBy(dx: -1, dy: -1).contains)
        panner.isHidden = !showsPanner || content.overview == nil || isWhole
        if !panner.isHidden {
            panner.place(in: bounds, center: center, sight: CGSize(width: bounds.width / scale, height: bounds.height / scale), layout: layout)
        }
    }

    private func fit() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        placeWhole()
        moved()
    }

    private func placeWhole() {
        scale = fittingScale
        center = CGPoint(x: layout.extent.midX, y: layout.extent.midY)
    }

    func zoomToFit() {
        isFitted = true
        fit()
    }

    func zoom(by factor: CGFloat) { setScale(scale * factor, around: CGPoint(x: bounds.midX, y: bounds.midY)) }
    func zoomToActualPixels() { setScale(1 / backing / layout.pixelSize, around: CGPoint(x: bounds.midX, y: bounds.midY)) }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        settle()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        DispatchQueue.main.async { [weak self] in
            self?.place()
            self?.tell()
        }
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
            center.x -= event.scrollingDeltaX / scale
            center.y += event.scrollingDeltaY / scale
            movedByHand()
        } else {
            let step = event.hasPreciseScrollingDeltas ? 0.01 : 0.1
            setScale(scale * exp(event.scrollingDeltaY * step), around: anchor(event))
        }
        point(event)
    }

    override func magnify(with event: NSEvent) { setScale(scale * (1 + event.magnification), around: anchor(event)) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        select()
        if event.clickCount == 2 {
            if tool != .radial, tool != .pixels, viewer.catalogue?.hasMark(at: imagePoint(location(event)), within: markReach) == true {
                isOpeningMark = true
                return
            }
            if tool != .pixels { zoomToFit() }
        }
        // With the tool for circles a click makes one
        pressed = event.clickCount == 1 && tool != .radial && tool != .pixels ? location(event) : nil
        switch tool {
        case .pan where beginPositionDrag(event): break
        case .pan: held = layoutPoint(location(event))
        case .zoom: zoomDrag = (location(event), location(event))
        case .line: beginLineDrag(location(event))
        case .radial: beginCircleDrag(event)
        case .pixels: paint(event)
        }
    }

    /// Keeps the grabbed point under the pointer.
    override func mouseDragged(with event: NSEvent) {
        if isOpeningMark { return }
        if let start = pressed, hypot(location(event).x - start.x, location(event).y - start.y) > 3 { pressed = nil }
        if positionDrag != nil {
            continuePositionDrag(event)
            point(event)
            return
        }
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
        if tool == .pixels {
            paint(event)
            point(event)
            return
        }
        let now = layoutPoint(location(event))
        center.x += held.x - now.x
        center.y += held.y - now.y
        movedByHand()
        point(event)
    }

    override func rightMouseDown(with event: NSEvent) {
        select()
        pressedRight = location(event)
        super.rightMouseDown(with: event)
    }

    /// The menu waits for the button to be released, as dragging with it changes the cuts.
    override func rightMouseUp(with event: NSEvent) {
        guard let at = pressedRight else { return super.rightMouseUp(with: event) }
        pressedRight = nil
        if !isOverPanner(event), isInside(imagePoint(at)) { NSMenu.popUpContextMenu(menu(at: at), with: event, for: self) }
    }

    private func menu(at point: CGPoint) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ object: Any? = nil) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            (item.target, item.representedObject) = (self, object)
            menu.addItem(item)
        }
        if let near = position(near: point) {
            add("Edit Mark \(near.label)…", #selector(editPosition(_:)), near.id)
            add("Remove Mark \(near.label)", #selector(removePosition(_:)), near.id)
            menu.addItem(.separator())
        }
        add("Mark This Position", #selector(markPosition(_:)), NSValue(point: imagePoint(point)))
        add("Mark Position…", #selector(askPosition(_:)))
        return menu
    }

    @objc private func removePosition(_ item: NSMenuItem) { if let id = item.representedObject as? UUID { viewer.positions.remove(id) } }
    @objc private func editPosition(_ item: NSMenuItem) { viewer.positions.ask(for: viewer.positions.all.first { $0.id == item.representedObject as? UUID }) }
    @objc private func markPosition(_ item: NSMenuItem) { if let at = item.representedObject as? NSValue { viewer.positions.add(at.pointValue, of: model) } }
    @objc private func askPosition(_ item: NSMenuItem) { viewer.positions.ask() }

    /// Sideways for the brightness, up and down for the contrast, as in ds9.
    override func rightMouseDragged(with event: NSEvent) {
        if let start = pressedRight {
            guard hypot(location(event).x - start.x, location(event).y - start.y) > 3 else { return }
            pressedRight = nil
        }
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
        if viewer.pointed === model { viewer.pointed = nil }
        share(pointer: nil)
        hoverMark(at: nil)
    }

    private func hoverMark(at point: CGPoint?) {
        // The catalogue knows those of the selected one
        guard model === viewer.image else { return }
        let new = viewer.catalogue?.hover(at: point, within: markReach) { [weak self] row, details in
            guard let self, hoveredMark != nil else { return }
            tip.update(row: row, details)
            isDescribed = true
            placeTip()
        }
        guard new != hoveredMark else { return }
        hoveredMark = new
        placeCuts()
    }

    private func point(_ event: NSEvent) {
        let at = isOverPanner(event) ? layout.imagePoint(panner.layoutPoint(panner.convert(event.locationInWindow, from: nil))) : imagePoint(location(event))
        model.point(at: (Double(at.x), Double(at.y)))
        if !viewer.tiles.isEmpty, viewer.pointed !== model { viewer.pointed = model }
        if pointer != nil {
            pointer = nil
            placeCuts()
        }
        share(pointer: layout.place(at))
        hoverMark(at: isOverPanner(event) ? nil : at)
    }

    // MARK: Drawing

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let renderer, let pass = currentRenderPassDescriptor, let drawable = currentDrawable else { return }
        let (layers, marks) = parts()
        renderer.draw(layers, marks: marks, joint: joint, backdrop: Backdrop(for: self), pass: pass, drawable: drawable)
    }

    /// What there is to be seen of the image, in the pixels of the screen, with the marks and the cuts.
    ///
    /// - Parameter isCropped: Whether to leave out what is around the image.
    func picture(isCropped: Bool = true) async -> CGImage? {
        // The tiles of it may still be on their way
        for _ in 0..<200 where shownContents.contains(where: { !$0.wanted.isEmpty }) { try? await Task.sleep(for: .milliseconds(50)) }
        let width = Int(bounds.width * backing), height = Int(bounds.height * backing), (layers, marks) = parts()
        guard let renderer, content.overview != nil, width > 0, height > 0, let data = NSMutableData(length: width * height * 4),
              renderer.draw(layers, marks: marks, joint: joint, backdrop: Backdrop(for: self), width: width, height: height, into: data.mutableBytes),
              let image = ImagePicture.image(data, width: width, height: height),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: image.colorSpace!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: backing, y: backing)
        context.draw(image, in: bounds)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        skyOverlay.draw(in: context)
        lineOverlay.draw(in: context)
        positionOverlay.draw(in: context)
        NSGraphicsContext.restoreGraphicsState()
        for layer in [pixelLayer, targetLayer, lineLayer] {
            guard let path = layer.path, let colour = layer.strokeColor else { continue }
            context.setShadow(offset: .zero, blur: 2 * backing, color: NSColor.black.withAlphaComponent(0.8).cgColor)
            context.setStrokeColor(colour)
            context.setLineWidth(layer.lineWidth)
            context.addPath(path)
            context.strokePath()
        }
        guard isCropped else { return context.makeImage() }
        // Rows of a picture go from the top
        let xs = outline.map(\.x), ys = outline.map(\.y), low = CGPoint(x: xs.min()!, y: ys.min()!), high = CGPoint(x: xs.max()!, y: ys.max()!)
        let part = CGRect(x: low.x * backing, y: CGFloat(height) - high.y * backing, width: (high.x - low.x) * backing, height: (high.y - low.y) * backing)
        return context.makeImage()?.cropping(to: part.intersection(CGRect(x: 0, y: 0, width: width, height: height)).integral)
    }

    private func parts() -> ([ImageRenderer.Layer], [ImageRenderer.Marks]) {
        frameNumber += 1
        // The same image may be in two of the colours
        var quads: [UUID: [ImageRenderer.Quad]] = [:]
        for content in shownContents where quads[content.model.id] == nil { quads[content.model.id] = self.quads(content) }
        let layers = shown.map { ImageRenderer.Layer(quads: quads[$0.content.model.id] ?? [], cuts: $0.cuts, display: $0.display, channel: $0.channel) }
        func rings(_ buffer: MTLBuffer, _ count: Int, radius: CGFloat, width: CGFloat, _ colour: SIMD4<Float>) -> ImageRenderer.Marks {
            ImageRenderer.Marks(buffer: buffer, count: count, center: [Float(center.x), Float(center.y)],
                                scale: [Float(scale / bounds.width * 2), Float(scale / bounds.height * 2)],
                                pixel: [Float(2 / (bounds.width * backing)), Float(2 / (bounds.height * backing))],
                                radius: Float(radius * backing), width: Float(width * backing), colour: colour)
        }
        // Not before the image itself
        guard content.overview != nil else { return (layers, []) }
        var drawn = marks.map { [rings($0.buffer, $0.points.count, radius: markRadius, width: min(1.25, markRadius * 0.6), [0.2, 0.85, 1, 1])] } ?? []
        if let selected { drawn.append(rings(selected.buffer, selected.points.count, radius: markRadius + 2, width: 2.5, [1, 0.75, 0, 1])) }
        return (layers, drawn)
    }

    /// The overview, and the tiles there are.
    private func quads(_ content: Content) -> [ImageRenderer.Quad] {
        guard let overview = content.overview else { return [] }
        var quads: [ImageRenderer.Quad] = []
        if let mesh = overviewMesh(content) {
            quads.append(quad(overview, mesh, part: CGSize(width: content.model.width, height: content.model.height), binning: content.overviewBinning, content.layout))
        }
        for tile in visibleTiles(of: content) {
            if let texture = content.tiles[tile] ?? nil, let mesh = mesh(tile, of: content) {
                quads.append(quad(texture, mesh, part: part(tile, of: content.model).size, binning: tile.binning, content.layout))
            }
        }
        return quads
    }

    private func overviewMesh(_ content: Content) -> ImageRenderer.Mesh? {
        if content.overviewMesh == nil {
            content.overviewMesh = renderer?.mesh(content.layout, CGRect(x: 0, y: 0, width: content.model.width, height: content.model.height))
        }
        return content.overviewMesh
    }

    /// Of the image, without what the last pixels of a reduced one may have past its sides.
    private func part(_ tile: Tile, of model: ImageModel) -> CGRect {
        let size = Self.tileSize * tile.binning
        return CGRect(x: tile.x * size, y: tile.y * size, width: min(size, model.width - tile.x * size), height: min(size, model.height - tile.y * size))
    }

    private func mesh(_ tile: Tile, of content: Content) -> ImageRenderer.Mesh? {
        if let known = content.meshes[tile] { return known }
        if content.meshes.count > 4 * Self.tilesKept { content.meshes = [:] }
        let new = renderer?.mesh(content.layout, part(tile, of: content.model))
        content.meshes[tile] = new
        return new
    }

    private func quad(_ texture: MTLTexture, _ mesh: ImageRenderer.Mesh, part: CGSize, binning: Int, _ layout: ImageLayout) -> ImageRenderer.Quad {
        let across = scale / bounds.width * 2, up = scale / bounds.height * 2
        return .init(texture: texture, mesh: mesh, origin: [Float((mesh.origin.x - center.x) * across), Float((mesh.origin.y - center.y) * up)],
                     scale: [Float(across), Float(up)], span: [Float(part.width) / Float(binning), Float(part.height) / Float(binning)],
                     footprint: Float(1 / (scale * layout.pixelSize * backing * CGFloat(binning))))
    }

    /// Tiles for the present zoom, from the middle outwards. Asks for those not read yet.
    private func visibleTiles(of content: Content) -> [Tile] {
        let model = content.model, layout = content.layout, perPixel = 1 / (scale * layout.pixelSize * backing)
        let binning = 1 << max(0, Int(log2(perPixel).rounded(.down)))
        guard binning < content.overviewBinning else {
            content.wanted = []
            return []
        }
        let size = CGFloat(Self.tileSize * binning)
        let sight = sight(layout), middle = layout.imagePoint(center)
        func range(_ low: CGFloat, _ high: CGFloat, _ length: Int) -> ClosedRange<Int>? {
            let first = max(0, Int((low / size).rounded(.down)))
            let last = min((length - 1) / Int(size), Int((high / size).rounded(.down)))
            return first <= last ? first...last : nil
        }
        guard let columns = range(sight.minX, sight.maxX, model.width), let rows = range(sight.minY, sight.maxY, model.height) else { return [] }
        func distance(_ tile: Tile) -> CGFloat {
            hypot((CGFloat(tile.x) + 0.5) * size - middle.x, (CGFloat(tile.y) + 0.5) * size - middle.y)
        }
        // Some of those around a turned view are not in it
        let low = layoutPoint(.zero), area = CGRect(x: low.x, y: low.y, width: bounds.width / scale, height: bounds.height / scale)
        func isInSight(_ tile: Tile) -> Bool { mesh(tile, of: content)?.extent.intersects(area) ?? false }
        let visible = rows.flatMap { y in columns.map { Tile(x: $0, y: y, binning: binning) } }.filter(isInSight).sorted { distance($0) < distance($1) }

        for tile in visible where content.tiles[tile] != nil { content.lastUse[tile] = frameNumber }
        content.wanted = visible.filter { content.tiles[$0] == nil }
        if !content.wanted.isEmpty { readTiles(of: content) }
        return visible
    }

    /// Reads the wanted tiles one by one, the list being replaced as the view moves.
    private func readTiles(of content: Content) {
        guard !content.isReading else { return }
        content.isReading = true
        Task { [weak self] in
            while let tile = content.wanted.first {
                let model = content.model, hdu = model.hdu, plane = content.plane, number = content.correction, correction = model.correction
                let size = Self.tileSize, x = tile.x * size * tile.binning, y = tile.y * size * tile.binning
                let width = min(size, (model.width - x + tile.binning - 1) / tile.binning)
                let height = min(size, (model.height - y + tile.binning - 1) / tile.binning)
                let pixels = try? await model.reader.read {
                    try $0.readTile(hdu, plane: plane, x: x, y: y, width: width, height: height, binning: tile.binning, corrected: correction)
                }
                guard let self else { return }
                guard plane == content.plane, number == content.correction else { continue }
                content.tiles.updateValue(pixels.flatMap { self.renderer?.texture($0, width: width, height: height) }, forKey: tile)
                content.lastUse[tile] = frameNumber
                content.wanted.removeAll { $0 == tile }
                dropOldTiles(of: content)
                if shownContents.contains(where: { $0 === content }) { needsDisplay = true }
            }
            content.isReading = false
        }
    }

    private func dropOldTiles(of content: Content) {
        // Enough for a large screen, however many images there are
        let kept = max(Self.tilesKept / contents.count, 64)
        guard content.tiles.count > kept else { return }
        // Those on the screen are never dropped, or they would be read again at once
        let old = content.lastUse.filter { $0.value < frameNumber }.sorted { $0.value < $1.value }.prefix(content.tiles.count - kept)
        for (tile, _) in old {
            content.tiles.removeValue(forKey: tile)
            content.lastUse.removeValue(forKey: tile)
        }
    }
}
