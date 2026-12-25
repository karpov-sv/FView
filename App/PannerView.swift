import FITSKit
import MetalKit

/// A small view of the whole image, with the part shown in the main one framed. Click or drag to move there.
final class PannerView: MTKView {
    private let renderer = ImageRenderer.shared
    private let frameLayer = CAShapeLayer()
    private var imageSize: CGSize { CGSize(width: layout.width, height: layout.height) }
    /// Takes the point of the layout to have in the middle of the main view.
    private let onMove: (CGPoint) -> Void

    private var texture: MTLTexture?
    private var binning = 1
    private var cuts: (low: Double, high: Double) = (0, 1)
    private var settings = DisplaySettings()
    /// As in the main view.
    private var layout: ImageLayout
    private var mesh: ImageRenderer.Mesh?
    private var extent: CGRect { layout.extent }
    /// The middle of the main view, and how much it has place for, in the layout.
    private var center = CGPoint.zero, sight = CGSize.zero
    /// From the pointer to the middle of the frame when a drag began, in the layout.
    private var grip = CGVector.zero

    init(layout: ImageLayout, onMove: @escaping (CGPoint) -> Void) {
        self.layout = layout
        self.onMove = onMove
        super.init(frame: .zero, device: renderer?.device)
        colorPixelFormat = .bgra8Unorm
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        isPaused = true
        enableSetNeedsDisplay = true
        wantsLayer = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.gray.cgColor
        frameLayer.fillColor = nil
        frameLayer.strokeColor = NSColor.systemYellow.cgColor
        frameLayer.lineWidth = 1.5
        layer?.addSublayer(frameLayer)
        setAccessibilityLabel("Panner")
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    func update(texture: MTLTexture?, binning: Int, cuts: (low: Double, high: Double), display: DisplaySettings) {
        self.texture = texture
        self.binning = binning
        self.cuts = cuts
        settings = display
        needsDisplay = true
    }

    /// Fits the view into a corner of the main one, and frames the visible part of the image.
    func place(in area: CGRect, center: CGPoint, sight: CGSize, layout: ImageLayout, mesh: ImageRenderer.Mesh?) {
        if layout !== self.layout || self.mesh == nil {
            (self.layout, self.mesh) = (layout, mesh)
            needsDisplay = true
        }
        (self.center, self.sight) = (center, sight)
        let most = min(180, min(area.width, area.height) / 3), whole = extent, longest = max(whole.width, whole.height)
        // Very elongated images get stretched, to remain something to grab
        let size = CGSize(width: max(16, (whole.width / longest * most).rounded()),
                          height: max(16, (whole.height / longest * most).rounded()))
        let new = CGRect(x: area.maxX - size.width - 10, y: area.maxY - size.height - 10, width: size.width, height: size.height)
        if frame != new {
            frame = new
            needsDisplay = true
        }
        // Without the animation layers have by default, for the frame to follow the pointer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frameLayer.path = CGPath(rect: framed, transform: nil)
        CATransaction.commit()
    }

    /// The frame on the screen, never too small to see.
    private var framed: CGRect {
        let size = CGSize(width: sight.width * bounds.width / extent.width, height: sight.height * bounds.height / extent.height), middle = place(center)
        let whole = CGRect(x: middle.x - size.width / 2, y: middle.y - size.height / 2, width: size.width, height: size.height)
        let small = CGSize(width: max(0, 5 - whole.width), height: max(0, 5 - whole.height))
        return whole.insetBy(dx: -small.width / 2, dy: -small.height / 2)
    }

    /// The point of the layout under one of this view.
    func layoutPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: extent.minX + point.x / bounds.width * extent.width, y: extent.minY + point.y / bounds.height * extent.height)
    }

    private func place(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - extent.minX) / extent.width * bounds.width, y: (point.y - extent.minY) / extent.height * bounds.height)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil), at = layoutPoint(point)
        // A click outside of the frame brings its middle there
        grip = framed.contains(point) ? CGVector(dx: center.x - at.x, dy: center.y - at.y) : .zero
        mouseDragged(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        let at = layoutPoint(convert(event.locationInWindow, from: nil))
        onMove(CGPoint(x: at.x + grip.dx, y: at.y + grip.dy))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let renderer, let pass = currentRenderPassDescriptor, let drawable = currentDrawable else { return }
        // Of the image, in the pixels of the texture and of the screen
        let span = SIMD2(Float(imageSize.width) / Float(binning), Float(imageSize.height) / Float(binning)), perPixel = Float(1 / layout.pixelSize) / Float(binning)
        let scale = SIMD2(Float(2 / extent.width), Float(2 / extent.height))
        var quads: [ImageRenderer.Quad] = []
        if let texture, let mesh {
            let origin = SIMD2(Float((mesh.origin.x - extent.midX) / extent.width * 2), Float((mesh.origin.y - extent.midY) / extent.height * 2))
            quads = [.init(texture: texture, mesh: mesh, origin: origin, scale: scale, span: span,
                           footprint: perPixel * Float(max(extent.width / drawableSize.width, extent.height / drawableSize.height)))]
        }
        renderer.draw(quads, cuts: cuts, display: settings, backdrop: Backdrop(for: self), pass: pass, drawable: drawable)
    }
}
