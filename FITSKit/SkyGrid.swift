import CoreGraphics
import Foundation

/// Lines of equal coordinates over a part of an image, which may be turned.
///
/// They are contours of what the coordinates are at each point, for this to work with any projection and distortion, and around the poles.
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
    ///   - outline: What to cover: corners of a figure of any form.
    ///   - spacing: Between the lines, more or less.
    ///   - cell: Size of the pieces that lines are made of.
    ///   - isEquatorial: Whether to have hours, and minutes with seconds.
    ///   - position: Longitude and latitude of a point, in degrees.
    public init(within outline: [CGPoint], spacing: Double, cell: Double, isEquatorial: Bool, position: (CGPoint) -> (longitude: Double, latitude: Double)?) {
        let xs = outline.map(\.x), ys = outline.map(\.y)
        guard outline.count > 2, xs.max()! > xs.min()!, ys.max()! > ys.min()!, spacing > 0, cell > 0 else { return }
        // Somewhat larger, for all the lines to be cut by the outline
        let area = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!).insetBy(dx: -cell, dy: -cell)
        let sides = Self.sides(outline)
        let columns = min(max(Int((area.width / cell).rounded(.up)), 2), 150), rows = min(max(Int((area.height / cell).rounded(.up)), 2), 150)
        func corner(_ i: Int, _ j: Int) -> CGPoint {
            CGPoint(x: area.minX + area.width * Double(i) / Double(columns), y: area.minY + area.height * Double(j) / Double(rows))
        }
        let positions = (0...rows).map { j in (0...columns).map { i in position(corner(i, j)) } }

        let known = positions.joined().compactMap { $0 }
        let middle = CGPoint(x: area.midX, y: area.midY)
        guard !known.isEmpty, let scale = Self.scale(middle, position) ?? Self.scale(outline[0], position) else { return }
        let shrinking = known.reduce(0) { $0 + cos($1.latitude * .pi / 180) } / Double(known.count)
        let latitudes = Step(atLeast: spacing * scale, isSexagesimal: isEquatorial, isLongitude: false)
        let longitudes = Step(atLeast: spacing * scale / max(shrinking, 1e-6), isSexagesimal: isEquatorial, isLongitude: true)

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
                guard ends.count == 2 else { continue }
                let (pieces, cuts) = Self.clip(ends[0], ends[1], sides)
                guard !pieces.isEmpty || !cuts.isEmpty else { continue }
                let turn = Int((360 / step.degrees).rounded()), key = isLongitude ? ((number % turn) + turn) % turn : number
                var line = found[isLongitude ? 0 : 1][key] ?? Line(isLongitude: isLongitude, value: Double(key) * step.degrees, label: step.label(key))
                line.segments += pieces
                line.ends += cuts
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

        let north = SkyCoordinates.directions(at: middle, step: 1, position)?.north ?? CGVector(dx: 0, dy: 1), isUpright = abs(north.dy) >= abs(north.dx)
        lines = found.flatMap { $0.sorted { $0.key < $1.key }.map(\.value) }.filter { !$0.segments.isEmpty }.map { line in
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
    private static func scale(_ at: CGPoint, _ position: (CGPoint) -> (longitude: Double, latitude: Double)?) -> Double? {
        guard let here = position(at), let right = position(CGPoint(x: at.x + 1, y: at.y)), let up = position(CGPoint(x: at.x, y: at.y + 1)) else { return nil }
        let x = SkyCoordinates.separation(here, right), y = SkyCoordinates.separation(here, up)
        return x > 0 && y > 0 ? (x * y).squareRoot() : nil
    }

    /// A side of the outline: its ends, and the direction inside, of unit length.
    private typealias Side = (from: CGPoint, to: CGPoint, inwards: CGVector)

    private static func sides(_ outline: [CGPoint]) -> [Side] {
        let pairs = zip(outline, outline.dropFirst() + outline.prefix(1))
        // Flipping changes the order of the corners
        let turn: Double = pairs.reduce(0) { $0 + $1.0.x * $1.1.y - $1.1.x * $1.0.y } < 0 ? -1 : 1
        return pairs.map { a, b in
            let length = max(hypot(b.x - a.x, b.y - a.y), 1e-12)
            return (a, b, CGVector(dx: -(b.y - a.y) * turn / length, dy: (b.x - a.x) * turn / length))
        }
    }

    /// The parts of a piece of a line that are inside, and where it was cut with the directions inside.
    /// These may be without a part, when it is the next piece that goes on from there.
    private static func clip(_ from: CGPoint, _ to: CGPoint, _ sides: [Side]) -> (pieces: [(from: CGPoint, to: CGPoint)], cuts: [(point: CGPoint, inwards: CGVector)]) {
        var ends = [0.0, 1], cuts: [(point: CGPoint, inwards: CGVector)] = []
        func at(_ t: Double) -> CGPoint { CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t) }
        for side in sides {
            func inside(_ point: CGPoint) -> Double { (point.x - side.from.x) * side.inwards.dx + (point.y - side.from.y) * side.inwards.dy }
            let a = inside(from), b = inside(to)
            guard (a < 0) != (b < 0) else { continue }
            // Within the side, and not only on its line
            let t = a / (a - b), point = at(t), dx = side.to.x - side.from.x, dy = side.to.y - side.from.y
            guard (0..<(dx * dx + dy * dy)).contains((point.x - side.from.x) * dx + (point.y - side.from.y) * dy) else { continue }
            ends.append(t)
            cuts.append((point, side.inwards))
        }
        ends.sort()
        var pieces: [(from: CGPoint, to: CGPoint)] = []
        for n in 1..<ends.count where ends[n] > ends[n - 1] {
            let middle = at((ends[n - 1] + ends[n]) / 2)
            var isInside = false
            for side in sides where (side.from.y > middle.y) != (side.to.y > middle.y) {
                if middle.x < side.from.x + (middle.y - side.from.y) / (side.to.y - side.from.y) * (side.to.x - side.from.x) { isInside.toggle() }
            }
            if isInside { pieces.append((at(ends[n - 1]), at(ends[n]))) }
        }
        return (pieces, cuts)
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
        Self.directions(at: point, step: 1) { self.position(x: $0.x + 0.5, y: $0.y + 0.5) }
    }

    /// The same for anything that has positions.
    public static func directions(at point: CGPoint, step: Double, _ position: (CGPoint) -> (longitude: Double, latitude: Double)?) -> (north: CGVector, east: CGVector)? {
        func near(_ dx: Double, _ dy: Double) -> (longitude: Double, latitude: Double)? { position(CGPoint(x: point.x + dx * step, y: point.y + dy * step)) }
        guard let here = near(0, 0), let left = near(-0.5, 0), let right = near(0.5, 0), let below = near(0, -0.5), let above = near(0, 0.5),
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
