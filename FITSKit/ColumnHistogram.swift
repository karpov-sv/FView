import Foundation

/// Where the bins of a histogram are.
public struct HistogramBins: Sendable, Equatable {
    /// One more than there are bins. Each has its lower edge, and the last one also the upper.
    public let edges: [Double]
    /// Whether they have whole numbers, the edges being between these.
    public let isOfIntegers: Bool

    public static let most = 1000
    /// When the number of them is not given: a few outliers would make it as large as one likes.
    static let mostAutomatic = 300

    public var count: Int { edges.count - 1 }

    /// - Parameters:
    ///   - range: What to cover. Nil for all the values.
    ///   - count: Nil to choose it, as `auto` of numpy does: by Freedman and Diaconis, and by Sturges for few values. Integers may get fewer of them, for
    ///     each to have as many whole numbers.
    ///   - isLogarithmic: Whether they are equal in the logarithm. Only positive values have a place then.
    public init?(_ values: [Double], range: ClosedRange<Double>? = nil, count: Int? = nil, isOfIntegers: Bool = false, isLogarithmic: Bool = false) {
        var taken: [Double] = []
        taken.reserveCapacity(values.count)
        for value in values where value.isFinite && (!isLogarithmic || value > 0) && range?.contains(value) ?? true { taken.append(value) }
        guard var low = taken.min(), var high = taken.max() else { return nil }
        // Whole numbers larger than that have nothing between them, and columns of integers may be scaled
        let isOfIntegers = isOfIntegers && max(abs(low), abs(high)) < 1e15 && taken.allSatisfy { $0 == $0.rounded() }
        if let range {
            if isOfIntegers { (low, high) = (max(range.lowerBound.rounded(.up), -1e15), min(range.upperBound.rounded(.down), 1e15)) } else { (low, high) = (range.lowerBound, range.upperBound) }
            if isLogarithmic, low <= 0 { return nil }
        }
        self.isOfIntegers = isOfIntegers
        let wanted = count.map { min(max($0, 1), Self.most) }
        if isOfIntegers, !isLogarithmic {
            let span = high - low + 1, count = wanted ?? Self.automaticCount(taken, span: high - low)
            let width = max((span / Double(count)).rounded(.up), 1), number = Int((span / width).rounded(.up))
            edges = (0...number).map { low - 0.5 + Double($0) * width }
            return
        }
        if isOfIntegers { (low, high) = (low - 0.5, high + 0.5) }
        // One is enough then, whatever it is widened to
        let isSingle = low == high
        if low == high { (low, high) = isLogarithmic ? (low / 1.1, high * 1.1) : (low - max(0.5, abs(low) * 1e-3), high + max(0.5, abs(high) * 1e-3)) }
        let start = isLogarithmic ? log10(low) : low, end = isLogarithmic ? log10(high) : high
        guard (end - start).isFinite, end > start else { return nil }
        let number = wanted ?? (isSingle ? 1 : Self.automaticCount(isLogarithmic ? taken.map { log10($0) } : taken, span: end - start))
        let step = (end - start) / Double(number)
        var edges = (0...number).map { i -> Double in
            let at = start + Double(i) * step
            return i == 0 ? low : i == number ? high : isLogarithmic ? pow(10, at) : at
        }
        if isOfIntegers {
            // Those at small numbers would have nothing in them
            edges = edges.map { ($0 - 0.5).rounded() + 0.5 }
            edges = edges.enumerated().filter { $0.offset == 0 || $0.element > edges[$0.offset - 1] }.map(\.element)
        }
        // There may be no numbers left between the edges
        guard zip(edges, edges.dropFirst()).allSatisfy({ $0 < $1 }) else {
            self.edges = [low, high]
            return
        }
        self.edges = edges
    }

    private static func automaticCount(_ values: [Double], span: Double) -> Int {
        guard span > 0, values.count > 1 else { return 1 }
        // The quartiles do not need all of them
        let every = max(values.count / 1_000_000, 1)
        let sorted = (every == 1 ? values : stride(from: 0, to: values.count, by: every).map { values[$0] }).sorted()
        func quantile(_ part: Double) -> Double {
            let at = part * Double(sorted.count - 1), i = Int(at), next = min(i + 1, sorted.count - 1)
            return sorted[i] + (sorted[next] - sorted[i]) * (at - Double(i))
        }
        let number = Double(values.count), sturges = span / (log2(number) + 1), freedman = 2 * (quantile(0.75) - quantile(0.25)) / cbrt(number)
        let width = freedman > 0 ? min(freedman, sturges) : sturges
        return Int(min((span / width).rounded(.up), Double(mostAutomatic)))
    }

    /// Which of them has a value. Nil if none does.
    public func index(of value: Double) -> Int? {
        guard value >= edges[0], value <= edges[count] else { return nil }
        var low = 0, high = count
        while high - low > 1 {
            let middle = (low + high) / 2
            if edges[middle] <= value { low = middle } else { high = middle }
        }
        return low
    }

    public func counts(_ values: some Sequence<Double>) -> [Int] {
        var counts = [Int](repeating: 0, count: count)
        for value in values { if let i = index(of: value) { counts[i] += 1 } }
        return counts
    }
}

/// How many rows of a table have each of the values of a column.
public struct ColumnHistogram: Sendable {
    public let bins: HistogramBins
    public let counts: [Int]
    /// Of the rows left out by the filter too. Nil if they are not to be shown.
    public let all: [Int]?
    /// Of the rows taken: in the bins, without a value, and with one that has no place in them.
    public let total, undefined, outside: Int

    /// - Parameters:
    ///   - rows: Which of the values to take. Nil for all.
    ///   - withAll: Whether to count all of them too, in bins that are then for all.
    public init?(_ values: [Double], rows: [Int]?, withAll: Bool, range: ClosedRange<Double>? = nil, count: Int? = nil, isOfIntegers: Bool, isLogarithmic: Bool) {
        let taken = rows.map { $0.map { values[$0] } } ?? values
        guard let bins = HistogramBins(withAll ? values : taken, range: range, count: count, isOfIntegers: isOfIntegers, isLogarithmic: isLogarithmic) else { return nil }
        self.bins = bins
        counts = bins.counts(taken)
        all = withAll ? bins.counts(values) : nil
        total = counts.reduce(0, +)
        undefined = taken.reduce(0) { $0 + ($1.isFinite ? 0 : 1) }
        outside = taken.count - total - undefined
    }
}
