import Foundation

/// Celestial coordinates of an image, as its header gives them.
///
/// Covers the zenithal projections, which is what images of the sky use, with SIP and TPV distortions.
public struct SkyCoordinates: Sendable {
    /// Of a polynomial: `c * x^i * y^j * r^k`.
    struct Term: Sendable {
        let i, j: Int
        var k = 0
        let c: Double
    }

    let projection: String
    /// Whether the coordinates are equatorial, to be written in hours.
    public let equatorial: Bool
    /// Whether they are of the old equinox, more than half a degree away from those of today.
    public let isB1950: Bool
    /// What turns directions of ICRS to those of its system, by rows. Nil if they are the same.
    private let turn: [Double]?
    /// Of the reference point: longitude and latitude, in degrees, and then its pixels.
    let center: [Double]
    let pixel: [Double]
    /// From pixels to degrees on the plane, first the row for the longitude.
    let matrix: [Double]
    /// SIP corrections, to add to the pixels.
    let a, b: [Term]
    /// TPV polynomials, to replace the positions on the plane; empty if there are none.
    let xi, eta: [Term]
    let radial: [Double]

    public init?(_ header: FITSHeader) {
        let types = (1...2).map { (header.string("CTYPE\($0)") ?? "").uppercased() }
        func isLongitude(_ type: String) -> Bool { ["RA--", "GLON", "ELON"].contains(where: type.hasPrefix) }
        func isLatitude(_ type: String) -> Bool { ["DEC-", "GLAT", "ELAT"].contains(where: type.hasPrefix) }
        let first: Int, second: Int
        if isLongitude(types[0]), isLatitude(types[1]) {
            (first, second) = (1, 2)
        } else if isLatitude(types[0]), isLongitude(types[1]) {
            (first, second) = (2, 1)
        } else {
            return nil
        }

        let code = String(types[0].dropFirst(5).prefix(3))
        guard ["TAN", "TPV", "SIN", "ARC", "ZPN", "STG", "ZEA"].contains(code),
              let longitude = header.double("CRVAL\(first)"), let latitude = header.double("CRVAL\(second)"),
              let x = header.double("CRPIX1"), let y = header.double("CRPIX2"),
              // A rotated native system is rare, and better not shown than shown wrong
              (header.double("LONPOLE") ?? 180) == 180 || latitude == 90 && header.double("LONPOLE") == nil,
              code != "SIN" || (header.double("PV\(second)_1") ?? 0) == 0 && (header.double("PV\(second)_2") ?? 0) == 0
        else { return nil }
        projection = code == "TPV" ? "TAN" : code
        equatorial = types[first - 1].hasPrefix("RA")
        let system = (header.string("RADESYS") ?? header.string("RADECSYS") ?? "").uppercased()
        isB1950 = equatorial && (system.hasPrefix("FK4") || system.isEmpty && (header.double("EQUINOX") ?? header.double("EPOCH") ?? 2000) < 1984)
        turn = isB1950 ? Self.toB1950 : equatorial ? nil : types[first - 1].hasPrefix("G") ? Self.toGalactic : Self.toEcliptic
        center = [longitude, latitude]
        pixel = [x, y]

        var rows: [[Double]]
        let cd = (1...2).map { i in (1...2).map { header.double("CD\(i)_\($0)") } }
        let given = (1...2).map { i in (1...2).map { header.double("PC\(i)_\($0)")
            // As it was before the standard, and is in Pan-STARRS
            ?? header.double("PC00\(i)00\($0)") } }
        let hasPC = given.joined().contains { $0 != nil }
        // There should not be both. If there are, CD is what was there before a new solution, and other software goes by PC too
        if !hasPC, cd.joined().contains(where: { $0 != nil }) {
            rows = cd.map { $0.map { $0 ?? 0 } }
        } else {
            guard let d1 = header.double("CDELT1") ?? (hasPC ? 1 : nil), let d2 = header.double("CDELT2") ?? (hasPC ? 1 : nil) else { return nil }
            var pc = (0...1).map { i in (0...1).map { given[i][$0] ?? (i == $0 ? 1 : 0) } }
            if let angle = header.double("CROTA\(second)"), angle != 0 {
                let c = cos(angle * .pi / 180), s = sin(angle * .pi / 180)
                pc = first == 1 ? [[c, -s * d2 / d1], [s * d1 / d2, c]] : [[c, s * d2 / d1], [-s * d1 / d2, c]]
            }
            rows = [pc[0].map { $0 * d1 }, pc[1].map { $0 * d2 }]
        }
        guard rows[0][0] * rows[1][1] - rows[0][1] * rows[1][0] != 0 else { return nil }
        matrix = rows[first - 1] + rows[second - 1]

        func terms(_ name: String) -> [Term] {
            guard code == "TAN" || types[0].hasSuffix("-SIP"), let order = header.double("\(name)_ORDER"), (2...9).contains(order) else { return [] }
            return (0...Int(order)).flatMap { i in
                (0...(Int(order) - i)).compactMap { j in header.double("\(name)_\(i)_\(j)").map { Term(i: i, j: j, c: $0) } }
            }
        }
        a = terms("A")
        b = terms("B")

        // Terms go by the degree, with a power of the radius after those of each odd one
        func polynomial(axis: Int) -> [Term] {
            var powers = [(0, 0, 0)]
            for degree in 1...7 {
                powers += (0...degree).map { (degree - $0, $0, 0) }
                if degree % 2 == 1 { powers.append((0, 0, degree)) }
            }
            return powers.enumerated().compactMap { n, power in
                guard let c = header.double("PV\(axis)_\(n)") ?? (n == 1 ? 1 : nil), c != 0 else { return nil }
                // Each axis has its own coordinate first
                return axis == first ? Term(i: power.0, j: power.1, k: power.2, c: c) : Term(i: power.1, j: power.0, k: power.2, c: c)
            }
        }
        xi = code == "TPV" ? polynomial(axis: first) : []
        eta = code == "TPV" ? polynomial(axis: second) : []
        radial = code == "ZPN" ? (0...9).map { header.double("PV\(second)_\($0)") ?? 0 } : []
        if code == "ZPN", !radial.contains(where: { $0 != 0 }) { return nil }
    }

    private static func sum(_ terms: [Term], _ x: Double, _ y: Double, _ r: Double = 0) -> Double {
        func power(_ value: Double, _ n: Int) -> Double {
            var result = 1.0
            for _ in 0..<n { result *= value }
            return result
        }
        return terms.reduce(0) { $0 + $1.c * power(x, $1.i) * power(y, $1.j) * power(r, $1.k) }
    }

    /// Of the pixels, by SIP.
    private func distorted(_ u: Double, _ v: Double) -> (Double, Double) { (u + Self.sum(a, u, v), v + Self.sum(b, u, v)) }

    /// Of the plane, by TPV.
    private func replaced(_ x: Double, _ y: Double) -> (Double, Double) {
        let r = hypot(x, y)
        return (Self.sum(xi, x, y, r), Self.sum(eta, x, y, r))
    }

    private static let toGalactic = [-0.0548755604162154, -0.8734370902348850, -0.4838350155487132, 0.4941094278755837, -0.4448296299600112, 0.7469822444972189,
                                     -0.8676661490190047, -0.1980763734312015, 0.4559837761750669]
    /// Without the terms of the aberration, which are below half an arcsecond.
    private static let toB1950 = [0.9999256782, 0.0111820610, 0.0048579479, -0.0111820611, 0.9999374784, -0.0000271474, -0.0048579477, -0.0000271765, 0.9999881997]
    private static let toEcliptic = [1, 0, 0, 0, 0.9174820621, 0.3977771559, 0, -0.3977771559, 0.9174820621]

    private static func turned(_ longitude: Double, _ latitude: Double, by m: [Double], isBack: Bool) -> (Double, Double) {
        let degree = Double.pi / 180, l = longitude * degree, b = latitude * degree
        let from: [Double] = [cos(b) * cos(l), cos(b) * sin(l), sin(b)]
        var to = [0.0, 0.0, 0.0]
        for i in 0..<3 {
            for k in 0..<3 { to[i] += (isBack ? m[k * 3 + i] : m[i * 3 + k]) * from[k] }
        }
        let angle = atan2(to[1], to[0]) / degree
        return (angle < 0 ? angle + 360 : angle, atan2(to[2], hypot(to[0], to[1])) / degree)
    }

    /// The pixel, counted from 1, of a position in ICRS, whatever system the image is in. Nil if it is out of the image.
    public func pixel(ra: Double, dec: Double, width: Int, height: Int) -> (x: Double, y: Double)? {
        let at = turn.map { Self.turned(ra, dec, by: $0, isBack: false) } ?? (ra, dec)
        return pixel(longitude: at.0, latitude: at.1, width: width, height: height)
    }

    /// The position in ICRS of a pixel counted from 1.
    public func equatorialPosition(x: Double, y: Double) -> (ra: Double, dec: Double)? {
        guard let at = position(x: x, y: y) else { return nil }
        return turn.map { Self.turned(at.longitude, at.latitude, by: $0, isBack: true) } ?? (at.longitude, at.latitude)
    }

    /// Whether the positions of both mean the same.
    public func isSameSystem(as other: SkyCoordinates) -> Bool { equatorial == other.equatorial && isB1950 == other.isB1950 }

    /// The pixel, counted from 1, of a position in degrees. Nil if it is out of an image of this size.
    public func pixel(longitude: Double, latitude: Double, width: Int, height: Int) -> (x: Double, y: Double)? {
        let degree = Double.pi / 180, d0 = center[1] * degree, l = latitude * degree, dl = (longitude - center[0]) * degree
        // The direction from the reference point, and how far it is
        let sx = cos(l) * sin(dl), sy = sin(l) * cos(d0) - cos(l) * cos(dl) * sin(d0), c = sin(l) * sin(d0) + cos(l) * cos(dl) * cos(d0)
        let s = hypot(sx, sy), d = atan2(s, c)
        var r: Double
        switch projection {
        case "TAN": r = c > 0 ? s / c : .nan
        case "SIN": r = c >= 0 ? s : .nan
        case "STG": r = 2 * tan(d / 2)
        case "ZEA": r = 2 * sin(d / 2)
        case "ZPN":
            // Past where it stops growing the polynomial means nothing
            let slope = (1...9).reduce(0) { $0 + Double($1) * radial[$1] * pow(d, Double($1 - 1)) }
            r = slope > 0 ? (0...9).reduce(0) { $0 + radial[$1] * pow(d, Double($1)) } : .nan
        default: r = d  // ARC
        }
        r /= degree
        let x = s > 0 ? r * sx / s : 0, y = s > 0 ? r * sy / s : 0
        guard x.isFinite, y.isFinite else { return nil }

        let determinant = matrix[0] * matrix[3] - matrix[1] * matrix[2]
        func linear(_ x: Double, _ y: Double) -> (Double, Double) {
            ((matrix[3] * x - matrix[1] * y) / determinant, (matrix[0] * y - matrix[2] * x) / determinant)
        }
        func isWithin(_ at: (Double, Double), margin: Double) -> Bool {
            let x = at.0 + pixel[0], y = at.1 + pixel[1]
            return x >= 0.5 - margin && y >= 0.5 - margin && x <= Double(width) + 0.5 + margin && y <= Double(height) + 0.5 + margin
        }
        var at = linear(x, y)
        // Far from the image the distortions are not defined, and may bring there what does not belong to it
        guard isWithin(at, margin: Double(max(width, height)) / 2) else { return nil }
        let size = abs(determinant).squareRoot()
        if !xi.isEmpty {
            guard let plane = Self.solve(replaced, (x, y), step: size) else { return nil }
            at = linear(plane.0, plane.1)
        }
        if !a.isEmpty || !b.isEmpty {
            guard let pixels = Self.solve(distorted, at, step: 1) else { return nil }
            at = pixels
        }
        return isWithin(at, margin: 0) ? (at.0 + pixel[0], at.1 + pixel[1]) : nil
    }

    /// Where a function has the given value, not far from there, by the method of Newton. The step is the size of a pixel.
    private static func solve(_ f: (Double, Double) -> (Double, Double), _ value: (Double, Double), step: Double) -> (Double, Double)? {
        var (x, y) = value
        for _ in 0..<20 {
            let now = f(x, y), dx = value.0 - now.0, dy = value.1 - now.1
            if abs(dx) + abs(dy) < step * 1e-6 { return (x, y) }
            let right = f(x + step, y), up = f(x, y + step)
            let a = (right.0 - now.0) / step, b = (up.0 - now.0) / step, c = (right.1 - now.1) / step, d = (up.1 - now.1) / step
            let determinant = a * d - b * c
            guard determinant != 0, determinant.isFinite else { return nil }
            x += (d * dx - b * dy) / determinant
            y += (a * dy - c * dx) / determinant
        }
        return nil
    }

    /// Longitude and latitude in degrees, for a pixel counted from 1 as FITS does; nil outside of the projection.
    public func position(x px: Double, y py: Double) -> (longitude: Double, latitude: Double)? {
        var u = px - pixel[0], v = py - pixel[1]
        (u, v) = distorted(u, v)
        var x = matrix[0] * u + matrix[1] * v, y = matrix[2] * u + matrix[3] * v
        if !xi.isEmpty {
            (x, y) = replaced(x, y)
        }
        let degree = Double.pi / 180
        x *= degree
        y *= degree
        let r = hypot(x, y)
        guard r > 0 else { return (center[0], center[1]) }

        // Distance from the reference point
        var d: Double
        switch projection {
        case "TAN": d = atan(r)
        case "SIN": d = asin(r)
        case "STG": d = 2 * atan(r / 2)
        case "ZEA": d = 2 * asin(r / 2)
        case "ZPN":
            d = r
            for _ in 0..<20 {
                var f = -r, slope = 0.0
                for m in 0...9 {
                    f += radial[m] * pow(d, Double(m))
                    if m > 0 { slope += Double(m) * radial[m] * pow(d, Double(m - 1)) }
                }
                if slope == 0 { break }
                d -= f / slope
                if abs(f) < 1e-14 { break }
            }
        default: d = r  // ARC
        }
        guard d.isFinite else { return nil }

        let d0 = center[1] * degree, sx = x / r * sin(d), sy = y / r * sin(d), c = cos(d)
        let latitude = asin(max(-1, min(1, c * sin(d0) + sy * cos(d0)))) / degree
        let longitude = center[0] + atan2(sx, c * cos(d0) - sy * sin(d0)) / degree
        return ((longitude.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360), latitude)
    }

    /// The angle in degrees between two points, in pixels from the corner of the image.
    public func separation(from: CGPoint, to: CGPoint) -> Double? {
        guard let a = position(x: Double(from.x) + 0.5, y: Double(from.y) + 0.5),
              let b = position(x: Double(to.x) + 0.5, y: Double(to.y) + 0.5) else { return nil }
        return Self.separation(a, b)
    }

    static func separation(_ a: (longitude: Double, latitude: Double), _ b: (longitude: Double, latitude: Double)) -> Double {
        let degree = Double.pi / 180
        let latitude = sin((b.latitude - a.latitude) / 2 * degree), longitude = sin((b.longitude - a.longitude) / 2 * degree)
        let h = latitude * latitude + cos(a.latitude * degree) * cos(b.latitude * degree) * longitude * longitude
        return 2 * asin(min(1, h.squareRoot())) / degree
    }

    /// The position as text, sexagesimal if equatorial.
    public func text(x: Double, y: Double) -> String? {
        guard let (longitude, latitude) = position(x: x, y: y) else { return nil }
        if equatorial {
            return Self.sexagesimal(longitude / 15, digits: 2, wrap: 24) + " " + Self.sexagesimal(latitude, digits: 1, sign: true)
        }
        return String(format: "%.5f %+.5f", longitude, latitude)
    }

    /// Rounded before splitting, for no 60 to appear in it.
    static func sexagesimal(_ value: Double, digits: Int, sign: Bool = false, wrap: Int? = nil) -> String {
        let k = pow(10, Double(digits)), total = (abs(value) * 3600 * k).rounded()
        let seconds = total.truncatingRemainder(dividingBy: 60 * k) / k, minutes = Int(total / (60 * k))
        let whole = wrap.map { minutes / 60 % $0 } ?? minutes / 60
        return (value < 0 ? "-" : sign ? "+" : "")
            + String(format: "%02d:%02d:%0\(digits + 3).\(digits)f", whole, minutes % 60, seconds)
    }
}
