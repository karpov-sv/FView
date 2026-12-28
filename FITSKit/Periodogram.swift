import Accelerate
import Foundation

/// The Lomb-Scargle periodogram of a light curve, with a floating mean: how much of its variance is explained by a sinusoid of each frequency, or by several harmonics of it.
///
/// The grid and the peaks are as in the period search of lcserver.
public struct Periodogram: Sendable {
    public struct Peak: Sendable, Equatable {
        /// By the fit of the harmonics around the peak, with its error, if it could be found.
        public let period: Double
        public let error: Double?
        /// The part of the variance that these harmonics explain.
        public let explained: Double
        /// Whether it is not the best one, but cannot be told from it.
        public let isAmbiguous: Bool
        /// In the periodogram.
        public let power: Double
        /// Probability of a peak as high as this in noise (Baluev 2008). Nil with several harmonics, when it is not known.
        public let falseAlarm: Double?
    }

    public let harmonics: Int
    /// The frequencies are at equal steps.
    public let first, step: Double
    /// From 0 to 1.
    public let power: [Double]
    /// That which fits best is the first. Not always the highest one.
    public let peaks: [Peak]
    /// Whether the steps are too long for all the peaks to be seen, as there would be too many of them.
    public let isCoarse: Bool
    /// Of the times alone, by the difference of frequencies from 0 at the same steps: how much of a signal is seen again so far from its own frequency.
    let window: [Double]
    /// Width of a peak in frequency.
    let width: Double

    public func frequency(_ i: Int) -> Double { first + step * Double(i) }

    /// Across the width of a peak.
    private static let samplesPerPeak = 5.0
    private static let maxPeaks = 5
    /// Fitted to the peaks, unless there were more in the periodogram.
    private static let leastFitted = 3
    public var fittedHarmonics: Int { max(harmonics, Self.leastFitted) }
    public static let maxHarmonics = 4
    public static let leastPoints = 10
    private static func maxFrequencies(_ harmonics: Int) -> Int { harmonics == 1 ? 1_000_000 : 300_000 }

    // MARK: What to look for

    /// Between times in increasing order, the shortest first, and whether most of them are the same.
    private static func steps(_ sorted: [Double]) -> (steps: [Double], areEqual: Bool) {
        let steps = zip(sorted.dropFirst(), sorted).map { $0 - $1 }.filter { $0 > 0 }.sorted()
        guard !steps.isEmpty else { return ([], false) }
        let middle = steps[steps.count / 2]
        return (steps, steps.lazy.filter { abs($0 - middle) < 0.1 * middle }.count * 2 >= steps.count)
    }

    /// The step between the times, if it is the same for most of them.
    public static func equalStep(_ times: [Double]) -> Double? {
        let (steps, areEqual) = steps(times.filter(\.isFinite).sorted())
        return areEqual ? steps[steps.count / 2] : nil
    }

    /// The periods that the times allow to look for. Nil if there are too few of them.
    /// - Parameter isDays: Whether the times are in days.
    public static func usualRange(times: [Double], isDays: Bool) -> ClosedRange<Double>? {
        let sorted = times.filter(\.isFinite).sorted()
        guard sorted.count >= leastPoints, let first = sorted.first, let last = sorted.last, last > first else { return nil }
        let (steps, areEqual) = steps(sorted), span = last - first
        var least = 2 * steps[steps.count / 2]
        // Times at random tell shorter periods apart than those at equal steps
        if !areEqual { least = min(least, isDays ? 0.1 : 2 * steps[steps.count / 10]) }
        least = max(least, samplesPerPeak * span / Double(maxFrequencies(1)) * 1.001)
        return least < span ? least...span : nil
    }

    /// - Parameters:
    ///   - error: Points without a positive one are left out, unless most of them are such.
    ///   - harmonics: How many of them to fit at each frequency.
    /// - Returns: Nil if there are too few points, they are all the same, or the task was cancelled.
    public init?(times: [Double], values: [Double], errors: [Double]?, periods: ClosedRange<Double>, harmonics: Int = 1) {
        self.init(LightCurve(bands: [.init(name: "", times: times, values: values, errors: errors)], timeUnit: nil, areMagnitudes: false), periods: periods, harmonics: harmonics)
    }

    /// Of all the bands together, each about its own level. The peaks are then fitted with a shape of its own for each.
    /// - Parameter trendWindow: Of the trends taken off the light curve, for these to be fitted again together with the peaks.
    public init?(_ curve: LightCurve, periods: ClosedRange<Double>, harmonics: Int = 1, trendWindow: Double? = nil) {
        guard periods.lowerBound > 0, periods.lowerBound < periods.upperBound, (1...Self.maxHarmonics).contains(harmonics) else { return nil }
        var (bands, hasErrors) = curve.prepared()
        let start = bands.lazy.flatMap(\.times).min() ?? 0
        for i in bands.indices { bands[i].times = bands[i].times.map { $0 - start } }
        let t = bands.flatMap(\.times), y = bands.flatMap(\.values), given = bands.flatMap(\.weights), total = given.reduce(0, +), weights = given.map { $0 / total }
        guard t.count >= max(Self.leastPoints, 2 * harmonics + 2), let span = t.max() else { return nil }
        let variance = zip(y, weights).reduce(0) { $0 + $1.0 * $1.0 * $1.1 }
        // Rounding makes some of it even if they are all the same
        let level = bands.map { abs($0.level) }.max()!
        guard span > 0, variance > 1e-20 * level * level else { return nil }

        let low = 1 / periods.upperBound, high = 1 / periods.lowerBound, wanted = (Self.samplesPerPeak * span * (high - low)).rounded(.up)
        let limit = Self.maxFrequencies(harmonics), count = Int(min(max(wanted, 100), Double(limit)))
        self.harmonics = harmonics
        (first, step, isCoarse) = (low, (high - low) / Double(count - 1), wanted > Double(limit))

        // Sums of the sines and the cosines, for the normal equations at each frequency
        guard let sums = FrequencySums(times: t, first: first, step: step, count: count) else { return nil }
        var ofWeights: [(cos: [Double], sin: [Double])] = [], ofValues = ofWeights
        let weighted = vDSP.multiply(weights, y)
        for k in 1...(2 * harmonics) {
            guard !Task.isCancelled else { return nil }
            ofWeights.append(sums.of(weights, harmonic: k))
            if k <= harmonics { ofValues.append(sums.of(weighted, harmonic: k)) }
        }
        guard !Task.isCancelled, let differences = FrequencySums(times: t, first: 0, step: step, count: Int((2 * high / step).rounded(.up)) + 2) else { return nil }
        let seen = differences.of(weights, harmonic: 1)
        (window, width) = (zip(seen.cos, seen.sin).map { min($0 * $0 + $1 * $1, 1) }, 1 / span)
        guard !Task.isCancelled else { return nil }
        let power = Self.solve(ofWeights, ofValues, count: count, harmonics: harmonics).map { min(max($0 / variance, 0), 1) }
        self.power = power

        let highest = Self.highest(power)
        // A sinusoid alone, for the peaks that come only of the other harmonics to be told apart
        let single = harmonics == 1 ? [] : Self.highest(Self.solve(ofWeights, ofValues, count: count, harmonics: 1)).prefix(3)
        let (first, step) = (first, step), deviation = Self.deviation(t, weights)
        let fit = PeriodFit(bands, hasErrors: hasErrors, harmonics: max(harmonics, Self.leastFitted), trend: trendWindow.map { ($0, LightCurve.day(curve.timeUnit)) })
        guard let ranked = fit.rank(highest.map { first + step * Double($0) }, others: single.map { first + step * Double($0) }, within: low...high), let best = ranked.first?.fit else { return nil }
        let scale = fit.scale(best)
        peaks = ranked.map { peak, its in
            let i = min(max(Int(((its.frequency - first) / step).rounded()), 0), power.count - 1)
            let height = power[peak.map { highest[$0] } ?? (max(i - 2, 0)...min(i + 2, power.count - 1)).max { power[$0] < power[$1] }!]
            return Peak(period: 1 / its.frequency, error: its.error.map { $0 * scale.squareRoot() / (its.frequency * its.frequency) }, explained: 1 - its.chi2 / fit.whole,
                        isAmbiguous: its.frequency != best.frequency && its.sinusoid > best.sinusoid / 2 && (its.chi2 - best.chi2) / scale < PeriodFit.ambiguous, power: height,
                        falseAlarm: harmonics == 1 ? Self.falseAlarm(height, points: t.count - bands.count + 1, highest: high, deviation: deviation) : nil)
        }
    }

    /// The one next to a frequency, if there is any.
    public func peak(at frequency: Double) -> Peak? {
        peaks.min { abs(1 / $0.period - frequency) < abs(1 / $1.period - frequency) }.flatMap { abs(1 / $0.period - frequency) < width / 2 ? $0 : nil }
    }

    /// Places of the highest peaks.
    private static func highest(_ power: [Double]) -> [Int] {
        let peaks = power.indices.dropFirst().dropLast().filter { power[$0] > power[$0 - 1] && power[$0] >= power[$0 + 1] }.sorted { power[$0] > power[$1] }
        return peaks.isEmpty ? [power.indices.max { power[$0] < power[$1] }!] : Array(peaks.prefix(maxPeaks))
    }

    private static func deviation(_ t: [Double], _ weights: [Double]) -> Double {
        let mean = vDSP.dot(t, weights)
        return zip(t, weights).reduce(0) { $0 + ($1.0 - mean) * ($1.0 - mean) * $1.1 }.squareRoot()
    }

    static func falseAlarm(_ power: Double, points: Int, highest: Double, deviation: Double) -> Double {
        let n = Double(points), nh = n - 1, nk = n - 3
        guard power < 1 else { return 0 }
        let single = pow(1 - power, 0.5 * nk), gamma = (2 / nh).squareRoot() * exp(lgamma(nh / 2) - lgamma((nh - 1) / 2))
        let tau = gamma * highest * (4 * Double.pi).squareRoot() * deviation * pow(1 - power, 0.5 * (nk - 1)) * (0.5 * nh * power).squareRoot()
        return single * exp(-tau) - expm1(-tau)
    }

    /// How much the squares of the deviations are reduced by the fit at each frequency.
    private static func solve(_ w: [(cos: [Double], sin: [Double])], _ v: [(cos: [Double], sin: [Double])], count: Int, harmonics n: Int) -> [Double] {
        let size = 2 * n
        var result = [Double](repeating: 0, count: count), a = [Double](repeating: 0, count: size * size), b = [Double](repeating: 0, count: size)
        var c = [Double](repeating: 1, count: size + 1), s = [Double](repeating: 0, count: size + 1)
        a.withUnsafeMutableBufferPointer { a in b.withUnsafeMutableBufferPointer { b in c.withUnsafeMutableBufferPointer { c in s.withUnsafeMutableBufferPointer { s in
            for i in 0..<count {
                for k in 1...size { (c[k], s[k]) = (w[k - 1].cos[i], w[k - 1].sin[i]) }
                // The cosines first, then the sines; the mean is taken out of both
                for p in 1...n {
                    (b[p - 1], b[n + p - 1]) = (v[p - 1].cos[i], v[p - 1].sin[i])
                    for q in 1...n {
                        let d = abs(p - q), sine = p >= q ? s[d] : -s[d]
                        if q <= p {
                            a[(p - 1) * size + q - 1] = (c[d] + c[p + q]) / 2 - c[p] * c[q]
                            a[(n + p - 1) * size + n + q - 1] = (c[d] - c[p + q]) / 2 - s[p] * s[q]
                        }
                        a[(n + p - 1) * size + q - 1] = (s[p + q] + sine) / 2 - s[p] * c[q]
                    }
                }
                // By Cholesky, without what the times cannot tell from the rest, as the sine at half the frequency of equal steps
                var explained = 0.0
                for p in 0..<size {
                    var pivot = a[p * size + p]
                    for k in 0..<p { pivot -= a[p * size + k] * a[p * size + k] }
                    guard pivot > 1e-5 else {
                        for r in p..<size { a[r * size + p] = 0 }
                        continue
                    }
                    let root = pivot.squareRoot()
                    var value = b[p]
                    for k in 0..<p { value -= a[p * size + k] * b[k] }
                    b[p] = value / root
                    explained += b[p] * b[p]
                    for r in (p + 1)..<max(size, p + 1) {
                        var sum = a[r * size + p]
                        for k in 0..<p { sum -= a[r * size + k] * a[p * size + k] }
                        a[r * size + p] = sum / root
                    }
                    a[p * size + p] = root
                }
                result[i] = explained
            }
        } } } }
        return result
    }

    // MARK: Aliases

    private func window(at difference: Double) -> Double {
        let at = abs(difference) / step, i = Int(at)
        return i + 1 < window.count ? window[i] + (window[i + 1] - window[i]) * (at - Double(i)) : 0
    }

    /// Height at a frequency. Zero if it is out of the range.
    private func height(at frequency: Double) -> Double {
        let place = ((frequency - first) / step).rounded()
        guard place >= 0, place < Double(power.count) else { return 0 }
        return power[max(Int(place) - 2, 0)...min(Int(place) + 2, power.count - 1)].max()!
    }

    /// Its power at each frequency, if there was nothing but this period: that of each of its harmonics, seen again wherever the times make it.
    public func expected(for period: Double) -> [Double] {
        let harmonics = (1...fittedHarmonics).map { (frequency: Double($0) / period, height: height(at: Double($0) / period)) }.filter { $0.height > 0 }
        // A sinusoid is one of the same negative frequency as well
        return power.indices.map { i in
            let frequency = frequency(i)
            return harmonics.reduce(0) { max($0, $1.height * max(window(at: frequency - $1.frequency), window(at: frequency + $1.frequency))) }
        }
    }

    /// The harmonic that is the highest: the second one if there are two waves in a cycle.
    public func strongest(of period: Double) -> Int { (1...fittedHarmonics).max { height(at: Double($0) / period) < height(at: Double($1) / period) }! }

    /// How well the times repeat with this frequency, within the width of a peak. Zero if it is of the peak of the window itself.
    private func repetition(_ frequency: Double) -> Double {
        guard abs(frequency) > 2 * width else { return 0 }
        return stride(from: -1, through: 1, by: 0.2).map { window(at: frequency + $0 * width) }.max()!
    }

    /// Whether it is enough for a signal to be seen again so far from its own one.
    private func isRepeated(_ frequency: Double) -> Bool { repetition(frequency) > 0.1 }

    /// A period that another one is seen at too, by how many cycles a day and a year they differ. One of each is a cycle in a sidereal day: a star seen all year
    /// at about the same sidereal time has this alias higher than that of the usual day.
    public struct Alias: Sendable {
        public let period: Double, days: Int, years: Int
        let repetition: Double

        public var name: String {
            [(days, "d"), (years, "yr")].filter { $0.0 != 0 }.map { ($0.0 < 0 ? "−" : "+") + "\(abs($0.0))/\($0.1)" }.joined(separator: " ")
        }
    }

    /// All that the times allow. Those by years are told from the others only if there are a few of these.
    private func allAliases(of period: Double, day: Double) -> [Alias] {
        let last = frequency(power.count - 1), year = 365.25 * day
        return (-2...2).flatMap { days in
            (1 / year > 2 * width ? -3...3 : 0...0).compactMap { years in
                let shift = Double(days) / day + Double(years) / year, frequency = abs(1 / period + shift), repetition = repetition(shift)
                return repetition > 0.1 && frequency >= first && frequency <= last ? Alias(period: 1 / frequency, days: days, years: years, repetition: repetition) : nil
            }
        }
    }

    /// The periods that this one is seen at too, if it was observed at the same time of the day, usual or sidereal, or between them: for each number of cycles a day the strongest one.
    /// - Parameter day: In the units of the times.
    public func aliases(of period: Double, day: Double) -> [Alias] {
        let all = allAliases(of: period, day: day)
        return [-2, -1, 1, 2].compactMap { days in all.filter { $0.days == days && (0...abs(days)).contains($0.years * days.signum()) }.max { $0.repetition < $1.repetition } }
    }

    /// What another period is to this one, within the width of a peak: a multiple, a harmonic, or an alias of these, by how many cycles a day and a year they differ. Nil if nothing.
    /// - Parameter day: Nil if it is not known.
    public func relation(_ other: Double, to period: Double, day: Double?) -> String? {
        for k in 2...3 where abs(1 / other - 1 / period / Double(k)) < width / 2 { return "\(k)P" }
        for k in 1...fittedHarmonics {
            let part = period / Double(k), name = k == 1 ? "" : "P/\(k)"
            if k > 1, abs(1 / other - 1 / part) < width / 2 { return name }
            guard let day else { continue }
            func distance(_ alias: Alias) -> Double { abs(1 / alias.period - 1 / other) }
            let alias = allAliases(of: part, day: day).filter { distance($0) < width }.min { distance($0) < distance($1) }?.name
            if let alias { return k == 1 ? alias : name + " " + alias }
        }
        return nil
    }

    /// The periods that the times themselves have, where peaks are often not real: of the day, its parts and the year.
    public func sampling(day: Double) -> [(period: Double, name: String)] {
        let last = frequency(power.count - 1)
        return [(day / 3, "⅓ d"), (day / 2, "½ d"), (day, "1 d"), (365.25 * day, "1 yr")].filter { 1 / $0.0 >= first && 1 / $0.0 <= last && isRepeated(1 / $0.0) }
    }

    // MARK: Folding

    /// From 0 to 1, being 0 at the epoch.
    public static func phases(_ times: [Double], period: Double, epoch: Double) -> [Double] {
        times.map { time in
            let cycles = (time - epoch) / period, phase = cycles - cycles.rounded(.down)
            return phase < 1 ? phase : 0
        }
    }

    /// The median in each part of the cycle that has enough points, with its error by their scatter.
    public static func medians(phases: [Double], values: [Double]) -> (phases: [Double], values: [Double], errors: [Double]) {
        var result: (phases: [Double], values: [Double], errors: [Double]) = ([], [], [])
        let known = zip(phases, values).filter { $0.0.isFinite && $0.1.isFinite }, parts = min(max(known.count / 10, 5), 50)
        var sorted = [[Double]](repeating: [], count: parts)
        for (phase, value) in known { sorted[min(max(Int(phase * Double(parts)), 0), parts - 1)].append(value) }
        for (i, part) in sorted.enumerated() where part.count >= 3 {
            let median = median(part)
            result.phases.append((Double(i) + 0.5) / Double(parts))
            result.values.append(median)
            // Of a median of normally distributed values
            result.errors.append(1.4826 * 1.2533 * Self.median(part.map { abs($0 - median) }) / Double(part.count).squareRoot())
        }
        return result
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted(), n = sorted.count
        return n == 0 ? .nan : n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
    }
}

/// Sums of values times the sines and the cosines at many equally spaced frequencies, for any times: the values are spread over a regular grid by a smooth kernel,
/// for the fast Fourier transform to be used, and its result is divided by the transform of the kernel (Barnett et al. 2019). Good to about 1e-6 of the sum of the values.
private final class FrequencySums {
    private let times: [Double], first, step: Double, count, size: Int, log2n: vDSP_Length
    private let setup: FFTSetupD
    /// One over the transform of the kernel, by how far a frequency is from the middle one.
    private let correction: [Double]

    private static let width = 8, sharpness = 2.3 * 8

    private static func kernel(_ z: Double) -> Double {
        let inside = 1 - z * z
        return inside > 0 ? exp(sharpness * (inside.squareRoot() - 1)) : 0
    }

    init?(times: [Double], first: Double, step: Double, count: Int) {
        (self.times, self.first, self.step, self.count) = (times, first, step, count)
        var log2n: vDSP_Length = 6
        while 1 << log2n < 2 * count { log2n += 1 }
        guard let setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        (self.setup, self.log2n, size) = (setup, log2n, 1 << log2n)
        // It is smooth, so the values between come from a table
        let nodes = 100, intervals = 8192, farthest = Double(count / 2 + 1), half = Double(Self.width) / 2, size = Double(size)
        let kernels = (0...nodes).map { Self.kernel(Double($0) / Double(nodes)) * ($0 == 0 ? 0.5 : 1) }
        let table = (0...(intervals + 1)).map { i -> Double in
            let angle = 2 * Double.pi * half * farthest * Double(i) / Double(intervals) / size
            var sum = 0.0
            for (k, kernel) in kernels.enumerated() { sum += kernel * cos(angle * Double(k) / Double(nodes)) }
            return 1 / (2 * half * sum / Double(nodes))
        }
        correction = (0...(count / 2 + 1)).map { m in
            let at = Double(m) / farthest * Double(intervals), i = Int(at)
            return table[i] + (table[i + 1] - table[i]) * (at - Double(i))
        }
    }

    deinit { vDSP_destroy_fftsetupD(setup) }

    /// - Parameter harmonic: What the frequencies are multiplied by.
    func of(_ values: [Double], harmonic: Int) -> (cos: [Double], sin: [Double]) {
        let middle = count / 2, central = (first + step * Double(middle)) * Double(harmonic), step = step * Double(harmonic), half = Double(Self.width) / 2, mask = size - 1
        var real = [Double](repeating: 0, count: size), imaginary = real
        var cosines = [Double](repeating: 0, count: count), sines = cosines
        real.withUnsafeMutableBufferPointer { real in imaginary.withUnsafeMutableBufferPointer { imaginary in
            for (time, value) in zip(times, values) {
                let turns = central * time, angle = 2 * Double.pi * (turns - turns.rounded(.down))
                let (re, im) = (value * cos(angle), value * sin(angle))
                let along = step * time, place = (along - along.rounded(.down)) * Double(size)
                var i = Int((place - half).rounded(.up))
                while Double(i) <= place + half {
                    let weight = Self.kernel((Double(i) - place) / half)
                    real[i & mask] += re * weight
                    imaginary[i & mask] += im * weight
                    i += 1
                }
            }
            var split = DSPDoubleSplitComplex(realp: real.baseAddress!, imagp: imaginary.baseAddress!)
            vDSP_fft_zipD(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Inverse))
            for i in 0..<count {
                let mode = i - middle, factor = correction[abs(mode)]
                cosines[i] = real[mode & mask] * factor
                sines[i] = imaginary[mode & mask] * factor
            }
        } }
        return (cosines, sines)
    }
}
