import FITSKit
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
    /// As in the main view.
    private var orientation = Orientation.identity
    private var extent: CGSize { orientation.extent(imageSize) }
    /// The middle of the main view, and how much of the image it has place for.
    private var center = CGPoint.zero, sight = CGSize.zero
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
    func place(in area: CGRect, center: CGPoint, sight: CGSize, orientation: Orientation) {
        if orientation != self.orientation { needsDisplay = true }
        (self.center, self.sight, self.orientation) = (center, sight, orientation)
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

    /// The point of the image under one of this view.
    func imagePoint(_ point: CGPoint) -> CGPoint {
        let from = orientation.reversed(CGVector(dx: (point.x / bounds.width - 0.5) * extent.width, dy: (point.y / bounds.height - 0.5) * extent.height))
        return CGPoint(x: imageSize.width / 2 + from.dx, y: imageSize.height / 2 + from.dy)
    }

    private func place(_ point: CGPoint) -> CGPoint {
        let from = orientation.applied(CGVector(dx: point.x - imageSize.width / 2, dy: point.y - imageSize.height / 2))
        return CGPoint(x: (from.dx / extent.width + 0.5) * bounds.width, y: (from.dy / extent.height + 0.5) * bounds.height)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil), at = imagePoint(point)
        // A click outside of the frame brings its middle there
        grip = framed.contains(point) ? CGVector(dx: center.x - at.x, dy: center.y - at.y) : .zero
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
        func side(_ x: Double, _ y: Double) -> SIMD2<Float> {
            let along = orientation.applied(CGVector(dx: x, dy: y))
            return [Float(along.dx / extent.width * 2), Float(along.dy / extent.height * 2)]
        }
        let right = side(imageSize.width, 0), up = side(0, imageSize.height), perPixel = span.x / Float(imageSize.width)
        let quads = texture.map {
            [ImageRenderer.Quad(texture: $0, origin: (right + up) / -2, right: right, up: up, span: span,
                                footprint: perPixel * Float(max(extent.width / drawableSize.width, extent.height / drawableSize.height)))]
        }
        renderer.draw(quads ?? [], cuts: cuts, display: settings, backdrop: Backdrop(for: self), pass: pass, drawable: drawable)
    }
}
