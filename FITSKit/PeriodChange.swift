import Foundation

/// A period that changes with time, fitted to a light curve together with its shape, as `_change_from_light_curve` of lcserver does.
///
/// The frequency is a polynomial of the time, and the phase its integral. Bands of the same group have one shape, for the phase to be followed from one to another, but levels or trends of their own.
public struct PeriodChange: Sendable, Equatable {
    /// A stretch of the light curve, and how much later it is than some phase, in cycles.
    public struct Shift: Sendable, Equatable {
        public let time, first, last: Double, count: Int
        public let shift, error, amplitude: Double
        /// Of a minimum timed by itself: the shallower eclipse, and whether it was fitted, or left out as far from the others.
        public var isSecondary = false, isUsed = true
    }

    /// The period of a stretch by itself.
    public struct Local: Sendable, Equatable {
        public let time, first, last: Double
        public let period: LineFit.Value
    }

    /// Another number of cycles across a gap that fits about as well.
    public struct Doubt: Sendable, Equatable {
        public let from, to: Double, cycles: Double
        /// More of them, or fewer if negative.
        public let others: [Int]
    }

    public static let maxOrder = 6
    /// The numbers of harmonics to choose from: a star that pulsates needs a few, and short eclipses a dozen or more, or the phase would be found wrong.
    public static let harmonics = [1, 2, 3, 4, 6, 8, 12, 16, 20]

    /// Of the frequency as a polynomial: 1 is for a steady change.
    public let order: Int
    /// The first and the last points.
    public let start, end: Double
    /// Of the powers of the time from the middle, in halves of the length.
    let coefficients: [Double]
    let covariance: [Double]
    /// Chi-squared by its degrees of freedom for each order from a constant period to this one, with the errors as scaled.
    public let reduced: [Double]
    /// That preferred by the Bayesian information criterion, as the others have more freedom than the points ask for. Unlike in lcserver, noise common to neighbouring points is taken into account, or it would ask for more and more.
    public let preferredOrder: Int
    /// By how much the errors of the groups are too small.
    public let scales: [(group: String, scale: Double)]
    public let doubt: Doubt?
    /// How much later the stretches are than the phase fitted, in cycles.
    public private(set) var shifts: [Shift]
    /// Of those that are certain by themselves.
    public private(set) var locals: [Local]
    /// In the units of time, if they are known.
    private let day: Double?
    /// Finds both in segments of this length.
    private let measure: @Sendable (Double) -> (shifts: [Shift], locals: [Local])
    /// How many the shapes have.
    public var harmonics: Int { shape.count / 2 }
    /// Of the group with the most points: the cosine and the sine of each harmonic of the phase.
    let shape: [Double]
    /// The phase of the primary minimum, if minima were timed.
    let zero: Double?
    /// If it was fitted to these, and not to the light curve.
    public let minima: Minima?

    public static func == (a: Self, b: Self) -> Bool { a.coefficients == b.coefficients && a.start == b.start && a.end == b.end && a.shape == b.shape && a.shifts == b.shifts && a.locals == b.locals }

    /// The middle of the points, which the phase is counted from.
    public var middle: Double { (start + end) / 2 }
    var clock: Clock { Clock(half: (end - start) / 2, count: order + 1) }

    /// In cycles.
    public func phase(_ time: Double) -> Double { clock.phase(time - middle, coefficients) }

    public func period(at time: Double) -> LineFit.Value {
        let powers = clock.powers(time - middle), frequency = zip(powers, coefficients).reduce(0) { $0 + $1.0 * $1.1 }
        return LineFit.Value(value: 1 / frequency, error: deviation(powers) / (frequency * frequency))
    }

    /// Of the period in the middle, by the same units of time.
    public var rate: LineFit.Value {
        guard order > 0 else { return LineFit.Value(value: 0, error: 0) }
        var slope = [Double](repeating: 0, count: order + 1)
        slope[1] = 2 / (end - start)
        let square = coefficients[0] * coefficients[0]
        return LineFit.Value(value: -coefficients[1] * slope[1] / square, error: deviation(slope) / square)
    }

    private func deviation(_ x: [Double]) -> Double {
        var sum = 0.0
        for i in x.indices { for j in x.indices { sum += x[i] * x[j] * covariance[i * x.count + j] } }
        return max(sum, 0).squareRoot()
    }

    /// O-C: how much later the phase is, in units of time, than with the period in the middle staying the same from the epoch on. The error grows with the distance from it.
    public func delay(at time: Double, epoch: Double) -> LineFit.Value {
        let step = zip(clock.integrals(time - middle), clock.integrals(epoch - middle)).map { $0 - $1 }, period = 1 / coefficients[0]
        return LineFit.Value(value: (time - epoch) - zip(step, coefficients).reduce(0) { $0 + $1.0 * $1.1 } * period, error: deviation(step) * period)
    }

    /// The same of a stretch, as measured.
    public func delay(of shift: Shift, epoch: Double) -> LineFit.Value {
        LineFit.Value(value: delay(at: shift.time, epoch: epoch).value + shift.shift / coefficients[0], error: shift.error / coefficients[0])
    }

    /// Chi-squared of the shifts, for each of them. Much above one, the phase wanders more than the noise accounts for.
    public var scatter: Double {
        let used = shifts.filter(\.isUsed)
        return used.isEmpty ? 0 : used.reduce(0) { $0 + pow($1.shift / $1.error, 2) } / Double(used.count)
    }

    /// When the smooth curve is the highest or the lowest, the time closest to the middle. If minima were timed, that of a primary one in any case.
    public func extremum(isHighest: Bool) -> Double {
        let zero = zero ?? PeriodFit.extremum(of: shape, isHighest: isHighest)
        return middle + clock.time(zero - zero.rounded(), coefficients)
    }

    init(order: Int, start: Double, end: Double, coefficients: [Double], covariance: [Double], reduced: [Double], preferredOrder: Int, scales: [(group: String, scale: Double)], doubt: Doubt?,
         shifts: [Shift], locals: [Local], shape: [Double], zero: Double?, minima: Minima?, day: Double?, measure: @escaping @Sendable (Double) -> (shifts: [Shift], locals: [Local])) {
        (self.order, self.start, self.end, self.coefficients, self.covariance) = (order, start, end, coefficients, covariance)
        (self.reduced, self.preferredOrder, self.scales, self.doubt) = (reduced, preferredOrder, scales, doubt)
        (self.shifts, self.locals, self.shape, self.zero, self.minima, self.day, self.measure) = (shifts, locals, shape, zero, minima, day, measure)
    }

    /// The same fit, with O-C and the periods found in segments of another length, though not less than a period. Nil is for the usual one, that the fit itself has.
    public func measured(segment: Double?) -> Self {
        var new = self
        let period = 1 / coefficients[0]
        (new.shifts, new.locals) = measure(max(segment ?? Self.usualWindow(span: end - start, period: period, day: day), period))
        return new
    }

    /// The length of the stretches that the period is found in and the phase measured.
    public static func usualWindow(span: Double, period: Double, day: Double?) -> Double { min(day.map { 100 * $0 } ?? .infinity, max(span / 10, 5 * period)) }

    // MARK: Fit

    /// Nil if there are too few points, or the task was cancelled.
    /// - Parameters:
    ///   - period: To start from, to about a twentieth of it.
    ///   - trendWindow: Of the trends to be fitted together with it, if there are any.
    ///   - harmonics: Of the shapes. Nil for as many as the light curve needs.
    ///   - isShared: Whether all the bands have the same shape, and not only those of the same group.
    public init?(_ curve: LightCurve, period: Double, order: Int, trendWindow: Double? = nil, isShared: Bool = false, harmonics: Int? = nil) {
        let (bands, hasErrors) = curve.prepared(), times = bands.flatMap(\.times)
        guard period > 0, period.isFinite, harmonics ?? 1 > 0, (0...Self.maxOrder).contains(order), let start = times.min(), let end = times.max(), end - start > 3 * period else { return nil }
        let middle = (start + end) / 2, day = LightCurve.day(curve.timeUnit)
        let series = bands.map { band -> Series in
            let sorted = band.times.indices.sorted { band.times[$0] < band.times[$1] }
            return Series(group: isShared ? "" : band.group, times: sorted.map { band.times[$0] - middle }, values: sorted.map { band.values[$0] }, weights: sorted.map { band.weights[$0] })
        }
        var fitter = Fitter(series: series, clock: Clock(half: (end - start) / 2, count: order + 1), harmonics: harmonics ?? 3, trend: trendWindow.map { ($0, day) }, hasErrors: hasErrors, frequency: 1 / period,
                            window: Self.usualWindow(span: end - start, period: period, day: day))
        // A few points with errors much too small would outweigh thousands of others, so those of each group are scaled to its scatter
        var factors: [String: Double] = [:], stages: [Fitted] = []
        for pass in 0...4 {
            guard let new = harmonics == nil ? fitter.stagesOfBestShape() : fitter.stages() else { return nil }
            stages = new
            // Before the scales, or they would be of a wrong count
            stages[order] = fitter.across(stages[order])
            guard hasErrors, pass < 4, fitter.scale(&factors, by: stages[order]) else { break }
            fitter.series = series.map { its in
                let factor = factors[its.group] ?? 1
                return Series(group: its.group, times: its.times, values: its.values, weights: its.weights.map { $0 / (factor * factor) })
            }
        }
        for k in stages.indices.dropLast() { stages[k] = fitter.across(stages[k]) }
        var doubt: Doubt?
        for k in stages.indices.dropFirst() {
            guard let again = fitter.again(stages[k]) else { continue }
            if k == order, let gap = again.doubt { doubt = Doubt(from: gap.from + middle, to: gap.to + middle, cycles: gap.cycles, others: gap.others) }
            stages[k] = again.fit
        }
        guard !Task.isCancelled else { return nil }
        let final = stages[order], scale = max(final.chi2 / Double(final.freedom), .leastNormalMagnitude) * final.redness * final.redness, points = log(Double(times.count))
        var sizes: [String: Int] = [:]
        for band in series { sizes[band.group, default: 0] += band.times.count }
        guard let main = final.shapes.keys.max(by: { (sizes[$0]!, $1) < (sizes[$1]!, $0) }), final.coefficients[0] > 0 else { return nil }
        let c = final.coefficients, clock = fitter.clock
        let known = fitter
        measure = { window in
            var fitter = known
            fitter.window = window
            let shifts = fitter.shifts(from: { clock.phase($0, c) }, frequency: { time in zip(clock.powers(time), c).reduce(0) { $0 + $1.0 * $1.1 } }, final.shapes)
                .map { Shift(time: $0.time + middle, first: $0.first + middle, last: $0.last + middle, count: $0.count, shift: $0.shift, error: $0.error, amplitude: $0.amplitude) }
            let locals = fitter.periods(around: c[0]).filter(\.isCertain)
                .map { Local(time: $0.time + middle, first: $0.first + middle, last: $0.last + middle, period: LineFit.Value(value: 1 / $0.frequency, error: $0.error / ($0.frequency * $0.frequency))) }
            return (shifts, locals)
        }
        (shifts, locals) = measure(fitter.window)
        guard !Task.isCancelled else { return nil }
        (self.order, self.start, self.end, self.doubt, zero, minima, self.day) = (order, start, end, doubt, nil, nil, day)
        (coefficients, covariance, shape) = (final.coefficients, final.covariance, final.shapes[main]!)
        reduced = stages.map { $0.chi2 / Double($0.freedom) }
        preferredOrder = stages.indices.min { stages[$0].chi2 / scale + Double($0) * points < stages[$1].chi2 / scale + Double($1) * points }!
        scales = factors.map { (group: $0.key, scale: $0.value) }.sorted { ($1.scale, $0.group) < ($0.scale, $1.group) }
    }

    // MARK: Time and phase

    /// The phase for the coefficients of the frequency, with the times from the middle.
    struct Clock {
        let half: Double, count: Int

        func powers(_ time: Double) -> [Double] {
            var power = 1.0
            return (0..<count).map { _ in
                defer { power *= time / half }
                return power
            }
        }

        /// What the phase is made of.
        func integrals(_ time: Double) -> [Double] { powers(time).enumerated().map { $1 * time / Double($0 + 1) } }

        func phase(_ time: Double, _ coefficients: [Double]) -> Double {
            let part = time / half
            var sum = 0.0
            for k in coefficients.indices.reversed() { sum = sum * part + coefficients[k] / Double(k + 1) }
            return sum * time
        }

        /// When the phase is this.
        func time(_ phase: Double, _ coefficients: [Double]) -> Double {
            var time = phase / coefficients[0]
            for _ in 0..<10 { time -= (self.phase(time, coefficients) - phase) / zip(powers(time), coefficients).reduce(0) { $0 + $1.0 * $1.1 } }
            return time
        }
    }

    fileprivate struct Series {
        let group: String
        let times, values, weights: [Double]

        func part(_ range: Range<Double>) -> Series? {
            let rows = times.indices.filter { range.contains(times[$0]) }
            return rows.isEmpty ? nil : Series(group: group, times: rows.map { times[$0] }, values: rows.map { values[$0] }, weights: rows.map { weights[$0] })
        }
    }

    fileprivate struct Fitted {
        var coefficients: [Double], covariance: [Double] = [], chi2: Double, freedom: Int, shapes: [String: [Double]]
        /// How much worse than white the noise is on the scale of a tenth of a cycle.
        var redness = 1.0
    }
}

/// The least squares of a symmetric matrix given by its lower half, without what cannot be told from the rest.
func leastSquares(_ a: [Double], _ b: [Double], width: Int = 1) -> [Double] {
    let n = b.count / width
    var l = a, x = b, isKept = [Bool](repeating: true, count: n)
    for i in 0..<n {
        for j in 0...i where isKept[j] {
            var sum = l[i * n + j]
            for k in 0..<j where isKept[k] { sum -= l[i * n + k] * l[j * n + k] }
            if i > j { l[i * n + j] = sum / l[j * n + j] } else if sum > 1e-11 * a[i * n + i], sum > 0 { l[i * n + i] = sum.squareRoot() } else { isKept[i] = false }
        }
    }
    for w in 0..<width {
        for i in 0..<n {
            guard isKept[i] else {
                x[i * width + w] = 0
                continue
            }
            for k in 0..<i where isKept[k] { x[i * width + w] -= l[i * n + k] * x[k * width + w] }
            x[i * width + w] /= l[i * n + i]
        }
        for i in (0..<n).reversed() where isKept[i] {
            for k in i + 1..<max(n, i + 1) where isKept[k] { x[i * width + w] -= l[k * n + i] * x[k * width + w] }
            x[i * width + w] /= l[i * n + i]
        }
    }
    return x
}

/// Weighted least squares for a few columns.
private func fitted(_ rows: [[Double]], _ y: [Double], _ weights: [Double]) -> [Double] {
    let n = rows[0].count
    var a = [Double](repeating: 0, count: n * n), b = [Double](repeating: 0, count: n)
    for (row, (value, weight)) in zip(rows, zip(y, weights)) {
        for i in 0..<n {
            b[i] += weight * row[i] * value
            for j in 0...i { a[i * n + j] += weight * row[i] * row[j] }
        }
    }
    return leastSquares(a, b)
}

// MARK: One series

/// The points with their level or trend, which is taken out of whatever is fitted to them.
private struct Member {
    let times, values, weights: [Double]
    let columns: Int
    /// What is left by the level or the trend alone.
    let whole: Double
    private let first: [Int], splines, matrix, ofValues: [Double]

    init(_ series: PeriodChange.Series, trend: (window: Double, day: Double?)?) {
        (times, values, weights) = (series.times, series.values, series.weights)
        var first = [Int](repeating: 0, count: times.count), splines = [Double](repeating: 0, count: 4 * times.count), count = 1, matrix = [weights.reduce(0, +).squareRoot(), 0, 0, 0]
        for i in times.indices { splines[4 * i] = 1 }
        if let trend {
            let its = Trend.Columns(times, window: trend.window, day: trend.day)
            if its.count > 1, let l = Trend.factor(its.matrix(weights, penalty: Trend.penalty * Periodogram.median(weights))) { (first, splines, count, matrix) = (its.first, its.values, its.count, l) }
        }
        var d = [Double](repeating: 0, count: count + 3), squares = 0.0
        for i in times.indices {
            squares += weights[i] * values[i] * values[i]
            for j in 0..<4 { d[first[i] + j] += weights[i] * values[i] * splines[4 * i + j] }
        }
        d.removeLast(3)
        Trend.forward(matrix, &d)
        (self.first, self.splines, self.matrix, ofValues, columns) = (first, splines, matrix, d, count)
        whole = max(squares - d.reduce(0) { $0 + $1 * $1 }, 0)
    }

    /// Adds the products of the columns, and those with the values, to the lower half of a matrix.
    @inline(__always)
    func add(to a: inout [Double], _ b: inout [Double], width: Int, _ fill: (Int, UnsafeMutableBufferPointer<Double>) -> Void) {
        var row = [Double](repeating: 0, count: width), c = [Double](repeating: 0, count: (columns + 3) * width)
        row.withUnsafeMutableBufferPointer { row in c.withUnsafeMutableBufferPointer { c in a.withUnsafeMutableBufferPointer { a in b.withUnsafeMutableBufferPointer { b in
            splines.withUnsafeBufferPointer { splines in
                for i in times.indices {
                    fill(i, row)
                    let weight = weights[i], value = values[i], at = first[i] * width, spline = splines.baseAddress! + 4 * i
                    for p in 0..<width {
                        let weighted = weight * row[p]
                        b[p] += weighted * value
                        for q in 0...p { a[p * width + q] += weighted * row[q] }
                        for j in 0..<4 where spline[j] != 0 { c[at + j * width + p] += weighted * spline[j] }
                    }
                }
            }
        } } } }
        c.removeLast(3 * width)
        Trend.forward(matrix, &c, width: width)
        for i in 0..<columns {
            for p in 0..<width {
                b[p] -= c[i * width + p] * ofValues[i]
                for q in 0...p { a[p * width + q] -= c[i * width + p] * c[i * width + q] }
            }
        }
    }

    /// What is left of each point, by its error, without a curve and the level or the trend under it.
    func residuals(_ curve: [Double]) -> [Double] {
        var left = zip(values, curve).map { $0 - $1 }, d = [Double](repeating: 0, count: columns + 3)
        for i in left.indices { for j in 0..<4 { d[first[i] + j] += weights[i] * left[i] * splines[4 * i + j] } }
        d.removeLast(3)
        Trend.forward(matrix, &d)
        Trend.backward(matrix, &d)
        d += [0, 0, 0]
        for i in left.indices {
            for j in 0..<4 { left[i] -= splines[4 * i + j] * d[first[i] + j] }
            left[i] *= weights[i].squareRoot()
        }
        return left
    }
}

// MARK: All of them

private struct Fitter {
    typealias Fitted = PeriodChange.Fitted

    var series: [PeriodChange.Series]
    let clock: PeriodChange.Clock
    var harmonics: Int
    let trend: (window: Double, day: Double?)?
    let hasErrors: Bool
    /// To start from.
    let frequency: Double
    var window: Double

    private typealias Groups = [(name: String, members: [Member])]

    private func groups(_ series: [PeriodChange.Series]) -> (fitted: Groups, others: Groups) {
        let all: Groups = Dictionary(grouping: series, by: \.group).sorted { $0.key < $1.key }.map { ($0.key, $0.value.map { Member($0, trend: trend) }) }
        func isEnough(_ members: [Member]) -> Bool { members.reduce(0) { $0 + $1.times.count - $1.columns } > 2 * harmonics + 2 }
        return (all.filter { isEnough($0.members) }, all.filter { !isEnough($0.members) })
    }

    /// Harmonics of the phases of a group, and what of the chi-squared they explain.
    private func shape(_ members: [Member], _ phase: (Double) -> Double) -> (shape: [Double], explained: Double, matrix: [Double], ofValues: [Double]) {
        let size = 2 * harmonics
        var a = [Double](repeating: 0, count: size * size), b = [Double](repeating: 0, count: size)
        for its in members { its.add(to: &a, &b, width: size) { PeriodFit.fill($1, phase(its.times[$0]), harmonics) } }
        let found = leastSquares(a, b)
        return (found, zip(found, b).reduce(0) { $0 + $1.0 * $1.1 }, a, b)
    }

    private func curve(_ shape: [Double], _ phases: [Double]) -> [Double] {
        var h = [Double](repeating: 0, count: shape.count)
        return h.withUnsafeMutableBufferPointer { h in
            phases.map { phase in
                PeriodFit.fill(h, phase, harmonics)
                var sum = 0.0
                for k in h.indices { sum += h[k] * shape[k] }
                return sum
            }
        }
    }

    /// In no particular order, as each takes long enough by itself.
    private func inParallel<T: Sendable>(_ count: Int, _ work: @Sendable (Int) -> T?) -> [T?] {
        var result = [T?](repeating: nil, count: count)
        result.withUnsafeMutableBufferPointer { result in
            nonisolated(unsafe) let result = result
            DispatchQueue.concurrentPerform(iterations: count) { i in if !Task.isCancelled { result[i] = work(i) } }
        }
        return result
    }

    // MARK: The phase

    /// The coefficients next to these, with the shapes of the groups solved for at each step.
    private func fit(_ start: [Double], _ groups: (fitted: Groups, others: Groups)) -> Fitted? {
        let count = start.count, clock = PeriodChange.Clock(half: clock.half, count: count), size = 2 * harmonics, width = size + count
        guard !groups.fitted.isEmpty else { return nil }
        let rest = groups.others.flatMap(\.members).reduce(0) { $0 + $1.whole }, all = groups.fitted.flatMap(\.members), whole = all.reduce(rest) { $0 + $1.whole }
        // For each of them to move the phase by a hundredth of a cycle at the ends
        let steps = (0..<count).map { 0.01 * Double($0 + 1) / clock.half }

        func chi2(_ c: [Double]) -> (chi2: Double, shapes: [[Double]]) {
            let found = groups.fitted.map { shape($0.members) { clock.phase($0, c) } }
            return (whole - found.reduce(0) { $0 + $1.explained }, found.map(\.shape))
        }
        /// The products of the derivatives by the coefficients, without what the shapes take of them, and with what is left of the values.
        func derivatives(_ c: [Double], _ shapes: [[Double]]) -> (a: [Double], b: [Double]) {
            var total = [Double](repeating: 0, count: count * count), gradient = [Double](repeating: 0, count: count)
            for (group, shape) in zip(groups.fitted, shapes) {
                var a = [Double](repeating: 0, count: width * width), b = [Double](repeating: 0, count: width)
                for its in group.members {
                    its.add(to: &a, &b, width: width) { i, row in
                        let time = its.times[i]
                        PeriodFit.fill(row, clock.phase(time, c), harmonics)
                        var slope = 0.0
                        for k in 0..<harmonics { slope += 2 * .pi * Double(k + 1) * (shape[2 * k + 1] * row[2 * k] - shape[2 * k] * row[2 * k + 1]) }
                        var power = slope * time
                        for k in 0..<count {
                            row[size + k] = power / Double(k + 1) * steps[k]
                            power *= time / clock.half
                        }
                    }
                }
                var own = [Double](repeating: 0, count: size * size), mixed = [Double](repeating: 0, count: size * count)
                for p in 0..<size {
                    for q in 0...p { own[p * size + q] = a[p * width + q] }
                    for k in 0..<count { mixed[p * count + k] = a[(size + k) * width + p] }
                }
                let taken = leastSquares(own, mixed, width: count)
                for k in 0..<count {
                    gradient[k] += b[size + k]
                    for p in 0..<size { gradient[k] -= mixed[p * count + k] * shape[p] }
                    for m in 0...k {
                        total[k * count + m] += a[(size + k) * width + size + m]
                        for p in 0..<size { total[k * count + m] -= mixed[p * count + k] * taken[p * count + m] }
                    }
                }
            }
            return (total, gradient)
        }

        var c = start, now = chi2(c), reach = 1.0, (a, b) = derivatives(c, now.shapes)
        for _ in 0..<100 {
            guard !Task.isCancelled else { return nil }
            // As far as the straight line may be trusted
            var damping = 0.0, step = leastSquares(a, b)
            let largest = (0..<count).map { a[$0 * count + $0] }.max()!
            func length(_ x: [Double]) -> Double { x.reduce(0) { $0 + $1 * $1 }.squareRoot() }
            while length(step) > reach {
                damping = max(damping * 2, 1e-9 * largest)
                guard damping < 1e30 * largest else { break }
                var damped = a
                for k in 0..<count { damped[k * count + k] += damping }
                step = leastSquares(damped, b)
            }
            var expected = 0.0
            for k in 0..<count {
                expected += 2 * step[k] * b[k]
                for m in 0..<count { expected -= step[k] * step[m] * a[max(k, m) * count + min(k, m)] }
            }
            let next = zip(c, zip(step, steps)).map { $0 + $1.0 * $1.1 }, new = chi2(next), gained = now.chi2 - new.chi2
            if gained > 0 {
                (c, now) = (next, new)
                (a, b) = derivatives(c, now.shapes)
            }
            if expected <= 1e-9 * max(now.chi2, .leastNormalMagnitude) || length(step) < 1e-7 { break }
            if gained < 0.25 * expected { reach = length(step) / 4 } else if gained > 0.75 * expected, length(step) > 0.9 * reach { reach *= 2 }
        }

        let points = all.reduce(0) { $0 + $1.times.count } + groups.others.flatMap(\.members).reduce(0) { $0 + $1.times.count }
        let used = (groups.fitted + groups.others).flatMap(\.members).reduce(0) { $0 + $1.columns } + size * groups.fitted.count + count, freedom = max(points - used, 1)
        var residuals: [Double] = []
        for (group, shape) in zip(groups.fitted, now.shapes) { for its in group.members { residuals += its.residuals(curve(shape, its.times.map { clock.phase($0, c) })) } }
        let redness = PeriodFit.redness(all.flatMap(\.times), residuals, frequency: c[0])
        var one = [Double](repeating: 0, count: count * count)
        for k in 0..<count { one[k * count + k] = 1 }
        var covariance = leastSquares(a, one, width: count)
        for i in 0..<count { for j in 0..<count { covariance[i * count + j] *= steps[i] * steps[j] * now.chi2 / Double(freedom) * redness * redness } }
        return Fitted(coefficients: c, covariance: covariance, chi2: now.chi2, freedom: freedom, shapes: Dictionary(uniqueKeysWithValues: zip(groups.fitted.map(\.name), now.shapes)), redness: redness)
    }

    /// From a constant period to the order asked for. Nil if there are too few points, or the task was cancelled.
    func stages() -> [Fitted]? {
        let groups = groups(series), local = periods(around: frequency)
        var stages: [Fitted] = []
        for order in 0..<clock.count {
            // From the last one, and from the periods of the stretches, as one that changes a lot is out of reach from a constant one
            var starts: [[Double]] = [[frequency]]
            if let last = stages.last { starts = [last.coefficients + [0]] }
            if order > 0, local.count > order + 1 { starts.append(coefficients(order + 1, frequencies: local)) }
            guard var best = starts.compactMap({ fit($0, groups) }).min(by: { $0.chi2 < $1.chi2 }) else { return nil }
            if order > 0 {
                // And from the phases of the stretches, with the cycles between them counted one after another. For each order, or one stuck far from its best would make the next one look needed
                let shifts = shifts(from: { $0 * frequency }, frequency: { _ in frequency }, best.shapes)
                if shifts.count > order + 1, let new = fit(coefficients(order + 1, phases: counted(shifts.map { ($0.time, $0.time * frequency - $0.shift, $0.error) }, order: order)), groups), new.chi2 < best.chi2 { best = new }
            }
            stages.append(best)
        }
        return Task.isCancelled ? nil : stages
    }

    /// The same with as many harmonics as are needed at the period to start from, and once more if there are others at the phase found: a period that changes smears any shape.
    mutating func stagesOfBestShape() -> [Fitted]? {
        guard let first = bestHarmonics([frequency]) else { return nil }
        harmonics = first
        guard let stages = stages(), let next = bestHarmonics(stages.last!.coefficients) else { return nil }
        guard next != first else { return stages }
        harmonics = next
        return self.stages()
    }

    /// By the Bayesian information criterion, in units of the scatter about the most detailed shape. Nil if there are too few points for any.
    private func bestHarmonics(_ coefficients: [Double]) -> Int? {
        let clock = PeriodChange.Clock(half: clock.half, count: coefficients.count), count = series.reduce(0) { $0 + $1.times.count }
        let found = inParallel(PeriodChange.harmonics.count) { k -> (harmonics: Int, chi2: Double, parameters: Int)? in
            var its = self
            its.harmonics = PeriodChange.harmonics[k]
            let (enough, others) = its.groups(series), members = (enough + others).flatMap(\.members)
            let parameters = coefficients.count + members.reduce(0) { $0 + $1.columns } + 2 * its.harmonics * enough.count
            guard !enough.isEmpty, count - parameters > 1 else { return nil }
            let chi2 = enough.reduce(members.reduce(0) { $0 + $1.whole }) { $0 - its.shape($1.members) { clock.phase($0, coefficients) }.explained }
            return (its.harmonics, chi2, parameters)
        }.compactMap { $0 }
        guard let last = found.last, !Task.isCancelled else { return nil }
        let scale = max(last.chi2 / Double(count - last.parameters), .leastNormalMagnitude), points = log(Double(count))
        return found.min { $0.chi2 / scale + Double($0.parameters) * points < $1.chi2 / scale + Double($1.parameters) * points }!.harmonics
    }

    // MARK: Stretches

    /// Each from the first point after the last one, for them to follow the seasons.
    private var stretches: [Range<Double>] {
        let times = series.flatMap(\.times).sorted()
        var result: [Range<Double>] = [], end = -Double.infinity
        for time in times where time >= end {
            end = time + window
            result.append(time..<end)
        }
        return result
    }

    struct Part {
        let time, first, last, frequency, error: Double, isCertain: Bool
    }

    /// The frequency in each stretch by itself, which needs no count of the cycles between them.
    func periods(around frequency: Double) -> [Part] {
        let stretches = stretches
        return inParallel(stretches.count) { k -> Part? in
            let its = series.compactMap { $0.part(stretches[k]) }, times = its.flatMap(\.times), span = times.max()! - times.min()!
            guard span * frequency >= 3 else { return nil }
            let groups = groups(its), members = (groups.fitted + groups.others).flatMap(\.members)
            guard !groups.fitted.isEmpty else { return nil }
            let whole = members.reduce(0) { $0 + $1.whole }, freedom = max(times.count - members.reduce(0) { $0 + $1.columns } - 2 * harmonics * groups.fitted.count - 1, 1)
            func chi2(_ f: Double) -> Double { groups.fitted.reduce(whole) { $0 - shape($1.members) { $0 * f }.explained } }
            let reach = 0.05 * frequency, step = max(0.1 / span, 2 * reach / 2000), grid = Array(stride(from: frequency - reach, to: frequency + reach + step / 2, by: step))
            var values: [Double] = []
            for f in grid {
                guard !Task.isCancelled else { return nil }
                values.append(chi2(f))
            }
            let i = values.indices.min { values[$0] < values[$1] }!
            guard i > 0, i < grid.count - 1 else { return nil }
            let bend = values[i - 1] - 2 * values[i] + values[i + 1]
            guard bend > 0 else { return nil }
            let found = grid[i] + 0.5 * step * (values[i - 1] - values[i + 1]) / bend
            var residuals: [Double] = []
            for group in groups.fitted {
                let shape = shape(group.members) { $0 * found }.shape
                for its in group.members { residuals += its.residuals(curve(shape, its.times.map { $0 * found })) }
            }
            let redness = PeriodFit.redness(groups.fitted.flatMap(\.members).flatMap(\.times), residuals, frequency: found)
            let error = step * (max(values[i] / Double(freedom), hasErrors ? 1 : 0) * 2 / bend).squareRoot() * redness
            // Another minimum nearly as deep cannot be told from it, and with a few points any is by chance
            let scale = max(values[i] / Double(freedom), hasErrors ? 1 : 0)
            let isCertain = freedom >= 10 && !(1..<values.count - 1).contains { $0 != i && values[$0] < values[$0 - 1] && values[$0] < values[$0 + 1] && values[$0] - values[i] < 9 * scale }
            return Part(time: times.reduce(0, +) / Double(times.count), first: times.min()!, last: times.max()!, frequency: found, error: max(error, .leastNormalMagnitude), isCertain: isCertain)
        }.compactMap { $0 }
    }

    /// How much later each stretch is than a phase, by the shapes of the groups moved together and with a common amplitude.
    func shifts(from phase: @Sendable (Double) -> Double, frequency: @Sendable (Double) -> Double, _ shapes: [String: [Double]]) -> [PeriodChange.Shift] {
        let stretches = stretches, size = 2 * harmonics, trials = 200
        var totals: [String: Int] = [:]
        for its in series { totals[its.group, default: 0] += its.times.count }
        @Sendable func rotated(_ shape: [Double], _ shift: Double) -> [Double] {
            var result = shape
            for k in 0..<harmonics {
                let angle = 2 * Double.pi * Double(k + 1) * shift, (c, s) = (cos(angle), sin(angle))
                (result[2 * k], result[2 * k + 1]) = (shape[2 * k] * c - shape[2 * k + 1] * s, shape[2 * k] * s + shape[2 * k + 1] * c)
            }
            return result
        }
        let known = totals
        return inParallel(stretches.count) { k -> PeriodChange.Shift? in
            let inside = Dictionary(grouping: series.compactMap { $0.part(stretches[k]) }, by: \.group)
            // One seen here only has its shape by the very points measured, and tells nothing
            let used = inside.filter { name, its in shapes[name] != nil && known[name]! - its.reduce(0) { $0 + $1.times.count } > 2 * harmonics + 2 }.sorted { $0.key < $1.key }
            let groups = used.map { name, its in (shape: shapes[name]!, members: its.map { Member($0, trend: trend) }) }, members = groups.flatMap(\.members)
            let times = members.flatMap(\.times), columns = members.reduce(0) { $0 + $1.columns }
            guard times.count >= columns + 12 else { return nil }
            let bins = Set(times.map { time -> Int in
                let cycles = phase(time)
                return min(Int((cycles - cycles.rounded(.down)) * 20), 19)
            })
            guard bins.count >= 8 else { return nil }
            let normal = groups.map { shape($0.members, phase) }, whole = members.reduce(0) { $0 + $1.whole }
            func parts(_ shift: Double) -> (num: Double, den: Double) {
                var (num, den) = (0.0, 0.0)
                for (group, its) in zip(groups, normal) {
                    let r = rotated(group.shape, shift)
                    for p in 0..<size {
                        num += r[p] * its.ofValues[p]
                        for q in 0..<size { den += r[p] * r[q] * its.matrix[max(p, q) * size + min(p, q)] }
                    }
                }
                return (num, den)
            }
            let found = (0..<trials).map { parts(Double($0) / Double(trials) - 0.5) }
            let values = found.map { $0.num > 0 && $0.den > 0 ? whole - $0.num * $0.num / $0.den : whole }
            let i = values.indices.min { values[$0] < values[$1] }!, step = 1 / Double(trials)
            let before = values[(i + trials - 1) % trials], after = values[(i + 1) % trials], bend = before - 2 * values[i] + after
            guard bend > 0, found[i].den > 0 else { return nil }
            let shift = Double(i) * step - 0.5 + 0.5 * step * (before - after) / bend, amplitude = found[i].num / found[i].den
            var residuals: [Double] = []
            for group in groups {
                let its = rotated(group.shape, shift).map { $0 * amplitude }
                for member in group.members { residuals += member.residuals(curve(its, member.times.map(phase))) }
            }
            let time = times.reduce(0, +) / Double(times.count), redness = PeriodFit.redness(times, residuals, frequency: frequency(time))
            let error = step * (max(values[i] / Double(max(times.count - columns - 2, 1)), hasErrors ? 1 : 0) * 2 / bend).squareRoot() * redness
            // Only guessed at otherwise
            guard error <= 0.25 else { return nil }
            return PeriodChange.Shift(time: time, first: times.min()!, last: times.max()!, count: times.count, shift: shift - (shift + 0.5).rounded(.down), error: max(error, 1e-12), amplitude: amplitude)
        }.compactMap { $0 }
    }

    /// The phases with whole cycles added, starting from that known best and always going on to the closest one, for each to be where those before it tell.
    private func counted(_ phases: [(time: Double, phase: Double, error: Double)], order most: Int) -> [(time: Double, phase: Double, error: Double)] {
        var known = phases.sorted { $0.time < $1.time }
        var low = known.indices.min { known[$0].error < known[$1].error }!, high = low
        func predicted(_ time: Double) -> Double {
            let its = known[low...high]
            guard low < high else { return known[low].phase + frequency * (time - known[low].time) }
            // What little a few stretches tell of the change is not to be carried further than they reach
            let first = known[low].time, last = known[high].time, isFar = max(first - time, time - last) > last - first
            let order = isFar ? 0 : min(most, max(0, (its.count - 2) / 2)), middle = (first + last) / 2, half = max((last - first) / 2, .leastNormalMagnitude)
            func row(_ time: Double) -> [Double] { (0...order + 1).map { pow((time - middle) / half, Double($0)) } }
            var found = fitted(its.map { row($0.time) }, its.map(\.phase), its.map { 1 / ($0.error * $0.error) })
            func value(_ time: Double) -> Double { zip(row(time), found).reduce(0) { $0 + $1.0 * $1.1 } }
            found[0] += Periodogram.median(its.map { $0.phase - value($0.time) })
            return value(time)
        }
        while high - low + 1 < known.count {
            let before = low > 0 ? known[low].time - known[low - 1].time : .infinity, after = high < known.count - 1 ? known[high + 1].time - known[high].time : .infinity
            let next = before < after ? low - 1 : high + 1
            known[next].phase += (predicted(known[next].time) - known[next].phase).rounded()
            (low, high) = (min(low, next), max(high, next))
        }
        return known
    }

    private func coefficients(_ count: Int, phases: [(time: Double, phase: Double, error: Double)]) -> [Double] {
        let clock = PeriodChange.Clock(half: clock.half, count: count)
        return Array(fitted(phases.map { [1] + clock.integrals($0.time).map { $0 / clock.half } }, phases.map(\.phase), phases.map { 1 / ($0.error * $0.error) })[1...]).map { $0 / clock.half }
    }

    /// Without those far from the others, and with none known much better than they are.
    private func coefficients(_ count: Int, frequencies: [Part]) -> [Double] {
        let clock = PeriodChange.Clock(half: clock.half, count: count), usual = Periodogram.median(frequencies.map(\.error)), errors = frequencies.map { max($0.error, usual) }, rows = frequencies.map { clock.powers($0.time) }
        var kept = [Bool](repeating: true, count: rows.count), found: [Double] = []
        for _ in 0..<4 {
            let its = kept.indices.filter { kept[$0] }
            found = fitted(its.map { rows[$0] }, its.map { frequencies[$0].frequency }, its.map { 1 / (errors[$0] * errors[$0]) })
            let left = rows.indices.map { i in abs(frequencies[i].frequency - zip(rows[i], found).reduce(0) { $0 + $1.0 * $1.1 }) / errors[i] }
            let scatter = 1.4826 * Periodogram.median(its.map { left[$0] }), next = left.map { $0 < 3 * scatter }
            guard scatter > 0, next.count(where: { $0 }) > count, next != kept else { break }
            kept = next
        }
        return found
    }

    // MARK: Once more

    /// What the errors are too small by. False if they were scaled well enough before.
    func scale(_ factors: inout [String: Double], by fit: Fitted) -> Bool {
        var sums: [String: (chi2: Double, freedom: Int)] = [:]
        for its in series {
            let member = Member(its, trend: trend), shape = fit.shapes[its.group]
            let chi2 = shape.map { shape in member.residuals(curve(shape, its.times.map { clock.phase($0, fit.coefficients) })).reduce(0) { $0 + $1 * $1 } } ?? member.whole
            let old = sums[its.group] ?? (0, shape == nil ? 0 : -2 * harmonics)
            sums[its.group] = (old.chi2 + chi2, old.freedom + its.times.count - member.columns)
        }
        let before = factors
        var isSettled = true
        for (name, sum) in sums {
            let old = before[name] ?? 1, new = max(old * (sum.chi2 / Double(max(sum.freedom, 1))).squareRoot(), 1)
            if abs(log(new / old)) >= log(1.05) { isSettled = false }
            factors[name] = new
        }
        if isSettled { factors = before }
        return !isSettled
    }

    /// With up to a cycle more or less across the longest time without points, by halves, if that fits better.
    ///
    /// Unlike in lcserver: with the two eclipses taken for each other on one side of it, the shape has both alike, and the phases of the stretches do not tell which is which. So this starts from the fit, and not from them.
    func across(_ fit: Fitted) -> Fitted {
        let times = series.flatMap(\.times).sorted()
        var first = 0, widest = 0.0
        for i in times.indices.dropFirst() where times[i] - times[i - 1] > widest { (first, widest) = (i, times[i] - times[i - 1]) }
        guard first > 0 else { return fit }
        let before = times[..<first].reduce(0, +) / Double(first), after = times[first...].reduce(0, +) / Double(times.count - first)
        let steps = [-0.5, 0.5, -1, 1], groups = groups(series)
        let found = inParallel(steps.count) { k -> Fitted? in
            var start = fit.coefficients
            start[0] += steps[k] / (after - before)
            return self.fit(start, groups)
        }.compactMap { $0 }
        return found.reduce(fit) { $1.chi2 < $0.chi2 ? $1 : $0 }
    }

    /// From where the stretches are by the fit itself, also with other numbers of cycles across the widest gap between them.
    func again(_ fit: Fitted) -> (fit: Fitted, doubt: PeriodChange.Doubt?)? {
        let c = fit.coefficients, clock = PeriodChange.Clock(half: clock.half, count: c.count)
        // Shorter ones where there are too few, as with a single gap between two parts of the light curve
        var its = self, measured: [PeriodChange.Shift] = []
        while true {
            measured = its.shifts(from: { clock.phase($0, c) }, frequency: { time in zip(clock.powers(time), c).reduce(0) { $0 + $1.0 * $1.1 } }, fit.shapes).sorted { $0.time < $1.time }
            if measured.count > max(c.count, 2) || its.window * frequency < 6 { break }
            its.window /= 2
        }
        let shifts = measured
        guard shifts.count > max(c.count, 2) else { return nil }
        let phases: [Double] = shifts.map { clock.phase($0.time, c) - $0.shift }, gaps: [Double] = (1..<phases.count).map { phases[$0] - phases[$0 - 1] }
        let widest = gaps.indices.max { gaps[$0] < gaps[$1] }! + 1
        let counts = [0, -1, 1, -2, 2], groups = groups(series)
        let found = inParallel(counts.count) { k -> Fitted? in
            var moved: [(time: Double, phase: Double, error: Double)] = []
            for (i, shift) in shifts.enumerated() { moved.append((shift.time, phases[i] - (i < widest ? Double(counts[k]) : 0), shift.error)) }
            let start = coefficients(c.count, phases: moved)
            return self.fit(start, groups)
        }.compactMap { $0 }
        guard let least = found.min(by: { $0.chi2 < $1.chi2 }) else { return nil }
        let best = least.chi2 < fit.chi2 ? least : fit
        /// From one side of the gap to the other. Not what it was started from, as it may have come back from that.
        func cycles(_ fit: Fitted) -> Double { clock.phase(shifts[widest].time, fit.coefficients) - clock.phase(shifts[widest - 1].time, fit.coefficients) }
        let scale = max(best.chi2 / Double(best.freedom), hasErrors ? 1 : .leastNormalMagnitude)
        let near = found.filter { ($0.chi2 - best.chi2) / scale < PeriodFit.ambiguous }, others = Set(near.map { Int((cycles($0) - cycles(best)).rounded()) }).subtracting([0]).sorted()
        guard !others.isEmpty else { return (best, nil) }
        return (best, PeriodChange.Doubt(from: shifts[widest - 1].time, to: shifts[widest].time, cycles: cycles(best), others: others))
    }
}
