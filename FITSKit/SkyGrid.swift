import CoreGraphics
import Foundation

/// Lines of equal coordinates over a part of an image, which may be turned.
///
/// They are contours of what `SkyCoordinates` has for the pixels, for this to work with any projection and distortion, and around the poles.
public struct SkyGrid {
    public enum Edge { case bottom, left, top, right, none }

    public struct Line {
        public let isLongitude: Bool
        /// In degrees.
        public let value: Double
        public let label: String
        /// In the units of the outline.
        public internal(set) var segments: [(from: CGPoint, to: CGPoint)] = []
        /// Where to write the label: on an edge of the outline, unless the line is all inside.
        public internal(set) var anchor: (point: CGPoint, edge: Edge) = (.zero, .none)
        /// Where it leaves the outline, with the directions inside from there.
        var ends: [(point: CGPoint, inwards: CGVector)] = []
    }

    public private(set) var lines: [Line] = []

    /// - Parameters:
    ///   - outline: Corners of what to cover, which is to be convex.
    ///   - spacing: Between the lines, more or less.
    ///   - cell: Size of the pieces that lines are made of.
    ///   - toImage: From these units to pixels from the corner of the image, by moving, turning, flipping and scaling only.
    public init(_ sky: SkyCoordinates, within outline: [CGPoint], spacing: Double, cell: Double, toImage: (CGPoint) -> CGPoint = { $0 }) {
        let xs = outline.map(\.x), ys = outline.map(\.y)
        guard outline.count > 2, xs.max()! > xs.min()!, ys.max()! > ys.min()!, spacing > 0, cell > 0 else { return }
        // Somewhat larger, for all the lines to be cut by the outline
        let area = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!).insetBy(dx: -cell, dy: -cell)
        let sides = Self.sides(outline)
        let columns = min(max(Int((area.width / cell).rounded(.up)), 2), 150), rows = min(max(Int((area.height / cell).rounded(.up)), 2), 150)
        func corner(_ i: Int, _ j: Int) -> CGPoint {
            CGPoint(x: area.minX + area.width * Double(i) / Double(columns), y: area.minY + area.height * Double(j) / Double(rows))
        }
        // FITS has the centre of the first pixel at 1
        func position(_ point: CGPoint) -> (longitude: Double, latitude: Double)? {
            let at = toImage(point)
            return sky.position(x: at.x + 0.5, y: at.y + 0.5)
        }
        let positions = (0...rows).map { j in (0...columns).map { i in position(corner(i, j)) } }

        let known = positions.joined().compactMap { $0 }
        let middle = CGPoint(x: area.midX, y: area.midY)
        guard !known.isEmpty, let scale = Self.scale(sky, middle, toImage) ?? Self.scale(sky, outline[0], toImage) else { return }
        let shrinking = known.reduce(0) { $0 + cos($1.latitude * .pi / 180) } / Double(known.count)
        let latitudes = Step(atLeast: spacing * scale, isSexagesimal: sky.equatorial, isLongitude: false)
        let longitudes = Step(atLeast: spacing * scale / max(shrinking, 1e-6), isSexagesimal: sky.equatorial, isLongitude: true)

        var found: [[Int: Line]] = [[:], [:]]
        /// The lines through a triangle.
        func cross(_ at: [CGPoint], _ values: [Double], _ step: Step, isLongitude: Bool) {
            let low = values.min()!, high = values.max()!
            guard (high - low) / step.degrees < 100 else { return }
            let first = Int((low / step.degrees).rounded(.up)), last = Int((high / step.degrees).rounded(.down))
            guard first <= last else { return }
            for number in first...last {
                let wanted = Double(number) * step.degrees
                func difference(_ point: CGPoint) -> Double? {
                    position(point).map { isLongitude ? Self.wrapped($0.longitude - wanted) : $0.latitude - wanted }
                }
                var ends: [CGPoint] = []
                for side in 0..<3 {
                    let other = (side + 1) % 3
                    // A corner right on the line belongs to one side only
                    guard (values[side] < wanted) != (values[other] < wanted) else { continue }
                    let a = at[side], b = at[other]
                    var from = (t: 0.0, value: values[side] - wanted), to = (t: 1.0, value: values[other] - wanted)
                    let enough = abs(to.value - from.value) * 0.005
                    var t = 0.0
                    // By false position. Near a pole one end would stay for long, unless its value is halved each time
                    for _ in 0..<30 {
                        t = from.t - from.value * (to.t - from.t) / (to.value - from.value)
                        guard let now = difference(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)), abs(now) > enough else { break }
                        if (now < 0) == (from.value < 0) {
                            from = (t, now)
                            to.value /= 2
                        } else {
                            to = (t, now)
                            from.value /= 2
                        }
                    }
                    ends.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                }
                guard ends.count == 2, let (from, to) = Self.clip(ends[0], ends[1], sides) else { continue }
                let turn = Int((360 / step.degrees).rounded()), key = isLongitude ? ((number % turn) + turn) % turn : number
                var line = found[isLongitude ? 0 : 1][key] ?? Line(isLongitude: isLongitude, value: Double(key) * step.degrees, label: step.label(key))
                line.segments.append((from.point, to.point))
                line.ends += [from, to].compactMap { end in end.inwards.map { (end.point, $0) } }
                found[isLongitude ? 0 : 1][key] = line
            }
        }
        for j in 0..<rows {
            for i in 0..<columns {
                let corners = [(i, j), (i + 1, j), (i + 1, j + 1), (i, j + 1)]
                for three in [[0, 1, 2], [0, 2, 3]] {
                    let at = three.map { corner(corners[$0].0, corners[$0].1) }, values = three.compactMap { positions[corners[$0].1][corners[$0].0] }
                    guard values.count == 3 else { continue }
                    cross(at, values.map(\.latitude), latitudes, isLongitude: false)
                    let second = Self.wrapped(values[1].longitude - values[0].longitude), third = second + Self.wrapped(values[2].longitude - values[1].longitude)
                    // Around a pole it does not come back to where it was
                    guard abs(third - Self.wrapped(values[2].longitude - values[0].longitude)) < 1 else { continue }
                    let start = values[0].longitude
                    cross(at, [start, start + second, start + third], longitudes, isLongitude: true)
                }
            }
        }

        let origin = toImage(middle), right = toImage(CGPoint(x: middle.x + 1, y: middle.y)), up = toImage(CGPoint(x: middle.x, y: middle.y + 1))
        let north = sky.directions(at: origin)?.north ?? CGVector(dx: up.x - origin.x, dy: up.y - origin.y)
        let isUpright = abs(north.dx * (up.x - origin.x) + north.dy * (up.y - origin.y)) >= abs(north.dx * (right.x - origin.x) + north.dy * (right.y - origin.y))
        lines = found.flatMap { $0.sorted { $0.key < $1.key }.map(\.value) }.map { line in
            var line = line
            // The lowest end of those going up, and the leftmost one of the others
            let isUp = line.isLongitude == isUpright
            guard let end = line.ends.min(by: { isUp ? $0.point.y < $1.point.y : $0.point.x < $1.point.x }) else {
                line.anchor = (line.segments.map(\.from).min { $0.y < $1.y }!, .none)
                return line
            }
            let (dx, dy) = (end.inwards.dx, end.inwards.dy)
            // The side may be slanted
            let edge: Edge = isUp && dy > 0.3 ? .bottom : !isUp && dx > 0.3 ? .left : abs(dx) > abs(dy) ? (dx > 0 ? .left : .right) : (dy > 0 ? .bottom : .top)
            line.anchor = (end.point, edge)
            return line
        }
    }

    /// Degrees for a unit of the outline.
    private static func scale(_ sky: SkyCoordinates, _ at: CGPoint, _ toImage: (CGPoint) -> CGPoint) -> Double? {
        guard let x = sky.separation(from: toImage(at), to: toImage(CGPoint(x: at.x + 1, y: at.y))),
              let y = sky.separation(from: toImage(at), to: toImage(CGPoint(x: at.x, y: at.y + 1))), x > 0, y > 0 else { return nil }
        return (x * y).squareRoot()
    }

    /// A side of the outline: a point of it, and the direction inside, of unit length.
    private typealias Side = (point: CGPoint, inwards: CGVector)

    private static func sides(_ outline: [CGPoint]) -> [Side] {
        let pairs = zip(outline, outline.dropFirst() + outline.prefix(1))
        // Flipping changes the order of the corners
        let turn: Double = pairs.reduce(0) { $0 + $1.0.x * $1.1.y - $1.1.x * $1.0.y } < 0 ? -1 : 1
        return pairs.map { a, b in
            let length = max(hypot(b.x - a.x, b.y - a.y), 1e-12)
            return (a, CGVector(dx: -(b.y - a.y) * turn / length, dy: (b.x - a.x) * turn / length))
        }
    }

    /// The part of a piece of a line that is inside, with the directions inside where it was cut.
    private static func clip(_ from: CGPoint, _ to: CGPoint, _ sides: [Side]) -> (from: (point: CGPoint, inwards: CGVector?), to: (point: CGPoint, inwards: CGVector?))? {
        var start = (t: 0.0, inwards: CGVector?.none), end = (t: 1.0, inwards: CGVector?.none)
        for side in sides {
            func inside(_ point: CGPoint) -> Double { (point.x - side.point.x) * side.inwards.dx + (point.y - side.point.y) * side.inwards.dy }
            let a = inside(from), b = inside(to)
            if a < 0, b < 0 { return nil }
            if a < 0, a / (a - b) >= start.t { start = (a / (a - b), side.inwards) }
            if b < 0, a / (a - b) <= end.t { end = (a / (a - b), side.inwards) }
        }
        guard start.t <= end.t else { return nil }
        func at(_ t: Double) -> CGPoint { CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t) }
        return ((at(start.t), start.inwards), (at(end.t), end.inwards))
    }

    /// Between -180 and 180 degrees.
    static func wrapped(_ angle: Double) -> Double { angle - (angle / 360).rounded() * 360 }

    /// A round distance between the lines.
    struct Step {
        /// In seconds of time or of arc, or in degrees if not sexagesimal.
        let size: Double
        let isSexagesimal, isLongitude: Bool

        private var isInHours: Bool { isSexagesimal && isLongitude }

        private var unit: Double { isSexagesimal ? (isInHours ? 15 : 1) / 3600 : 1 }
        var degrees: Double { size * unit }

        init(atLeast least: Double, isSexagesimal: Bool, isLongitude: Bool) {
            self.isSexagesimal = isSexagesimal
            self.isLongitude = isLongitude
            let isInHours = isSexagesimal && isLongitude
            let wanted = least / (isSexagesimal ? (isInHours ? 15 : 1) / 3600 : 1)
            let sizes: [Double] = isSexagesimal
                ? [1, 2, 5, 10, 20, 30, 60, 120, 300, 600, 1200, 1800, 3600, 7200] + (isInHours ? [] : [18000, 36000, 72000, 108_000])
                : [1, 2, 5, 10, 20, 30]
            if wanted < 1 {
                let power = pow(10, floor(log10(max(wanted, 1e-9))))
                size = [1, 2, 5, 10].map { $0 * power }.first { $0 >= wanted * 0.999 } ?? power * 10
            } else {
                size = sizes.first { $0 >= wanted } ?? sizes.last!
            }
        }

        /// With no more parts than the step needs.
        func label(_ number: Int) -> String {
            let digits = size < 1 ? Int((-log10(size) - 1e-9).rounded(.up)) : 0
            let value = Double(number) * size, sign = isLongitude ? "" : value < 0 ? "-" : "+"
            guard isSexagesimal else { return sign + String(format: "%.\(digits)f°", abs(value)) }
            let marks = isInHours ? ["h", "m", "s"] : ["°", "′", "″"], k = pow(10, Double(digits))
            // Rounded before splitting, for no 60 to appear in it
            let total = (abs(value) * k).rounded(), whole = Int(total / k)
            var text = sign + String(format: "%02d", whole / 3600) + marks[0]
            if size < 3600 { text += String(format: "%02d", whole / 60 % 60) + marks[1] }
            if size < 60 { text += String(format: "%0\(digits > 0 ? digits + 3 : 2).\(digits)f", total.truncatingRemainder(dividingBy: 60 * k) / k) + marks[2] }
            return text
        }
    }
}

extension SkyCoordinates {
    /// Where north and east are at a point of the image, in pixels from its corner, as vectors of unit length. Nil at the poles.
    public func directions(at point: CGPoint) -> (north: CGVector, east: CGVector)? {
        func position(_ dx: Double, _ dy: Double) -> (longitude: Double, latitude: Double)? { self.position(x: point.x + 0.5 + dx, y: point.y + 0.5 + dy) }
        guard let here = position(0, 0), let left = position(-0.5, 0), let right = position(0.5, 0), let below = position(0, -0.5), let above = position(0, 0.5),
              abs(here.latitude) < 90 - 1e-9 else { return nil }
        let shrinking = cos(here.latitude * .pi / 180)
        // How the coordinates change along the axes of the image, to be inverted
        let a = SkyGrid.wrapped(right.longitude - left.longitude) * shrinking, b = SkyGrid.wrapped(above.longitude - below.longitude) * shrinking
        let c = right.latitude - left.latitude, d = above.latitude - below.latitude
        let determinant = a * d - b * c
        guard determinant != 0, determinant.isFinite else { return nil }
        func unit(_ x: Double, _ y: Double) -> CGVector { CGVector(dx: x / hypot(x, y), dy: y / hypot(x, y)) }
        return (unit(-b / determinant, a / determinant), unit(d / determinant, -c / determinant))
    }
}
