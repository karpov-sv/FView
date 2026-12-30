import Foundation

/// Harmonics of a frequency fitted to a light curve together with its level, for each band by itself, for the peaks of a periodogram to be told apart and to have errors.
///
/// The same as `refine_peaks` in the period search of lcserver. If trends were taken off, they are fitted again together with the harmonics, for what they took of these not to matter.
struct PeriodFit {
    /// Those with enough points for their harmonics.
    private let bands: [Band]
    /// Of the others, which only have their levels.
    private let rest: Double
    private let hasErrors: Bool
    private let harmonics: Int
    /// Points above the number of the parameters.
    private let freedom: Int
    let span: Double
    /// About the means.
    let whole: Double

    /// Peaks with a scaled difference of chi-squared less than this cannot be told apart: five sigma.
    static let ambiguous = 25.0
    /// Trial frequencies across the width of a peak.
    private static let samples = 21

    struct Fitted {
        var frequency: Double
        /// Nil if there is no minimum next to it.
        var error: Double?
        var chi2: Double
        /// How much worse than white the noise is on the scale of a tenth of a cycle.
        let redness: Double
        /// The part of the variance that a sinusoid alone explains, without the other harmonics.
        var sinusoid = 0.0
    }

    /// - Parameters:
    ///   - curves: With the times from the first point, and the values about the means.
    ///   - trend: The window of the trends taken off, and the length of a day.
    init(_ curves: [LightCurve.Prepared], hasErrors: Bool, harmonics: Int, trend: (window: Double, day: Double?)? = nil) {
        (self.hasErrors, self.harmonics) = (hasErrors, harmonics)
        let all = curves.map { Band($0, trend: trend) }
        func isEnough(_ band: Band) -> Bool { band.times.count - band.columns > 2 * harmonics + 2 }
        let enough = all.filter(isEnough)
        // Together, if each of them is too short
        bands = enough.isEmpty ? [Band(.init(times: curves.flatMap(\.times), values: curves.flatMap(\.values), weights: curves.flatMap(\.weights)), trend: nil)] : enough
        whole = all.reduce(0) { $0 + $1.whole }
        rest = enough.isEmpty ? 0 : all.filter { !isEnough($0) }.reduce(0) { $0 + $1.whole }
        let times = curves.flatMap(\.times)
        freedom = max(times.count - all.reduce(0) { $0 + $1.columns } - 2 * harmonics * bands.count, 1)
        span = (times.max() ?? 0) - (times.min() ?? 0)
    }

    /// What differences of chi-squared are divided by, as errors in files are often too small.
    func scale(_ best: Fitted) -> Double {
        // Of values that have no noise at all something is left by rounding
        max(best.chi2 / Double(freedom), hasErrors ? 1 : 1e-12 * whole / Double(freedom))
    }

    // MARK: One frequency

    private struct Band {
        let times, values, weights: [Double], total: Double
        /// What is left by the level or the trend alone.
        let whole: Double
        /// Of the trend, or one for the level.
        let columns: Int
        /// The splines of the trend at each point, their matrix as decomposed, and what they have of the values. Nil for a level.
        private let trend: (first: [Int], values: [Double], matrix: [Double], ofValues: [Double])?

        init(_ curve: LightCurve.Prepared, trend: (window: Double, day: Double?)?) {
            let order = curve.times.indices.sorted { curve.times[$0] < curve.times[$1] }
            (times, values, weights) = trend == nil ? (curve.times, curve.values, curve.weights) : (order.map { curve.times[$0] }, order.map { curve.values[$0] }, order.map { curve.weights[$0] })
            total = weights.reduce(0, +)
            let squares = zip(values, weights).reduce(0) { $0 + $1.0 * $1.0 * $1.1 }
            if let trend {
                let splines = Trend.Columns(times, window: trend.window, day: trend.day)
                if splines.count > 1, let l = Trend.factor(splines.matrix(weights, penalty: Trend.penalty * Periodogram.median(weights))) {
                    var d = [Double](repeating: 0, count: splines.count + 3)
                    for i in times.indices { for j in 0..<4 { d[splines.first[i] + j] += weights[i] * values[i] * splines.values[4 * i + j] } }
                    d.removeLast(3)
                    Trend.forward(l, &d)
                    (self.trend, columns, whole) = ((splines.first, splines.values, l, d), splines.count, max(squares - d.reduce(0) { $0 + $1 * $1 }, 0))
                    return
                }
            }
            (self.trend, columns, whole) = (nil, 1, squares)
        }

        /// What is left of each point, by its error.
        func residuals(_ frequency: Double, harmonics: Int) -> [Double] {
            let (_, coefficients, level, slow) = solve(frequency, harmonics: harmonics)
            var h = [Double](repeating: 0, count: 2 * harmonics)
            return h.withUnsafeMutableBufferPointer { h in
                times.indices.map { i -> Double in
                    PeriodFit.fill(h, frequency * times[i], harmonics)
                    var rest = values[i] - level
                    for k in h.indices { rest -= h[k] * coefficients[k] }
                    if let trend { for j in 0..<4 { rest -= trend.values[4 * i + j] * slow[trend.first[i] + j] } }
                    return rest * weights[i].squareRoot()
                }
            }
        }

        /// Weighted means of the harmonics and their products, from which the level is taken out, or the trend.
        /// - Returns: With the coefficients of the trend, if there is one.
        func solve(_ frequency: Double, harmonics n: Int) -> (chi2: Double, coefficients: [Double], level: Double, slow: [Double]) {
            let size = 2 * n
            var a = [Double](repeating: 0, count: size * size), b = [Double](repeating: 0, count: size), means = b, h = b
            times.withUnsafeBufferPointer { times in values.withUnsafeBufferPointer { values in weights.withUnsafeBufferPointer { weights in
                a.withUnsafeMutableBufferPointer { a in b.withUnsafeMutableBufferPointer { b in means.withUnsafeMutableBufferPointer { means in h.withUnsafeMutableBufferPointer { h in
                    for i in times.indices {
                        PeriodFit.fill(h, frequency * times[i], n)
                        let w = weights[i], value = values[i]
                        for p in 0..<size {
                            let weighted = w * h[p]
                            means[p] += weighted
                            b[p] += weighted * value
                            for q in 0...p { a[p * size + q] += weighted * h[q] }
                        }
                    }
                } } } }
            } } }
            var ofTrend: [Double] = []
            if let trend {
                ofTrend = [Double](repeating: 0, count: (columns + 3) * size)
                h.withUnsafeMutableBufferPointer { h in ofTrend.withUnsafeMutableBufferPointer { c in trend.values.withUnsafeBufferPointer { splines in
                    for i in times.indices {
                        PeriodFit.fill(h, frequency * times[i], n)
                        for j in 0..<4 {
                            let weighted = weights[i] * splines[4 * i + j], at = (trend.first[i] + j) * size
                            for p in 0..<size { c[at + p] += weighted * h[p] }
                        }
                    }
                } } }
                ofTrend.removeLast(3 * size)
                Trend.forward(trend.matrix, &ofTrend, width: size)
                for i in 0..<columns {
                    for p in 0..<size {
                        b[p] -= ofTrend[i * size + p] * trend.ofValues[i]
                        for q in 0...p { a[p * size + q] -= ofTrend[i * size + p] * ofTrend[i * size + q] }
                    }
                }
            } else {
                for p in 0..<size { for q in 0...p { a[p * size + q] -= means[p] * means[q] / total } }
            }
            // By Cholesky, without what the times cannot tell from the rest
            var isKept = [Bool](repeating: true, count: size), explained = 0.0
            for p in 0..<size {
                var pivot = a[p * size + p]
                for k in 0..<p where isKept[k] { pivot -= a[p * size + k] * a[p * size + k] }
                guard pivot > 1e-9 * total else {
                    isKept[p] = false
                    continue
                }
                let root = pivot.squareRoot()
                for k in 0..<p where isKept[k] { b[p] -= a[p * size + k] * b[k] }
                b[p] /= root
                explained += b[p] * b[p]
                for r in p + 1..<max(size, p + 1) {
                    for k in 0..<p where isKept[k] { a[r * size + p] -= a[r * size + k] * a[p * size + k] }
                    a[r * size + p] /= root
                }
                a[p * size + p] = root
            }
            var coefficients = [Double](repeating: 0, count: size)
            for p in stride(from: size - 1, through: 0, by: -1) where isKept[p] {
                var value = b[p]
                for r in p + 1..<max(size, p + 1) where isKept[r] { value -= a[r * size + p] * coefficients[r] }
                coefficients[p] = value / a[p * size + p]
            }
            if let trend {
                var slow = trend.ofValues
                for i in 0..<columns { for p in 0..<size { slow[i] -= ofTrend[i * size + p] * coefficients[p] } }
                Trend.backward(trend.matrix, &slow)
                return (max(whole - explained, 0), coefficients, 0, slow + [0, 0, 0])
            }
            return (max(whole - explained, 0), coefficients, -zip(coefficients, means).reduce(0) { $0 + $1.0 * $1.1 } / total, [])
        }
    }

    private func chi2(_ frequency: Double, harmonics: Int) -> Double { bands.reduce(rest) { $0 + $1.solve(frequency, harmonics: harmonics).chi2 } }

    /// The cosine and the sine of each harmonic.
    static func fill(_ h: UnsafeMutableBufferPointer<Double>, _ cycles: Double, _ n: Int) {
        let angle = 2 * Double.pi * (cycles - cycles.rounded(.down)), c = cos(angle), s = sin(angle)
        var (re, im) = (c, s)
        for k in 0..<n {
            (h[2 * k], h[2 * k + 1]) = (re, im)
            (re, im) = (re * c - im * s, re * s + im * c)
        }
    }

    private func chi2(_ frequencies: [Double]) -> [Double] {
        var result = [Double](repeating: 0, count: frequencies.count)
        result.withUnsafeMutableBufferPointer { result in
            // Each of them has a place of its own
            nonisolated(unsafe) let result = result
            DispatchQueue.concurrentPerform(iterations: frequencies.count) { result[$0] = chi2(frequencies[$0], harmonics: harmonics) }
        }
        return result
    }

    // MARK: A peak

    /// The best frequency next to this one, within the width of a peak or a bit more. Nil if the task was cancelled.
    func refine(_ frequency: Double) -> Fitted? {
        let step = 1 / span / Double(Self.samples - 1)
        var middle = frequency, best = Fitted(frequency: frequency, chi2: .infinity, redness: 1)
        // It may be a bit further away than expected
        for _ in 0..<3 {
            guard !Task.isCancelled else { return nil }
            let around = (0..<Self.samples).map { (i: Int) -> Double in middle + step * Double(i - Self.samples / 2) }
            let grid = around.filter { $0 > 0 }, found = chi2(grid)
            let i = found.indices.min { found[$0] < found[$1] }!
            best = Fitted(frequency: grid[i], chi2: found[i], redness: 1)
            guard i > 0, i < grid.count - 1 else {
                middle = grid[i]
                continue
            }
            // The parabola through the three, its bend being how well the frequency is known
            let bend = found[i - 1] - 2 * found[i] + found[i + 1]
            guard bend > 0 else { break }
            let slope: Double = found[i - 1] - found[i + 1], between: Double = grid[i] + 0.5 * step * slope / bend
            let its = chi2(between, harmonics: harmonics)
            if its < best.chi2 { (best.frequency, best.chi2) = (between, its) }
            best.error = step * (2 / bend).squareRoot()
            break
        }
        let redness = redness(best.frequency)
        return Fitted(frequency: best.frequency, error: best.error.map { $0 * redness }, chi2: best.chi2, redness: redness, sinusoid: 1 - chi2(best.frequency, harmonics: 1) / whole)
    }

    /// The scatter of the means of the residuals over a tenth of a cycle, to that expected of white noise (Pont, Zucker & Queloz 2006). One if there are too few points to tell.
    private func redness(_ frequency: Double) -> Double {
        Self.redness(bands.flatMap(\.times), bands.flatMap { $0.residuals(frequency, harmonics: harmonics) }, frequency: frequency)
    }

    static func redness(_ times: [Double], _ residuals: [Double], frequency: Double) -> Double {
        var residuals = residuals
        let start = times.min() ?? 0, mean = residuals.reduce(0, +) / Double(residuals.count)
        for i in residuals.indices { residuals[i] -= mean }
        var bins: [Int: (sum: Double, squares: Double, count: Int)] = [:]
        for (time, residual) in zip(times, residuals) {
            let place = Int((time - start) * frequency * 10), its = bins[place, default: (0, 0, 0)]
            bins[place] = (its.sum + residual, its.squares + residual * residual, its.count + 1)
        }
        let full = bins.values.filter { $0.count > 1 }
        guard full.count >= 3 else { return 1 }
        let white = full.reduce(0) { $0 + $1.squares } / Double(full.reduce(0) { $0 + $1.count })
        let binned = full.reduce(0) { $0 + $1.sum * $1.sum / Double($1.count) } / Double(full.count)
        return white > 0 ? max((binned / white).squareRoot(), 1) : 1
    }

    // MARK: The shape

    /// The phase, by the times as they are given, at which the smooth curve with this period is the highest or the lowest. Nil if the points do not tell.
    static func extremum(_ curve: LightCurve.Prepared, period: Double, harmonics: Int, trend: (window: Double, day: Double?)?, isHighest: Bool) -> Double? {
        let band = Band(curve, trend: trend), phases = Periodogram.phases(band.times, period: period, epoch: 0).sorted()
        guard let first = phases.first, let last = phases.last else { return nil }
        let gap = zip(phases.dropFirst(), phases).reduce(first + 1 - last) { max($0, $1.0 - $1.1) }
        // More harmonics would have waves of their own where there are no points
        guard let n = (1...max(harmonics, 1)).last(where: { band.times.count - band.columns > 2 * $0 + 2 && gap * Double($0 + 1) < 1 }) else { return nil }
        let coefficients = band.solve(1 / period, harmonics: n).coefficients
        guard coefficients.contains(where: { $0 != 0 }) else { return nil }
        return extremum(of: coefficients, isHighest: isHighest)
    }

    /// Of the harmonics alone.
    static func extremum(of coefficients: [Double], isHighest: Bool) -> Double {
        let n = coefficients.count / 2
        var h = [Double](repeating: 0, count: 2 * n)
        func height(_ phase: Double) -> Double {
            h.withUnsafeMutableBufferPointer { fill($0, phase, n) }
            let value = zip(h, coefficients).reduce(0) { $0 + $1.0 * $1.1 }
            return isHighest ? value : -value
        }
        var step = 0.005, best = (0..<200).map { Double($0) * step }.max { height($0) < height($1) }!
        while step > 1e-7 {
            step /= 4
            best = (-4...4).map { best + Double($0) * step }.max { height($0) < height($1) }!
        }
        return best - best.rounded(.down)
    }

    // MARK: All of them

    /// The peaks refined, the best first, each with its number among those given, or nil if the best one was not among them.
    /// - Parameters:
    ///   - others: To be tried as well.
    ///   - range: Of frequencies, for nothing out of it to be tried.
    func rank(_ frequencies: [Double], others: [Double], within range: ClosedRange<Double>) -> [(peak: Int?, fit: Fitted)]? {
        var result: [(peak: Int?, fit: Fitted)] = []
        /// False if the task was cancelled.
        func add(_ frequency: Double, _ peak: Int?) -> Bool {
            guard peak != nil || range.contains(frequency) else { return true }
            guard let new = refine(frequency) else { return false }
            if peak != nil || range.contains(new.frequency), !result.contains(where: { abs($0.fit.frequency - new.frequency) < 0.5 / span }) { result.append((peak, new)) }
            return true
        }
        func best() -> Fitted { result.min { $0.fit.chi2 < $1.fit.chi2 }!.fit }
        for (i, frequency) in frequencies.enumerated() { guard add(frequency, i) else { return nil } }
        for frequency in others { guard add(frequency, nil) else { return nil } }
        guard !result.isEmpty else { return [] }
        // Twice the period, for two different waves in a cycle, and its parts, as all the multiples of a period have the same waves
        guard add(best().frequency / 2, nil) else { return nil }
        let first = best()
        for k in 2...max(harmonics, 2) { guard add(first.frequency * Double(k), nil) else { return nil } }

        // Those that fit no worse may be made of the higher harmonics only: multiples of the period, or what equal steps between the points make of it
        let least = best(), scale = scale(least) * least.redness * least.redness
        let place = result.indices.filter { (result[$0].fit.chi2 - least.chi2) / scale < Self.ambiguous }.max { result[$0].fit.sinusoid < result[$1].fit.sinusoid }!
        let chosen = result.remove(at: place)
        return [chosen] + result.filter { $0.peak != nil }.sorted { $0.fit.chi2 < $1.fit.chi2 }
    }
}
