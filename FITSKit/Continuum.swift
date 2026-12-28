import Foundation

/// The continuum of a spectrum: a smooth curve through what is left of it without the lines.
///
/// The spectrum is averaged in cells along the logarithm of the wavelength, and a smoothing spline goes through these, of the logarithms of the values if they are positive,
/// as those of a wide spectrum may differ by orders of magnitude. Cells too far from it are left out then, and it is made anew until they are the same.
public struct Continuum: Sendable, Equatable {
    public struct Options: Sendable, Equatable {
        public enum Level: String, CaseIterable, Sendable { case middle, upper }

        /// Where most of the points are, or over the absorption lines where these are most of them.
        public var level = Level.middle
        /// How many times longer than usual the details are that it does not follow, as a power of two.
        public var stiffness = 0.0

        public init(level: Level = .middle, stiffness: Double = 0) { (self.level, self.stiffness) = (level, stiffness) }
    }

    /// The usual length of the details not followed, in logarithms of the wavelength. Shorter spectra have half of their length.
    static let usualLength = 0.2
    private static let maxCells = 3000

    /// Of the first cell, and between them, in the units of the axis or their logarithms.
    private let first, step: Double
    private let values: [Double]
    private let isLogarithmicX, isLogarithmicY: Bool
    private let scale: Double
    /// Of the details not followed, in the same units as the step.
    private let length: Double

    /// Nil if there are too few points.
    /// - Parameters:
    ///   - isWavelength: Whether the lengths are to be along its logarithm, if it is positive.
    ///   - ignored: Ranges that have no continuum to be seen.
    public init?(x: [Double], y: [Double], error: [Double]? = nil, isWavelength: Bool = true, ignored: [ClosedRange<Double>] = [], options: Options = Options()) {
        var points = x.indices.filter { x[$0].isFinite && y[$0].isFinite }
        if let error {
            // Those without an error are masked, if others have it
            let known = points.filter { error[$0].isFinite && error[$0] > 0 }
            if !known.isEmpty { points = known }
        }
        guard points.count >= 20 else { return nil }
        let isLogarithmicX = isWavelength && points.allSatisfy { x[$0] > 0 }
        let u = points.map { isLogarithmicX ? log(x[$0]) : x[$0] }, low = u.min()!, high = u.max()!
        let count = min(Self.maxCells, points.count), step = (high - low) / Double(count)
        guard step > 0, step.isFinite else { return nil }

        var members = [[Double]](repeating: [], count: count)
        for (u, i) in zip(u, points) { members[min(Int((u - low) / step), count - 1)].append(y[i]) }
        var cells = members.map { $0.isEmpty ? Double.nan : Self.median($0) }
        // Unless there would be too little left
        let masked = cells.indices.filter { i in
            let u = low + step * (Double(i) + 0.5), x = isLogarithmicX ? exp(u) : u
            return cells[i].isFinite && ignored.contains { $0.contains(x) }
        }
        let known = cells.count { $0.isFinite }
        if masked.count * 2 < known { for i in masked { cells[i] = .nan } }

        let finite = cells.filter(\.isFinite), scale = Self.median(finite.map(abs))
        guard finite.count >= 20, scale > 0, scale.isFinite else { return nil }
        let isLogarithmicY = finite.count { $0 > 0 } * 50 > finite.count * 49
        cells = cells.map { isLogarithmicY ? $0 > 0 ? log($0 / scale) : .nan : $0 / scale }

        let whole = high - low, usual = isLogarithmicX ? min(Self.usualLength, whole / 2) : whole / 8
        let length = min(max(usual * pow(2, options.stiffness), 8 * step), 2 * whole)
        guard let values = Self.fit(cells, length: length / step, isUpper: options.level == .upper) else { return nil }
        (self.first, self.step, self.values, self.scale, self.length) = (low + step / 2, step, values, scale, length)
        (self.isLogarithmicX, self.isLogarithmicY) = (isLogarithmicX, isLogarithmicY)
    }

    public func value(at x: Double) -> Double {
        guard x.isFinite, !isLogarithmicX || x > 0 else { return .nan }
        let place = min(max(((isLogarithmicX ? log(x) : x) - first) / step, 0), Double(values.count - 1)), i = min(Int(place), values.count - 2)
        let value = values[i] + (values[i + 1] - values[i]) * (place - Double(i))
        return (isLogarithmicY ? exp(value) : value) * scale
    }

    /// FWHM of the broadest lines that it does not follow.
    func longest(at x: Double) -> Double { length / 4 * (isLogarithmicX ? x : 1) }

    // MARK: Fit

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted(), n = sorted.count
        return n == 0 ? .nan : (sorted[(n - 1) / 2] + sorted[n / 2]) / 2
    }

    /// The scatter by the side that has less of it, the other one having the lines.
    private static func spread(_ values: [Double]) -> Double {
        let above = values.filter { $0 > 0 }, below = values.filter { $0 < 0 }
        let sides = [above, below].filter { $0.count >= 3 }.map { median($0.map(abs)) }
        return (sides.min() ?? median(values.map(abs))) / 0.6745
    }

    /// - Parameter length: In cells.
    private static func fit(_ cells: [Double], length: Double, isUpper: Bool) -> [Double]? {
        let n = cells.count, isKnown = cells.map(\.isFinite), filled = cells.map { $0.isFinite ? $0 : 0 }
        let penalty = pow(length / (2 * .pi), 4), size = max(Int(length), 30), parts = max(n / size, 1)

        /// A quantity of the values around, interpolated.
        func local(_ values: [Double], _ isUsed: [Bool], _ quantity: ([Double]) -> Double) -> [Double] {
            let width = Double(n) / Double(parts)
            var found: [(place: Double, value: Double)] = []
            for part in 0..<parts {
                let range = max(0, Int((Double(part) - 0.5) * width))..<min(n, Int((Double(part) + 1.5) * width))
                let its = range.filter { isUsed[$0] }.map { values[$0] }
                if its.count >= 8 { found.append(((Double(part) + 0.5) * width, quantity(its))) }
            }
            guard let first = found.first, let last = found.last else { return [Double](repeating: quantity(values.indices.filter { isUsed[$0] }.map { values[$0] }), count: n) }
            var k = 0
            return (0..<n).map { i in
                let place = Double(i)
                if place <= first.place { return first.value }
                if place >= last.place { return last.value }
                while found[k + 1].place < place { k += 1 }
                let (a, b) = (found[k], found[k + 1])
                return a.value + (b.value - a.value) * (place - a.place) / (b.place - a.place)
            }
        }

        let known = isKnown.indices.filter { isKnown[$0] }
        var noise: [Double] = []
        if isUpper {
            // By the sixth differences of the cells, as lines are smooth from one to the next, and noise is not
            let weights: [Double] = [1, -6, 15, -20, 15, -6, 1], norm = 924.0.squareRoot()
            var differences = [Double](repeating: 0, count: n), hasThem = [Bool](repeating: false, count: n)
            for k in 3..<max(known.count - 3, 3) {
                var sum = 0.0
                for j in 0..<7 { sum += weights[j] * cells[known[k + j - 3]] }
                (differences[known[k]], hasThem[known[k]]) = (abs(sum) / norm, true)
            }
            noise = local(differences, hasThem) { max(median($0) / 0.6745, 1e-9) }
        }

        var isUsed = isKnown
        guard var curve = smoothed(filled, isUsed, penalty) else { return nil }
        let widest = spread(known.map { filled[$0] - curve[$0] })
        for round in 0..<60 {
            let residuals = (0..<n).map { isKnown[$0] ? filled[$0] - curve[$0] : 0 }
            var new = isKnown
            if isUpper {
                for i in known {
                    let limit = max(noise[i], widest * pow(0.8, Double(round)))
                    new[i] = residuals[i] > -limit && residuals[i] < 3 * limit
                }
            } else {
                let scatter = local(residuals, isKnown, spread)
                let limit = max(2.5, 5 * pow(0.8, Double(round)))
                for i in known { new[i] = abs(residuals[i]) < limit * max(scatter[i], 1e-12) }
                // The wings of the lines, which only a few points together tell from the noise
                for width in [5, 15] {
                    var sums = [0.0], counts = [0]
                    for i in 0..<n {
                        sums.append(sums[i] + residuals[i])
                        counts.append(counts[i] + (isKnown[i] ? 1 : 0))
                    }
                    let averages = (0..<n).map { i -> Double in
                        let low = max(0, i - width / 2), high = min(n, i + width / 2 + 1)
                        return (sums[high] - sums[low]) / Double(max(counts[high] - counts[low], 1))
                    }
                    let scatter = local(averages, isKnown, spread)
                    for i in known where abs(averages[i]) >= limit * max(scatter[i], 1e-12) { new[i] = false }
                }
            }
            // No part of it is to be left without any points
            for start in stride(from: 0, to: n, by: size) {
                let its = (start..<min(start + size, n)).filter { isKnown[$0] }
                guard !its.isEmpty, its.count(where: { new[$0] }) * (isUpper ? 20 : 10) < its.count else { continue }
                if isUpper {
                    let sorted = its.map { residuals[$0] }.sorted(), last = Double(sorted.count - 1)
                    let highest = sorted[Int(last * 0.85)]...sorted[Int(last * 0.98)]
                    for i in its { new[i] = highest.contains(residuals[i]) }
                } else {
                    let nearest = its.map { abs(residuals[$0]) }.sorted()[its.count / 4]
                    for i in its { new[i] = abs(residuals[i]) <= nearest }
                }
            }
            guard let next = smoothed(filled, new, penalty) else { return nil }
            let isDone = new == isUsed && round > (isUpper ? 30 : 8)
            (curve, isUsed) = (next, new)
            if isDone { break }
        }
        // Noise alone, cut at one sigma below and at three above, has it half a sigma over the middle
        return isUpper ? zip(curve, noise).map { $0 - 0.5 * $1 } : curve
    }

    /// Those with the least sum of the squares of differences from the values used, and of the second differences times the penalty.
    private static func smoothed(_ values: [Double], _ isUsed: [Bool], _ penalty: Double) -> [Double]? {
        let n = values.count
        guard n >= 5, isUsed.count(where: { $0 }) >= 3 else { return nil }
        // The matrix has two diagonals on each side: it is factored as L D L'
        var d = [Double](repeating: 0, count: n), a = d, b = d, x = d
        for i in 0..<n {
            let own: Double = i == 0 || i == n - 1 ? 1 : i == 1 || i == n - 2 ? 5 : 6
            d[i] = penalty * own + (isUsed[i] ? 1 : 0)
            // With the one before, and with that before it
            var near = i == 0 ? 0 : penalty * (i == 1 || i == n - 1 ? -2 : -4)
            let far = i < 2 ? 0 : penalty
            if i > 1 {
                near -= far * a[i - 1]
                b[i] = far / d[i - 2]
            }
            if i > 0 { a[i] = near / d[i - 1] }
            d[i] -= (i > 0 ? a[i] * near : 0) + (i > 1 ? b[i] * far : 0)
            guard d[i] > 0 else { return nil }
            x[i] = (isUsed[i] ? values[i] : 0) - (i > 0 ? a[i] * x[i - 1] : 0) - (i > 1 ? b[i] * x[i - 2] : 0)
        }
        for i in 0..<n { x[i] /= d[i] }
        for i in stride(from: n - 1, through: 0, by: -1) {
            if i + 1 < n { x[i] -= a[i + 1] * x[i + 1] }
            if i + 2 < n { x[i] -= b[i + 2] * x[i + 2] }
        }
        return x.allSatisfy(\.isFinite) ? x : nil
    }
}

extension Plot {
    /// Whether it is a spectrum that may have a continuum.
    public var hasContinuum: Bool { !isLightCurve && style != .points }

    /// Its absorption bands.
    var atmosphere: [ClosedRange<Double>] {
        wavelengthUnit.map { unit in SpectralLines.all.filter(\.isSky).flatMap { $0.ranges(unit: unit, isVacuum: isVacuum, redshift: 0) ?? [] }.map(\.range) } ?? []
    }

    /// Those of its series, without the bands of the atmosphere.
    public func continua(_ options: Continuum.Options) -> [Continuum?] {
        guard hasContinuum else { return series.map { _ in nil } }
        let ignored = atmosphere
        return series.map { $0.isFlagged ? nil : Continuum(x: $0.x, y: $0.y, error: $0.error, isWavelength: wavelengthUnit != nil, ignored: ignored, options: options) }
    }

    /// Divided by them, or with them subtracted.
    public func without(_ continua: [Continuum?], isRatio: Bool) -> Plot {
        var result = self
        for (i, continuum) in zip(series.indices, continua) {
            guard let continuum else { continue }
            let levels = series[i].x.map(continuum.value)
            result.series[i].y = zip(series[i].y, levels).map { isRatio ? $1 > 0 ? $0 / $1 : .nan : $0 - $1 }
            if isRatio { result.series[i].error = series[i].error.map { zip($0, levels).map { $1 > 0 ? $0 / $1 : .nan } } }
        }
        return result
    }
}
