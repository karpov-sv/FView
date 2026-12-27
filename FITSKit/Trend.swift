import Foundation

/// The slow changes of a light curve, to be taken off before looking for what is faster, as `detrend_series` of lcserver does: a cubic spline
/// for each stretch without long gaps, fitted without the points far from it.
///
/// Only the knots are counted in another way: by how much of the time has points, and not by the gaps alone, for those without any, as of TESS,
/// to have a trend too.
public struct Trend: Sendable {
    /// Of the points that it was fitted to, in increasing order.
    public let times: [Double]
    public let values: [Double]
    /// Whether values are divided by it, as fluxes are, unless they are about zero.
    let isRatio: Bool
    /// The median of it, which the values stay at.
    let level: Double
    private let window: Double

    private static let leastPoints = 9
    /// For a stretch to be by itself, and not together with the other short ones.
    private static let leastTogether = 10
    /// For each interval between the knots, so that what is faster averages out.
    private static let leastVisits = 8.0
    /// Of the change of the slope, to what a point has.
    private static let penalty = 0.1

    /// - Parameters:
    ///   - window: Between the knots, in the units of the times.
    ///   - day: In the same units. Nil if they are not known.
    /// - Returns: Nil if there are too few points.
    public init?(times: [Double], values: [Double], window: Double, day: Double?, areMagnitudes: Bool) {
        let order = times.indices.filter { times[$0].isFinite && values[$0].isFinite }.sorted { times[$0] < times[$1] }
        guard order.count >= Self.leastPoints, window > 0, window.isFinite else { return nil }
        let t = order.map { times[$0] }, y = order.map { values[$0] }
        // Points of a night are one visit
        let visit = min(window / 10, day.map { $0 / 2 } ?? .infinity)
        var stretches: [[Int]] = [[0]], short: [Int] = []
        for i in t.indices.dropFirst() {
            if t[i] - t[i - 1] > window { stretches.append([]) }
            stretches[stretches.count - 1].append(i)
        }
        var fitted = [Double](repeating: 0, count: t.count)
        func fit(_ rows: [Int]) {
            for (row, value) in zip(rows, Self.spline(rows.map { t[$0] }, rows.map { y[$0] }, window: window, visit: visit)) { fitted[row] = value }
        }
        for rows in stretches { if rows.count < Self.leastTogether { short += rows } else { fit(rows) } }
        if !short.isEmpty { fit(short) }
        let median = Periodogram.median(y), scatter = 1.4826 * Periodogram.median(y.map { abs($0 - median) })
        (self.times, self.values, self.window) = (t, fitted, window)
        level = Periodogram.median(fitted)
        isRatio = !areMagnitudes && median > 3 * scatter && fitted.allSatisfy { $0 > 0 }
    }

    /// At each of the times, which are in increasing order.
    private static func spline(_ t: [Double], _ y: [Double], window: Double, visit: Double) -> [Double] {
        let low = t[0], span = t[t.count - 1] - low, median = Periodogram.median(y), y = y.map { $0 - median }
        var visits = 1.0, start = low
        for time in t where time - start > visit { (visits, start) = (visits + 1, time) }
        let intervals = Int(min((span / window).rounded(), (visits / leastVisits).rounded(.down)))
        // Of each point: the first of the four splines that are there, and their values
        var first = [Int](repeating: 0, count: t.count), basis = [[Double]](repeating: [1], count: t.count), count = 1
        if intervals >= 1, t.count > intervals + 3 {
            count = intervals + 3
            func knot(_ i: Int) -> Double { low + span * Double(min(max(i, 0), intervals)) / Double(intervals) }
            for (i, time) in t.enumerated() {
                let k = min(Int((time - low) / span * Double(intervals)), intervals - 1)
                var its = [1.0]
                for degree in 1...3 {
                    var next = [Double](repeating: 0, count: degree + 1)
                    for j in 0..<degree {
                        let left = knot(k + 1 + j - degree), right = knot(k + 1 + j), part = its[j] / (right - left)
                        next[j] += (right - time) * part
                        next[j + 1] += (time - left) * part
                    }
                    its = next
                }
                (first[i], basis[i]) = (k, its)
            }
        }
        func value(_ i: Int, _ c: [Double]) -> Double { basis[i].indices.reduce(0) { $0 + basis[i][$1] * c[first[i] + $1] } }

        var kept = [Bool](repeating: true, count: t.count), found = [Double](repeating: 0, count: t.count)
        for _ in 0..<3 {
            // The lower half of the matrix, by the distance from the diagonal
            var a = [Double](repeating: 0, count: count * 4), b = [Double](repeating: 0, count: count)
            for i in t.indices where kept[i] {
                for (j, one) in basis[i].enumerated() {
                    b[first[i] + j] += one * y[i]
                    for k in 0...j { a[(first[i] + j) * 4 + j - k] += one * basis[i][k] }
                }
            }
            if count >= 3 {
                let bend = [1.0, -2, 1]
                for i in 0..<(count - 2) { for j in 0..<3 { for k in 0...j { a[(i + j) * 4 + j - k] += penalty * bend[j] * bend[k] } } }
            }
            guard let c = solved(a, b) else { break }
            found = t.indices.map { value($0, c) }
            let left = t.indices.filter { kept[$0] }.map { y[$0] - found[$0] }, middle = Periodogram.median(left)
            let scatter = 1.4826 * Periodogram.median(left.map { abs($0 - middle) })
            guard scatter > 0 else { break }
            let next = t.indices.map { abs(y[$0] - found[$0]) < 3 * scatter }
            if next == kept || next.lazy.filter({ $0 }).count <= count { break }
            kept = next
        }
        return found.map { $0 + median }
    }

    /// By the Cholesky decomposition of a matrix with three diagonals on each side.
    private static func solved(_ a: [Double], _ b: [Double]) -> [Double]? {
        var l = a, x = b
        for i in b.indices {
            for d in stride(from: min(3, i), through: 0, by: -1) {
                let j = i - d
                var sum = l[i * 4 + d]
                for k in max(0, i - 3)..<max(j, max(0, i - 3)) { sum -= l[i * 4 + i - k] * l[j * 4 + j - k] }
                if d > 0 {
                    l[i * 4 + d] = sum / l[j * 4]
                } else {
                    guard sum > 1e-12 * a[i * 4], sum > 0 else { return nil }
                    l[i * 4] = sum.squareRoot()
                }
            }
        }
        for i in x.indices {
            for d in 1...3 where i >= d { x[i] -= l[i * 4 + d] * x[i - d] }
            x[i] /= l[i * 4]
        }
        for i in x.indices.reversed() {
            for d in 1...3 where i + d < x.count { x[i] -= l[(i + d) * 4 + d] * x[i + d] }
            x[i] /= l[i * 4]
        }
        return x
    }

    /// Between the points it goes straight.
    func value(at time: Double) -> Double {
        var low = 0, high = times.count
        while low < high {
            let middle = (low + high) / 2
            if times[middle] < time { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return values[0] }
        guard low < times.count else { return values[times.count - 1] }
        let step = times[low] - times[low - 1]
        return step > 0 ? values[low - 1] + (values[low] - values[low - 1]) * (time - times[low - 1]) / step : values[low]
    }

    /// What is left without it, about the same level.
    func removed(from values: [Double], errors: [Double]?, at times: [Double]) -> (values: [Double], errors: [Double]?) {
        let trend = times.map { $0.isFinite ? value(at: $0) : .nan }
        guard isRatio else { return (zip(values, trend).map { $0 - $1 + level }, errors) }
        return (zip(values, trend).map { $0 / $1 * level }, errors.map { zip($0, trend).map { $0 / $1 * level } })
    }

    /// To be drawn, not a number in the gaps.
    public var line: (x: [Double], y: [Double]) {
        var x: [Double] = [], y: [Double] = []
        for i in times.indices {
            if i > 0, times[i] - times[i - 1] > window {
                x.append((times[i] + times[i - 1]) / 2)
                y.append(.nan)
            }
            x.append(times[i])
            y.append(values[i])
        }
        return (x, y)
    }
}

extension LightCurve {
    /// In the units of the times. Nil if these are not known.
    public static func day(_ unit: String?) -> Double? { unit.flatMap { ["d": 1, "h": 24, "min": 1440, "s": 86400][$0] } }

    /// Each band without a trend of its own, and the trends of the bands.
    public func withoutTrends(window: Double) -> (curve: LightCurve, trends: [Trend?]) {
        let day = Self.day(timeUnit)
        let trends = bands.map { Trend(times: $0.times, values: $0.values, window: window, day: day, areMagnitudes: areMagnitudes) }
        return (LightCurve(bands: zip(bands, trends).map { band, trend in
            guard let trend else { return band }
            let left = trend.removed(from: band.values, errors: band.errors, at: band.times)
            return Band(name: band.name, times: band.times, values: left.values, errors: left.errors)
        }, timeUnit: timeUnit, areMagnitudes: areMagnitudes), trends)
    }
}

extension Plot {
    /// With the trends taken off its series, whichever each of them has.
    public func without(_ trends: [Trend?]) -> Plot {
        var result = self
        for (i, trend) in zip(series.indices, trends) {
            guard let trend else { continue }
            (result.series[i].y, result.series[i].error) = trend.removed(from: series[i].y, errors: series[i].error, at: series[i].x)
        }
        return result
    }

    /// The trends for its series, of those that a light curve made of them has from the given place on. Points with flags have that of their band.
    /// - Parameter next: Where those of the next plot begin.
    public func trends(_ all: [Trend?], from next: inout Int) -> [Trend?] {
        guard isLightCurve else { return series.map { _ in nil } }
        var own: [(band: String?, trend: Trend?)] = []
        let found = series.map { series -> Trend? in
            guard !series.isFlagged, !series.x.isEmpty, all.indices.contains(next) else { return nil }
            defer { next += 1 }
            own.append((series.band, all[next]))
            return all[next]
        }
        return zip(series, found).map { series, trend in series.isFlagged ? (own.first { $0.band == series.band } ?? own.first)?.trend : trend }
    }
}
