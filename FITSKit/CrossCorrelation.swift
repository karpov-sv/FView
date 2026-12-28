import Accelerate
import Foundation

/// The shift of a spectrum from another one, or from a list of lines, by all that is in it.
///
/// Both are divided by their continua and put on a grid of the logarithm of the vacuum wavelength, where a redshift is a shift.
public struct CrossCorrelation: Sendable {
    public enum Template: Sendable {
        case spectrum(Plot, Continuum.Options)
        case lines([SpectralLines])
    }

    public struct Peak: Sendable, Equatable {
        /// From the template.
        public let redshift: LineFit.Value
        /// Of the correlation, one being the best there may be.
        public let height: Double
        /// FWHM, in redshifts.
        public let width: Double
        /// The height in the deviations of what is away from it.
        public let significance: Double
    }

    /// The correlation at each of the redshifts, which grow. Not a number where the spectra have too little in common.
    public let redshifts, values: [Double]
    /// The highest first.
    public let peaks: [Peak]
    /// Whether the lines of the list are in absorption, when the correlation has its sign changed.
    public let isInverted: Bool

    /// Without the waves longer than this, which are not of the lines but of the continuum found.
    private static let longest = 0.02
    private static let maxCells = 1 << 19

    /// Nil if there is too little to compare.
    /// - Parameters:
    ///   - range: Of the redshifts.
    ///   - region: Of the spectrum, on its own axis. Nil for all of it.
    public init?(_ plot: Plot, _ options: Continuum.Options, template: Template, range: ClosedRange<Double>, region: ClosedRange<Double>? = nil) {
        guard range.lowerBound > -1, let own = Self.points(plot, options, region) else { return nil }
        let steps = own.flatMap { part in zip(part.u.dropFirst(), part.u).map { $0 - $1 } }.sorted()
        guard steps.count >= 20, let low = own.map({ $0.u[0] }).min(), let high = own.map({ $0.u[$0.u.count - 1] }).max(), low < high else { return nil }
        let shifts = log(1 + range.lowerBound)...log(1 + range.upperBound)
        let step = max(steps[steps.count / 2], (high - low + shifts.upperBound - shifts.lowerBound) / Double(Self.maxCells - 64))
        guard step > 0, let spectrum = Grid(own, low...high, step: step) else { return nil }

        // What may come under it, and a part more for the correlation around to be known
        let margin = max(0.03, 40 * step), wide = (low - shifts.upperBound - margin)...(high - shifts.lowerBound + margin)
        let other: Grid
        switch template {
        case .spectrum(let plot, let options):
            guard let points = Self.points(plot, options, nil), let grid = Grid(points, wide, step: step) else { return nil }
            other = grid
        case .lines(let groups):
            let places = Set(groups.filter { !$0.isSky }.flatMap(\.lines).map { log(SpectralLines.vacuum($0.wavelength)) }).filter(wide.contains)
            guard !places.isEmpty else { return nil }
            other = Grid(lines: places.sorted(), wide, step: step, width: max(3 * step, 7e-5))
        }

        guard let all = Self.correlation(other, spectrum) else { return nil }
        // Of this shift are the first of the values
        let first = Double(spectrum.first - other.first - other.values.count + 1)
        func index(_ shift: Double) -> Int { min(max(Int((shift / step - first).rounded()), 0), all.count - 1) }
        let seen = index(shifts.lowerBound)...index(shifts.upperBound), around = index(shifts.lowerBound - margin)...index(shifts.upperBound + margin)
        guard seen.count >= 3 else { return nil }
        var isInverted = false
        if case .lines = template {
            let known = all[seen].filter(\.isFinite)
            isInverted = -(known.min() ?? 0) > known.max() ?? 0
        }
        let values = isInverted ? all.map { -$0 } : all
        (self.isInverted, self.values) = (isInverted, Array(values[seen]))
        redshifts = seen.map { exp((Double($0) + first) * step) - 1 }

        let highest = seen.filter { i in
            i > 0 && i < values.count - 1 && values[i] > 0 && values[i] >= values[i - 1] && values[i] > values[i + 1]
        }.sorted { values[$0] > values[$1] }
        var peaks: [Peak] = [], taken: [ClosedRange<Double>] = []
        for i in highest.prefix(200) where peaks.count < 5 {
            guard values[i] > 0.3 * values[highest[0]], !taken.contains(where: { $0.contains(Double(i)) }) else { continue }
            // Where it falls to a half on both sides
            func half(_ way: Int) -> Double {
                var k = i
                while values.indices.contains(k + way), values[k + way] > values[i] / 2 { k += way }
                guard values.indices.contains(k + way), values[k + way].isFinite else { return Double(k) }
                return Double(k) + Double(way) * (values[k] - values[i] / 2) / (values[k] - values[k + way])
            }
            let left = half(-1), right = half(1), width = max(right - left, 1)
            taken.append((left - width / 2)...(right + width / 2))
            let away = around.filter { abs(Double($0 - i)) > 1.5 * width }.map { values[$0] }.filter(\.isFinite)
            guard away.count >= 10 else { continue }
            let middle = Self.median(away), scatter = Self.median(away.map { abs($0 - middle) }) / 0.6745
            let start = Double(i) + first
            guard let fine = Self.refined(other, spectrum, shift: start, width: width) else { continue }
            let ratio = exp(fine.shift * step)
            peaks.append(Peak(redshift: .init(value: ratio - 1, error: ratio * fine.error * step), height: values[i], width: ratio * width * step,
                              significance: scatter > 0 ? (values[i] - middle) / scatter : .infinity))
        }
        self.peaks = peaks
    }

    // MARK: Spectra

    private struct Points { let u, y: [Double] }

    /// Those of each series, over the continuum, by the logarithm of the vacuum wavelength in Angstroms, without what is of the atmosphere.
    private static func points(_ plot: Plot, _ options: Continuum.Options, _ region: ClosedRange<Double>?) -> [Points]? {
        guard let scale = plot.wavelengthUnit.flatMap({ SpectralLines.units[$0] }) else { return nil }
        let sky = [5577.34, 6300.30, 6363.78].map { plot.isVacuum ? SpectralLines.vacuum($0) : $0 }.map { ($0 - 1.5) * scale...($0 + 1.5) * scale }, ignored = plot.atmosphere + sky
        var result: [Points] = []
        for (series, continuum) in zip(plot.series, plot.continua(options)) {
            guard let continuum, !series.isFlagged else { continue }
            var known = series.x.indices.filter { i in
                let x = series.x[i]
                return x > 0 && x.isFinite && region?.contains(x) ?? true
            }
            known.sort { series.x[$0] < series.x[$1] }
            var u: [Double] = [], y: [Double] = []
            for i in known {
                let x = series.x[i], level = continuum.value(at: x), place = log(plot.isVacuum ? x / scale : SpectralLines.vacuum(x / scale))
                if let last = u.last, place <= last { continue }
                let isGood = series.y[i].isFinite && level > 0 && (series.error.map { $0[i] > 0 && $0[i].isFinite } ?? true) && !ignored.contains { $0.contains(x) }
                u.append(place)
                y.append(isGood ? series.y[i] / level - 1 : .nan)
            }
            if u.count >= 20 { result.append(Points(u: u, y: y)) }
        }
        return result.isEmpty ? nil : result
    }

    /// Averages over cells of the same size, the numbers of which are the same for all.
    private struct Grid {
        /// The number of the first one.
        let first: Int
        /// The length of the parts that have weights of their own, longer than lines.
        private static let part = 0.04
        /// Zero where nothing is known.
        var values, weights: [Double]

        init?(_ parts: [Points], _ range: ClosedRange<Double>, step: Double) {
            first = Int((range.lowerBound / step).rounded(.down))
            let count = Int((range.upperBound / step).rounded(.up)) - first
            guard count >= 20 else { return nil }
            var sums = [Double](repeating: 0, count: count), shares = sums
            for part in parts {
                // Lines from a point to the next one, cut by the borders of the cells
                for i in 1..<part.u.count {
                    let (a, b) = (part.u[i - 1], part.u[i]), (p, q) = (part.y[i - 1], part.y[i])
                    let near = max(i > 1 ? a - part.u[i - 2] : 0, i + 1 < part.u.count ? part.u[i + 1] - b : 0)
                    // Not over the gaps
                    guard p.isFinite, q.isFinite, b - a <= 4 * near else { continue }
                    var from = max(a, Double(first) * step)
                    let end = min(b, Double(first + count) * step)
                    while from < end {
                        let cell = min(max(Int((from / step).rounded(.down)) - first, 0), count - 1)
                        var to = min(end, Double(first + cell + 1) * step)
                        if to <= from { to = min(end, from + step * 1e-6) }
                        let middle = p + (q - p) * ((from + to) / 2 - a) / (b - a)
                        sums[cell] += middle * (to - from)
                        shares[cell] += to - from
                        from = to
                    }
                }
            }
            values = zip(sums, shares).map { $1 > 0.7 * step ? $0 / $1 : 0 }
            weights = shares.map { $0 > 0.7 * step ? 1 : 0 }
            guard weights.reduce(0, +) >= 20 else { return nil }
            limit()
            flatten(Int(longest / step))
            let trusted = trust(step: step)
            smooth()
            weights = trusted
        }

        /// Lines of the same strength.
        init(lines: [Double], _ range: ClosedRange<Double>, step: Double, width: Double) {
            let first = Int((range.lowerBound / step).rounded(.down)), count = Int((range.upperBound / step).rounded(.up)) - first
            self.first = first
            (values, weights) = ([Double](repeating: 0, count: count), [Double](repeating: 1, count: count))
            for line in lines {
                let place = line / step - Double(first) - 0.5, reach = 3 * width / step
                for i in max(Int(place - reach), 0)..<max(min(Int(place + reach) + 2, count), max(Int(place - reach), 0)) {
                    values[i] += exp(-4 * log(2) * pow((Double(i) - place) * step / width, 2))
                }
            }
            smooth()
            flatten(Int(longest / step))
        }

        /// For a few wrong points not to outweigh all the lines.
        private mutating func limit() {
            let sizes = values.indices.filter { weights[$0] > 0 }.map { abs(values[$0]) }.sorted(), most = 4 * sizes[sizes.count * 99 / 100]
            if most > 0 { values = values.map { min(max($0, -most), most) } }
        }

        /// By a little more than a cell, as between them the noise is averaged and would draw the shift there.
        private mutating func smooth() {
            let kernel = (-3...3).map { exp(-Double($0 * $0) / 2) }
            values = values.indices.map { i in
                guard weights[i] > 0 else { return 0 }
                var sum = 0.0, share = 0.0
                for k in -3...3 where values.indices.contains(i + k) && weights[i + k] > 0 {
                    sum += kernel[k + 3] * values[i + k]
                    share += kernel[k + 3]
                }
                return sum / share
            }
        }

        /// Takes off the averages around.
        private mutating func flatten(_ size: Int) {
            guard size > 8 else { return }
            var sums = [0.0], counts = [0.0]
            for (value, weight) in zip(values, weights) {
                sums.append(sums[sums.count - 1] + value * weight)
                counts.append(counts[counts.count - 1] + weight)
            }
            values = values.indices.map { i in
                let low = max(i - size / 2, 0), high = min(i + size / 2 + 1, values.count), count = counts[high] - counts[low]
                return weights[i] > 0 && count > 0 ? values[i] - (sums[high] - sums[low]) / count : 0
            }
        }

        /// The weights, less where there is more noise than lines, or much more of anything than elsewhere, as at the ends, for these not to outweigh the rest.
        /// They are for parts longer than the lines, and change slowly from one to the next, not to distort those.
        private func trust(step: Double) -> [Double] {
            let size = max(Int(Self.part / step), 50), count = max(values.count / size, 1), width = Double(values.count) / Double(count)
            var parts: [(place: Double, noise: Double, square: Double)] = []
            for k in 0..<count {
                let its = (Int(Double(k) * width)..<min(Int(Double(k + 1) * width), values.count)).filter { weights[$0] > 0 }.map { values[$0] }
                guard its.count >= 20 else { continue }
                // By the second differences, as lines are smooth from a cell to the next one
                var steps: [Double] = []
                for i in 1..<(its.count - 1) {
                    let sides = its[i - 1] + its[i + 1]
                    steps.append(abs(sides - 2 * its[i]))
                }
                let square: Double = vDSP.sumOfSquares(its) / Double(its.count)
                parts.append(((Double(k) + 0.5) * width, median(steps) / 0.6745 / 6.0.squareRoot(), square))
            }
            let usual = median(parts.map { $0.square })
            guard parts.count > 1, usual > 0 else { return weights }
            let trusted = parts.map { part -> Double in
                let excess = max(part.square - 4 * usual, 0)
                return usual / (usual + 4 * part.noise * part.noise + excess)
            }
            var k = 0
            return weights.indices.map { i in
                guard weights[i] > 0 else { return 0 }
                let place = Double(i) + 0.5
                while k < parts.count - 2, parts[k + 1].place < place { k += 1 }
                let share = min(max((place - parts[k].place) / (parts[k + 1].place - parts[k].place), 0), 1)
                return trusted[k] + (trusted[k + 1] - trusted[k]) * share
            }
        }
    }

    private static func median(_ values: [Double]) -> Double { values.isEmpty ? 0 : values.sorted()[values.count / 2] }

    // MARK: Correlation

    /// The coefficient for each shift of the second one, from that when only its first cell is over the last one of the other. Only of what both have.
    private static func correlation(_ a: Grid, _ b: Grid) -> [Double]? {
        let n = a.values.count, m = b.values.count, count = n + m - 1
        var log2n: vDSP_Length = 4
        while 1 << log2n < count { log2n += 1 }
        let size = 1 << Int(log2n)
        guard let setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetupD(setup) }
        func transform(_ real: inout [Double], _ imaginary: inout [Double], _ way: Int) {
            real.withUnsafeMutableBufferPointer { r in
                imaginary.withUnsafeMutableBufferPointer { i in
                    var split = DSPDoubleSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    vDSP_fft_zipD(setup, &split, 1, log2n, FFTDirection(way))
                }
            }
        }
        func spectrum(_ values: [Double]) -> (r: [Double], i: [Double]) {
            var r = values + [Double](repeating: 0, count: size - values.count), i = [Double](repeating: 0, count: size)
            transform(&r, &i, kFFTDirection_Forward)
            return (r, i)
        }
        typealias Transform = (r: [Double], i: [Double])
        // Turned round, for the sum of products to be a convolution
        func three(_ grid: Grid, _ isTurned: Bool) -> [Transform] {
            let products = [grid.weights, vDSP.multiply(grid.weights, grid.values), vDSP.multiply(grid.weights, vDSP.multiply(grid.values, grid.values))]
            return products.map { spectrum(isTurned ? $0.reversed() : $0) }
        }
        func sums(_ x: Transform, _ y: Transform) -> [Double] {
            var r = vDSP.subtract(vDSP.multiply(x.r, y.r), vDSP.multiply(x.i, y.i)), i = vDSP.add(vDSP.multiply(x.r, y.i), vDSP.multiply(x.i, y.r))
            transform(&r, &i, kFFTDirection_Inverse)
            return r[..<count].map { $0 / Double(size) }
        }
        let first = three(a, true), second = three(b, false)
        let w = sums(first[0], second[0]), x = sums(first[1], second[0]), y = sums(first[0], second[1])
        let xx = sums(first[2], second[0]), yy = sums(first[0], second[2]), xy = sums(first[1], second[1])
        // Where they have next to nothing in common, any correlation may be there
        let least = max(20, 0.1 * (w.max() ?? 0))
        return (0..<count).map { k in
            guard w[k] >= least else { return .nan }
            let p = xx[k] - x[k] * x[k] / w[k], q = yy[k] - y[k] * y[k] / w[k]
            return p > 1e-9 * xx[k] && q > 1e-9 * yy[k] ? (xy[k] - x[k] * y[k] / w[k]) / (p * q).squareRoot() : .nan
        }
    }

    /// The shift, in cells, for the first one to be the closest to the second, with its error.
    /// - Parameter width: Of the peak.
    private static func refined(_ a: Grid, _ b: Grid, shift start: Double, width: Double) -> (shift: Double, error: Double)? {
        var shift = start, found: (shift: Double, error: Double)?
        for round in 0..<12 {
            // The template there, and how it changes
            let away = Double(b.first - a.first) - shift, whole = Int(away.rounded(.down)), t = away - Double(whole)
            let low = max(0, 1 - whole), high = min(b.values.count, a.values.count - 2 - whole)
            guard high - low >= 20 else { return nil }
            var rows: [(s: Double, d: Double, y: Double, w: Double)] = []
            rows.reserveCapacity(high - low)
            for i in low..<high {
                let k = i + whole, w = b.weights[i] * min(a.weights[k - 1], a.weights[k], a.weights[k + 1], a.weights[k + 2])
                guard w > 0 else {
                    rows.append((0, 0, 0, 0))
                    continue
                }
                let (p, q, r, s) = (a.values[k - 1], a.values[k], a.values[k + 1], a.values[k + 2])
                let c1 = (r - p) / 2, c2 = p - 2.5 * q + 2 * r - s / 2, c3 = (s - p) / 2 + 1.5 * (q - r)
                rows.append((q + t * (c1 + t * (c2 + t * c3)), c1 + t * (2 * c2 + 3 * t * c3), b.values[i], w))
            }
            // Its strength, the level, and the shift
            var m = [Double](repeating: 0, count: 6), v = [Double](repeating: 0, count: 3)
            for row in rows where row.w > 0 {
                m[0] += row.w; m[1] += row.w * row.s; m[2] += row.w * row.s * row.s
                m[3] += row.w * row.d; m[4] += row.w * row.s * row.d; m[5] += row.w * row.d * row.d
                v[0] += row.w * row.y; v[1] += row.w * row.s * row.y; v[2] += row.w * row.d * row.y
            }
            let ss = m[2] - m[1] * m[1] / m[0], sd = m[4] - m[1] * m[3] / m[0], dd = m[5] - m[3] * m[3] / m[0]
            let sy = v[1] - m[1] * v[0] / m[0], dy = v[2] - m[3] * v[0] / m[0]
            guard ss > 0, dd - sd * sd / ss > 0 else { return nil }
            let strength = sy / ss, slope = sd / ss, own = dd - sd * slope
            // Moving the template forward by a cell takes its derivative off
            let change = -(dy - slope * sy) / (own * strength)
            guard strength != 0, change.isFinite else { return nil }
            let isDone = abs(change) < 1e-4 || round == 11
            if isDone {
                // By what is left, together with that of the cells around, which are not independent: by the noise, or by the lines that differ
                let level = (v[0] - strength * m[1]) / m[0], middle = (m[3] - slope * m[1]) / m[0]
                let parts = rows.map { row in row.w * (row.d - slope * row.s - middle) * (row.y - level - strength * row.s) }
                // How sharp it is, by both of them for the noise of one not to count as its lines
                var sharpness = 0.0
                for (n, i) in (low..<high).enumerated() where rows[n].w > 0 && i > 0 && i + 1 < b.values.count && b.weights[i - 1] > 0 && b.weights[i + 1] > 0 {
                    sharpness += rows[n].w * (rows[n].d - slope * rows[n].s - middle) * (b.values[i + 1] - b.values[i - 1]) / 2
                }
                guard sharpness * strength > 0 else { return nil }
                let reach = min(max(Int(2 * width), 3), 200)
                var sum = vDSP.sumOfSquares(parts)
                for k in 1...reach where k < parts.count {
                    sum += 2 * (1 - Double(k) / Double(reach + 1)) * vDSP.dot(parts[..<(parts.count - k)], parts[k...])
                }
                // The interpolation itself is good to about a hundredth of a cell
                found = (shift, (max(sum, 0) / (sharpness * sharpness) + 1e-4).squareRoot())
                break
            }
            shift += min(max(change, -width / 3), width / 3)
            guard abs(shift - start) < max(width, 2) else { return nil }
        }
        return found
    }
}

extension Plot {
    /// Whether it is a spectrum with wavelengths, as a cross-correlation needs.
    public var canCorrelate: Bool { hasContinuum && wavelengthUnit.map { SpectralLines.units[$0] != nil } ?? false }
}
