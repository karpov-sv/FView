import CoreGraphics

/// How an image is turned, and maybe flipped, on the screen.
public struct Orientation: Equatable, Sendable {
    /// Where the axes of the image go: `x' = xx * x + xy * y` and `y' = yx * x + yy * y`, upwards in both.
    public let xx, xy, yx, yy: Double

    public static let identity = Orientation(xx: 1, xy: 0, yx: 0, yy: 1)

    private init(xx: Double, xy: Double, yx: Double, yy: Double) { (self.xx, self.xy, self.yx, self.yy) = (xx, xy, yx, yy) }

    /// North up and east to the left, for the middle of an image. Nil if there is no north there.
    public init?(northUp sky: SkyCoordinates, width: Int, height: Int) {
        guard let (north, east) = sky.directions(at: CGPoint(x: Double(width) / 2, y: Double(height) / 2)) else { return nil }
        // East is to the left of the north in the sky, unless the image is flipped. Not from its own direction, for the image not to be skewed
        let side = north.dx * east.dy - north.dy * east.dx < 0 ? -1.0 : 1
        self.init(xx: side * north.dy, xy: -side * north.dx, yx: north.dx, yy: north.dy)
    }

    /// From the image to the screen.
    public func applied(_ vector: CGVector) -> CGVector { CGVector(dx: xx * vector.dx + xy * vector.dy, dy: yx * vector.dx + yy * vector.dy) }

    /// From the screen to the image.
    public func reversed(_ vector: CGVector) -> CGVector { CGVector(dx: xx * vector.dx + yx * vector.dy, dy: xy * vector.dx + yy * vector.dy) }

    /// What an image takes on the screen, in its pixels.
    public func extent(_ size: CGSize) -> CGSize {
        CGSize(width: abs(xx) * size.width + abs(xy) * size.height, height: abs(yx) * size.width + abs(yy) * size.height)
    }
}
