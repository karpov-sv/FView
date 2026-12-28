import Foundation

/// How to find the PSF of an image.
public struct PSFOptions: Equatable, Sendable {
    /// Of the polynomial by which it changes over the image, or nil for what suits the stars best.
    public var degree: Int?
    public init(degree: Int? = nil) { self.degree = degree }
}

/// What a star looks like in each place of an image: the light of a pixel by its distance from the star, as the effective PSF of Anderson & King (2000).
/// It is on a grid of nodes, each with a polynomial of the position, as that of PSFEx.
public struct PSF: Sendable {
    /// One that it was looked for in.
    public struct Star: Sendable {
        /// Row of the object.
        public let row: Int
        /// In FITS pixels, as all positions here.
        public let x, y: Double
        let sky: (longitude: Double, latitude: Double)?
        /// Found by the PSF.
        public let flux: Double
        /// How far the pixels of its core are from the PSF, to its peak.
        public let residual: Double
        /// Or else thrown out, being different from the others.
        public let isUsed: Bool
    }

    /// Tells one from another.
    public let id = UUID()
    /// Of the grid along each side, with the star in the middle.
    public let nodes: Int
    /// Pixels between them.
    public let sampling: Double
    public let degree: Int
    public let stars: [Star]
    /// Of the image, for the positions to be from -1 to 1.
    let middle, half: (x: Double, y: Double)
    /// Of each term, as those of `terms`, by rows. The first one has the sum of 1, and the others that of 0.
    let planes: [Double]
    private let spline: SplinePlanes

    init(nodes: Int, sampling: Double, degree: Int, middle: (x: Double, y: Double), half: (x: Double, y: Double), planes: [Double], stars: [Star]) {
        (self.nodes, self.sampling, self.degree, self.middle, self.half, self.planes, self.stars) = (nodes, sampling, degree, middle, half, planes, stars)
        spline = SplinePlanes(planes, nodes: nodes)
    }

    public var usedCount: Int { stars.count { $0.isUsed } }

    static func count(degree: Int) -> Int { (degree + 1) * (degree + 2) / 2 }

    /// In the order of PSFEx.
    static func terms(_ x: Double, _ y: Double, degree: Int) -> [Double] {
        var result: [Double] = []
        for j in 0...degree { for i in 0...(degree - j) { result.append(pow(x, Double(i)) * pow(y, Double(j))) } }
        return result
    }

    // MARK: At a place

    /// What it is like in one place.
    public struct Shape: Sendable {
        /// Diameter of a circle with the area where the light is over the half of the peak, in pixels, and the ratio of the axes of that area.
        public let fwhm, elongation: Double
        /// Of the longer axis, in degrees from that of x.
        public let angle: Double
        /// Mean light at each distance from the middle of it, the peak being 1.
        public let profile: [(radius: Double, value: Double)]
        /// What pixels of the image get, by rows from the bottom, to the peak: the star is in the middle of that in the middle.
        public let picture: (side: Int, values: [Double])
    }

    public func shape(x: Double, y: Double) -> Shape {
        let grid = spline.combined(Self.terms((x - middle.x) / half.x, (y - middle.y) / half.y, degree: degree))
        let centre = Double(nodes - 1) / 2
        func value(_ x: Double, _ y: Double) -> Double {
            let at = (x: centre + x / sampling, y: centre + y / sampling), last = Double(nodes - 1)
            return at.x >= 0 && at.y >= 0 && at.x <= last && at.y <= last ? spline.value(grid, at.x, at.y) : 0
        }
        // What is over the half of the highest point: the light may be not in the middle, nor in an ellipse
        let reach = centre * sampling, steps = 100, step = reach / Double(steps)
        let cells = (0...(2 * steps)).flatMap { j in (0...(2 * steps)).map { i in value(Double(i - steps) * step, Double(j - steps) * step) } }
        let highest = cells.max() ?? 0, level = highest / 2
        guard highest > 0 else { return Shape(fwhm: .nan, elongation: .nan, angle: .nan, profile: [], picture: (0, [])) }
        var count = 0.0, x = 0.0, y = 0.0, xx = 0.0, yy = 0.0, xy = 0.0
        for (k, cell) in cells.enumerated() where cell > level {
            let i = Double(k % (2 * steps + 1) - steps) * step, j = Double(k / (2 * steps + 1) - steps) * step
            count += 1
            x += i
            y += j
            xx += i * i
            yy += j * j
            xy += i * j
        }
        (x, y) = (x / count, y / count)
        (xx, yy, xy) = (xx / count - x * x, yy / count - y * y, xy / count - x * y)
        let wave = hypot((xx - yy) / 2, xy), long = (xx + yy) / 2 + wave, short = (xx + yy) / 2 - wave

        let directions = 72
        let profile = stride(from: 0, through: reach - max(abs(x), abs(y)), by: 0.25).map { radius in
            (radius: radius, value: (0..<directions).reduce(0.0) { sum, i in
                let angle = 2 * Double.pi * Double(i) / Double(directions)
                return sum + value(x + radius * cos(angle), y + radius * sin(angle))
            } / Double(directions) / highest)
        }
        let half = Int(reach), side = 2 * half + 1
        let picture = (0..<side * side).map { value(Double($0 % side - half), Double($0 / side - half)) / highest }
        return Shape(fwhm: 2 * (count * step * step / .pi).squareRoot(), elongation: short > 0 ? (long / short).squareRoot() : .nan, angle: atan2(2 * xy, xx - yy) * 90 / .pi,
                     profile: profile, picture: (side, picture))
    }

    /// The part of the light of a star in a place that a pixel gets, by how far its middle is from the star.
    func light(x: Double, y: Double) -> (Double, Double) -> Double {
        let grid = spline.combined(Self.terms((x - middle.x) / half.x, (y - middle.y) / half.y, degree: degree)), centre = Double(nodes - 1) / 2
        return { [spline, sampling, nodes] x, y in
            let at = (x: centre + x / sampling, y: centre + y / sampling), last = Double(nodes - 1)
            return at.x >= 0 && at.y >= 0 && at.x <= last && at.y <= last ? spline.value(grid, at.x, at.y) / (sampling * sampling) : 0
        }
    }

    // MARK: Table

    /// Of the stars. A new one each time, a file being for one thread.
    public func table(name: String) throws -> FITSFile {
        func column(_ name: String, _ unit: String? = nil, _ comment: String, isShort: Bool = false, _ value: (Star) -> Double) -> NewColumn {
            let column = NewColumn(name: name, unit: unit, comment: comment, kind: isShort ? .float : .real)
            for star in stars { column.append(value(star)) }
            return column
        }
        let state = NewColumn(name: "STATE", comment: "0: used, 1: thrown out, being different from the others", kind: .integer)
        for star in stars { state.append(Int64(star.isUsed ? 0 : 1)) }
        var columns = [column("X", "pix", "Centre, the first pixel being 1", \.x), column("Y", "pix", "Centre, the first pixel being 1", \.y)]
        if stars.contains(where: { $0.sky != nil }) {
            columns += [column("RA", "deg", "Of the centre") { $0.sky?.longitude ?? .nan }, column("DEC", "deg", "Of the centre") { $0.sky?.latitude ?? .nan }]
        }
        columns += [column("FLUX_PSF", nil, "By the PSF", isShort: true, \.flux), column("RESIDUAL", nil, "Of the pixels of the core, to the peak", isShort: true, \.residual), state]
        return try FITSFile(tables: [NewTable(name: "PSF_STARS", columns: columns)], name: name)
    }
}

/// Planes of values at the nodes of a grid, to be found between them by cubic splines.
struct SplinePlanes: Sendable {
    /// Added around, as if the last values went on, for the splines not to be affected by the edges.
    static let margin = 12
    let count, side: Int
    let values: [Double]

    init(_ planes: [Double], nodes: Int) {
        let margin = Self.margin, side = nodes + 2 * margin, count = planes.count / (nodes * nodes)
        var values = [Double](repeating: 0, count: count * side * side)
        values.withUnsafeMutableBufferPointer { values in
            for plane in 0..<count {
                let base = values.baseAddress! + plane * side * side
                for y in 0..<side { for x in 0..<side {
                    base[y * side + x] = planes[(plane * nodes + min(max(y - margin, 0), nodes - 1)) * nodes + min(max(x - margin, 0), nodes - 1)]
                } }
                for i in 0..<side {
                    Self.filter(base + i * side, count: side, step: 1)
                }
                for i in 0..<side { Self.filter(base + i, count: side, step: side) }
            }
        }
        (self.count, self.side, self.values) = (count, side, values)
    }

    /// From values to coefficients of the splines.
    private static func filter(_ values: UnsafeMutablePointer<Double>, count: Int, step: Int) {
        let pole = 3.0.squareRoot() - 2
        // The edges are flat, so the sums there are of equal values
        values[0] *= 6 / (1 - pole)
        for i in 1..<count { values[i * step] = 6 * values[i * step] + pole * values[(i - 1) * step] }
        values[(count - 1) * step] *= -pole / (1 - pole)
        for i in stride(from: count - 2, through: 0, by: -1) { values[i * step] = pole * (values[(i + 1) * step] - values[i * step]) }
    }

    /// Weights of the four nodes from the one before, and their derivatives.
    static func weights(_ t: Double) -> (SIMD4<Double>, SIMD4<Double>) {
        let u = 1 - t
        return (SIMD4(u * u * u, (3 * t - 6) * t * t + 4, (3 * u - 6) * u * u + 4, t * t * t) / 6, SIMD4(-u * u / 2, (1.5 * t - 2) * t, (2 - 1.5 * u) * u, t * t / 2))
    }

    func combined(_ terms: [Double]) -> [Double] {
        var result = [Double](repeating: 0, count: side * side)
        result.withUnsafeMutableBufferPointer { combine(terms, into: $0.baseAddress!) }
        return result
    }

    func combine(_ terms: [Double], into result: UnsafeMutablePointer<Double>) {
        let size = side * side
        result.update(repeating: 0, count: size)
        values.withUnsafeBufferPointer { values in
            for (k, term) in terms.enumerated() where term != 0 {
                let plane = values.baseAddress! + k * size
                for i in 0..<size { result[i] += term * plane[i] }
            }
        }
    }

    /// Positions are in nodes, not beyond the grid.
    func value(_ grid: [Double], _ x: Double, _ y: Double) -> Double {
        let i = Int(x), j = Int(y), (wx, _) = Self.weights(x - Double(i)), (wy, _) = Self.weights(y - Double(j))
        var sum = 0.0
        for k in 0..<4 {
            let at = (j + k - 1 + Self.margin) * side + i - 1 + Self.margin
            sum += wy[k] * (wx[0] * grid[at] + wx[1] * grid[at + 1] + wx[2] * grid[at + 2] + wx[3] * grid[at + 3])
        }
        return sum
    }
}
