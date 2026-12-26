import Foundation

/// What makes faint objects easier to see in the noise. The pixels stay where they are, for the coordinates to be the same.
public enum Smoothing: Hashable, Sendable {
    case none
    /// By a Gaussian of this sigma, in pixels.
    case gaussian(Double)
    /// Each pixel becomes the mean of the square of so many pixels a side that it is in.
    case blocks(Int)

    private var reach: Int { if case .gaussian(let sigma) = self { Int((3 * sigma).rounded(.up)) } else { 0 } }

    /// What has to be read for a range of pixels, if there is as much.
    /// - Parameter origin: Where the blocks start from.
    func source(of range: Range<Int>, from origin: Int, in all: Range<Int>) -> Range<Int> {
        guard case .blocks(let side) = self else { return max(all.lowerBound, range.lowerBound - reach)..<min(all.upperBound, range.upperBound + reach) }
        func start(_ position: Int) -> Int { origin + Int((Double(position - origin) / Double(side)).rounded(.down)) * side }
        return max(all.lowerBound, start(range.lowerBound))..<min(all.upperBound, start(range.upperBound - 1) + side)
    }

    /// Smooths `source`, which has the pixels `from`, into those of `to`. The undefined ones are left out of the averages.
    func apply<T: BinaryFloatingPoint>(_ source: UnsafeBufferPointer<T>, from: (x: Range<Int>, y: Range<Int>),
                                       into result: UnsafeMutableBufferPointer<T>, to: (x: Range<Int>, y: Range<Int>), kept: (x: Range<Int>, y: Range<Int>)) {
        switch self {
        case .none: return
        case .gaussian(let sigma): smooth(source, from, result, to, sigma)
        case .blocks(let side): average(source, from, result, to, side, kept)
        }
    }

    private func average<T: BinaryFloatingPoint>(_ source: UnsafeBufferPointer<T>, _ from: (x: Range<Int>, y: Range<Int>),
                                                 _ result: UnsafeMutableBufferPointer<T>, _ to: (x: Range<Int>, y: Range<Int>), _ side: Int, _ kept: (x: Range<Int>, y: Range<Int>)) {
        for i in 0..<(to.x.count * to.y.count) { result[i] = .nan }
        let x = to.x.clamped(to: kept.x), y = to.y.clamped(to: kept.y)
        guard !x.isEmpty, !y.isEmpty else { return }
        var bottom = kept.y.lowerBound + (y.lowerBound - kept.y.lowerBound) / side * side
        while bottom < y.upperBound {
            let rows = (bottom..<(bottom + side)).clamped(to: from.y), rowsTo = (bottom..<(bottom + side)).clamped(to: y)
            var left = kept.x.lowerBound + (x.lowerBound - kept.x.lowerBound) / side * side
            while left < x.upperBound {
                let columns = (left..<(left + side)).clamped(to: from.x), columnsTo = (left..<(left + side)).clamped(to: x)
                var sum: T = 0, count: T = 0
                for row in rows {
                    let first = (row - from.y.lowerBound) * from.x.count - from.x.lowerBound
                    for column in columns {
                        let value = source[first + column]
                        if value.isFinite { sum += value; count += 1 }
                    }
                }
                if count > 0 {
                    let mean = sum / count
                    for row in rowsTo {
                        let first = (row - to.y.lowerBound) * to.x.count - to.x.lowerBound
                        for column in columnsTo { result[first + column] = mean }
                    }
                }
                left += side
            }
            bottom += side
        }
    }

    private func smooth<T: BinaryFloatingPoint>(_ source: UnsafeBufferPointer<T>, _ from: (x: Range<Int>, y: Range<Int>),
                                                _ result: UnsafeMutableBufferPointer<T>, _ to: (x: Range<Int>, y: Range<Int>), _ sigma: Double) {
        let reach = reach, weights = (-reach...reach).map { T(exp(-0.5 * pow(Double($0) / sigma, 2))) }
        let width = to.x.count, height = to.y.count, wide = from.x.count, high = from.y.count
        let left = to.x.lowerBound - from.x.lowerBound, bottom = to.y.lowerBound - from.y.lowerBound

        /// Along the rows, and then across them, a whole row at a time.
        func pass(_ values: UnsafePointer<T>, _ output: UnsafeMutablePointer<T>) {
            withUnsafeTemporaryAllocation(of: T.self, capacity: width * high) { rows in
                rows.initialize(repeating: 0)
                for row in 0..<high {
                    let line = rows.baseAddress! + row * width
                    for k in -reach...reach {
                        let weight = weights[k + reach], shift = left + k
                        let start = max(0, -shift), end = min(width, wide - shift)
                        guard start < end else { continue }
                        Self.add(values + row * wide + shift + start, times: weight, to: line + start, count: end - start)
                    }
                }
                for row in 0..<height {
                    let line = output + row * width
                    line.update(repeating: 0, count: width)
                    for k in -reach...reach where (0..<high).contains(bottom + row + k) {
                        Self.add(rows.baseAddress! + (bottom + row + k) * width, times: weights[k + reach], to: line, count: width)
                    }
                }
            }
        }

        if source.allSatisfy(\.isFinite) {
            pass(source.baseAddress!, result.baseAddress!)
            // Of the weights inside the image, which is all that differs
            func totals(_ count: Int, _ offset: Int, _ all: Int) -> [T] {
                (0..<count).map { i in (-reach...reach).reduce(0) { (0..<all).contains(offset + i + $1) ? $0 + weights[$1 + reach] : $0 } }
            }
            let across = totals(width, left, wide), along = totals(height, bottom, high)
            for row in 0..<height { for column in 0..<width { result[row * width + column] /= along[row] * across[column] } }
        } else {
            let values = source.map { $0.isFinite ? $0 : 0 }, known: [T] = source.map { $0.isFinite ? 1 : 0 }
            var total = [T](repeating: 0, count: width * height)
            pass(values, result.baseAddress!)
            pass(known, &total)
            for row in 0..<height {
                for column in 0..<width {
                    let i = row * width + column
                    result[i] = known[(bottom + row) * wide + left + column] > 0 ? result[i] / total[i] : .nan
                }
            }
        }
    }

    @inline(__always)
    private static func add<T: BinaryFloatingPoint>(_ values: UnsafePointer<T>, times weight: T, to sum: UnsafeMutablePointer<T>, count: Int) {
        for i in 0..<count { sum[i] += weight * values[i] }
    }
}
