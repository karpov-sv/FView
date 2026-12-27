import Foundation

/// An axis of a plot: places values along it, and chooses the ticks.
public struct PlotAxis {
    public struct Tick {
        public let value: Double
        public let label: String
    }

    public let range: ClosedRange<Double>
    public let isLogarithmic: Bool
    /// Power of ten that the labels of the ticks are to be multiplied by.
    public let exponent: Int

    /// Falls back to a linear scale if there is nothing positive in the range.
    public init(_ range: ClosedRange<Double>, isLogarithmic: Bool = false) {
        self.range = range
        self.isLogarithmic = isLogarithmic && range.lowerBound > 0
        let magnitude = max(abs(range.lowerBound), abs(range.upperBound))
        let power = magnitude > 0 ? Int(floor(log10(magnitude))) : 0
        exponent = self.isLogarithmic || (-3...6).contains(power) ? 0 : power
    }

    /// The range covering the values, with some space around. A logarithmic one has only the positive values.
    public init(covering values: some Sequence<Double>, isLogarithmic: Bool = false) {
        var extent = Extent()
        for value in values { extent.add(value) }
        self.init(extent, isLogarithmic: isLogarithmic)
    }

    /// For those of the points that are in a horizontal range.
    public init(covering curves: [(x: [Double], y: [Double])], over range: ClosedRange<Double>) {
        var extent = Extent()
        for (x, y) in curves {
            // There may be millions of them, each time that a plot is shown: plain loops are many times faster than sequences
            for i in 0..<min(x.count, y.count) where x[i] >= range.lowerBound && x[i] <= range.upperBound { extent.add(y[i]) }
        }
        self.init(extent, isLogarithmic: false)
    }

    /// Whether anything is to be seen in a horizontal range.
    public static func hasPoints(_ curves: [(x: [Double], y: [Double])], over range: ClosedRange<Double>) -> Bool {
        for (x, y) in curves {
            for i in 0..<min(x.count, y.count) where x[i] >= range.lowerBound && x[i] <= range.upperBound && y[i].isFinite { return true }
        }
        return false
    }

    /// Of the finite values, only the positive ones having a place on a logarithmic axis. Nil if there are none.
    public static func range(of values: [[Double]], isLogarithmic: Bool) -> ClosedRange<Double>? {
        var extent = Extent()
        for part in values { for value in part { extent.add(value) } }
        guard extent.low <= extent.high else { return nil }
        return (isLogarithmic && extent.high > 0 ? extent.lowPositive : extent.low)...extent.high
    }

    private struct Extent {
        var low = Double.infinity, high = -Double.infinity, lowPositive = Double.infinity

        @inline(__always)
        mutating func add(_ value: Double) {
            guard value.isFinite else { return }
            if value < low { low = value }
            if value > high { high = value }
            if value > 0, value < lowPositive { lowPositive = value }
        }
    }

    private init(_ extent: Extent, isLogarithmic: Bool) {
        var low = extent.low, high = extent.high
        let lowPositive = extent.lowPositive
        if isLogarithmic, high > 0 {
            // Noise around zero has values as small as one likes
            let bottom = max(lowPositive, high * 1e-6), margin = pow(max(high / bottom, 1.1), 0.05)
            self.init((bottom / margin)...(high * margin), isLogarithmic: true)
            return
        }
        if !(low <= high) { (low, high) = (0, 1) }
        let margin = high > low ? (high - low) * 0.05 : low == 0 ? 1 : abs(low) * 0.1
        self.init((low - margin)...(high + margin))
    }

    /// A logarithmic range for each of the curves to be seen, however far they are from each other. Nil if nothing in them is positive.
    ///
    /// - Parameter top: Where the values are not worth showing any more.
    public static func logarithmicRange(covering curves: [[Double]], top: Double? = nil) -> ClosedRange<Double>? {
        var low = Double.infinity, high = 0.0
        for curve in curves {
            let values = curve.filter(\.isFinite), positive = values.filter { $0 > 0 }.sorted()
            guard let least = positive.first, var most = positive.last else { continue }
            if let top, top > least { most = min(most, top) }
            // Noise around zero has values as small as one likes: by most of them then, and not by the least
            let isNoisy = positive.count >= 20 && values.count - positive.count > values.count / 100
            low = min(low, max(isNoisy ? max(least, positive[positive.count / 10] / 3) : least, most * 1e-6))
            high = max(high, most)
        }
        guard high > 0 else { return nil }
        let margin = pow(max(high / low, 1.1), 0.05)
        return (low / margin)...(high * margin)
    }

    /// Where a value is along the axis, from 0 to 1 inside of the range. NaN if it has no place on it.
    public func position(_ value: Double) -> Double {
        guard isLogarithmic else { return (value - range.lowerBound) / (range.upperBound - range.lowerBound) }
        return value > 0 ? log(value / range.lowerBound) / log(range.upperBound / range.lowerBound) : .nan
    }

    public func value(at position: Double) -> Double {
        isLogarithmic ? range.lowerBound * pow(range.upperBound / range.lowerBound, position)
            : range.lowerBound + position * (range.upperBound - range.lowerBound)
    }

    // MARK: Zooming

    /// The range after zooming in by a factor, or out if it is less than one, with a position along the axis staying where it is.
    /// Zooming out stops at the limits, which are what it gives then.
    public func zoomed(by factor: Double, around position: Double, within limits: ClosedRange<Double>) -> ClosedRange<Double> {
        let low = self.position(limits.lowerBound), high = self.position(limits.upperBound), span = 1 / factor
        guard factor > 0, factor.isFinite, low.isFinite, high.isFinite else { return range }
        var start = position - position * span
        if factor < 1 {
            guard span < (high - low) * (1 - 1e-9) else { return limits }
            start = max(min(start, high - span), low)
        } else if span < (high - low) * 1e-6 {
            // Not closer than the points can be told apart
            return range
        }
        return value(at: start)...value(at: start + span)
    }

    /// The range after moving what is in it by a part of its length, but not past the limits, unless it is there already.
    public func moved(by shift: Double, within limits: ClosedRange<Double>) -> ClosedRange<Double> {
        let low = position(limits.lowerBound), high = position(limits.upperBound)
        guard shift.isFinite, low.isFinite, high.isFinite else { return range }
        let shift = min(max(shift, min(1 - high, 0)), max(-low, 0))
        return shift == 0 ? range : value(at: -shift)...value(at: 1 - shift)
    }

    // MARK: Ticks

    public func ticks(count: Int) -> [Tick] {
        if isLogarithmic, let ticks = logarithmicTicks(count: count) { return ticks }
        let scale = pow(10, Double(exponent))
        return Self.linearTicks(range.lowerBound / scale, range.upperBound / scale, count: count).map {
            Tick(value: $0.value * scale, label: $0.label)
        }
    }

    private static func linearTicks(_ low: Double, _ high: Double, count: Int) -> [Tick] {
        let raw = (high - low) / Double(count)
        guard raw > 0, raw.isFinite else { return [] }
        let power = pow(10, floor(log10(raw)))
        let step = [1, 2, 5, 10].map { $0 * power }.first { $0 >= raw * 0.999 } ?? raw
        let digits = max(0, -Int(floor(log10(step) + 1e-9)))
        let first = (low / step).rounded(.up), last = (high / step).rounded(.down)
        // Past that there is no precision left for the values to differ
        guard digits < 15, first <= last, max(abs(first), abs(last)) < 1e15 else { return [] }
        return (Int(first)...Int(last)).map { Tick(value: Double($0) * step, label: String(format: "%.\(digits)f", Double($0) * step)) }
    }

    /// Powers of ten, with 2 and 5 between them if there is room. Nil if the range is too narrow for those.
    private func logarithmicTicks(count: Int) -> [Tick]? {
        let low = log10(range.lowerBound), high = log10(range.upperBound)
        guard high - low > 0.7 else { return nil }
        let powers = Int(low.rounded(.down))...Int(high.rounded(.up))
        let every = max(1, Int(((high - low) / Double(count)).rounded(.up)))
        let factors: [Double] = (high - low) * 3 <= Double(2 * count) ? [1, 2, 5] : [1]
        return powers.filter { $0 % every == 0 }.flatMap { power in factors.map { $0 * pow(10, Double(power)) } }
            .filter(range.contains).map { Tick(value: $0, label: String(format: "%g", $0)) }
    }
}

/// Splits points into unbroken runs, and leaves only those that matter for a line drawn on the screen:
/// the first, lowest, highest and last ones of each column of its pixels.
///
/// The points have to be in the order of their columns. Those with undefined positions break the line.
public func reducedRuns(_ points: [CGPoint]) -> [[CGPoint]] {
    var runs: [[CGPoint]] = []
    for run in points.split(whereSeparator: { !$0.x.isFinite || !$0.y.isFinite }) {
        var result: [CGPoint] = []
        var start = run.startIndex
        while start < run.endIndex {
            var end = start + 1, low = start, high = start
            while end < run.endIndex, run[end].x.rounded(.down) == run[start].x.rounded(.down) {
                if run[end].y < run[low].y { low = end }
                if run[end].y > run[high].y { high = end }
                end += 1
            }
            for i in Set([start, low, high, end - 1]).sorted() { result.append(run[i]) }
            start = end
        }
        runs.append(result)
    }
    return runs
}
