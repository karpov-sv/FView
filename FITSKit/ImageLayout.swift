import CoreGraphics
import Foundation
import simd

/// A map of the sky with north up and east to the left in its middle, where all the angles are kept (the stereographic projection).
public struct SkyPlane: Equatable, Sendable {
    /// What is in the middle, at zero, in degrees.
    public let longitude, latitude: Double
    /// Of a unit of the map, in the middle.
    public let degrees: Double

    public init(longitude: Double, latitude: Double, degrees: Double) { (self.longitude, self.latitude, self.degrees) = (longitude, latitude, degrees) }

    /// Nil for the opposite point of the sky.
    public func place(longitude: Double, latitude: Double) -> CGPoint? {
        let degree = Double.pi / 180, d0 = self.latitude * degree, d = latitude * degree, dl = (longitude - self.longitude) * degree
        let cosine = sin(d) * sin(d0) + cos(d) * cos(d0) * cos(dl)
        guard 1 + cosine > 1e-6 else { return nil }
        let k = 2 / (1 + cosine) / (degrees * degree)
        return CGPoint(x: -k * cos(d) * sin(dl), y: k * (sin(d) * cos(d0) - cos(d) * sin(d0) * cos(dl)))
    }

    public func position(_ point: CGPoint) -> (longitude: Double, latitude: Double) {
        let degree = Double.pi / 180, x = -point.x * degrees * degree, y = point.y * degrees * degree, r = hypot(x, y)
        guard r > 0 else { return (longitude, latitude) }
        let angle = 2 * atan(r / 2), d0 = latitude * degree, sx = x / r * sin(angle), sy = y / r * sin(angle), c = cos(angle)
        let l = longitude + atan2(sx, c * cos(d0) - sy * sin(d0)) / degree
        return ((l.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360), asin(max(-1, min(1, c * sin(d0) + sy * cos(d0)))) / degree)
    }
}

/// How the pixels of an image are laid out for the screen: as they are, or as they are on the sky.
///
/// The layout has units of its own, which are the pixels in the middle of the image, or of the one that it is to match. The screen only moves and scales it.
public final class ImageLayout {
    private enum Kind {
        case plain, turned(Orientation), sky(SkyPlane)
        /// As the pixels of another image are, given how that one is on the sky.
        case pixels(ImageLayout)
    }

    public let width, height: Int
    /// Of a pixel in the middle of the image, in the units of the layout. It is 1 unless these are of another image.
    public private(set) var pixelSize = 1.0
    /// What the image takes.
    public private(set) var extent = CGRect.zero
    private let kind: Kind
    private let sky: SkyCoordinates?
    /// Where the nodes of a grid over the image are, by the rows, unless straight lines remain straight.
    private var grid: [CGPoint] = []
    private static let cells = 64
    /// From the layout to the image, near its middle.
    private var guess: (origin: CGPoint, xx: Double, xy: Double, yx: Double, yy: Double) = (.zero, 1, 0, 0, 1)

    /// Whether straight lines remain straight, and circles circles.
    public var isStraight: Bool {
        switch kind {
        case .plain, .turned: return true
        case .sky, .pixels: return false
        }
    }

    private init(_ kind: Kind, _ sky: SkyCoordinates?, _ width: Int, _ height: Int) {
        (self.kind, self.sky, self.width, self.height) = (kind, sky, width, height)
    }

    /// The pixels as they are in the file.
    public static func plain(_ sky: SkyCoordinates?, width: Int, height: Int) -> ImageLayout {
        let layout = ImageLayout(.plain, sky, width, height)
        layout.extent = CGRect(x: 0, y: 0, width: width, height: height)
        return layout
    }

    /// The north up in the middle, and free of distortions unless the coordinates are not good enough for that. Nil if there is no north.
    public static func northUp(_ sky: SkyCoordinates, width: Int, height: Int) -> ImageLayout? {
        let x = Double(width) / 2 + 0.5, y = Double(height) / 2 + 0.5
        if let middle = sky.position(x: x, y: y), let left = sky.position(x: x - 0.5, y: y), let right = sky.position(x: x + 0.5, y: y),
           let below = sky.position(x: x, y: y - 0.5), let above = sky.position(x: x, y: y + 0.5) {
            // Of a unit that is one degree
            let plane = SkyPlane(longitude: middle.longitude, latitude: middle.latitude, degrees: 1)
            if let a = plane.place(longitude: left.longitude, latitude: left.latitude), let b = plane.place(longitude: right.longitude, latitude: right.latitude),
               let c = plane.place(longitude: below.longitude, latitude: below.latitude), let d = plane.place(longitude: above.longitude, latitude: above.latitude) {
                let area = abs((b.x - a.x) * (d.y - c.y) - (b.y - a.y) * (d.x - c.x))
                if area > 0, let layout = on(SkyPlane(longitude: middle.longitude, latitude: middle.latitude, degrees: area.squareRoot()), sky, width: width, height: height) {
                    return layout
                }
            }
        }
        guard let turned = Orientation(northUp: sky, width: width, height: height) else { return nil }
        let layout = ImageLayout(.turned(turned), sky, width, height), size = turned.extent(CGSize(width: width, height: height))
        layout.extent = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
        return layout
    }

    /// On a given map. Nil if the image does not fit it, or folds over itself, as polynomials may do far from the stars they were made for.
    public static func on(_ plane: SkyPlane, _ sky: SkyCoordinates, width: Int, height: Int) -> ImageLayout? { of(.sky(plane), sky, width, height) }

    /// With everything on the sky where it is in another image, as that one is with the north up, or as its pixels are.
    ///
    /// - Parameter other: The other image with the north up. Nil if it is only turned for that.
    public static func matching(_ other: ImageLayout, isNorthUp: Bool, _ sky: SkyCoordinates, width: Int, height: Int) -> ImageLayout? {
        guard case .sky(let plane) = other.kind, let its = other.sky, its.isSameSystem(as: sky) else { return nil }
        return of(isNorthUp ? .sky(plane) : .pixels(other), sky, width, height)
    }

    private static func of(_ kind: Kind, _ sky: SkyCoordinates, _ width: Int, _ height: Int) -> ImageLayout? {
        let layout = ImageLayout(kind, sky, width, height), n = cells
        var grid: [CGPoint] = []
        grid.reserveCapacity((n + 1) * (n + 1))
        for j in 0...n {
            for i in 0...n {
                guard let at = layout.exact(CGPoint(x: Double(width * i) / Double(n), y: Double(height * j) / Double(n))) else { return nil }
                grid.append(at)
            }
        }
        // Compared to the middle one, for the cells not to shrink to nothing, grow out of measure or turn over
        func area(_ i: Int, _ j: Int) -> Double {
            let a = grid[j * (n + 1) + i], b = grid[j * (n + 1) + i + 1], c = grid[(j + 1) * (n + 1) + i], d = grid[(j + 1) * (n + 1) + i + 1]
            return ((d.x - a.x) * (c.y - b.y) - (d.y - a.y) * (c.x - b.x)) / 2
        }
        let middle = area(n / 2, n / 2)
        guard middle != 0, (0..<n).allSatisfy({ j in (0..<n).allSatisfy { i in (0.05...20).contains(area(i, j) / middle) } }) else { return nil }
        layout.grid = grid
        layout.pixelSize = (abs(middle) / (Double(width) / Double(n) * Double(height) / Double(n))).squareRoot()
        let xs = grid.map(\.x), ys = grid.map(\.y)
        layout.extent = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)

        let k = n / 2, w = Double(width) / Double(n), h = Double(height) / Double(n), origin = grid[k * (n + 1) + k], right = grid[k * (n + 1) + k + 1], up = grid[(k + 1) * (n + 1) + k]
        let a = (right.x - origin.x) / w, b = (up.x - origin.x) / h, c = (right.y - origin.y) / w, d = (up.y - origin.y) / h, determinant = a * d - b * c
        layout.guess = (origin, d / determinant, -b / determinant, -c / determinant, a / determinant)
        return layout
    }

    /// Of a point inside of the image, on the map.
    private func exact(_ point: CGPoint) -> CGPoint? {
        guard let at = sky?.position(x: point.x + 0.5, y: point.y + 0.5) else { return nil }
        let to: CGPoint?
        switch kind {
        case .plain, .turned: return nil
        case .sky(let plane): to = plane.place(longitude: at.longitude, latitude: at.latitude)
        // Past the sides of the other image too, going on as it is there
        case .pixels(let other):
            guard case .sky(let plane) = other.kind else { return nil }
            to = plane.place(longitude: at.longitude, latitude: at.latitude).map(other.imagePoint)
        }
        return to.flatMap { $0.x.isFinite && $0.y.isFinite ? $0 : nil }
    }

    /// Where a point of the image goes, in pixels from its corner. Past the sides distortions go on as they are there, not being defined.
    public func place(_ point: CGPoint) -> CGPoint {
        switch kind {
        case .plain: return point
        case .turned(let turned):
            let to = turned.applied(CGVector(dx: point.x - Double(width) / 2, dy: point.y - Double(height) / 2))
            return CGPoint(x: to.dx, y: to.dy)
        case .sky, .pixels:
            let inside = CGPoint(x: min(max(point.x, 0), Double(width)), y: min(max(point.y, 0), Double(height)))
            guard let at = exact(inside) else { return approximate(inside) }
            if inside == point { return at }
            let dx = inside.x > Double(width) / 2 ? -1.0 : 1, dy = inside.y > Double(height) / 2 ? -1.0 : 1
            guard let x = exact(CGPoint(x: inside.x + dx, y: inside.y)), let y = exact(CGPoint(x: inside.x, y: inside.y + dy)) else { return at }
            let right = (point.x - inside.x) / dx, up = (point.y - inside.y) / dy
            return CGPoint(x: at.x + (x.x - at.x) * right + (y.x - at.x) * up, y: at.y + (x.y - at.y) * right + (y.y - at.y) * up)
        }
    }

    /// The point of the image, in pixels from its corner, that goes there.
    public func imagePoint(_ point: CGPoint) -> CGPoint {
        switch kind {
        case .plain: return point
        case .turned(let turned):
            let from = turned.reversed(CGVector(dx: point.x, dy: point.y))
            return CGPoint(x: Double(width) / 2 + from.dx, y: Double(height) / 2 + from.dy)
        case .sky, .pixels:
            // By the method of Newton
            func linear(_ x: Double, _ y: Double) -> (Double, Double) { (guess.xx * x + guess.xy * y, guess.yx * x + guess.yy * y) }
            let start = linear(point.x - guess.origin.x, point.y - guess.origin.y), k = Double(Self.cells / 2)
            var at = CGPoint(x: Double(width) / Double(Self.cells) * k + start.0, y: Double(height) / Double(Self.cells) * k + start.1)
            for _ in 0..<30 {
                let now = place(at), dx = point.x - now.x, dy = point.y - now.y
                if abs(dx) + abs(dy) < 1e-6 { break }
                let right = place(CGPoint(x: at.x + 1, y: at.y)), up = place(CGPoint(x: at.x, y: at.y + 1))
                let a = right.x - now.x, b = up.x - now.x, c = right.y - now.y, d = up.y - now.y, determinant = a * d - b * c
                guard determinant != 0, determinant.isFinite else { break }
                at = CGPoint(x: at.x + (d * dx - b * dy) / determinant, y: at.y + (a * dy - c * dx) / determinant)
            }
            return at
        }
    }

    /// The same as `place` for the points inside of the image, up to a small part of a pixel and much faster.
    public func approximate(_ point: CGPoint) -> CGPoint {
        guard !grid.isEmpty else { return place(point) }
        let n = Self.cells, x = point.x / Double(width) * Double(n), y = point.y / Double(height) * Double(n)
        let i = min(max(Int(x), 0), n - 1), j = min(max(Int(y), 0), n - 1), u = x - Double(i), v = y - Double(j)
        func between(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) }
        let below = between(grid[j * (n + 1) + i], grid[j * (n + 1) + i + 1], u), above = between(grid[(j + 1) * (n + 1) + i], grid[(j + 1) * (n + 1) + i + 1], u)
        return between(below, above, v)
    }

    public func approximate(_ points: [SIMD2<Float>]) -> [SIMD2<Float>] {
        if case .plain = kind { return points }
        return points.map { point in
            let to = approximate(CGPoint(x: Double(point.x), y: Double(point.y)))
            return [Float(to.x), Float(to.y)]
        }
    }

    /// Nodes of a mesh over a part of the image, by the rows and counted from the first one, to draw it by.
    public func mesh(_ part: CGRect) -> (origin: CGPoint, cells: Int, nodes: [SIMD2<Float>]) {
        // As fine for the parts as for the whole
        let cells = isStraight ? 1 : min(max(Int((max(part.width / Double(width), part.height / Double(height)) * Double(Self.cells)).rounded(.up)), 1), Self.cells)
        let origin = place(part.origin)
        var nodes: [SIMD2<Float>] = []
        nodes.reserveCapacity((cells + 1) * (cells + 1))
        for j in 0...cells {
            for i in 0...cells {
                let to = place(CGPoint(x: part.minX + part.width * Double(i) / Double(cells), y: part.minY + part.height * Double(j) / Double(cells)))
                nodes.append([Float(to.x - origin.x), Float(to.y - origin.y)])
            }
        }
        return (origin, cells, nodes)
    }

    /// The sides of the image, going around it.
    public private(set) lazy var outline: [CGPoint] = {
        let corners = [CGPoint.zero, CGPoint(x: width, y: 0), CGPoint(x: width, y: height), CGPoint(x: 0, y: height)], steps = isStraight ? 1 : 16
        return corners.indices.flatMap { n in
            let from = corners[n], to = corners[(n + 1) % 4]
            return (0..<steps).map { place(CGPoint(x: from.x + (to.x - from.x) * Double($0) / Double(steps), y: from.y + (to.y - from.y) * Double($0) / Double(steps))) }
        }
    }()

    /// Longitude and latitude in degrees of a point of the layout.
    public func position(_ point: CGPoint) -> (longitude: Double, latitude: Double)? {
        if case .sky(let plane) = kind { return plane.position(point) }
        if case .pixels(let other) = kind { return other.position(other.place(point)) }
        let at = imagePoint(point)
        return sky?.position(x: at.x + 0.5, y: at.y + 0.5)
    }
}
