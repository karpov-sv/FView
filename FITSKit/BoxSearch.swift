import Foundation

/// Box least squares: a dip once a cycle, as those of eclipses and transits, looked for at each period, with any duration and time.
///
/// The grid, the durations and the power are as in the period search of lcserver, but for finer steps when there is time for them. The peaks are then fitted by a dip with smooth sides, and compared with the multiples and the parts of their periods.
public struct BoxSearch: Sendable {
    public struct Peak: Sendable, Equatable {
        public let period: Double
        /// By the fit, for the scatter that there is. Nil if it is not known.
        public let error: Double?
        /// The signal detection efficiency there.
        public let power: Double
        /// How much is missing in the dip, in the units of the values, magnitudes growing in it.
        public let depth, depthError: Double
        /// In the units of the times, as is the middle of a dip, which is that closest to the middle of the light curve.
        public let duration, middle: Double
        /// Of the depth.
        public var signalToNoise: Double { depth / depthError }
        /// Noise alone often has such.
        public var isDoubtful: Bool { signalToNoise < 7.5 }
        /// Of every other dip, if both are seen.
        public let alternate: [Double]
        /// Whether these clearly differ, so the period is likely to be twice as long.
        public let isAlternating: Bool
        /// Whether it is not the best one, but cannot be told from it.
        public internal(set) var isAmbiguous = false
        /// Dips with points in them.
        public let dips: Int
    }

    /// Growing, but not at equal steps.
    public let frequencies: [Double]
    /// Signal to noise of the best box, less its running median, by the scatter about that.
    public let power: [Double]
    /// The best one is the first.
    public let peaks: [Peak]
    /// Whether the steps are longer than the narrowest dips need.
    public let isCoarse: Bool
    /// The mean level outside of the dips for a single band, or one that is the same for all. Nil if there is none.
    public let level: Double?

    /// The range is searched in parts of this ratio of periods, each with durations of its own, as parts of its shortest period.
    private static let ratio = 3.0, shortest = 0.01, longest = 0.25, durations = 6
    private static let samplesPerPeak = 2.0, binsInShortest = 10.0
    /// The running median is over a part of the periods, but over enough of them for the peak of the longest dips, about 150 wide, not to be taken for the level.
    private static let windows = 50, leastWindow = 1001
    private static let maxPeaks = 5
    /// The shortest part of a period to be tried in its place.
    private static let mostParts = 50

    // MARK: What to look for

    /// Periods of a few steps, if these are equal, make dips of whatever there is.
    private static let leastSteps = 10.0

    /// Of those usual for a periodogram, only those short enough for a dip to be seen twice, and long enough for two stars that do not touch.
    /// - Parameter step: Between the times, if they are at equal steps.
    public static func usualRange(_ range: ClosedRange<Double>, isDays: Bool, step: Double?) -> ClosedRange<Double>? {
        let least = max(range.lowerBound, isDays ? 0.2 : 0, leastSteps * (step ?? 0))
        return least < range.upperBound / 2 ? least...range.upperBound / 2 : nil
    }

    /// Without the trends of the light curve. Once the dips are known, the trends are found again together with them, for these to have all of their depth.
    public static func search(_ curve: LightCurve, periods: ClosedRange<Double>, trendWindow: Double) -> BoxSearch? {
        guard let first = BoxSearch(curve.withoutTrends(window: trendWindow).curve, periods: periods) else { return nil }
        let best = first.peaks[0], times = curve.times.filter(\.isFinite), span = times.max()! - times.min()!
        guard let second = BoxSearch(curve.withoutTrends(window: trendWindow, signal: .init(best)).curve, periods: periods) else { return Task.isCancelled ? nil : first }
        // The trend is only for these dips, so others are not to be found by it
        return abs(1 / second.peaks[0].period - 1 / best.period) < 1 / span ? second : first
    }

    /// - Returns: Nil if there are too few points, they are all the same, or the task was cancelled.
    public init?(_ curve: LightCurve, periods: ClosedRange<Double>) {
        guard periods.lowerBound > 0, periods.lowerBound < periods.upperBound else { return nil }
        let (bands, hasErrors) = curve.prepared(), start = bands.lazy.flatMap(\.times).min() ?? 0
        let t = bands.flatMap { $0.times.map { $0 - start } }, w = bands.flatMap(\.weights)
        // About the medians, which dips change less than the means; brighter is up
        let medians = bands.map { Periodogram.median($0.values) }, sign = curve.areMagnitudes ? -1.0 : 1
        var y = zip(bands, medians).flatMap { band, median in band.values.map { sign * ($0 - median) } }
        guard t.count >= Periodogram.leastPoints, let span = t.max(), span > 0 else { return nil }
        let total = w.reduce(0, +), mean = zip(y, w).reduce(0) { $0 + $1.0 * $1.1 } / total
        y = y.map { $0 - mean }
        let levels = zip(bands, medians).map { $0.level + $1 }, whole = zip(y, w).reduce(0) { $0 + $1.0 * $1.0 * $1.1 }
        guard let highest = levels.map(abs).max(), whole > 1e-20 * highest * highest * total else { return nil }
        let points = Points(times: t, weights: w, values: zip(y, w).map { $0 * $1 }, total: total)

        var parts: [(low: Double, high: Double, durations: [Double], count: Double)] = [], low = periods.lowerBound
        while low < periods.upperBound {
            let high = min(low * Self.ratio, periods.upperBound)
            let durations = (0..<Self.durations).map { low * Self.shortest * pow(Self.longest / Self.shortest, Double($0) / Double(Self.durations - 1)) }
            parts.append((low, high, durations, (1 / low - 1 / high) / (durations[0] / high / (Self.samplesPerPeak * span))))
            low = high
        }
        let wanted = parts.reduce(0) { $0 + $1.count }, limit = min(max(6e9 / Double(4 * t.count + 6_000), 100_000), 500_000), shrink = min(1, limit / wanted)
        isCoarse = shrink < 1

        var frequencies: [Double] = [], power: [Double] = [], steps: [(from: Double, step: Double)] = []
        for part in parts.reversed() {
            let count = max(Int(part.count * shrink), 10), from = 1 / part.high, step = (1 / part.low - from) / Double(count - 1)
            let grid = (0..<count).map { from + step * Double($0) }
            guard let found = points.search(grid, bin: part.durations[0] / Self.binsInShortest, durations: part.durations) else { return nil }
            frequencies += grid
            power += Self.efficiency(found.map { ($0.score * total).squareRoot() })
            steps.append((from, step))
        }
        guard !Task.isCancelled else { return nil }
        (self.frequencies, self.power) = (frequencies, power)

        // Peaks next to each other are the same one
        let candidates = power.indices.dropFirst().dropLast().filter { power[$0] > power[$0 - 1] && power[$0] >= power[$0 + 1] }.sorted { power[$0] > power[$1] }
        let all = candidates.isEmpty ? [power.indices.max { power[$0] < power[$1] }!] : candidates
        var places: [Int] = []
        for i in all where !places.contains(where: { abs(frequencies[$0] - frequencies[i]) < 1 / span }) {
            places.append(i)
            if places.count == Self.maxPeaks { break }
        }
        let range = 1 / periods.upperBound...1 / periods.lowerBound
        /// - Parameter reach: How far from it to look at least.
        func refined(_ frequency: Double, reach: Double = 0) -> Points.Refined? {
            let step = steps.last { $0.from <= frequency }?.step ?? steps[0].step
            return points.refine(frequency, step: step, reach: max(1.5 * step, reach), span: span, scale: { max((whole - $0) / Double(max(t.count - 4, 1)), hasErrors ? 1 : 1e-12 * whole / Double(t.count)) })
        }
        var fits: [(fit: Points.Refined, power: Double)] = []
        for i in places {
            guard let fit = refined(frequencies[i]) else { return nil }
            if !fits.contains(where: { abs($0.fit.frequency - fit.frequency) < 0.5 / span }) { fits.append((fit, power[i])) }
        }
        // Something seen once has any period
        let repeated = fits.filter { $0.fit.dips > 1 }
        if !repeated.isEmpty { fits = repeated }
        // The dips are also seen at the multiples of the period, and at its parts, which may stand out more, their surroundings being different
        func put(_ fit: Points.Refined) {
            let i = Self.nearest(frequencies, fit.frequency)
            fits.removeAll { abs($0.fit.frequency - fit.frequency) < 0.5 / span }
            fits.insert((fit, power[max(i - 2, 0)...min(i + 2, power.count - 1)].max()!), at: 0)
        }
        /// They are the same dips only if they take as long, and not a slow change of the star.
        func isAlike(_ fit: Points.Refined, _ other: Points.Refined) -> Bool { fit.width / fit.frequency < 3 * other.width / other.frequency }
        func isMultiple(_ a: Double, _ b: Double) -> Bool {
            let ratio = max(a / b, b / a)
            return abs(ratio - ratio.rounded()) * min(a, b) < 0.5 / span
        }
        for _ in 0..<8 {
            let old = fits[0].fit
            var found = [old]
            // At long periods there are few dips to fold and little noise around, so even a period many times too long may stand out
            for factor in [1.0 / 2, 1.0 / 3, 2.0 / 3, 3.0 / 2] + (2...Self.mostParts).map(Double.init) where range.contains(old.frequency * factor) {
                // What is not known of the frequency grows with it
                guard let fit = refined(old.frequency * factor, reach: factor * old.width / span / 2) else { return nil }
                if fit.dips > 1, factor < 2 || isAlike(fit, old) { found.append(fit) }
            }
            // Those found already may be longer by any number of times
            for (fit, _) in fits.dropFirst() where fit.dips > 1 && isAlike(fit, old) && isMultiple(fit.frequency, old.frequency) { found.append(fit) }
            // Among those that fit about as well the shortest one, if more of its dips are seen
            let top = found.max { $0.gain < $1.gain }!, least = top.gain - max(0.01 * top.gain, 9 * top.scale)
            var best = old.gain >= least ? old : top
            for fit in found where fit.gain >= least && fit.frequency > best.frequency && fit.dips > best.dips { best = fit }
            guard best.frequency != old.frequency else { break }
            put(best)
        }
        // Eclipses of two different stars
        if fits[0].fit.isAlternating, range.contains(fits[0].fit.frequency / 2) {
            guard let fit = refined(fits[0].fit.frequency / 2) else { return nil }
            if fit.dips > 1 { put(fit) }
        }
        let best = fits[0].fit, scale = best.scale
        peaks = fits.prefix(Self.maxPeaks).map { fit, power in
            let period = 1 / fit.frequency, center = zip(t, w).reduce(0) { $0 + $1.0 * $1.1 } / total, first = fit.phase * period
            var peak = Peak(period: period, error: fit.error.map { $0 * period * period }, power: power, depth: fit.depth, depthError: (fit.variance * fit.scale).squareRoot(), duration: fit.width * period,
                            middle: start + first + ((center - first) / period).rounded() * period, alternate: fit.alternate.map(\.depth), isAlternating: fit.isAlternating, dips: fit.dips)
            // Its multiples and parts are of the same dips
            peak.isAmbiguous = fit.frequency != best.frequency && !isMultiple(fit.frequency, best.frequency) && (best.gain - fit.gain) / scale < PeriodFit.ambiguous
            return peak
        }
        let outside = levels.map { $0 + sign * (mean + best.level) }
        level = outside.allSatisfy { abs($0 - outside[0]) < 0.1 * abs(outside[0]) } && !curve.areMagnitudes && outside[0] > 0 ? outside[0] : nil
    }

    private static func nearest(_ sorted: [Double], _ value: Double) -> Int {
        var low = 0, high = sorted.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if sorted[middle] < value { low = middle } else { high = middle }
        }
        return value - sorted[low] < sorted[high] - value ? low : high
    }

    /// The one next to a frequency, if there is any.
    public func peak(at frequency: Double) -> Peak? {
        peaks.first { abs(1 / $0.period - frequency) < max(2 * step(at: frequency), 3 * ($0.error ?? 0) / ($0.period * $0.period)) }
    }

    private func step(at frequency: Double) -> Double {
        let i = min(max(Self.nearest(frequencies, frequency), 1), frequencies.count - 1)
        return frequencies[i] - frequencies[i - 1]
    }

    /// What another period is to this one: a multiple of it or a part. Nil if nothing.
    public func relation(_ other: Peak, to period: Double) -> String? {
        for k in 2...6 {
            if abs(other.period * Double(k) / period - 1) < 0.1 * other.duration / other.period { return "P/\(k)" }
            if abs(other.period / Double(k) / period - 1) < 0.1 * other.duration / other.period { return "\(k)P" }
        }
        return nil
    }

    // MARK: Power

    /// How much each value is above the running median, by the usual difference from it.
    static func efficiency(_ values: [Double]) -> [Double] {
        let half = max(leastWindow, values.count / windows) / 2, n = values.count
        let order = values.indices.sorted { values[$0] < values[$1] }
        var ranks = [Int](repeating: 0, count: n)
        for (rank, i) in order.enumerated() { ranks[i] = rank }
        // The sums of a Fenwick tree tell which rank is in the middle of the window
        var tree = [Int32](repeating: 0, count: n + 1), top = 1
        while top * 2 <= n { top *= 2 }
        var count: Int32 = 0
        func change(_ i: Int, _ by: Int32) {
            guard i >= 0, i < n else { return }
            count += by
            var k = ranks[i] + 1
            while k <= n {
                tree[k] += by
                k += k & -k
            }
        }
        for i in -half...half { change(i, 1) }
        var result = values
        for i in 0..<n {
            var place = 0, rest = (count - 1) / 2, step = top
            while step > 0 {
                if place + step <= n, tree[place + step] <= rest {
                    place += step
                    rest -= tree[place]
                }
                step /= 2
            }
            result[i] -= values[order[place]]
            change(i - half, -1)
            change(i + half + 1, 1)
        }
        let middle = Periodogram.median(result), scatter = 1.4826 * Periodogram.median(result.map { abs($0 - middle) })
        return scatter > 0 ? result.map { $0 / scatter } : result
    }

    // MARK: Boxes

    private struct Points {
        /// The values are multiplied by the weights, and are about their mean.
        let times, weights, values: [Double], total: Double

        struct Box {
            /// Times the total weight it is how much chi-squared is less with the box.
            var score = 0.0
            /// In bins, of those in the cycle.
            var start = 0, length = 0, bins = 1
        }

        struct Refined {
            var frequency: Double, error: Double? = nil, gain: Double, scale = 1.0
            /// Of the middle, and how much of the cycle is in the dip.
            var phase: Double, width: Double
            var depth = 0.0, variance = 0.0, dips = 0
            /// Outside of the dips, from the mean of all.
            var level = 0.0
            var alternate: [(depth: Double, variance: Double)] = []

            /// How much dips of the same kind differ, as the scale of the variances, and how many there are of the kind with fewer: a few tell little of it.
            var spread = 0.0, fewest = 0
            var isAlternating: Bool {
                alternate.count == 2 && abs(alternate[0].depth - alternate[1].depth) > (fewest < 3 ? 15 : 5) * (max(scale, spread) * (alternate[0].variance + alternate[1].variance)).squareRoot()
            }
        }

        /// The best box at each frequency. Nil if the task was cancelled.
        func search(_ frequencies: [Double], bin: Double, durations: [Double]) -> [Box]? {
            var result = [Box](repeating: Box(), count: frequencies.count)
            let block = 128, blocks = (frequencies.count + block - 1) / block, atOnce = 64
            let isDone = result.withUnsafeMutableBufferPointer { result -> Bool in
                // Each of them has a place of its own
                nonisolated(unsafe) let result = result
                for first in stride(from: 0, to: blocks, by: atOnce) {
                    guard !Task.isCancelled else { return false }
                    DispatchQueue.concurrentPerform(iterations: min(atOnce, blocks - first)) { number in
                        var room: [Double] = []
                        for i in (first + number) * block..<min((first + number + 1) * block, frequencies.count) {
                            let bins = Int((1 / frequencies[i] / bin).rounded(.up))
                            result[i] = best(frequencies[i], bins: bins, lengths: durations.map { max(Int(($0 * frequencies[i] * Double(bins)).rounded()), 1) }, &room)
                        }
                    }
                }
                return true
            }
            return isDone ? result : nil
        }

        private static let startsInBox = 10

        /// The place of the best box of a length, by the running sums.
        private static func highest(_ v: UnsafePointer<Double>, _ w: UnsafePointer<Double>, count: Int, across: Int, total: Double) -> (place: Int, score: Double) {
            // Rounding leaves something in empty bins too
            let least = 1e-11 * total * total
            func score(_ k: Int) -> Double {
                let sum = v[k + across] - v[k], weight = w[k + across] - w[k], product = weight * (total - weight)
                return product < least || sum > 0 ? 0 : sum * sum / product
            }
            // Compared without dividing: a box is better than the best so far if its square is more than that times its product
            typealias Four = SIMD4<Double>
            var best = (place: 0, score: 0.0), limit = Four(repeating: 0), k = 0
            let all = Four(repeating: total), floor = Four(repeating: least)
            func load(_ at: UnsafePointer<Double>) -> Four { UnsafeRawPointer(at).loadUnaligned(as: Four.self) }
            while k + 4 <= count {
                let sum = load(v + k + across) - load(v + k), weight = load(w + k + across) - load(w + k), product = weight * (all - weight)
                let isBetter = (sum * sum .> limit * product) .& (sum .< 0) .& (product .> floor)
                if any(isBetter) {
                    for i in k..<k + 4 {
                        let new = score(i)
                        if new > best.score { best = (i, new) }
                    }
                    limit = Four(repeating: best.score)
                }
                k += 4
            }
            for i in k..<max(count, k) {
                let new = score(i)
                if new > best.score { best = (i, new) }
            }
            return best
        }

        /// By the sums over the bins of phase, which go on past the end of the cycle.
        private func best(_ frequency: Double, bins: Int, lengths: [Int], _ room: inout [Double]) -> Box {
            let size = bins + lengths.max()! + 1
            if room.count < 4 * size { room = [Double](repeating: 0, count: 4 * size) }
            var best = Box(bins: bins)
            room.withUnsafeMutableBufferPointer { room in times.withUnsafeBufferPointer { times in values.withUnsafeBufferPointer { values in weights.withUnsafeBufferPointer { weights in
                let v = room.baseAddress!, w = v + size
                v.update(repeating: 0, count: 2 * size)
                let count = Double(bins)
                for i in 0..<times.count {
                    let cycles = times[i] * frequency, k = min(Int((cycles - cycles.rounded(.down)) * count), bins - 1) + 1
                    v[k] += values[i]
                    w[k] += weights[i]
                }
                for k in bins + 1..<max(size, bins + 1) { (v[k], w[k]) = (v[k - bins], w[k - bins]) }
                for k in 1..<size {
                    v[k] += v[k - 1]
                    w[k] += w[k - 1]
                }
                let av = w + size, aw = av + size
                for length in lengths where length < bins {
                    // Longer boxes need not begin at each bin
                    let stride = max(length / Self.startsInBox, 1), across = length / stride, count = bins / stride
                    var (sums, all) = (UnsafePointer(v), UnsafePointer(w))
                    if stride > 1 {
                        for k in 0..<count + across { (av[k], aw[k]) = (v[k * stride], w[k * stride]) }
                        (sums, all) = (UnsafePointer(av), UnsafePointer(aw))
                    }
                    let (place, top) = Self.highest(sums, all, count: count, across: across, total: total)
                    guard top > best.score else { continue }
                    (best.score, best.start, best.length) = (top, place * stride, across * stride)
                }
            } } } }
            return best
        }

        /// The best frequency next to this one, with the time and the duration in smaller steps. Nil if the task was cancelled.
        /// - Parameter scale: What differences of chi-squared are divided by, for how much of it is taken by the box.
        func refine(_ frequency: Double, step: Double, reach: Double, span: Double, scale: (Double) -> Double) -> Refined? {
            var room: [Double] = []
            let widths = (0..<16).map { 0.002 * pow(0.35 / 0.002, Double($0) / 15) }
            func box(_ frequency: Double, _ widths: [Double]) -> Box {
                let bins = min(Int((20 / widths[0]).rounded(.up)), 20_000)
                return best(frequency, bins: bins, lengths: Array(Set(widths.map { max(Int(($0 * Double(bins)).rounded()), 1) })).sorted(), &room)
            }
            func width(_ box: Box) -> Double { Double(box.length) / Double(box.bins) }
            /// Durations next to one.
            func around(_ width: Double, _ range: Double, _ count: Int) -> [Double] { (0..<count).map { min(width * pow(range, 2 * Double($0) / Double(count - 1) - 1), 0.4) } }

            var center = frequency, found = box(frequency, widths), reach = reach
            // Each time closer
            for turn in 0..<3 {
                let fraction = turn == 0 ? 0.2 : turn == 1 ? 0.05 : 0.01, its = around(max(width(found), 0.001), turn == 0 ? 2 : 1.4, turn == 0 ? 7 : 9)
                let step = max(fraction * width(found) / span, reach / 2000), middle = center, count = Int((reach / step).rounded(.up))
                for i in -count...count where middle + Double(i) * step > 0 {
                    guard !Task.isCancelled else { return nil }
                    let new = box(middle + Double(i) * step, its)
                    if new.score > found.score { (found, center) = (new, middle + Double(i) * step) }
                }
                reach = 2 * step
            }
            let its = around(width(found), 1.4, 9)
            found = box(center, its)
            let gain = found.score * total
            var result = Refined(frequency: center, gain: gain, scale: scale(gain), phase: (Double(found.start) + Double(found.length) / 2) / Double(found.bins), width: width(found))
            let smooth = smoothed(result, scale: scale)
            if let smooth { result = smooth }
            // In and out of the dips, and in every other one
            var inside: [(sum: Double, weight: Double)] = [(0, 0), (0, 0)], seen: [Int: (sum: Double, weight: Double)] = [:]
            for i in times.indices {
                let cycles = times[i] * center - result.phase, number = cycles.rounded()
                guard abs(cycles - number) <= result.width / 2 else { continue }
                let k = Int(number)
                inside[k & 1].sum += values[i]
                inside[k & 1].weight += weights[i]
                seen[k, default: (0, 0)].sum += values[i]
                seen[k, default: (0, 0)].weight += weights[i]
            }
            let sum = inside[0].sum + inside[1].sum, weight = inside[0].weight + inside[1].weight, rest = total - weight
            guard weight > 0, rest > 0 else { return result }
            result.dips = seen.count
            if smooth == nil { (result.depth, result.variance, result.level) = (-sum / rest - sum / weight, 1 / weight + 1 / rest, -sum / rest) }
            if inside.allSatisfy({ $0.weight > 0 }), seen.count > 2 {
                result.alternate = inside.map { (-sum / rest - $0.sum / $0.weight, 1 / $0.weight) }
                let odd = seen.keys.lazy.filter { $0 & 1 == 1 }.count
                result.fewest = min(odd, seen.count - odd)
                for (k, dip) in seen where dip.weight > 0 {
                    let off = dip.sum / dip.weight - inside[k & 1].sum / inside[k & 1].weight
                    result.spread += dip.weight * off * off / Double(seen.count - 2)
                }
            }
            return result
        }

        /// Fits a dip with smooth sides, starting from the box, for the period to have an error: the sums change by jumps as the points go in and out of a box. Nil if that fits no better.
        private func smoothed(_ box: Refined, scale: (Double) -> Double) -> Refined? {
            // The frequency, the phase at the middle of the light curve, the logarithms of the width and of the length of its sides, the depth and the level
            let center = zip(times, weights).reduce(0) { $0 + $1.0 * $1.1 } / total, n = 6, squares = zip(values, weights).reduce(0) { $1.1 > 0 ? $0 + $1.0 * $1.0 / $1.1 : $0 }
            var place = box.phase - center * box.frequency
            place -= place.rounded()
            var p = [box.frequency, place, log(box.width), log(0.1), 0, 0]
            /// What is left, with the matrix and the vector for the next step.
            func equations(_ p: [Double]) -> (chi2: Double, a: [Double], b: [Double]) {
                var a = [Double](repeating: 0, count: n * n), b = [Double](repeating: 0, count: n), h = b, chi2 = 0.0
                let width = exp(p[2]), side = width * exp(p[3])
                a.withUnsafeMutableBufferPointer { a in b.withUnsafeMutableBufferPointer { b in h.withUnsafeMutableBufferPointer { h in times.withUnsafeBufferPointer { times in values.withUnsafeBufferPointer { values in weights.withUnsafeBufferPointer { weights in
                    for i in 0..<times.count where weights[i] > 0 {
                        let from = times[i] - center, cycles = from * p[0] - p[1], x = cycles - cycles.rounded(), near = (abs(x) - width / 2) / side
                        var shape = 0.0
                        (h[0], h[1], h[2], h[3], h[5]) = (0, 0, 0, 0, 1)
                        if near < 12 {
                            let left = tanh((x + width / 2) / side), right = tanh((x - width / 2) / side), l = (1 - left * left) / side, r = (1 - right * right) / side
                            shape = (left - right) / 2
                            let along = (l - r) / 2
                            (h[0], h[1]) = (-p[4] * along * from, p[4] * along)
                            // The sides are in proportion to the width
                            let ofSide = -((x + width / 2) * l - (x - width / 2) * r) / 2
                            (h[2], h[3]) = (-p[4] * ((l + r) / 4 * width + ofSide), -p[4] * ofSide)
                        }
                        h[4] = -shape
                        let w = weights[i], rest = values[i] / w - p[5] + p[4] * shape
                        chi2 += w * rest * rest
                        for j in 0..<n where h[j] != 0 {
                            b[j] += w * h[j] * rest
                            for k in 0...j { a[j * n + k] += w * h[j] * h[k] }
                        }
                    }
                } } } } } }
                return (chi2, a, b)
            }
            var now = equations(p)
            // The depth and the level first, as they are not known at all
            guard var step = Self.solved(now.a, now.b, n, of: [4, 5]) else { return nil }
            var next = zip(p, step).map(+)
            now = equations(next)
            p = next
            // The sides may be too short to tell anything of them
            func bounded(_ p: [Double]) -> [Double] { [p[0], p[1], min(max(p[2], log(box.width / 4)), log(min(box.width * 4, 0.5))), min(max(p[3], log(0.02)), 0), p[4], p[5]] }
            var damping = 1e-3
            for _ in 0..<60 {
                guard !Task.isCancelled else { return nil }
                var a = now.a
                for j in 0..<n { a[j * n + j] = a[j * n + j] * (1 + damping) + 1e-30 }
                step = Self.solved(a, now.b, n, of: Array(0..<n)) ?? step.map { _ in 0 }
                next = bounded(zip(p, step).map(+))
                let new = equations(next)
                if new.chi2 < now.chi2 {
                    let isDone = now.chi2 - new.chi2 < 1e-7 * new.chi2
                    (p, now, damping) = (next, new, max(damping / 8, 1e-9))
                    if isDone { break }
                } else {
                    damping *= 6
                    if damping > 1e8 { break }
                }
            }
            let gain = squares - now.chi2
            // A box may follow the noise a bit closer
            guard p[4] > 0, gain > 0.8 * box.gain else { return nil }
            // The length of the sides is left out if it is at its limit
            let isFree = p[3] > log(0.021) && p[3] < log(0.98), free = isFree ? Array(0..<n) : [0, 1, 2, 4, 5], scale = scale(gain)
            // With long sides, as in eclipses without a flat bottom, it is less deep in the middle, and wider at half of that
            let ratio = exp(p[3]), middle = tanh(0.5 / ratio)
            /// Of something that changes so with the parameters.
            func variance(_ slopes: [Double]) -> Double? { Self.solved(now.a, slopes, n, of: free).map { zip($0, slopes).reduce(0) { $0 + $1.0 * $1.1 } } }
            let ofSides = isFree ? -p[4] * (1 - middle * middle) * 0.5 / ratio : 0
            guard let ofFrequency = variance([1, 0, 0, 0, 0, 0]), let ofDepth = variance([0, 0, 0, ofSides, middle, 0]), ofFrequency > 0, ofDepth > 0 else { return nil }
            var result = box
            (result.frequency, result.error, result.scale) = (p[0], (ofFrequency * scale).squareRoot(), scale)
            (result.width, result.depth, result.variance, result.level) = (exp(p[2]) * ratio * acosh(2 + cosh(1 / ratio)), p[4] * middle, ofDepth, p[5])
            result.phase = p[1] + center * p[0]
            result.phase -= result.phase.rounded(.down)
            return result
        }

        /// Of the lower half of a symmetric matrix, only with some of its rows. Nil if it cannot be solved.
        private static func solved(_ a: [Double], _ b: [Double], _ n: Int, of rows: [Int]) -> [Double]? {
            let m = rows.count
            var l = [Double](repeating: 0, count: m * m), y = rows.map { b[$0] }
            // By their own scales, which are very different
            let sizes = rows.map { a[$0 * n + $0].squareRoot() }
            guard sizes.allSatisfy({ $0 > 0 && $0.isFinite }) else { return nil }
            for i in 0..<m {
                for j in 0...i {
                    var sum = a[max(rows[i], rows[j]) * n + min(rows[i], rows[j])] / sizes[i] / sizes[j]
                    for k in 0..<j { sum -= l[i * m + k] * l[j * m + k] }
                    if i == j {
                        guard sum > 1e-13 else { return nil }
                        l[i * m + i] = sum.squareRoot()
                    } else {
                        l[i * m + j] = sum / l[j * m + j]
                    }
                }
            }
            for i in 0..<m {
                y[i] /= sizes[i]
                for k in 0..<i { y[i] -= l[i * m + k] * y[k] }
                y[i] /= l[i * m + i]
            }
            for i in stride(from: m - 1, through: 0, by: -1) {
                for k in i + 1..<max(m, i + 1) { y[i] -= l[k * m + i] * y[k] }
                y[i] /= l[i * m + i]
            }
            var result = [Double](repeating: 0, count: n)
            for i in 0..<m { result[rows[i]] = y[i] / sizes[i] }
            return result
        }
    }
}
