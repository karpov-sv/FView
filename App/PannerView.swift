import MetalKit

/// A small view of the whole image, with the part shown in the main one framed. Click or drag to move there.
final class PannerView: MTKView {
    private let renderer = ImageRenderer.shared
    private let frameLayer = CAShapeLayer()
    private let imageSize: CGSize
    /// Takes the point of the image to have in the middle of the main view.
    private let onMove: (CGPoint) -> Void

    private var texture: MTLTexture?
    /// Extent of the image in the pixels of the texture.
    private var span = SIMD2<Float>(1, 1)
    private var cuts: (low: Double, high: Double) = (0, 1)
    private var settings = DisplaySettings()
    /// The part of the image in the main view.
    private var visible = CGRect.zero
    /// From the pointer to the middle of the frame when a drag began, in pixels of the image.
    private var grip = CGVector.zero

    init(imageSize: CGSize, onMove: @escaping (CGPoint) -> Void) {
        self.imageSize = imageSize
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
        span = [Float(imageSize.width) / Float(binning), Float(imageSize.height) / Float(binning)]
        self.cuts = cuts
        settings = display
        needsDisplay = true
    }

    /// Fits the view into a corner of the main one, and frames the visible part of the image.
    func place(in area: CGRect, visible: CGRect) {
        self.visible = visible
        let most = min(180, min(area.width, area.height) / 3), longest = max(imageSize.width, imageSize.height)
        // Very elongated images get stretched, to remain something to grab
        let size = CGSize(width: max(16, (imageSize.width / longest * most).rounded()),
                          height: max(16, (imageSize.height / longest * most).rounded()))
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
        let x = bounds.width / imageSize.width, y = bounds.height / imageSize.height
        let whole = CGRect(x: visible.minX * x, y: visible.minY * y, width: visible.width * x, height: visible.height * y)
        let small = CGSize(width: max(0, 5 - whole.width), height: max(0, 5 - whole.height))
        return whole.insetBy(dx: -small.width / 2, dy: -small.height / 2)
    }

    /// The point of the image under one of this view.
    func imagePoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x / bounds.width * imageSize.width, y: point.y / bounds.height * imageSize.height)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil), at = imagePoint(point)
        // A click outside of the frame brings its middle there
        grip = framed.contains(point) ? CGVector(dx: visible.midX - at.x, dy: visible.midY - at.y) : .zero
        mouseDragged(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        let at = imagePoint(convert(event.locationInWindow, from: nil))
        onMove(CGPoint(x: at.x + grip.dx, y: at.y + grip.dy))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let renderer, let pass = currentRenderPassDescriptor, let drawable = currentDrawable else { return }
        let quads = texture.map {
            [ImageRenderer.Quad(texture: $0, from: [-1, -1], to: [1, 1], span: span,
                                footprint: max(span.x / Float(drawableSize.width), span.y / Float(drawableSize.height)))]
        }
        renderer.draw(quads ?? [], cuts: cuts, display: settings, backdrop: Backdrop(for: self), pass: pass, drawable: drawable)
    }
}
