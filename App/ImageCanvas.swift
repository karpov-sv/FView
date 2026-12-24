import FITSKit
import MetalKit
import SwiftUI

struct ImageCanvasView: NSViewRepresentable {
    let viewer: ViewerModel
    let model: ImageModel

    func makeNSView(context: Context) -> ImageCanvas {
        let canvas = ImageCanvas(model: model)
        viewer.canvas = canvas
        return canvas
    }

    func updateNSView(_ canvas: ImageCanvas, context: Context) {
        // Reading them here is what makes SwiftUI call this when they change
        canvas.update(overview: model.overview, cuts: model.cuts, display: model.display, showsPanner: viewer.showsPanner)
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

    private let model: ImageModel
    private let renderer = ImageRenderer.shared
    private var cuts: (low: Double, high: Double) = (0, 1)
    private var settings = DisplaySettings()
    private var showsPanner = true
    private lazy var panner = PannerView(imageSize: CGSize(width: model.width, height: model.height)) { [weak self] point in
        self?.move(to: point)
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
    /// The point of the image where a drag began.
    private var grabbed = CGPoint.zero
    /// Whether to keep the whole image visible when the size changes.
    private var isFitted = true

    init(model: ImageModel) {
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

    // MARK: Geometry

    private var backing: CGFloat { window?.backingScaleFactor ?? 2 }
    private var fittingScale: CGFloat { min(bounds.width / CGFloat(model.width), bounds.height / CGFloat(model.height)) }

    private func imagePoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: center.x + (point.x - bounds.midX) / scale, y: center.y + (point.y - bounds.midY) / scale)
    }

    /// Changes the scale, with the given point of the view staying where it is.
    private func setScale(_ new: CGFloat, around point: CGPoint) {
        guard fittingScale > 0 else { return }
        let fixed = imagePoint(point)
        scale = min(max(new, min(fittingScale, 1 / backing) / 2), 64)
        center = CGPoint(x: fixed.x - (point.x - bounds.midX) / scale, y: fixed.y - (point.y - bounds.midY) / scale)
        isFitted = false
        moved()
    }

    private func moved() {
        center.x = min(max(center.x, 0), CGFloat(model.width))
        center.y = min(max(center.y, 0), CGFloat(model.height))
        let zoom = Double(scale * backing)
        if model.zoom != zoom { model.zoom = zoom }
        placePanner()
        needsDisplay = true
    }

    private func move(to point: CGPoint) {
        center = point
        isFitted = false
        moved()
    }

    /// The panner is only there when some of the image is out of sight.
    private func placePanner() {
        let low = imagePoint(.zero), high = imagePoint(CGPoint(x: bounds.maxX, y: bounds.maxY)), margin = 1 / scale
        let isWhole = low.x < margin && low.y < margin
            && high.x > CGFloat(model.width) - margin && high.y > CGFloat(model.height) - margin
        panner.isHidden = !showsPanner || overview == nil || isWhole
        if !panner.isHidden {
            panner.place(in: bounds, visible: CGRect(x: low.x, y: low.y, width: high.x - low.x, height: high.y - low.y))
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
            center.x -= event.scrollingDeltaX / scale
            center.y += event.scrollingDeltaY / scale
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
        grabbed = imagePoint(location(event))
    }

    /// Keeps the grabbed point under the pointer.
    override func mouseDragged(with event: NSEvent) {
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
    override func mouseExited(with event: NSEvent) { model.point(at: nil) }

    private func point(_ event: NSEvent) {
        let at = isOverPanner(event) ? panner.imagePoint(panner.convert(event.locationInWindow, from: nil)) : imagePoint(location(event))
        model.point(at: (Double(at.x), Double(at.y)))
    }

    // MARK: Drawing

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let renderer, let pass = currentRenderPassDescriptor, let drawable = currentDrawable else { return }
        var quads: [ImageRenderer.Quad] = []
        if let overview {
            quads.append(quad(overview, x: 0, y: 0, binning: overviewBinning))
            for tile in visibleTiles() {
                if let texture = tiles[tile] ?? nil {
                    quads.append(quad(texture, x: tile.x * Self.tileSize * tile.binning, y: tile.y * Self.tileSize * tile.binning, binning: tile.binning))
                }
            }
        }
        renderer.draw(quads, cuts: cuts, display: settings, backdrop: Backdrop(for: self), pass: pass, drawable: drawable)
    }

    private func quad(_ texture: MTLTexture, x: Int, y: Int, binning: Int) -> ImageRenderer.Quad {
        // The last pixels of a reduced image may be only partly in it
        let right = min(x + texture.width * binning, model.width), top = min(y + texture.height * binning, model.height)
        func place(_ x: Int, _ y: Int) -> SIMD2<Float> {
            [Float((CGFloat(x) - center.x) * scale / bounds.width * 2), Float((CGFloat(y) - center.y) * scale / bounds.height * 2)]
        }
        return .init(texture: texture, from: place(x, y), to: place(right, top),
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
        let low = imagePoint(.zero), high = imagePoint(CGPoint(x: bounds.maxX, y: bounds.maxY))
        func range(_ low: CGFloat, _ high: CGFloat, _ length: Int) -> ClosedRange<Int>? {
            let first = max(0, Int((low / size).rounded(.down)))
            let last = min((length - 1) / Int(size), Int((high / size).rounded(.down)))
            return first <= last ? first...last : nil
        }
        guard let columns = range(low.x, high.x, model.width), let rows = range(low.y, high.y, model.height) else { return [] }
        func distance(_ tile: Tile) -> CGFloat {
            hypot((CGFloat(tile.x) + 0.5) * size - center.x, (CGFloat(tile.y) + 0.5) * size - center.y)
        }
        let visible = rows.flatMap { y in columns.map { Tile(x: $0, y: y, binning: binning) } }.sorted { distance($0) < distance($1) }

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
