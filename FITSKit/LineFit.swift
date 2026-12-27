import Foundation

/// A spectral line, in emission or in absorption, over a sloping continuum.
public struct LineFit: Sendable, Equatable {
    public enum Shape: String, CaseIterable, Sendable {
        case gaussian, lorentzian

        /// One in the middle, and a half at a half of FWHM from it; the argument is in units of FWHM.
        func value(_ u: Double) -> Double {
            switch self {
            case .gaussian: return exp(-4 * log(2) * u * u)
            case .lorentzian: return 1 / (1 + 4 * u * u)
            }
        }

        func derivative(_ u: Double) -> Double {
            let s = value(u)
            switch self {
            case .gaussian: return -8 * log(2) * u * s
            case .lorentzian: return -8 * u * s * s
            }
        }

        /// The integral, for the unit height and FWHM.
        var area: Double {
            switch self {
            case .gaussian: return (Double.pi / log(2)).squareRoot() / 2
            case .lorentzian: return .pi / 2
            }
        }
    }

    public struct Value: Sendable, Equatable {
        public let value, error: Double

        public init(value: Double, error: Double) { (self.value, self.error) = (value, error) }
    }

    public let shape: Shape
    public let range: ClosedRange<Double>
    /// Negative in absorption, as is the flux.
    public let amplitude, center, fwhm, flux: Value
    /// In the middle of the line.
    public let continuum: Value
    /// Positive in absorption. Nil if there is no positive continuum to compare with.
    public let equivalentWidth: Value?
    private let slope: Double

    public func continuum(at x: Double) -> Double { continuum.value + slope * (x - center.value) }
    public func value(at x: Double) -> Double { continuum(at: x) + amplitude.value * shape.value((x - center.value) / fwhm.value) }

    /// Fits the points inside of the range. Errors, if known, are the weights only: the uncertainties are from the scatter.
    /// Nil if there is no line to see.
    public init?(x: [Double], y: [Double], error: [Double]?, range: ClosedRange<Double>, shape: Shape) {
        var points = x.indices.filter { range.contains(x[$0]) && y[$0].isFinite }
        var errors: [Double]?
        if let error {
            let known = points.filter { error[$0].isFinite && error[$0] > 0 }
            // Those without an error are masked, if others have it
            if !known.isEmpty { (points, errors) = (known, known.map { error[$0] }) }
        }
        guard points.count >= 8 else { return nil }

        // Everything of the order of one: from -1 to 1 along the range, and in units of the scatter
        let n = Double(points.count), middle = (range.lowerBound + range.upperBound) / 2, half = (range.upperBound - range.lowerBound) / 2
        let mean = points.reduce(0) { $0 + y[$1] } / n
        let scale = (points.reduce(0) { $0 + (y[$1] - mean) * (y[$1] - mean) } / n).squareRoot()
        guard half > 0, scale > 0, scale.isFinite else { return nil }
        let t = points.map { (x[$0] - middle) / half }, v = points.map { (y[$0] - mean) / scale }
        let typical = errors.map { $0.sorted()[$0.count / 2] } ?? 1
        let w = errors?.map { typical * typical / ($0 * $0) } ?? [Double](repeating: 1, count: points.count)

        guard let flat = Self.linear(t, v, w, profile: nil),
              let start = Self.search(t, v, w, shape),
              let (p, inverse, residual) = Self.refine(t, v, w, shape, start) else { return nil }
        let width = exp(p[2])
        // Five sigmas better than the continuum alone
        guard abs(p[1]) < 1, width < 2, flat.residual - residual > 25 * residual / (n - 5) else { return nil }

        let variance = residual / (n - 5)
        /// The uncertainty of something with these derivatives by the parameters.
        func uncertainty(_ gradient: [Double]) -> Double {
            var sum = 0.0
            for i in 0..<5 { for j in 0..<5 { sum += gradient[i] * inverse[i][j] * gradient[j] } }
            return (max(sum, 0) * variance).squareRoot()
        }
        self.shape = shape
        self.range = range
        slope = p[4] * scale / half
        amplitude = Value(value: p[0] * scale, error: uncertainty([scale, 0, 0, 0, 0]))
        center = Value(value: middle + p[1] * half, error: uncertainty([0, half, 0, 0, 0]))
        fwhm = Value(value: width * half, error: uncertainty([0, 0, width * half, 0, 0]))
        let level = mean + (p[3] + p[4] * p[1]) * scale, levelGradient = [0, p[4] * scale, 0, scale, p[1] * scale]
        continuum = Value(value: level, error: uncertainty(levelGradient))
        let unit = shape.area * width * half * scale, total = p[0] * unit, totalGradient = [unit, 0, total, 0, 0]
        flux = Value(value: total, error: uncertainty(totalGradient))
        equivalentWidth = level <= 0 ? nil : Value(value: -total / level, error: uncertainty(zip(totalGradient, levelGradient).map {
            -$0 / level + total * $1 / (level * level)
        }))
    }

    // MARK: Least squares

    /// The best amplitude and continuum for a given profile, or the continuum alone.
    private static func linear(_ t: [Double], _ v: [Double], _ w: [Double],
                               profile: ((Double) -> Double)?) -> (values: [Double], residual: Double)? {
        let size = profile == nil ? 2 : 3
        var matrix = [[Double]](repeating: [Double](repeating: 0, count: size), count: size), right = [Double](repeating: 0, count: size)
        var total = 0.0
        for i in t.indices {
            let s = profile?(t[i]) ?? 0
            let row = (1.0, t[i], s)
            matrix[0][0] += w[i]; matrix[0][1] += w[i] * row.1; matrix[1][1] += w[i] * row.1 * row.1
            right[0] += w[i] * v[i]; right[1] += w[i] * row.1 * v[i]
            if size == 3 {
                matrix[0][2] += w[i] * s; matrix[1][2] += w[i] * row.1 * s; matrix[2][2] += w[i] * s * s
                right[2] += w[i] * s * v[i]
            }
            total += w[i] * v[i] * v[i]
        }
        for i in 0..<size { for j in 0..<i { matrix[i][j] = matrix[j][i] } }
        guard let inverse = inverted(matrix) else { return nil }
        let values = inverse.map { zip($0, right).reduce(0) { $0 + $1.0 * $1.1 } }
        return (values, total - zip(values, right).reduce(0) { $0 + $1.0 * $1.1 })
    }

    /// The best of many positions and widths, for the fit not to end at a wrong line.
    private static func search(_ t: [Double], _ v: [Double], _ w: [Double], _ shape: Shape) -> [Double]? {
        // Averages are enough here if there are too many points
        let group = (t.count + 1999) / 2000
        var (bt, bv, bw) = (t, v, w)
        if group > 1 {
            (bt, bv, bw) = ([], [], [])
            for first in stride(from: 0, to: t.count, by: group) {
                let part = first..<min(first + group, t.count), weight = part.reduce(0) { $0 + w[$1] }
                bt.append(part.reduce(0) { $0 + w[$1] * t[$1] } / weight)
                bv.append(part.reduce(0) { $0 + w[$1] * v[$1] } / weight)
                bw.append(weight)
            }
        }
        var best: [Double]?, least = Double.infinity
        var width = max(1.5 * 2 / Double(bt.count), 0.02)
        while width < 1.5 {
            var center = -0.98
            while center < 1 {
                if let (values, residual) = linear(bt, bv, bw, profile: { shape.value(($0 - center) / width) }), residual < least {
                    least = residual
                    best = [values[2], center, log(width), values[0], values[1]]
                }
                center += max(width / 2, 0.02)
            }
            width *= 1.4
        }
        return best
    }

    /// Levenberg-Marquardt over the amplitude, centre, logarithm of FWHM, and the continuum with its slope.
    private static func refine(_ t: [Double], _ v: [Double], _ w: [Double], _ shape: Shape,
                               _ start: [Double]) -> (parameters: [Double], inverse: [[Double]], residual: Double)? {
        func residual(_ p: [Double]) -> Double {
            let width = exp(p[2])
            var sum = 0.0
            for i in t.indices {
                let r = v[i] - p[0] * shape.value((t[i] - p[1]) / width) - p[3] - p[4] * t[i]
                sum += w[i] * r * r
            }
            return sum
        }
        func equations(_ p: [Double]) -> (matrix: [[Double]], right: [Double]) {
            let width = exp(p[2])
            var matrix = [[Double]](repeating: [Double](repeating: 0, count: 5), count: 5), right = [Double](repeating: 0, count: 5)
            var row = [0, 0, 0, 1, 0.0]
            for i in t.indices {
                let u = (t[i] - p[1]) / width, s = shape.value(u), d = p[0] * shape.derivative(u)
                (row[0], row[1], row[2], row[4]) = (s, -d / width, -d * u, t[i])
                let r = v[i] - p[0] * s - p[3] - p[4] * t[i]
                for j in 0..<5 {
                    right[j] += w[i] * row[j] * r
                    for k in 0...j { matrix[j][k] += w[i] * row[j] * row[k] }
                }
            }
            for j in 0..<5 { for k in 0..<j { matrix[k][j] = matrix[j][k] } }
            return (matrix, right)
        }

        var p = start, current = residual(p), damping = 1e-3
        search: for _ in 0..<100 {
            let (matrix, right) = equations(p)
            while true {
                var damped = matrix
                for i in 0..<5 { damped[i][i] *= 1 + damping }
                if let inverse = inverted(damped) {
                    let new = zip(p, inverse).map { $0 + zip($1, right).reduce(0) { $0 + $1.0 * $1.1 } }
                    let value = residual(new)
                    if value <= current {
                        let isDone = current - value <= 1e-10 * current
                        (p, current, damping) = (new, value, damping / 10)
                        if isDone { break search }
                        break
                    }
                }
                damping *= 10
                if damping > 1e10 { break search }
            }
        }
        guard current.isFinite, p.allSatisfy(\.isFinite), let inverse = inverted(equations(p).matrix) else { return nil }
        return (p, inverse, current)
    }

    /// By elimination with a choice of the pivot. Nil if there is no inverse.
    private static func inverted(_ matrix: [[Double]]) -> [[Double]]? {
        let n = matrix.count
        var a = matrix, b = (0..<n).map { i in (0..<n).map { $0 == i ? 1.0 : 0.0 } }
        for column in 0..<n {
            let pivot = (column..<n).max { abs(a[$0][column]) < abs(a[$1][column]) }!
            guard abs(a[pivot][column]) > 1e-12 else { return nil }
            a.swapAt(column, pivot)
            b.swapAt(column, pivot)
            let factor = 1 / a[column][column]
            for k in 0..<n { a[column][k] *= factor; b[column][k] *= factor }
            for row in 0..<n where row != column {
                let factor = a[row][column]
                if factor == 0 { continue }
                for k in 0..<n { a[row][k] -= factor * a[column][k]; b[row][k] -= factor * b[column][k] }
            }
        }
        return b
    }
}
