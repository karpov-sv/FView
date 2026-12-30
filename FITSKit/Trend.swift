import Foundation

/// The slow changes of a light curve, to be taken off before looking for what is faster, as `detrend_series` of lcserver does: a cubic spline
/// for each stretch without long gaps, fitted without the points far from it.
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
    fileprivate static let leastTogether = 10
    /// For each interval between the knots, so that what is faster averages out.
    fileprivate static let leastVisits = 8.0
    /// Of the change of the slope, to what a point has.
    static let penalty = 0.1

    /// - Parameters:
    ///   - window: Between the knots, in the units of the times.
    ///   - day: In the same units. Nil if they are not known.
    ///   - signal: If it is known already.
    /// - Returns: Nil if there are too few points.
    public init?(times: [Double], values: [Double], window: Double, day: Double?, areMagnitudes: Bool, signal: Signal? = nil) {
        let order = times.indices.filter { times[$0].isFinite && values[$0].isFinite }.sorted { times[$0] < times[$1] }
        guard order.count >= Self.leastPoints, window > 0, window.isFinite else { return nil }
        let t = order.map { times[$0] }, y = order.map { values[$0] }, columns = Columns(t, window: window, day: day)
        var fitted = [Double](repeating: 0, count: t.count)
        let isSlow = signal.map { $0.period > Self.longest * window } ?? false
        for part in columns.parts { for (row, value) in zip(part.rows, Self.spline(part, part.rows.map { y[$0] }, isUsed: part.rows.map { !isSlow || !signal!.isInDip(t[$0]) })) { fitted[row] = value } }
        let median = Periodogram.median(y), scatter = 1.4826 * Periodogram.median(y.map { abs($0 - median) })
        isRatio = !areMagnitudes && median > 3 * scatter && fitted.allSatisfy { $0 > 0 }
        if let signal, !isSlow, let better = Self.refined(fitted, t, y, columns, isRatio: isRatio, signal) { fitted = better }
        (self.times, self.values, self.window) = (t, fitted, window)
        level = Periodogram.median(fitted)
    }

    /// What is known to repeat, and is not to be taken for a part of the trend.
    public struct Signal: Sendable, Equatable {
        public let period: Double
        /// Of a dip, if it is one, at half of its depth.
        public let middle, duration: Double?
        /// If the period changes.
        public let change: PeriodChange?

        public init?(period: Double, middle: Double? = nil, duration: Double? = nil, change: PeriodChange? = nil) {
            guard period > 0, period.isFinite else { return nil }
            (self.period, self.middle, self.duration, self.change) = (period, middle, duration, change)
        }

        public init?(_ dip: BoxSearch.Peak, change: PeriodChange? = nil) { self.init(period: dip.period, middle: dip.middle, duration: dip.duration, change: change) }

        fileprivate func cycles(from start: Double, to time: Double) -> Double { change.map { $0.phase(time) - $0.phase(start) } ?? (time - start) / period }

        /// Whether it is in the dip or next to it.
        fileprivate func isInDip(_ time: Double) -> Bool {
            guard let middle, let duration else { return false }
            return abs(cycles(from: middle, to: time).remainder(dividingBy: 1)) * period < duration
        }
    }

    /// The longest period, in windows, that anything repeating is told from the trend for. What is slower may be either of them,
    /// and with a few cycles only the trend would lose a part to it.
    private static let longest = 2.0

    /// How many times it was visited, of which each knot needs a few. Points without a gap of half a day are one visit, as those of a night or of WISE,
    /// unless there are more days or windows of them than that takes, as of TESS: then as many as there are parts of the window with points.
    static func visits(_ t: [Double], window: Double, day: Double?) -> Int {
        let gap = day.map { $0 / 2 } ?? window / 2, longest = min(5 * window, day.map { $0 * 5 } ?? .infinity), part = min(window / 10, gap)
        var count = 0, start = 0
        for i in t.indices where i == t.count - 1 || t[i + 1] - t[i] > gap {
            if t[i] - t[start] > longest {
                var last = -1.0
                for time in t[start...i] {
                    let place = ((time - t[start]) / part).rounded(.down)
                    if place != last { (count, last) = (count + 1, place) }
                }
            } else {
                count += 1
            }
            start = i + 1
        }
        return count
    }

    // MARK: Splines

    /// The splines of all the stretches at each point, four at most.
    struct Columns {
        struct Part {
            let rows: [Int]
            /// Of each row: the first of the splines that are there, and the values of four.
            var first: [Int], values: [Double], count = 1
        }

        let parts: [Part]
        /// The same for each of the points, with the splines of the parts one after another.
        let first: [Int], values: [Double], count: Int

        /// - Parameter t: In increasing order.
        init(_ t: [Double], window: Double, day: Double?) {
            var stretches: [[Int]] = [[0]], short: [Int] = []
            for i in t.indices.dropFirst() {
                if t[i] - t[i - 1] > window { stretches.append([]) }
                stretches[stretches.count - 1].append(i)
            }
            var parts: [Part] = []
            for rows in stretches { if rows.count < Trend.leastTogether { short += rows } else { parts.append(Part(rows, t, window: window, day: day)) } }
            if !short.isEmpty { parts.append(Part(short, t, window: window, day: day)) }
            var first = [Int](repeating: 0, count: t.count), values = [Double](repeating: 0, count: 4 * t.count), count = 0
            for part in parts {
                for (i, row) in part.rows.enumerated() {
                    first[row] = count + part.first[i]
                    for j in 0..<4 { values[4 * row + j] = part.values[4 * i + j] }
                }
                count += part.count
            }
            (self.parts, self.first, self.values, self.count) = (parts, first, values, count)
        }

        /// The normal matrix, by the distance from the diagonal in its lower half.
        /// - Parameter penalty: Of the change of the slope.
        func matrix(_ weights: [Double], penalty: Double) -> [Double] {
            var a = Trend.matrix(first, values, count: count, weights), from = 0
            for part in parts {
                Trend.addPenalty(&a, from: from, count: part.count, penalty)
                from += part.count
            }
            return a
        }
    }

    /// Adds up the products of the splines. Those past the last are zeros.
    fileprivate static func matrix(_ first: [Int], _ values: [Double], count: Int, _ weights: [Double]) -> [Double] {
        var a = [Double](repeating: 0, count: (count + 3) * 4)
        for i in first.indices where weights[i] > 0 {
            for j in 0..<4 { for k in 0...j { a[(first[i] + j) * 4 + j - k] += weights[i] * values[4 * i + j] * values[4 * i + k] } }
        }
        a.removeLast(12)
        return a
    }

    fileprivate static func addPenalty(_ a: inout [Double], from: Int, count: Int, _ penalty: Double) {
        guard count >= 3 else { return }
        let bend = [1.0, -2, 1]
        for i in 0..<(count - 2) { for j in 0..<3 { for k in 0...j { a[(from + i + j) * 4 + j - k] += penalty * bend[j] * bend[k] } } }
    }

    private static func spline(_ part: Columns.Part, _ y: [Double], isUsed: [Bool]) -> [Double] {
        // Something has to be left for a level
        let isUsed = isUsed.lazy.filter({ $0 }).count >= leastPoints ? isUsed : isUsed.map { _ in true }
        let median = Periodogram.median(zip(y, isUsed).filter(\.1).map(\.0)), y = y.map { $0 - median }, count = part.count
        var kept = isUsed, found = [Double](repeating: 0, count: y.count)
        for _ in 0..<3 {
            var a = matrix(part.first, part.values, count: count, kept.map { $0 ? 1 : 0 }), b = [Double](repeating: 0, count: count + 3)
            for i in y.indices where kept[i] { for j in 0..<4 { b[part.first[i] + j] += part.values[4 * i + j] * y[i] } }
            addPenalty(&a, from: 0, count: count, penalty)
            guard let l = factor(a) else { break }
            var c = Array(b[..<count])
            forward(l, &c)
            backward(l, &c)
            c += [0, 0, 0]
            found = y.indices.map { i in (0..<4).reduce(0) { $0 + part.values[4 * i + $1] * c[part.first[i] + $1] } }
            guard let next = close(zip(y, found).map(-), kept).map({ zip($0, isUsed).map { $0 && $1 } }), next != kept, next.lazy.filter({ $0 }).count > count else { break }
            kept = next
        }
        return found.map { $0 + median }
    }

    /// Which points are not far from what was fitted to those kept. Nil if there is no scatter.
    private static func close(_ left: [Double], _ kept: [Bool]) -> [Bool]? {
        let used = zip(left, kept).filter(\.1).map(\.0), middle = Periodogram.median(used), scatter = 1.4826 * Periodogram.median(used.map { abs($0 - middle) })
        return scatter > 0 ? left.map { abs($0) < 3 * scatter } : nil
    }

    /// The Cholesky decomposition of a matrix with three diagonals on each side.
    static func factor(_ a: [Double]) -> [Double]? {
        var l = a
        for i in 0..<a.count / 4 {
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
        return l
    }

    /// Of a few vectors at once, each number of the first being followed by that of the next.
    static func forward(_ l: [Double], _ x: inout [Double], width: Int = 1) {
        l.withUnsafeBufferPointer { l in x.withUnsafeMutableBufferPointer { x in
            for i in 0..<l.count / 4 {
                for d in 1...3 where i >= d && l[i * 4 + d] != 0 { for k in 0..<width { x[i * width + k] -= l[i * 4 + d] * x[(i - d) * width + k] } }
                for k in 0..<width { x[i * width + k] /= l[i * 4] }
            }
        } }
    }

    static func backward(_ l: [Double], _ x: inout [Double]) {
        for i in x.indices.reversed() {
            for d in 1...3 where i + d < x.count { x[i] -= l[(i + d) * 4 + d] * x[i + d] }
            x[i] /= l[i * 4]
        }
    }

    // MARK: Under a period

    /// The trend fitted together with what repeats with a period, of any shape: straight lines between points of the phase. Nil if there are too few points for that.
    private static func refined(_ trend: [Double], _ t: [Double], _ y: [Double], _ columns: Columns, isRatio: Bool, _ signal: Signal) -> [Double]? {
        let bins = min(t.count / 10, 100), m = columns.count
        guard bins >= 4 else { return nil }
        // Of each point: that of the phase before it, and how far it is on the way to the next one
        let places = t.map { time -> (at: Int, part: Double) in
            let cycles = signal.cycles(from: t[0], to: time), place = (cycles - cycles.rounded(.down)) * Double(bins), at = min(Int(place), bins - 1)
            return (at, place - Double(at))
        }
        var trend = trend, kept = [Bool](repeating: true, count: t.count)
        // Again, as fluxes are multiplied by it, and for the points far from both
        for _ in 0..<6 {
            guard !Task.isCancelled else { return nil }
            let level = Periodogram.median(trend), v = zip(y, trend).map { isRatio ? ($0 / $1 - 1) * level : $0 - $1 }
            var c = [Double](repeating: 0, count: (m + 3) * bins), d = [Double](repeating: 0, count: m + 3), e = [Double](repeating: 0, count: bins)
            // The level is of the trend
            var shape = [Double](repeating: 0, count: bins * bins)
            for k in 0..<bins { shape[k * bins + k] = 1e-3 }
            for i in t.indices where kept[i] {
                let (at, part) = places[i], next = (at + 1) % bins, first = columns.first[i]
                shape[at * bins + at] += (1 - part) * (1 - part)
                shape[next * bins + next] += part * part
                shape[max(at, next) * bins + min(at, next)] += part * (1 - part)
                e[at] += (1 - part) * v[i]
                e[next] += part * v[i]
                for j in 0..<4 {
                    let value = columns.values[4 * i + j]
                    d[first + j] += value * v[i]
                    c[(first + j) * bins + at] += value * (1 - part)
                    c[(first + j) * bins + next] += value * part
                }
            }
            c.removeLast(3 * bins)
            d.removeLast(3)
            guard let l = factor(columns.matrix(kept.map { $0 ? 1 : 0 }, penalty: penalty)) else { return nil }
            var z = c, u = d
            forward(l, &z, width: bins)
            forward(l, &u)
            z.withUnsafeBufferPointer { z in shape.withUnsafeMutableBufferPointer { shape in
                for i in 0..<m {
                    let row = z.baseAddress! + i * bins
                    for p in 0..<bins where row[p] != 0 {
                        e[p] -= row[p] * u[i]
                        for q in 0...p { shape[p * bins + q] -= row[p] * row[q] }
                    }
                }
            } }
            guard let s = solved(shape, e) else { return nil }
            for i in 0..<m { for k in 0..<bins { d[i] -= c[i * bins + k] * s[k] } }
            forward(l, &d)
            backward(l, &d)
            d += [0, 0, 0]
            // The trend is at the level seen most of the time
            let usual = Periodogram.median(s)
            var slow = [Double](repeating: 0, count: t.count), rest = v
            for i in t.indices {
                let (at, part) = places[i], its = (0..<4).reduce(0) { $0 + columns.values[4 * i + $1] * d[columns.first[i] + $1] }
                slow[i] = its + usual
                rest[i] -= its + s[at] * (1 - part) + s[(at + 1) % bins] * part
            }
            let new = zip(trend, slow).map { isRatio ? $0 * (1 + $1 / level) : $0 + $1 }
            guard new.allSatisfy({ $0.isFinite && (!isRatio || $0 > 0) }) else { return nil }
            trend = new
            guard let next = close(rest, kept), next.lazy.filter({ $0 }).count > m + bins else { break }
            if next == kept, slow.lazy.map(abs).max()! < 1e-6 * abs(level) { break }
            kept = next
        }
        return trend
    }

    /// Of the lower half of a symmetric matrix.
    private static func solved(_ a: [Double], _ b: [Double]) -> [Double]? {
        let n = b.count
        var l = a, x = b
        for i in 0..<n {
            for j in 0...i {
                var sum = l[i * n + j]
                for k in 0..<j { sum -= l[i * n + k] * l[j * n + k] }
                if i == j {
                    guard sum > 0 else { return nil }
                    l[i * n + i] = sum.squareRoot()
                } else {
                    l[i * n + j] = sum / l[j * n + j]
                }
            }
        }
        for i in 0..<n {
            for k in 0..<i { x[i] -= l[i * n + k] * x[k] }
            x[i] /= l[i * n + i]
        }
        for i in (0..<n).reversed() {
            for k in i + 1..<max(n, i + 1) { x[i] -= l[k * n + i] * x[k] }
            x[i] /= l[i * n + i]
        }
        return x
    }

    /// What to multiply the values without this trend by, and to add then, for them to be at the level of those without another one. Nil if they are of different kinds.
    func change(to other: Trend) -> (scale: Double, shift: Double)? {
        guard isRatio == other.isRatio else { return nil }
        return isRatio ? (other.level / level, 0) : (1, other.level - level)
    }

    // MARK: Taking it off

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

extension Trend.Columns.Part {
    /// - Parameter t: Of all the points.
    fileprivate init(_ rows: [Int], _ t: [Double], window: Double, day: Double?) {
        let low = t[rows[0]], span = t[rows[rows.count - 1]] - low
        let visits = Trend.visits(rows.map { t[$0] }, window: window, day: day), intervals = Int(min((span / window).rounded(), (Double(visits) / Trend.leastVisits).rounded(.down)))
        self.rows = rows
        (first, values) = ([Int](repeating: 0, count: rows.count), [Double](repeating: 0, count: 4 * rows.count))
        guard intervals >= 1, rows.count > intervals + 3 else {
            for i in rows.indices { values[4 * i] = 1 }
            return
        }
        count = intervals + 3
        func knot(_ i: Int) -> Double { low + span * Double(min(max(i, 0), intervals)) / Double(intervals) }
        for (i, row) in rows.enumerated() {
            let time = t[row], k = min(Int((time - low) / span * Double(intervals)), intervals - 1)
            var its = SIMD4<Double>(1, 0, 0, 0)
            for degree in 1...3 {
                var next = SIMD4<Double>(repeating: 0)
                for j in 0..<degree {
                    let left = knot(k + 1 + j - degree), right = knot(k + 1 + j), part = its[j] / (right - left)
                    next[j] += (right - time) * part
                    next[j + 1] += (time - left) * part
                }
                its = next
            }
            first[i] = k
            for j in 0..<4 { values[4 * i + j] = its[j] }
        }
    }
}

extension LightCurve {
    /// In the units of the times. Nil if these are not known.
    public static func day(_ unit: String?) -> Double? { unit.flatMap { ["d": 1, "h": 24, "min": 1440, "s": 86400][$0] } }

    /// Each band without a trend of its own, and the trends of the bands.
    /// - Parameter signal: What is to stay, if it is known already.
    public func withoutTrends(window: Double, signal: Trend.Signal? = nil) -> (curve: LightCurve, trends: [Trend?]) {
        let day = Self.day(timeUnit)
        let trends = bands.map { Trend(times: $0.times, values: $0.values, window: window, day: day, areMagnitudes: areMagnitudes, signal: signal) }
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

    /// What brings this plot without its trends to the level of another one without its own: by a band that both have, or else by the first ones.
    public func leveling(_ own: [Trend?], to other: Plot, _ its: [Trend?]) -> (scale: Double, shift: Double)? {
        func bands(_ plot: Plot, _ trends: [Trend?]) -> [(band: String?, trend: Trend)] { zip(plot.series, trends).compactMap { series, trend in series.isFlagged ? nil : trend.map { (series.band, $0) } } }
        let mine = bands(self, own), theirs = bands(other, its)
        for (band, trend) in mine { if let same = theirs.first(where: { $0.band == band }) { return trend.change(to: same.trend) } }
        guard let first = mine.first, let wanted = theirs.first else { return nil }
        return first.trend.change(to: wanted.trend)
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
