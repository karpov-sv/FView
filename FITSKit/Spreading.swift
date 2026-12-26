import Foundation

/// Moves curves apart, for them to be plotted one above another without crossing.
public enum Spreading {
    /// What a curve takes in each part of the range: most of its points there, the odd ones not counting.
    private struct Band {
        var parts: [(low: Double, middle: Double, high: Double)?]
        let whole: (low: Double, high: Double)
    }

    private static let parts = 100
    /// Of a curve. More would not change the result.
    private static let maxPoints = 20_000

    private static func quantile(_ sorted: [Double], _ q: Double) -> Double { sorted[Int((Double(sorted.count - 1) * q).rounded())] }

    private static func band(_ curve: (x: [Double], y: [Double]), _ range: ClosedRange<Double>, isLogarithmic: Bool, isInverted: Bool) -> Band? {
        let size = range.upperBound - range.lowerBound
        var indices = curve.x.indices.filter { range.contains(curve.x[$0]) && curve.y[$0].isFinite }
        if indices.count > maxPoints {
            let step = indices.count / maxPoints + 1
            indices = stride(from: 0, to: indices.count, by: step).map { indices[$0] }
        }
        var values = [[Double]](repeating: [], count: parts)
        for i in indices { values[min(size > 0 ? Int((curve.x[i] - range.lowerBound) / size * Double(parts)) : 0, parts - 1)].append(curve.y[i]) }
        var bands = values.map { values -> (low: Double, middle: Double, high: Double)? in
            let sorted = values.sorted()
            return sorted.isEmpty ? nil : (quantile(sorted, 0.1), quantile(sorted, 0.5), quantile(sorted, 0.9))
        }
        if isLogarithmic {
            // Not by the logarithms of the points, as noise around zero has only a half of them. Where there is nothing but noise there is no level
            let known = bands.map { band in band.flatMap { $0.middle > 0 && $0.high < 3 * $0.middle ? $0 : nil } }
            bands = known.contains { $0 != nil } ? known : bands.map { band in band.flatMap { $0.middle > 0 ? $0 : nil } }
            bands = bands.map { band in
                band.map { band in
                    let middle = log10(band.middle), high = log10(band.high)
                    return (max(band.low > 0 ? log10(band.low) : -.infinity, 2 * middle - high), middle, high)
                }
            }
        }
        if isInverted { bands = bands.map { band in band.map { (-$0.high, -$0.middle, -$0.low) } } }
        let known = bands.compactMap { $0 }
        guard !known.isEmpty else { return nil }
        return Band(parts: bands, whole: (quantile(known.map(\.low).sorted(), 0.05), quantile(known.map(\.high).sorted(), 0.95)))
    }

    /// What to add to each curve, given from the top one to the bottom one, which stays where it is.
    ///
    /// They are compared at the same places, for those with the same slope to be close to each other. Where few of them cross, as at strong lines
    /// and noisy ends, is not taken into account.
    ///
    /// - Parameters:
    ///   - range: Where they are to be apart. Nil for everywhere.
    ///   - isLogarithmic: Whether the shifts are to be of the logarithms.
    ///   - isInverted: Whether the values grow downwards. The shifts are upwards still.
    public static func shifts(_ curves: [(x: [Double], y: [Double])], over range: ClosedRange<Double>? = nil, isLogarithmic: Bool = false, isInverted: Bool = false) -> [Double] {
        guard curves.count > 1 else { return curves.map { _ in 0 } }
        let xs = curves.lazy.flatMap(\.x).filter(\.isFinite)
        guard let range = range ?? xs.min().flatMap({ low in xs.max().map { low...$0 } }) else { return curves.map { _ in 0 } }
        let bands = curves.map { band($0, range, isLogarithmic: isLogarithmic, isInverted: isInverted) }, known = bands.compactMap { $0 }
        guard known.count > 1 else { return curves.map { _ in 0 } }

        // Some air between them, by how much they change themselves
        let sizes = known.map { $0.whole.high - $0.whole.low }.sorted(), size = sizes[sizes.count / 2]
        let highest = known.map { abs($0.whole.high) }.max()!
        let gap = size > 0 ? 0.15 * size : highest > 0 ? 0.1 * highest : 1

        func quantile(_ q: Double, _ upper: Band, _ lower: Band, _ difference: ((low: Double, middle: Double, high: Double), (low: Double, middle: Double, high: Double)) -> Double) -> Double? {
            let differences = zip(upper.parts, lower.parts).compactMap { upper, lower in upper.flatMap { upper in lower.map { difference(upper, $0) } } }.sorted()
            return differences.isEmpty ? nil : Self.quantile(differences, q)
        }
        /// How much higher one has to be for it to be over another. With nothing in common it is by the whole of them.
        func distance(_ upper: Band, _ lower: Band) -> Double { quantile(0.9, upper, lower) { $1.high - $0.low } ?? lower.whole.high - upper.whole.low }
        /// How much higher it is to be for them to be at the same level.
        func level(_ upper: Band, _ lower: Band) -> Double {
            quantile(0.5, upper, lower) { $1.middle - $0.middle } ?? (lower.whole.low + lower.whole.high - upper.whole.low - upper.whole.high) / 2
        }
        var shifts = [Double](repeating: 0, count: curves.count), below: [Int] = []
        for i in curves.indices.reversed() {
            guard let band = bands[i] else { continue }
            if let least = below.map({ distance(band, bands[$0]!) + shifts[$0] }).max() { shifts[i] = least + gap }
            below.append(i)
        }

        // What is seen is how far the levels are from each other: the same everywhere, if it does not take much more place
        let placed = Array(below.reversed()), pairs = Array(zip(placed, placed.dropFirst()))
        let levels = pairs.map { level(bands[$0]!, bands[$1]!) }
        let steps = zip(pairs, levels).map { shifts[$0.0] - shifts[$0.1] - $1 }
        if let least = steps.min(), let most = steps.max(), least > 0, most < 2 * least {
            // At one level, as when normalised, the shifts themselves are equal
            let isLevel = levels.allSatisfy { abs($0) < 0.1 * most }
            let step = !isLevel ? most : isLogarithmic ? log10(rounded(pow(10, most))) : rounded(most)
            for (n, (upper, lower)) in pairs.enumerated().reversed() { shifts[upper] = shifts[lower] + step + (isLevel ? 0 : levels[n]) }
        }
        // Out of the range they go with the one under them
        for i in curves.indices.reversed() where bands[i] == nil && i + 1 < curves.count { shifts[i] = shifts[i + 1] }
        return shifts
    }

    /// Up to a number with few digits.
    static func rounded(_ value: Double) -> Double {
        let unit = pow(10, floor(log10(value)))
        return ([1, 1.2, 1.5, 2, 2.5, 3, 4, 5, 6, 8].first { $0 * unit >= value * (1 - 1e-9) } ?? 10) * unit
    }
}
