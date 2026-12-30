import Foundation

/// The minima of an eclipsing binary, each timed by itself, as `eclipse_minima` of lcserver does: by a curve symmetric about it, whatever its shape.
struct EclipseMinima {
    struct Eclipse {
        /// In cycles, the width being to where the light is back to a fifth of the depth.
        let phase, halfWidth, depth: Double
    }

    struct Minimum {
        let time, error, first, last: Double, count: Int
        let isSecondary: Bool
        /// How much fainter it is than the median.
        let depth: Double
        /// The number of the light curve it is in.
        let band: Int
        /// Where the phase told it to be, in whole cycles.
        let cycle: Double
    }

    let primary: Eclipse, secondary: Eclipse?
    /// By time.
    let minima: [Minimum]

    private static let bins = 200
    /// Of the depth, below the light outside: the steep sides are what tells the time, and the shoulders have other shapes.
    private static let level = 0.2

    /// Nil if there are no eclipses.
    /// - Parameters:
    ///   - bands: By time.
    ///   - phase: In cycles, near enough for the eclipses to be sharp.
    ///   - time: The opposite.
    init?(_ bands: [LightCurve.Prepared], areMagnitudes: Bool, hasErrors: Bool, phase: (Double) -> Double, time: (Double) -> Double) {
        // As light, for all eclipses to be minima
        let light = bands.map { band -> [Double] in
            let median = Periodogram.median(band.values)
            return band.values.map { areMagnitudes ? median - $0 : $0 - median }
        }
        guard let (primary, secondary) = Self.eclipses(phases: bands.flatMap { $0.times.map(phase) }, light: light.flatMap { $0 }) else { return nil }
        (self.primary, self.secondary) = (primary, secondary)
        var found: [Minimum] = []
        for (n, band) in bands.enumerated() {
            guard let start = band.times.first, let end = band.times.last else { continue }
            for (isSecondary, eclipse) in [(false, primary)] + (secondary.map { [(true, $0)] } ?? []) {
                let from = (phase(start) - eclipse.phase - eclipse.halfWidth).rounded(.up), to = (phase(end) - eclipse.phase + eclipse.halfWidth).rounded(.down)
                for cycle in stride(from: from, through: to, by: 1) {
                    guard !Task.isCancelled else { return nil }
                    var middle = time(cycle + eclipse.phase)
                    let width = time(cycle + eclipse.phase + eclipse.halfWidth) - middle
                    // The points are taken anew about the minimum found, until it stays
                    for _ in 0..<4 {
                        let rows = Self.first(band.times, from: middle - width)..<Self.first(band.times, from: middle + width)
                        guard let its = Self.minimum(Array(band.times[rows]), Array(light[n][rows]), Array(band.weights[rows]), middle: middle, width: width, hasErrors: hasErrors) else { break }
                        guard abs(its.time - middle) < width / 8 else {
                            middle = its.time
                            continue
                        }
                        found.append(Minimum(time: its.time, error: its.error, first: band.times[rows.lowerBound], last: band.times[rows.upperBound - 1], count: rows.count, isSecondary: isSecondary, depth: its.depth, band: n, cycle: cycle))
                        break
                    }
                }
            }
        }
        minima = found.sorted { $0.time < $1.time }
    }

    private static func first(_ times: [Double], from time: Double) -> Int {
        var low = 0, high = times.count
        while low < high {
            let middle = (low + high) / 2
            if times[middle] < time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// The deepest place of the folded light curve, and the deepest away from it, if that stands out.
    private static func eclipses(phases: [Double], light: [Double]) -> (Eclipse, Eclipse?)? {
        var parts = [[Double]](repeating: [], count: bins)
        for (phase, value) in zip(phases, light) { parts[min(Int((phase - phase.rounded(.down)) * Double(bins)), bins - 1)].append(value) }
        let filled = parts.indices.filter { !parts[$0].isEmpty }
        guard filled.count * 2 >= bins else { return nil }
        var medians = parts.map { Periodogram.median($0) }
        // Those with no points are between their neighbours
        for (k, i) in filled.enumerated() {
            let next = k + 1 < filled.count ? filled[k + 1] : filled[0] + bins, low = medians[i], high = medians[next % bins]
            for j in i + 1..<max(next, i + 1) { medians[j % bins] = low + (high - low) * Double(j - i) / Double(next - i) }
        }
        let profile = medians.indices.map { Periodogram.median([medians[($0 + bins - 1) % bins], medians[$0], medians[($0 + 1) % bins]]) }, usual = Periodogram.median(profile)
        func eclipse(_ i: Int) -> Eclipse {
            let depth = usual - profile[i], edge = usual - level * depth
            func reach(_ way: Int) -> Int {
                var k = 1
                while k < bins / 4, profile[(i + way * k + bins) % bins] < edge { k += 1 }
                return k
            }
            return Eclipse(phase: (Double(i) + 0.5) / Double(bins), halfWidth: Double(max(reach(-1), reach(1))) / Double(bins), depth: depth)
        }
        let primary = eclipse(profile.indices.min { profile[$0] < profile[$1] }!)
        guard primary.depth > 0 else { return nil }
        let away = profile.indices.filter { abs(((Double($0) + 0.5) / Double(bins) - primary.phase).remainder(dividingBy: 1)) > min(2 * primary.halfWidth, 0.35) }
        guard let deepest = away.min(by: { profile[$0] < profile[$1] }) else { return (primary, nil) }
        let outside = away.map { profile[$0] }, median = Periodogram.median(outside), scatter = 1.4826 * Periodogram.median(outside.map { abs($0 - median) }), depth = usual - profile[deepest]
        if depth > 0.03 * primary.depth, depth > 5 * scatter { return (primary, eclipse(deepest)) }
        // Unlike in lcserver, a star that changes all the time may have one too, though it does not stand out of the scatter that these changes are: the light has to rise on both sides of it, much more than the noise of the profile
        let first = profile.indices.min { profile[$0] < profile[$1] }!, apart = (deepest - first + bins) % bins
        func highest(_ steps: Range<Int>) -> Double { steps.map { profile[(first + $0) % bins] }.max() ?? -.infinity }
        let rise = min(highest(0..<apart), highest(apart..<bins)) - profile[deepest], height = profile.max()! - profile[first]
        let bends = medians.indices.map { i -> Double in abs(medians[(i + bins - 1) % bins] - 2 * medians[i] + medians[(i + 1) % bins]) }, noise = 1.4826 * Periodogram.median(bends) / 6.0.squareRoot()
        return (primary, depth > 0.03 * primary.depth && rise > 0.2 * height && rise > 5 * noise ? eclipse(deepest) : nil)
    }

    /// Even powers of the time from the minimum, which is moved for them to fit best. Nil if the points do not tell it.
    private static func minimum(_ t: [Double], _ light: [Double], _ weights: [Double], middle: Double, width: Double, hasErrors: Bool) -> (time: Double, error: Double, depth: Double)? {
        guard t.count >= 7 else { return nil }
        let terms = t.count >= 12 ? 4 : 3, trials = 41, step = 0.5 * width / Double(trials - 1)
        func fit(_ time: Double) -> (chi2: Double, coefficients: [Double], residuals: [Double]) {
            var a = [Double](repeating: 0, count: terms * terms), b = [Double](repeating: 0, count: terms)
            let rows = t.map { t -> [Double] in
                let square = (t - time) * (t - time) / (width * width)
                return (0..<terms).map { pow(square, Double($0)) }
            }
            for (i, row) in rows.enumerated() {
                for p in 0..<terms {
                    b[p] += weights[i] * row[p] * light[i]
                    for q in 0...p { a[p * terms + q] += weights[i] * row[p] * row[q] }
                }
            }
            let c = leastSquares(a, b), residuals = rows.indices.map { i in (light[i] - zip(rows[i], c).reduce(0) { $0 + $1.0 * $1.1 }) * weights[i].squareRoot() }
            return (residuals.reduce(0) { $0 + $1 * $1 }, c, residuals)
        }
        let values = (0..<trials).map { fit(middle + Double($0 - trials / 2) * step).chi2 }, i = values.indices.min { values[$0] < values[$1] }!
        guard i > 0, i < trials - 1 else { return nil }
        let bend = values[i - 1] - 2 * values[i] + values[i + 1]
        guard bend > 0 else { return nil }
        let time = middle + Double(i - trials / 2) * step + 0.5 * step * (values[i - 1] - values[i + 1]) / bend, (chi2, coefficients, residuals) = fit(time)
        // Both sides seen, and what is between them
        let before = t.filter { $0 < time }.count, after = t.filter { $0 > time }.count, inside = t.filter { abs($0 - time) < 0.5 * width }.count
        guard min(before, after) >= 3, inside >= 2, coefficients[1...].reduce(0, +) > 0 else { return nil }
        let scale = max(chi2 / Double(max(t.count - terms - 1, 1)), hasErrors ? 1 : 0), redness = PeriodFit.redness(t, residuals, frequency: 0.3 / width)
        return (time, max((scale * 2 * step * step / bend).squareRoot() * redness, 1e-9 * width), -coefficients[0])
    }
}

extension PeriodChange {
    /// What was found in the minima.
    public struct Minima: Sendable, Equatable {
        /// How many were timed, and how many of them are left out as far from the others.
        public let primary, secondary, leftOut: Int
        /// The phase of the secondary ones, 0 being the primary. A half for a circular orbit. Nil if there are none of one kind.
        public let secondaryPhase: LineFit.Value?
    }

    /// Fitted to the times of the eclipses, as `_change_from_minima` of lcserver does. They are looked for where the fit of the light curve itself tells, though, and their cycles counted by it:
    /// with a constant period they would soon be too far away. Nil if there are too few of them with points on both sides and between, or if the task was cancelled.
    public init?(minimaOf curve: LightCurve, period: Double, order: Int, trendWindow: Double? = nil) {
        guard let near = PeriodChange(curve, period: period, order: order, trendWindow: trendWindow) else { return nil }
        // A slope across an eclipse would move it
        let flat = trendWindow.map { curve.withoutTrends(window: $0, signal: Trend.Signal(period: near.period(at: near.middle).value, change: near)).curve } ?? curve
        var (bands, hasErrors) = flat.prepared()
        let middle = near.middle, clock = near.clock, known = near.coefficients
        bands = bands.map { band in
            let order = band.times.indices.sorted { band.times[$0] < band.times[$1] }
            return .init(times: order.map { band.times[$0] - middle }, values: order.map { band.values[$0] }, weights: order.map { band.weights[$0] })
        }
        guard let eclipses = EclipseMinima(bands, areMagnitudes: curve.areMagnitudes, hasErrors: hasErrors, phase: { clock.phase($0, known) }, time: { clock.time($0, known) }), !Task.isCancelled else { return nil }
        let minima = eclipses.minima, isSecondary = minima.map(\.isSecondary), hasBoth = isSecondary.contains(true) && isSecondary.contains(false), frequency = known[0]
        guard minima.count >= max(order + 3, 4) else { return nil }
        // The cycles of the secondary ones are of the primary before
        let late = eclipses.secondary.map { ($0.phase - eclipses.primary.phase) } ?? 0.5
        let cycles = minima.map { $0.cycle + ($0.isSecondary ? (late < 0 ? -1.0 : 0) + 0.5 : 0) }

        /// What is added to the phase known, for the sums not to lose digits. That is without the terms of higher orders, or a constant period would still have the change in it.
        struct Solution { var constant, late: Double, steps: [Double], covariance: [Double], chi2: Double }
        func solve(_ order: Int, _ errors: [Double], _ kept: [Bool]) -> Solution {
            let its = Clock(half: clock.half, count: order + 1), size = order + 2 + (hasBoth ? 1 : 0)
            var a = [Double](repeating: 0, count: size * size), b = [Double](repeating: 0, count: size), chi2 = 0.0
            func row(_ i: Int) -> [Double] { [1] + its.integrals(minima[i].time).map { $0 / clock.half } + (hasBoth ? [isSecondary[i] ? -1 : 0] : []) }
            let start = Array(known.prefix(order + 1)), targets = minima.indices.map { cycles[$0] - its.phase(minima[$0].time, start) }
            for i in minima.indices where kept[i] {
                let x = row(i), weight = 1 / (errors[i] * errors[i])
                for p in 0..<size {
                    b[p] += weight * x[p] * targets[i]
                    for q in 0...p { a[p * size + q] += weight * x[p] * x[q] }
                }
            }
            let found = leastSquares(a, b)
            for i in minima.indices where kept[i] { chi2 += pow((zip(row(i), found).reduce(0) { $0 + $1.0 * $1.1 } - targets[i]) / errors[i], 2) }
            var one = [Double](repeating: 0, count: size * size)
            for k in 0..<size { one[k * size + k] = 1 }
            return Solution(constant: found[0], late: hasBoth ? found[size - 1] : 0, steps: found[1..<order + 2].map { $0 / clock.half }, covariance: leastSquares(a, one, width: size), chi2: chi2)
        }
        /// How much later each is than the fit, in cycles.
        func residuals(_ s: Solution) -> [Double] {
            let its = Clock(half: clock.half, count: s.steps.count), start = Array(known.prefix(s.steps.count))
            return minima.indices.map { i in
                let time = minima[i].time
                return its.phase(time, start) + s.constant + its.phase(time, s.steps) - cycles[i] - (isSecondary[i] ? s.late : 0)
            }
        }
        var errors = minima.map { $0.error * frequency }, kept = [Bool](repeating: true, count: minima.count)
        // First by the least absolute deviations, for the fit not to bend to a wrong one where there are a few
        var first = solve(order, errors, kept)
        for _ in 0..<20 {
            let left = residuals(first)
            first = solve(order, zip(errors, left).map { $0 * max(abs($1) / $0, 0.1).squareRoot() }, kept)
        }
        for pass in 0..<10 {
            var left = residuals(pass == 0 ? first : solve(order, errors, kept))
            left = zip(left, errors).map { $0 / $1 }
            // The errors of each kind in each light curve are brought to their scatter, both ways: the shape is not the same for deep and shallow ones
            // Unlike in lcserver, without those far away: one of a few would never stand out of a scatter that it makes itself
            func scatter(_ rows: [Int]) -> Double {
                let usual = 1.4826 * Periodogram.median(rows.map { abs(left[$0]) }), its = rows.filter { abs(left[$0]) <= 5 * usual }
                return (its.reduce(0) { $0 + left[$1] * left[$1] } / Double(max(its.count, 1))).squareRoot()
            }
            let usual = scatter(minima.indices.filter { kept[$0] })
            var isSettled = true
            for rows in Dictionary(grouping: minima.indices, by: { [minima[$0].band, isSecondary[$0] ? 1 : 0] }).values {
                let used = rows.filter { kept[$0] }, scale = max(used.count >= 5 ? scatter(used) : usual, 1e-3)
                if abs(scale - 1) >= 0.02, !used.isEmpty { isSettled = false }
                for i in rows {
                    errors[i] *= scale
                    left[i] /= scale
                }
            }
            let limit = 5 * max(1.4826 * Periodogram.median(minima.indices.filter { kept[$0] }.map { abs(left[$0]) }), 1), next = left.map { abs($0) < limit }
            if next.filter({ $0 }).count <= order + 3 || (next == kept && isSettled) { break }
            kept = next
        }
        let count = kept.filter { $0 }.count, stages = (0...order).map { solve($0, errors, kept) }, final = stages[order], left = residuals(final)
        func freedom(_ order: Int) -> Double { Double(max(count - order - 2 - (hasBoth ? 1 : 0), 1)) }
        let size = order + 2 + (hasBoth ? 1 : 0), scale = max(final.chi2 / freedom(order), .leastNormalMagnitude), grown = max(scale, 1)
        var covariance = [Double](repeating: 0, count: (order + 1) * (order + 1))
        for i in 0...order { for j in 0...order { covariance[i * (order + 1) + j] = final.covariance[(i + 1) * size + j + 1] * grown / (clock.half * clock.half) } }
        let coefficients = zip(known, final.steps).map { $0 + $1 }
        guard coefficients[0] > 0, final.steps.allSatisfy(\.isFinite), !Task.isCancelled else { return nil }

        // The period of each stretch: a straight line through the minima there
        let used = minima.indices.filter { kept[$0] }, scaled = errors, secondaryLate = final.late
        let periods = { @Sendable (window: Double) -> [Local] in
            var locals: [Local] = [], i = 0
            while i < used.count {
                let end = minima[used[i]].time + window, its = used[i...].prefix { minima[$0].time < end }
                i += its.count
                let times = its.map { minima[$0].time }, span = times.last! - times.first!, mean = times.reduce(0, +) / Double(times.count)
                guard its.count >= 3, span * frequency >= 3 else { continue }
                var sums = (w: 0.0, x: 0.0, y: 0.0, xx: 0.0, xy: 0.0)
                let from = cycles[its.first!]
                func value(_ k: Int) -> (w: Double, x: Double, y: Double) {
                    let x: Double = minima[k].time - mean, phase: Double = cycles[k] - from + (isSecondary[k] ? secondaryLate : 0)
                    return (1 / (scaled[k] * scaled[k]), x, phase - frequency * x)
                }
                for k in its {
                    let (w, x, y) = value(k)
                    sums = (sums.w + w, sums.x + w * x, sums.y + w * y, sums.xx + w * x * x, sums.xy + w * x * y)
                }
                let bottom = sums.w * sums.xx - sums.x * sums.x
                guard bottom > 0 else { continue }
                let slope = (sums.w * sums.xy - sums.x * sums.y) / bottom, level = (sums.y - slope * sums.x) / sums.w
                var chi2 = 0.0
                for k in its {
                    let (w, x, y) = value(k), rest: Double = y - level - slope * x
                    chi2 += w * rest * rest
                }
                let own = frequency + slope, grown = max(chi2 / Double(max(its.count - 2, 1)), 1), error: Double = (sums.w / bottom * grown).squareRoot()
                locals.append(Local(time: mean + middle, first: times.first! + middle, last: times.last! + middle, period: LineFit.Value(value: 1 / own, error: error / (own * own))))
            }
            return locals
        }
        let points = log(Double(count))
        var shifts: [Shift] = []
        for (k, its) in minima.enumerated() {
            shifts.append(Shift(time: its.time + middle, first: its.first + middle, last: its.last + middle, count: its.count, shift: left[k], error: errors[k], amplitude: its.depth, isSecondary: its.isSecondary, isUsed: kept[k]))
        }
        let scores: [Double] = stages.enumerated().map { $1.chi2 / scale + Double($0) * points }, reduced: [Double] = stages.enumerated().map { $1.chi2 / freedom($0) }
        let secondaries = isSecondary.filter { $0 }.count, lateError = (max(final.covariance[size * size - 1], 0) * grown).squareRoot()
        let day = LightCurve.day(curve.timeUnit), locals = periods(Self.usualWindow(span: 2 * clock.half, period: 1 / frequency, day: day)), all = shifts
        self.init(order: order, start: near.start, end: near.end, coefficients: coefficients, covariance: covariance, reduced: reduced,
                  preferredOrder: scores.indices.min { scores[$0] < scores[$1] }!, scales: [], doubt: near.doubt, shifts: shifts, locals: locals, shape: [], zero: -final.constant,
                  minima: Minima(primary: minima.count - secondaries, secondary: secondaries, leftOut: minima.count - count, secondaryPhase: hasBoth ? LineFit.Value(value: 0.5 + final.late, error: lateError) : nil),
                  day: day, measure: { (all, periods($0)) })
    }
}
