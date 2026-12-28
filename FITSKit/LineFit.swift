import Accelerate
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
    /// That of the whole spectrum, if it was fitted over it and not over a line of its own.
    public private(set) var level: Continuum?

    public func continuum(at x: Double) -> Double { level?.value(at: x) ?? continuum.value + slope * (x - center.value) }
    public func value(at x: Double) -> Double { continuum(at: x) + light(at: x) }
    /// Without the continuum.
    func light(at x: Double) -> Double {
        let u = (x - center.value) / fwhm.value
        return abs(u) > 20 && shape == .gaussian ? 0 : amplitude.value * shape.value(u)
    }

    /// How many lines were fitted together with it, with itself.
    public let together: Int

    /// What to fit.
    public struct Model: Sendable, Equatable {
        public var shape = Shape.gaussian
        /// The most lines to look for, over the same continuum.
        public var count = 1
        /// Whether these have the same FWHM.
        public var sharesWidth = false

        public init(shape: Shape = .gaussian, count: Int = 1, sharesWidth: Bool = false) { (self.shape, self.count, self.sharesWidth) = (shape, count, sharesWidth) }
    }

    /// The sum of lines fitted together.
    public static func value(of lines: [LineFit], at x: Double) -> Double {
        lines.first.map { first in lines.reduce(first.continuum(at: x)) { $0 + $1.light(at: x) } } ?? .nan
    }

    /// A single line. Nil if there is none to see.
    public init?(x: [Double], y: [Double], error: [Double]?, range: ClosedRange<Double>, shape: Shape) {
        guard let line = Self.lines(x: x, y: y, error: error, range: range, model: Model(shape: shape)).first else { return nil }
        self = line
    }

    private init(shape: Shape, range: ClosedRange<Double>, amplitude: Value, center: Value, fwhm: Value, flux: Value, continuum: Value, equivalentWidth: Value?, slope: Double, together: Int) {
        (self.shape, self.range, self.amplitude, self.center, self.fwhm, self.flux) = (shape, range, amplitude, center, fwhm, flux)
        (self.continuum, self.equivalentWidth, self.slope, self.together) = (continuum, equivalentWidth, slope, together)
    }

    /// Fits the points inside of the range. Errors, if known, are the weights only: the uncertainties are from the scatter.
    /// There are fewer lines than asked for, in the order of their positions, if no more are to be seen.
    public static func lines(x: [Double], y: [Double], error: [Double]?, range: ClosedRange<Double>, model: Model) -> [LineFit] {
        var points = x.indices.filter { range.contains(x[$0]) && y[$0].isFinite }
        var errors: [Double]?
        if let error {
            let known = points.filter { error[$0].isFinite && error[$0] > 0 }
            // Those without an error are masked, if others have it
            if !known.isEmpty { (points, errors) = (known, known.map { error[$0] }) }
        }
        guard points.count >= 8 else { return [] }

        // Everything of the order of one: from -1 to 1 along the range, and in units of the scatter
        let n = Double(points.count), middle = (range.lowerBound + range.upperBound) / 2, half = (range.upperBound - range.lowerBound) / 2
        let mean = points.reduce(0) { $0 + y[$1] } / n
        let scale = (points.reduce(0) { $0 + (y[$1] - mean) * (y[$1] - mean) } / n).squareRoot()
        guard half > 0, scale > 0, scale.isFinite else { return [] }
        let t = points.map { (x[$0] - middle) / half }, v = points.map { (y[$0] - mean) / scale }
        let typical = errors.map { $0.sorted()[$0.count / 2] } ?? 1
        let data = Points(t: t, v: v, w: errors?.map { typical * typical / ($0 * $0) } ?? [Double](repeating: 1, count: points.count))

        guard var least = linear(data, [])?.residual else { return [] }
        let shape = model.shape
        var found: Solution?
        for count in 1...max(model.count, 1) {
            let layout = Layout(count: count, sharesWidth: model.sharesWidth), free = n - Double(layout.size)
            guard free >= 3 else { break }
            var first = starts(data, shape, layout, after: found)
            if count > 1, !model.sharesWidth {
                // Where they are with the same width, which is found more surely: a broad one may take the light of its neighbour otherwise
                let common = Layout(count: count, sharesWidth: true)
                first += first.prefix(3).compactMap { start in
                    refine(data, shape, common, Array(start[...layout.width(0)] + start[(layout.size - 2)...])).map { solution in
                        let p = solution.parameters
                        return p[..<(2 * count)] + [Double](repeating: p[common.width(0)], count: count) + p[(common.size - 2)...]
                    }
                }
            }
            let solutions = first.compactMap { refine(data, shape, layout, $0) }.sorted { $0.residual < $1.residual }
            // Five sigmas better for each one added to those found, or to the continuum alone
            let added = Double(count - (found?.layout.count ?? 0))
            guard let solution = solutions.first(where: { solution in
                let p = solution.parameters, variance = solution.residual / free
                return least - solution.residual > 25 * added * variance && (0..<count).allSatisfy { k in
                    abs(p[layout.center(k)]) < 1 && exp(p[layout.width(k)]) < 2
                        // Two that cancel each other are none
                        && (count == 1 || abs(p[layout.amplitude(k)]) > 3 * (solution.inverse[layout.amplitude(k)][layout.amplitude(k)] * variance).squareRoot())
                }
            }) else { continue }
            (found, least) = (solution, solution.residual)
        }
        guard let found else { return [] }

        let p = found.parameters, layout = found.layout, size = layout.size, covariance = covariance(data, shape, found, correlation(y))
        /// With the uncertainty by its derivatives by the parameters.
        func value(_ value: Double, _ gradient: [(index: Int, by: Double)]) -> Value {
            var sum = 0.0
            for a in gradient { for b in gradient { sum += a.by * covariance[a.index][b.index] * b.by } }
            return Value(value: value, error: max(sum, 0).squareRoot())
        }
        let level = size - 2, slope = size - 1
        return (0..<layout.count).map { k -> LineFit in
            let a = layout.amplitude(k), c = layout.center(k), w = layout.width(k), width = exp(p[w])
            let continuum = mean + (p[level] + p[slope] * p[c]) * scale, continuumGradient = [(c, p[slope] * scale), (level, scale), (slope, p[c] * scale)]
            let unit = shape.area * width * half * scale, total = p[a] * unit, totalGradient = [(a, unit), (w, total)]
            return LineFit(shape: shape, range: range, amplitude: value(p[a] * scale, [(a, scale)]), center: value(middle + p[c] * half, [(c, half)]),
                           fwhm: value(width * half, [(w, width * half)]), flux: value(total, totalGradient), continuum: value(continuum, continuumGradient),
                           equivalentWidth: continuum <= 0 ? nil : value(-total / continuum, totalGradient.map { ($0.0, -$0.1 / continuum) } + continuumGradient.map { ($0.0, total * $0.1 / (continuum * continuum)) }),
                           slope: p[slope] * scale / half, together: layout.count)
        }.sorted { $0.center.value < $1.center.value }
    }

    /// Fits lines known to be there over a continuum found already. Empty if that fails, or else all of them, in the same order.
    /// - Parameters:
    ///   - light: What is over the continuum.
    ///   - correlation: Of the noise.
    static func lines(x: [Double], light: [Double], error: [Double]?, correlation: [Double], over level: Continuum, starts: [(amplitude: Double, center: Double, fwhm: Double)], shape: Shape) -> [LineFit] {
        let n = Double(x.count), layout = Layout(count: starts.count, sharesWidth: false, isLevel: true), free = n - Double(3 * starts.count)
        guard free >= 3, let low = x.min(), let high = x.max(), low < high else { return [] }
        let middle = (low + high) / 2, half = (high - low) / 2, scale = (light.reduce(0) { $0 + $1 * $1 } / n).squareRoot()
        guard scale > 0, scale.isFinite else { return [] }
        let typical = error.map { $0.sorted()[$0.count / 2] } ?? 1
        let data = Points(t: x.map { ($0 - middle) / half }, v: light.map { $0 / scale }, w: error?.map { typical * typical / ($0 * $0) } ?? [Double](repeating: 1, count: x.count))
        let first = layout.parameters(starts.map { ($0.amplitude / scale, ($0.center - middle) / half, $0.fwhm / half) }, [0, 0])
        // Many points are of use for the errors only
        guard let near = refine(data.averaged(max(400, 60 * starts.count)), shape, layout, first), let found = refine(data, shape, layout, near.parameters) else { return [] }
        let p = found.parameters, covariance = covariance(data, shape, found, correlation)
        func value(_ value: Double, _ gradient: [(index: Int, by: Double)]) -> Value {
            var sum = 0.0
            for a in gradient { for b in gradient { sum += a.by * covariance[a.index][b.index] * b.by } }
            return Value(value: value, error: max(sum, 0).squareRoot())
        }
        return starts.indices.map { k in
            let a = layout.amplitude(k), c = layout.center(k), w = layout.width(k), width = exp(p[w]), center = middle + p[c] * half
            let unit = shape.area * width * half * scale, total = p[a] * unit, gradient = [(a, unit), (w, total)], continuum = level.value(at: center)
            var line = LineFit(shape: shape, range: low...high, amplitude: value(p[a] * scale, [(a, scale)]), center: value(center, [(c, half)]), fwhm: value(width * half, [(w, width * half)]),
                               flux: value(total, gradient), continuum: Value(value: continuum, error: 0),
                               equivalentWidth: continuum > 0 ? value(-total / continuum, gradient.map { ($0.0, -$0.1 / continuum) }) : nil, slope: 0, together: starts.count)
            line.level = level
            return line
        }
    }

    /// Lines fitted over the continuum of the spectrum, with another profile. Nil if they were not, or cannot be.
    public static func refitted(_ lines: [LineFit], x: [Double], y: [Double], error: [Double]?, shape: Shape) -> [LineFit]? {
        guard let first = lines.first, let level = first.level else { return nil }
        var points = x.indices.filter { first.range.contains(x[$0]) && y[$0].isFinite }
        if let error {
            let known = points.filter { error[$0].isFinite && error[$0] > 0 }
            if !known.isEmpty { points = known }
        }
        let errors = error.map { error in points.map { error[$0] } }.flatMap { $0.allSatisfy { $0 > 0 && $0.isFinite } ? $0 : nil }
        let fits = Self.lines(x: points.map { x[$0] }, light: points.map { y[$0] - level.value(at: x[$0]) }, error: errors, correlation: correlation(y), over: level,
                              starts: lines.map { ($0.amplitude.value, $0.center.value, $0.fwhm.value) }, shape: shape)
        return fits.isEmpty ? nil : fits
    }

    // MARK: Noise

    /// How much the noise of points is as that of the next ones, by the distance from one, as it is after resampling. Empty if it is independent,
    /// or if there is no telling it from the lines.
    static func correlation(_ y: [Double]) -> [Double] {
        let most = 12
        var known: [Int: Double] = [:]
        /// The square of what points differ by from the middle of those at a distance on both sides: with noise, it grows until that is not correlated.
        func spread(_ distance: Int) -> Double {
            if let value = known[distance] { return value }
            let step = max((y.count - 2 * distance) / 20000, 1)
            var values: [Double] = []
            for i in stride(from: 0, to: y.count - 2 * distance, by: step) {
                let sides = y[i] + y[i + 2 * distance], value = abs(sides - 2 * y[i + distance])
                if value.isFinite { values.append(value) }
            }
            values.sort()
            // The smaller ones are between the lines
            let usual = values.isEmpty ? 0 : values[values.count * 3 / 10] / 0.3853
            known[distance] = usual * usual
            return usual * usual
        }
        guard y.count >= 8 * most, spread(1) > 0 else { return [] }
        let limit = 1.15 + 6 / Double(min(y.count, 20000)).squareRoot(), growth = (1...most).map { spread(2 * $0) / spread($0) }
        // Lines, if there are many, make it grow further on, but slower than such noise does at first
        guard let reach = growth.firstIndex(where: { $0 < limit }) ?? growth.indices.prefix(6).min(by: { growth[$0] < growth[$1] }).flatMap({ growth[$0] < 2 ? $0 : nil }), reach > 0 else { return [] }
        // Of independent points it is 6 times the variance
        let whole = (spread(reach + 1) + spread(2 * reach + 2)) / 2 / 6
        var result = [Double](repeating: 0, count: reach + 1)
        for k in stride(from: reach, to: 0, by: -1) {
            let twice: Double = 2 * k <= reach ? result[2 * k] : 0, value: Double = (6 + 2 * twice - spread(k) / whole) / 8
            result[k] = min(max(value, 0), 1)
        }
        return Array(result.dropFirst())
    }

    /// Of the parameters, by the scatter of the points around the fit.
    private static func covariance(_ data: Points, _ shape: Shape, _ solution: Solution, _ correlation: [Double]) -> [[Double]] {
        let layout = solution.layout, size = layout.size, inverse = solution.inverse
        let free = Double(data.t.count - size + (layout.isLevel ? 2 : 0)), usual = solution.residual / free
        let plain = inverse.map { $0.map { $0 * usual } }
        guard !correlation.isEmpty else { return plain }
        let rows = data.t.indices.map { i in derivatives(data.t[i], shape, layout, solution.parameters).map { $0 * data.w[i].squareRoot() } }
        // What noise adds to the equations
        var noise = [[Double]](repeating: [Double](repeating: 0, count: size), count: size)
        for i in rows.indices {
            for distance in 0...correlation.count where i + distance < rows.count {
                let share = distance == 0 ? 0.5 : correlation[distance - 1], other = rows[i + distance]
                for j in 0..<size {
                    let by = share * rows[i][j]
                    if by != 0 { for k in 0..<size { noise[j][k] += by * other[k] } }
                }
            }
        }
        noise = (0..<size).map { j in (0..<size).map { k in noise[j][k] + noise[k][j] } }
        func product(_ a: [[Double]], _ b: [[Double]]) -> [[Double]] {
            a.map { row in (0..<size).map { k in (0..<size).reduce(0) { $0 + row[$1] * b[$1][k] } } }
        }
        let part = product(inverse, noise), result = product(part, inverse)
        // The fit takes more of such noise in
        let taken = (0..<size).reduce(0) { $0 + part[$1][$1] }, variance = solution.residual / max(Double(data.t.count) - taken, free / 4)
        return result.map { $0.map { $0 * variance } }
    }

    /// Of the fit by its parameters.
    private static func derivatives(_ t: Double, _ shape: Shape, _ layout: Layout, _ p: [Double]) -> [Double] {
        var row = [Double](repeating: 0, count: layout.size)
        if !layout.isLevel { (row[layout.size - 2], row[layout.size - 1]) = (1, t) }
        for k in 0..<layout.count {
            let width = exp(p[layout.width(k)]), a = p[layout.amplitude(k)], u = (t - p[layout.center(k)]) / width, d = a * shape.derivative(u)
            (row[layout.amplitude(k)], row[layout.center(k)]) = (shape.value(u), -d / width)
            row[layout.width(k)] -= d * u
        }
        return row
    }

    // MARK: Least squares

    private struct Points {
        let t, v, w: [Double]
        /// Multiplied by the weights.
        let weighted: (t: [Double], v: [Double])

        init(t: [Double], v: [Double], w: [Double]) {
            (self.t, self.v, self.w) = (t, v, w)
            weighted = (vDSP.multiply(w, t), vDSP.multiply(w, v))
        }

        /// Averages, if there are too many of them.
        func averaged(_ most: Int) -> Points {
            let group = (self.t.count + most - 1) / most
            guard group > 1 else { return self }
            var t: [Double] = [], v: [Double] = [], w: [Double] = []
            for first in stride(from: 0, to: self.t.count, by: group) {
                let part = first..<min(first + group, self.t.count), weight = part.reduce(0) { $0 + self.w[$1] }
                t.append(part.reduce(0) { $0 + weighted.t[$1] } / weight)
                v.append(part.reduce(0) { $0 + weighted.v[$1] } / weight)
                w.append(weight)
            }
            return Points(t: t, v: v, w: w)
        }
    }

    /// Where the parameters are: the amplitude and the centre of each line, the logarithms of FWHM, and the continuum with its slope.
    private struct Layout {
        let count: Int, sharesWidth: Bool
        /// Whether the continuum is taken off already: its parameters stay as they are.
        var isLevel = false
        var size: Int { 2 * count + (sharesWidth ? 1 : count) + 2 }
        func amplitude(_ k: Int) -> Int { 2 * k }
        func center(_ k: Int) -> Int { 2 * k + 1 }
        func width(_ k: Int) -> Int { 2 * count + (sharesWidth ? 0 : k) }

        func parameters(_ lines: [(amplitude: Double, center: Double, width: Double)], _ continuum: ArraySlice<Double>) -> [Double] {
            lines.flatMap { [$0.amplitude, $0.center] } + (sharesWidth ? [log(lines[0].width)] : lines.map { log($0.width) }) + Array(continuum)
        }
    }

    private struct Solution {
        let layout: Layout
        let parameters: [Double]
        let inverse: [[Double]]
        let residual: Double
    }

    /// The best continuum with its slope, and the amplitudes of given profiles.
    private static func linear(_ data: Points, _ profiles: [[Double]]) -> (values: [Double], residual: Double)? {
        let size = profiles.count + 2, weighted = data.weighted
        var matrix = [[Double]](repeating: [Double](repeating: 0, count: size), count: size), right = [Double](repeating: 0, count: size)
        let total = vDSP.dot(weighted.v, data.v)
        (matrix[0][0], matrix[0][1], matrix[1][1]) = (vDSP.sum(data.w), vDSP.sum(weighted.t), vDSP.dot(weighted.t, data.t))
        (right[0], right[1]) = (vDSP.sum(weighted.v), vDSP.dot(weighted.v, data.t))
        for (k, s) in profiles.enumerated() {
            (matrix[0][k + 2], matrix[1][k + 2], right[k + 2]) = (vDSP.dot(data.w, s), vDSP.dot(weighted.t, s), vDSP.dot(weighted.v, s))
            let product = vDSP.multiply(data.w, s)
            for l in 0...k { matrix[l + 2][k + 2] = vDSP.dot(product, profiles[l]) }
        }
        for i in 0..<size { for j in 0..<i { matrix[i][j] = matrix[j][i] } }
        guard let inverse = inverted(matrix) else { return nil }
        let values = inverse.map { zip($0, right).reduce(0) { $0 + $1.0 * $1.1 } }
        return (values, total - zip(values, right).reduce(0) { $0 + $1.0 * $1.1 })
    }

    /// The best of many positions and widths, for the fit not to end at wrong lines.
    /// - Parameter before: The fit with fewer lines.
    private static func starts(_ data: Points, _ shape: Shape, _ layout: Layout, after before: Solution?) -> [[Double]] {
        let data = data.averaged(layout.count == 1 ? 2000 : 600), count = layout.count
        var known: [(residual: Double, start: [Double])] = [], added: (residual: Double, start: [Double])?
        // The lines there are already, for one more of any width: a narrow one over a broad one has to be found too
        let old = count == 1 || layout.sharesWidth ? [] : before.map { before in
            (0..<before.layout.count).map { (center: before.parameters[before.layout.center($0)], width: exp(before.parameters[before.layout.width($0)])) }
        } ?? []
        let oldProfiles = old.map { line in data.t.map { shape.value(($0 - line.center) / line.width) } }
        var width = max(1.5 * 2 / Double(data.t.count), 0.02)
        while width < 1.5 {
            let centers = Array(stride(from: -0.98, to: 1, by: max(width / 2, 0.02)))
            let profiles = centers.map { center in data.t.map { shape.value(($0 - center) / width) } }
            func best(with others: [[Double]]) -> (index: Int, values: [Double], residual: Double)? {
                var best: (index: Int, values: [Double], residual: Double)?
                for i in centers.indices {
                    if let (values, residual) = linear(data, others + [profiles[i]]), residual < best?.residual ?? .infinity { best = (i, values, residual) }
                }
                return best
            }
            // All of this width: one after another, and then each of them once more with the others there
            var chosen: [Int] = [], last: (values: [Double], residual: Double)?
            for step in 0..<(count == 1 ? 1 : 3 * count) {
                if step >= count { chosen.removeFirst() }
                guard let next = best(with: chosen.map { profiles[$0] }) else { break }
                chosen.append(next.index)
                last = (next.values, next.residual)
            }
            if chosen.count == count, let last {
                known.append((last.residual, layout.parameters(chosen.enumerated().map { (last.values[$0 + 2], centers[$1], width) }, last.values[..<2])))
            }
            if !old.isEmpty, old.count == count - 1, let next = best(with: oldProfiles), next.residual < added?.residual ?? .infinity {
                let lines = old + [(centers[next.index], width)]
                added = (next.residual, layout.parameters(lines.enumerated().map { (next.values[$0 + 2], $1.center, $1.width) }, next.values[..<2]))
            }
            width *= 1.4
        }
        return known.sorted { $0.residual < $1.residual }.prefix(count == 1 ? 1 : 3).map(\.start) + (added.map { [$0.start] } ?? [])
    }

    /// Levenberg-Marquardt over all the parameters.
    private static func refine(_ data: Points, _ shape: Shape, _ layout: Layout, _ start: [Double]) -> Solution? {
        let size = layout.size, (t, v, w) = (data.t, data.v, data.w)
        func residual(_ p: [Double]) -> Double {
            let widths = (0..<layout.count).map { exp(p[layout.width($0)]) }
            var sum = 0.0
            for i in t.indices {
                var r = v[i] - p[size - 2] - p[size - 1] * t[i]
                for k in 0..<layout.count { r -= p[layout.amplitude(k)] * shape.value((t[i] - p[layout.center(k)]) / widths[k]) }
                sum += w[i] * r * r
            }
            return sum
        }
        func equations(_ p: [Double]) -> (matrix: [[Double]], right: [Double]) {
            let widths = (0..<layout.count).map { exp(p[layout.width($0)]) }
            var matrix = [[Double]](repeating: [Double](repeating: 0, count: size), count: size), right = [Double](repeating: 0, count: size)
            var row = [Double](repeating: 0, count: size)
            for i in t.indices {
                var r = v[i] - p[size - 2] - p[size - 1] * t[i]
                if !layout.isLevel { (row[size - 2], row[size - 1]) = (1, t[i]) }
                if layout.sharesWidth { row[layout.width(0)] = 0 }
                for k in 0..<layout.count {
                    let a = p[layout.amplitude(k)], u = (t[i] - p[layout.center(k)]) / widths[k], s = shape.value(u), d = a * shape.derivative(u)
                    (row[layout.amplitude(k)], row[layout.center(k)]) = (s, -d / widths[k])
                    if layout.sharesWidth { row[layout.width(k)] -= d * u } else { row[layout.width(k)] = -d * u }
                    r -= a * s
                }
                for j in 0..<size {
                    let weighted = w[i] * row[j]
                    right[j] += weighted * r
                    for k in 0...j { matrix[j][k] += weighted * row[k] }
                }
            }
            for j in 0..<size { for k in 0..<j { matrix[k][j] = matrix[j][k] } }
            if layout.isLevel { (matrix[size - 2][size - 2], matrix[size - 1][size - 1]) = (1, 1) }
            return (matrix, right)
        }

        var p = start, current = residual(p), damping = 1e-3
        search: for _ in 0..<100 {
            let (matrix, right) = equations(p)
            while true {
                var damped = matrix
                for i in 0..<size { damped[i][i] *= 1 + damping }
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
        return Solution(layout: layout, parameters: p, inverse: inverse, residual: current)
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
