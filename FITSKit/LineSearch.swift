import Foundation

/// Finds the lines of a spectrum over its continuum, and fits them.
///
/// The spectrum without the continuum is compared with lines of all widths. The strongest ones are fitted, those that overlap together,
/// and it is done anew with what is left, for the narrow ones over the broad ones, and for those blended.
public enum LineSearch {
    public struct Options: Sendable, Equatable {
        public enum Kind: String, CaseIterable, Sendable { case all, emission, absorption }

        public var kind = Kind.all
        /// In the deviations of the noise, for a line as a whole.
        public var threshold = 5.0

        public init(kind: Kind = .all, threshold: Double = 5) { (self.kind, self.threshold) = (kind, threshold) }

        fileprivate func allows(_ amplitude: Double) -> Bool { kind == .all || (amplitude > 0) == (kind == .emission) }
    }

    struct Candidate {
        var amplitude, center, fwhm: Double
        var significance: Double
    }


    /// Lines fitted together at the most.
    private static let most = 6
    private static let passes = 6

    /// Those that overlap are together.
    /// - Parameters:
    ///   - known: Lines fitted already, which are left as they are.
    ///   - ignored: Where there is other absorption: that no broader than these is not looked for.
    public static func lines(x: [Double], y: [Double], error: [Double]? = nil, continuum: Continuum, known: [LineFit] = [], ignored: [ClosedRange<Double>] = [],
                             shape: LineFit.Shape = .gaussian, options: Options = Options()) -> [[LineFit]] {
        var points = x.indices.filter { x[$0].isFinite && y[$0].isFinite && continuum.value(at: x[$0]).isFinite }
        if let error {
            let trusted = points.filter { error[$0].isFinite && error[$0] > 0 }
            if !trusted.isEmpty { points = trusted } else if points.isEmpty { return [] }
        }
        guard points.count >= 20 else { return [] }
        points.sort { x[$0] < x[$1] }
        let xs = points.map { x[$0] }
        let rest = points.map { i in y[i] - continuum.value(at: x[i]) - known.reduce(0) { $0 + $1.light(at: x[i]) } }
        let noise = noise(rest), correlation = LineFit.correlation(rest), errors = error.map { error in points.map { error[$0] } }
        let sigma: [Double]
        if let errors, errors.allSatisfy({ $0 > 0 }) { sigma = errors } else { sigma = noise }

        var found: [[LineFit]] = [], left = rest, wrong: [Candidate] = []
        for pass in 0..<passes {
            let lines = found.flatMap { $0 }
            var new = candidates(xs, left, sigma, continuum, wrong, options).filter { candidate in 
                candidate.amplitude > 0 || !ignored.contains { $0.contains(candidate.center) && candidate.fwhm < $0.upperBound - $0.lowerBound }
            }
            if pass > 0 {
                // What is left of a line of another shape is not one more
                new = new.filter { new in
                    let light = lines.reduce(0) { $0 + $1.light(at: new.center) }
                    return abs(new.amplitude) > (new.amplitude * light > 0 ? 0.2 : 0.5) * abs(light) && lines.allSatisfy { line in
                        let isSame = new.amplitude * line.amplitude.value > 0
                        return abs(new.center - line.center.value) > 1.5 * line.fwhm.value || abs(new.amplitude) > (isSame ? 0.15 : 0.5) * abs(line.amplitude.value)
                    }
                }
            }
            if new.isEmpty { break }
            let all = lines.map(Candidate.init) + new
            found = fit(all, xs, rest, errors == nil ? nil : sigma, noise, correlation, continuum, shape, options, kept: found)
            // Those that are broader than they seemed may be together now
            let again = found.flatMap { $0 }.map(Candidate.init)
            if groups(again).count < found.count { found = fit(again, xs, rest, errors == nil ? nil : sigma, noise, correlation, continuum, shape, options, kept: found) }
            // Many lines together may look as a broad one, but not in detail
            let bad = found.flatMap { group in group.filter { isRough($0, in: group, xs, rest, noise) } }
            if !bad.isEmpty {
                // Neither they, nor what they began with
                wrong += bad.map(Candidate.init) + new.filter { new in bad.contains { abs($0.center.value - new.center) < $0.fwhm.value && new.fwhm > 0.4 * $0.fwhm.value } }
                found = found.map { group in group.filter { !bad.contains($0) } }.filter { !$0.isEmpty }
            }
            left = zip(xs, rest).map { x, y in y - found.reduce(0) { $0 + $1.reduce(0) { $0 + $1.light(at: x) } } }
        }
        return found
    }

    /// Whether a line does not follow the points, though these are not that noisy.
    private static func isRough(_ line: LineFit, in group: [LineFit], _ x: [Double], _ y: [Double], _ noise: [Double]) -> Bool {
        let its = x.partition { $0 >= line.center.value - line.fwhm.value / 2 }..<x.partition { $0 > line.center.value + line.fwhm.value / 2 }
        guard its.count >= 8 else { return false }
        var squares = 0.0, usual = 0.0
        for i in its {
            let left = y[i] - group.reduce(0) { $0 + $1.light(at: x[i]) }
            squares += left * left
            usual += noise[i]
        }
        let scatter = (squares / Double(its.count)).squareRoot(), height = max(abs(line.amplitude.value), abs(group.reduce(0) { $0 + $1.light(at: line.center.value) }))
        return scatter > 0.25 * height && scatter > 2 * usual / Double(its.count)
    }

    /// By the sixth differences around, as lines are smooth from a point to the next one, and noise is not.
    private static func noise(_ y: [Double]) -> [Double] {
        let weights: [Double] = [1, -6, 15, -20, 15, -6, 1], norm = 924.0.squareRoot(), n = y.count
        var differences = [Double](repeating: 0, count: n)
        for i in 3..<(n - 3) {
            var sum = 0.0
            for j in 0..<7 { sum += weights[j] * y[i + j - 3] }
            differences[i] = abs(sum) / norm
        }
        for i in 0..<3 { (differences[i], differences[n - 1 - i]) = (differences[3], differences[n - 4]) }
        let largest = y.reduce(0) { max($0, abs($1)) }, least = max(largest * 1e-7, .leastNormalMagnitude)
        return blocks(differences, size: 100) { max($0.sorted()[$0.count / 2] / 0.6745, least) }
    }

    /// A quantity of the values around, between the middles of blocks.
    private static func blocks(_ values: [Double], size: Int, _ quantity: ([Double]) -> Double) -> [Double] {
        let n = values.count, count = max(n / size, 1), width = Double(n) / Double(count)
        let found = (0..<count).map { k in quantity(Array(values[max(0, Int((Double(k) - 0.5) * width))..<min(n, Int((Double(k) + 1.5) * width))])) }
        return (0..<n).map { i in
            let place = min(max((Double(i) + 0.5) / width - 0.5, 0), Double(count - 1)), k = min(Int(place), max(count - 2, 0))
            return count == 1 ? found[0] : found[k] + (found[k + 1] - found[k]) * (place - Double(k))
        }
    }

    // MARK: Search

    private struct Peak {
        /// In points, as the width is.
        let place, width: Double
        let level: Int, index: Int
        let amplitude, significance: Double
    }

    /// Where lines of some width stand out most, the strongest first.
    /// - Parameter wrong: Those that were none, for the narrower ones to be found there.
    private static func candidates(_ x: [Double], _ y: [Double], _ sigma: [Double], _ continuum: Continuum, _ wrong: [Candidate], _ options: Options) -> [Candidate] {
        // For the broader ones points are put together, by two each time
        var sums = zip(y, sigma).map { $0 / ($1 * $1) }, weights = sigma.map { 1 / ($0 * $0) }, scale = 1.0
        var peaks: [Peak] = [], outputs: [[Double]] = []
        func position(_ place: Double) -> Double {
            let place = min(max(place, 0), Double(x.count - 1)), i = min(Int(place), x.count - 2)
            return x[i] + (x[i + 1] - x[i]) * (place - Double(i))
        }
        while sums.count >= 12 {
            for width in scale == 1 ? [2, 2 * 2.0.squareRoot(), 4, 4 * 2.0.squareRoot()] : [4, 4 * 2.0.squareRoot()] {
                let reach = Int(width * 2.5) + 1, n = sums.count
                let profile = (-reach...reach).map { LineFit.Shape.gaussian.value(Double($0) / width) }
                var output = [Double](repeating: 0, count: n), amplitudes = output, plain = output
                for i in 0..<n {
                    // Over the continuum, and over what is around, for bumps of the former not to be lines
                    var top = 0.0, bottom = 0.0, all = 0.0, weight = 0.0, line = 0.0
                    for j in max(-reach, -i)...min(reach, n - 1 - i) {
                        let p = profile[j + reach], w = weights[i + j]
                        top += p * sums[i + j]
                        bottom += p * p * w
                        all += sums[i + j]
                        weight += w
                        line += p * w
                    }
                    guard bottom > 0 else { continue }
                    (plain[i], amplitudes[i]) = (top / bottom.squareRoot(), top / bottom)
                    let rest = bottom - line * line / weight
                    if rest > 1e-9 * bottom { output[i] = (top - all * line / weight) / rest.squareRoot() }
                }
                // More than the noise of single points, if that is not independent, or there are other lines everywhere
                let scatter = blocks(output, size: max(Int(40 * width), 100)) { values in
                    let sides = [values.filter { $0 > 0 }, values.filter { $0 < 0 }.map { -$0 }].filter { $0.count * 5 > values.count }.map { $0.sorted()[$0.count / 2] }
                    return max((sides.min() ?? values.map(abs).sorted()[values.count / 2]) / 0.6745, 1)
                }
                for i in 0..<n {
                    output[i] /= scatter[i]
                    if output[i] * plain[i] <= 0 { output[i] = 0 } else if abs(plain[i]) < abs(output[i]) { output[i] = plain[i] }
                }
                for i in 0..<n where abs(output[i]) >= options.threshold && options.allows(output[i]) {
                    let sign = output[i] > 0 ? 1.0 : -1.0
                    guard i == 0 || sign * output[i - 1] < sign * output[i], i == n - 1 || sign * output[i + 1] <= sign * output[i] else { continue }
                    let place = (Double(i) + 0.5) * scale - 0.5, center = position(place), size = position(place + width * scale / 2) - position(place - width * scale / 2)
                    // Broader ones are details of the continuum
                    guard size > 0, size <= continuum.longest(at: center), wrong.allSatisfy({ abs(center - $0.center) > $0.fwhm || size < 0.8 * $0.fwhm }) else { continue }
                    peaks.append(Peak(place: place, width: width * scale, level: outputs.count, index: i, amplitude: amplitudes[i], significance: abs(output[i])))
                }
                outputs.append(output)
            }
            let half = sums.count / 2
            sums = (0..<half).map { sums[2 * $0] + sums[2 * $0 + 1] }
            weights = (0..<half).map { weights[2 * $0] + weights[2 * $0 + 1] }
            scale *= 2
        }

        var chosen: [Peak] = []
        for peak in peaks.sorted(by: { $0.significance > $1.significance }) {
            guard chosen.allSatisfy({ abs($0.place - peak.place) > 0.6 * max($0.width, peak.width) }) else { continue }
            // Two lines of a half of its width, with a gap between them, are not a broad one
            let parts = peaks.filter { part in
                part.level == peak.level - 2 && (part.amplitude > 0) == (peak.amplitude > 0) && abs(part.place - peak.place) < 0.8 * peak.width && part.significance > 0.4 * peak.significance
            }.sorted { $0.place < $1.place }
            let isSplit = zip(parts, parts.dropFirst()).contains { a, b in
                a.index + 1 < b.index && outputs[a.level][(a.index + 1)..<b.index].map(abs).min()! < min(a.significance, b.significance) - 3
            }
            if isSplit { continue }
            chosen.append(peak)
        }
        return chosen.map { peak in
            Candidate(amplitude: peak.amplitude, center: position(peak.place), fwhm: position(peak.place + peak.width / 2) - position(peak.place - peak.width / 2), significance: peak.significance)
        }
    }

    // MARK: Fit

    /// - Parameter kept: Groups fitted already, which stay if nothing is added to them.
    private static func fit(_ candidates: [Candidate], _ x: [Double], _ y: [Double], _ error: [Double]?, _ noise: [Double], _ correlation: [Double], _ continuum: Continuum, _ shape: LineFit.Shape, _ options: Options, kept: [[LineFit]]) -> [[LineFit]] {
        let groups = groups(candidates)
        func light(_ line: Candidate, _ x: Double) -> Double {
            let u = (x - line.center) / line.fwhm
            return abs(u) > 20 ? 0 : line.amplitude * shape.value(u)
        }
        var result: [[LineFit]] = []
        for (i, group) in groups.enumerated() {
            if let same = kept.first(where: { $0.map(\.center.value).sorted() == group.map(\.center) }) {
                result.append(same)
                continue
            }
            var starts = group, before: [LineFit]?
            let others = groups.indices.filter { $0 != i }.flatMap { groups[$0] }
            for round in 0..<8 where !starts.isEmpty {
                let low = starts.map { $0.center - 1.5 * $0.fwhm }.min()!, high = starts.map { $0.center + 1.5 * $0.fwhm }.max()!
                var first = x.partition { $0 >= low }, last = x.partition { $0 > high }
                while last - first < 3 * starts.count + 6, first > 0 || last < x.count { (first, last) = (max(first - 1, 0), min(last + 1, x.count)) }
                let part = first..<last, near = others.filter { $0.center + 3 * $0.fwhm > x[first] && $0.center - 3 * $0.fwhm < x[last - 1] }
                let values = part.map { i in y[i] - near.reduce(0) { $0 + light($1, x[i]) } }
                let fits = LineFit.lines(x: Array(x[part]), light: values, error: error.map { Array($0[part]) }, correlation: correlation, over: continuum, starts: starts.map { ($0.amplitude, $0.center, $0.fwhm) }, shape: shape)
                let step = (x[last - 1] - x[first]) / Double(part.count - 1)
                let isGood = fits.map { line in
                    options.allows(line.amplitude.value) && abs(line.flux.value) > 3 * line.flux.error && abs(line.amplitude.value) > 3 * line.amplitude.error
                        && line.range.contains(line.center.value) && line.fwhm.value > step && line.fwhm.value < 1.5 * continuum.longest(at: line.center.value)
                }
                if !fits.isEmpty, isGood.allSatisfy({ $0 }) {
                    // Of a line much broader than it seemed only the top was fitted
                    if round < 7, zip(starts, fits).contains(where: { $1.fwhm.value > 1.3 * $0.fwhm }) {
                        if before == nil { before = fits }
                        starts = fits.map(Candidate.init)
                        continue
                    }
                    // Among many lines it may have taken the others too
                    if let narrow = before, fits.contains(where: { isRough($0, in: fits, Array(x[part]), values, Array(noise[part])) }) { result.append(narrow) } else { result.append(fits) }
                    break
                }
                if fits.count == starts.count, isGood.contains(true) {
                    starts = zip(starts, isGood).filter(\.1).map(\.0)
                } else {
                    // Without the weakest
                    let weakest = starts.indices.min { starts[$0].significance < starts[$1].significance }!
                    starts.remove(at: weakest)
                }
            }
        }
        return result
    }

    /// Those that overlap together.
    private static func groups(_ candidates: [Candidate]) -> [[Candidate]] {
        let sorted = candidates.sorted { $0.center < $1.center }
        var groups: [[Candidate]] = [], end = -Double.infinity
        for one in sorted {
            if one.center - 1.2 * one.fwhm < end { groups[groups.count - 1].append(one) } else { groups.append([one]) }
            end = max(end, one.center + 1.2 * one.fwhm)
        }
        // The larger ones are cut where the lines are the farthest
        var i = 0
        while i < groups.count {
            guard groups[i].count > most else { i += 1; continue }
            let group = groups[i], cut = (1..<group.count).max { a, b in
                func gap(_ k: Int) -> Double { (group[k].center - group[k - 1].center) / max(group[k].fwhm, group[k - 1].fwhm) * Double(min(k, group.count - k, 3)) }
                return gap(a) < gap(b)
            }!
            groups.replaceSubrange(i...i, with: [Array(group[..<cut]), Array(group[cut...])])
        }
        return groups
    }
}

private extension LineSearch.Candidate {
    init(_ line: LineFit) {
        self.init(amplitude: line.amplitude.value, center: line.center.value, fwhm: line.fwhm.value, significance: abs(line.flux.value / line.flux.error))
    }
}

private extension [Double] {
    /// The first one that satisfies it, all those after it doing the same.
    func partition(_ isAfter: (Double) -> Bool) -> Int {
        var (low, high) = (0, count)
        while low < high {
            let middle = (low + high) / 2
            if isAfter(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

extension Plot {
    /// The lines of its series over their continua, those that overlap together, with what is known already in each of them. Absorption in the bands of the atmosphere is not one.
    public func lines(over options: Continuum.Options, known: [Int: [LineFit]] = [:], shape: LineFit.Shape, search: LineSearch.Options) -> [(series: Int, lines: [LineFit])] {
        let ignored = atmosphere
        return zip(series.indices, continua(options)).flatMap { i, continuum -> [(series: Int, lines: [LineFit])] in
            guard let continuum else { return [] }
            return LineSearch.lines(x: series[i].x, y: series[i].y, error: series[i].error, continuum: continuum, known: known[i] ?? [], ignored: ignored, shape: shape, options: search).map { (i, $0) }
        }
    }
}
