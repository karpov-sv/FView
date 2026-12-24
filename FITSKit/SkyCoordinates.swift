import Foundation

/// Celestial coordinates of an image, as its header gives them.
///
/// Covers the zenithal projections, which is what images of the sky use, with SIP and TPV distortions.
public struct SkyCoordinates {
    /// Of a polynomial: `c * x^i * y^j * r^k`.
    struct Term {
        let i, j: Int
        var k = 0
        let c: Double
    }

    let projection: String
    /// Whether the coordinates are equatorial, to be written in hours.
    public let equatorial: Bool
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
        center = [longitude, latitude]
        pixel = [x, y]

        var rows: [[Double]]
        let cd = (1...2).map { i in (1...2).map { header.double("CD\(i)_\($0)") } }
        if cd.joined().contains(where: { $0 != nil }) {
            rows = cd.map { $0.map { $0 ?? 0 } }
        } else {
            guard let d1 = header.double("CDELT1"), let d2 = header.double("CDELT2") else { return nil }
            var pc = (1...2).map { i in (1...2).map { header.double("PC\(i)_\($0)")
                // As it was before the standard, and is in Pan-STARRS
                ?? header.double("PC00\(i)00\($0)") ?? (i == $0 ? 1 : 0) } }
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

    /// Longitude and latitude in degrees, for a pixel counted from 1 as FITS does; nil outside of the projection.
    public func position(x px: Double, y py: Double) -> (longitude: Double, latitude: Double)? {
        func sum(_ terms: [Term], _ x: Double, _ y: Double, _ r: Double = 0) -> Double {
            terms.reduce(0) { $0 + $1.c * pow(x, Double($1.i)) * pow(y, Double($1.j)) * pow(r, Double($1.k)) }
        }
        var u = px - pixel[0], v = py - pixel[1]
        (u, v) = (u + sum(a, u, v), v + sum(b, u, v))
        var x = matrix[0] * u + matrix[1] * v, y = matrix[2] * u + matrix[3] * v
        if !xi.isEmpty {
            let r = hypot(x, y)
            (x, y) = (sum(xi, x, y, r), sum(eta, x, y, r))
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
