import Foundation

/// Of the values of a plane, which are given in pieces.
public struct ImageStatistics: Sendable {
    public struct Extreme: Sendable {
        public let value: Double
        /// From 0.
        public let x, y: Int
    }

    /// Of the values kept for the median.
    private static let sampleSize = 5_000_000

    public let plane: Int
    private let width, step: Int
    /// Defined pixels, and the others.
    public private(set) var count = 0, undefined = 0
    public private(set) var minimum, maximum: Extreme?
    /// After `finish`, as is the next one: the standard deviation that a normal distribution has with the same median deviation from the median.
    public private(set) var median = Double.nan
    public private(set) var robustDeviation = Double.nan
    /// Whether the file ended before the image did.
    public internal(set) var isIncomplete = false
    /// Sums are of the differences from the first value, not to lose digits when they are small.
    private var origin = 0.0, sum = 0.0, squares = 0.0
    private var sample: [Double] = []

    init(plane: Int, width: Int, height: Int) {
        self.plane = plane
        self.width = width
        // Odd, not to follow the columns of the image
        step = width * height <= Self.sampleSize ? 1 : (width * height / Self.sampleSize + 1) | 1
    }

    public var mean: Double { count > 0 ? origin + sum / Double(count) : .nan }
    public var total: Double { origin * Double(count) + sum }
    public var deviation: Double {
        guard count > 0 else { return .nan }
        let mean = sum / Double(count)
        return max(squares / Double(count) - mean * mean, 0).squareRoot()
    }
    /// Whether the median is of only some of the pixels.
    public var isSampled: Bool { step > 1 }

    /// - Parameter first: The number of the first of them in the plane.
    mutating func add(_ values: [Double], first: Int) {
        var low = minimum?.value ?? .infinity, high = maximum?.value ?? -.infinity, lowAt = -1, highAt = -1
        for (i, value) in values.enumerated() {
            guard value.isFinite else { undefined += 1; continue }
            if count == 0 { origin = value }
            count += 1
            let difference = value - origin
            sum += difference
            squares += difference * difference
            if value < low { (low, lowAt) = (value, first + i) }
            if value > high { (high, highAt) = (value, first + i) }
        }
        if lowAt >= 0 { minimum = Extreme(value: low, x: lowAt % width, y: lowAt / width) }
        if highAt >= 0 { maximum = Extreme(value: high, x: highAt % width, y: highAt / width) }
        for i in stride(from: (step - first % step) % step, to: values.count, by: step) where values[i].isFinite { sample.append(values[i]) }
    }

    /// To be called once all the values are there.
    /// - Parameter correction: What they were corrected by. Pixels that it leaves out are not undefined ones.
    public mutating func finish(corrected correction: ImageCorrection? = nil) {
        if let correction { undefined -= count + undefined - correction.x.count * correction.y.count }
        func middle(_ values: [Double]) -> Double {
            let n = values.count
            return n == 0 ? .nan : n % 2 == 1 ? values[n / 2] : (values[n / 2 - 1] + values[n / 2]) / 2
        }
        sample.sort()
        median = middle(sample)
        robustDeviation = 1.4826 * middle(sample.map { [median] in abs($0 - median) }.sorted())
        sample = []
    }
}

extension FITSFile {
    /// Reads the next piece of a plane, for other reading to get in between. Nil after the last one.
    /// - Parameter statistics: Of the pieces before, nil for none.
    public func addStatistics(of hdu: FITSHDU, plane: Int, to statistics: ImageStatistics?, pixels: Int = 2_000_000,
                              corrected correction: ImageCorrection? = nil) -> ImageStatistics? {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { return nil }
        var statistics = statistics ?? ImageStatistics(plane: plane, width: axes[0], height: axes[1])
        let first = statistics.count + statistics.undefined, total = axes[0] * axes[1]
        guard first < total, !statistics.isIncomplete else { return nil }
        var start = [1, first / axes[0] + 1], rest = plane
        for length in axes.dropFirst(2) {
            start.append(rest % length + 1)
            rest /= length
        }
        // Whole rows, as the tiles of compressed images usually are
        let count = min(max(pixels / axes[0], 1) * axes[0], total - first)
        func read() throws -> [Double] {
            guard let correction else { return try readPixels(hdu, start: start, count: count) }
            var values = [Double](repeating: .nan, count: count)
            try select(hdu)
            try readRectangle(axes, plane: plane, x: 0, y: first / axes[0], width: axes[0], height: count / axes[0], into: &values, corrected: correction)
            return values
        }
        if let values = try? read() {
            statistics.add(values, first: first)
        } else {
            statistics.isIncomplete = true
        }
        return statistics
    }
}
