import Foundation
import SEP

extension DetectionArea {
    /// Finds the PSF by the brighter ones of the objects found here, as `create_psf_model` of STDPipe does. Takes a while.
    public func psf(of found: DetectedObjects, options: PSFOptions = .init()) throws -> PSF {
        let (pixels, _) = try withoutBackground()
        try Task.checkCancellation()
        let sources = found.objects.indices.filter { found.objects[$0].circle.flux > 0 }
        let objects = sources.map { found.objects[$0] }, x = objects.map { $0.x - 1 - Double(self.x) }, y = objects.map { $0.y - 1 - Double(self.y) }
        let (chosen, fwhm) = try stars(objects, x, y)
        let samplesPerPixel = fwhm >= 2.5 ? 1 : 2
        let size = Self.size(pixels, width: width, height: height, x: chosen.map { x[$0] }, y: chosen.map { y[$0] }, fwhm: fwhm)
        let builder = PSFBuilder(pixels: pixels, width: width, height: height, x: x, y: y, flux: objects.map(\.circle.flux), chosen: chosen, fwhm: fwhm, size: size, perPixel: samplesPerPixel)
        let result = try builder.build(degree: options.degree)

        let middle = Double(width) / 2 + Double(self.x) + 1, height = Double(height) / 2
        return PSF(nodes: builder.nodes, sampling: 1 / Double(samplesPerPixel), degree: result.degree, middle: (middle, height + Double(self.y) + 1), half: (Double(width) / 2, height),
                   planes: result.planes, stars: result.stars.map { star in
            let object = objects[star.source]
            return PSF.Star(row: sources[star.source], x: object.x, y: object.y, sky: object.sky, flux: star.flux, residual: star.residual, isUsed: star.isUsed)
        })
    }

    // MARK: Stars

    /// Good ones all over the image, and their width.
    private func stars(_ objects: [DetectedObjects.Object], _ x: [Double], _ y: [Double]) throws -> ([Int], Double) {
        let isTooBright = saturated(objects, x, y)
        // Fainter ones only if there are not many, and then merged ones. Pixels left out are mostly those of others in the ellipse
        let others = Int(SEP_APER_HASMASKED), merged = Int(SEP_OBJ_MERGED)
        var good: [Int] = []
        for (flags, ratio, enough) in [(others, 20.0, 300), (others, 10, 50), (others | merged, 10, 20), (others | merged, 5, 1)] {
            good = objects.indices.filter { i in
                let its = objects[i]
                return its.flags & ~flags == 0 && its.circle.flux > ratio * its.circle.error && its.fwhm > 0.9 && its.fwhm.isFinite && !isTooBright[i]
            }
            if good.count >= enough { break }
        }
        guard !good.isEmpty else { throw FITSError("There are no stars good enough for the PSF") }
        let side = 6, cell = { (i: Int) in min(Int(y[i] / Double(height) * Double(side)), side - 1) * side + min(Int(x[i] / Double(width) * Double(side)), side - 1) }
        // Those narrower than a pixel are cosmic rays. Bright stars are all of the same width in each place, and most of the fainter objects may be galaxies
        let widths = objects.map { log($0.fwhm) }, ratio = { (i: Int) in objects[i].circle.flux / objects[i].circle.error }
        var bright = [80.0, 40].lazy.map { least in good.filter { ratio($0) > least } }.first { $0.count >= 30 } ?? good
        // Galaxies are only wider, and may be more than the stars somewhere
        let common = Self.mode(bright.map { widths[$0] }.sorted())!
        bright = bright.filter { widths[$0] < common + 0.4 }
        let usual = (0..<side * side).map { k -> Double in
            let cx = (Double(k % side) + 0.5) * Double(width) / Double(side), cy = (Double(k / side) + 0.5) * Double(height) / Double(side)
            let near = bright.count < 40 ? bright : Array(bright.sorted { hypot(x[$0] - cx, y[$0] - cy) < hypot(x[$1] - cx, y[$1] - cy) }.prefix(20))
            return Self.mode(near.map { widths[$0] }.sorted())!
        }
        let below = bright.map { usual[cell($0)] - widths[$0] }.filter { $0 >= 0 }, limit = min(max(3 * median(below) / 0.6745, 0.25), 0.4)
        good = good.filter { abs(widths[$0] - usual[cell($0)]) < limit }
        let fwhm = max(median(good.map { objects[$0].fwhm }), 1)

        let edge = min(20, Double(min(width, height)) / 10)
        var cells = [[Int]](repeating: [], count: side * side)
        // The brightest ones are the first
        for i in good where x[i] > edge && y[i] > edge && x[i] < Double(width) - edge && y[i] < Double(height) - edge {
            cells[cell(i)].append(i)
        }
        let spread = cells.flatMap { $0.prefix(25) }.sorted()

        // Fainter ones around are subtracted well enough
        let least = 2 * fwhm, index = PointCells(x: x, y: y, size: least)
        let distances = spread.map { i in
            index.near(x[i], y[i]).reduce(Double.infinity) { nearest, k in
                k == i || objects[k].circle.flux < 0.1 * objects[i].circle.flux ? nearest : min(nearest, hypot(x[k] - x[i], y[k] - y[i]))
            }
        }
        var chosen = spread.indices.filter { distances[$0] > least }
        if chosen.count < 10 { chosen = Array(spread.indices.sorted { distances[$0] > distances[$1] }.prefix(max(10, spread.count / 5))).sorted() }
        guard chosen.count >= PSFBuilder.leastStars else { throw FITSError("Only \(chosen.count) stars are good enough for the PSF, and at least \(PSFBuilder.leastStars) are needed") }
        return (chosen.map { spread[$0] }, fwhm)
    }

    /// Whether they reach the level of the header, or else the one where many of them end.
    private func saturated(_ objects: [DetectedObjects.Object], _ x: [Double], _ y: [Double]) -> [Bool] {
        let peaks = objects.indices.map { i -> Double in
            let cx = Int(x[i].rounded()), cy = Int(y[i].rounded())
            var peak = -Double.infinity
            for py in max(cy - 1, 0)...max(min(cy + 1, height - 1), max(cy - 1, 0)) { for px in max(cx - 1, 0)...max(min(cx + 1, width - 1), max(cx - 1, 0)) where py < height && px < width {
                let value = Double(pixels[py * width + px])
                if value > peak { peak = value }
            } }
            return peak
        }
        var level = saturation ?? .infinity
        let highest = peaks.filter(\.isFinite).max() ?? 0
        // The brightest stars are of quite different brightness, unless something stops them
        if highest > 0, peaks.count(where: { $0 > 0.97 * highest }) >= max(4, peaks.count / 500) { level = min(level, highest) }
        return peaks.map { $0 >= 0.9 * level }
    }

    /// Of sorted values: the middle of the densest part.
    static func mode(_ sorted: [Double]) -> Double? {
        var range = sorted[...]
        guard !range.isEmpty else { return nil }
        while range.count > 3 {
            let half = (range.count + 1) / 2
            let first = (range.startIndex...(range.endIndex - half)).min { range[$0 + half - 1] - range[$0] < range[$1 + half - 1] - range[$1] }!
            range = range[first..<(first + half)]
        }
        return range.reduce(0, +) / Double(range.count)
    }

    /// Of a square for the wings of the stars to be in, as far as they can be seen in the brightest ones.
    private static func size(_ pixels: [Float], width: Int, height: Int, x: [Double], y: [Double], fwhm: Double) -> Int {
        func odd(_ size: Double) -> Int { Int(size.rounded(.up)) | 1 }
        let least = max(15, odd(5 * fwhm)), most = max(least, odd(10 * fwhm)), half = most / 2
        var radii: [Double] = [], values: [Double] = [], count = 0
        for i in x.indices where count < 100 {
            let cx = Int(x[i].rounded()), cy = Int(y[i].rounded())
            guard cx >= half, cy >= half, cx < width - half - 1, cy < height - half - 1 else { continue }
            var its: [(Double, Double)] = []
            for py in (cy - half)...(cy + half) { for px in (cx - half)...(cx + half) {
                let value = Double(pixels[py * width + px])
                if value.isFinite { its.append((hypot(Double(px) - x[i], Double(py) - y[i]), value)) }
            } }
            let level = median(its.filter { $0.0 > Double(half) - 1 }.map(\.1)), core = its.reduce(0) { $1.0 < 1.5 * fwhm ? $0 + $1.1 - level : $0 }
            guard core > 0 else { continue }
            count += 1
            for (radius, value) in its {
                radii.append(radius)
                values.append((value - level) / core)
            }
        }
        guard count >= 5 else { return least }
        let end = PSFBuilder.end(radii, values, from: 1.25 * fwhm, to: .infinity) ?? Double(half)
        return min(max(2 * Int(end.rounded(.up)) + 1, least), most)
    }
}

/// Points by the squares that they are in, to find those near a place.
struct PointCells {
    private let size: Double, columns, rows: Int
    private var starts: [Int], members: [Int]

    init(x: [Double], y: [Double], size: Double) {
        self.size = size
        columns = Int((x.max() ?? 0) / size) + 1
        rows = Int((y.max() ?? 0) / size) + 1
        let columns = columns
        let cells = x.indices.map { max(Int(y[$0] / size), 0) * columns + max(Int(x[$0] / size), 0) }
        starts = [Int](repeating: 0, count: columns * rows + 1)
        for cell in cells { starts[cell + 1] += 1 }
        for i in 1..<starts.count { starts[i] += starts[i - 1] }
        members = [Int](repeating: 0, count: cells.count)
        var next = starts
        for (i, cell) in cells.enumerated() {
            members[next[cell]] = i
            next[cell] += 1
        }
    }

    /// All those within `size`, and some more.
    func near(_ x: Double, _ y: Double) -> [Int] {
        let i = Int(x / size), j = Int(y / size)
        var result: [Int] = []
        for row in max(j - 1, 0)..<max(min(j + 2, rows), max(j - 1, 0)) { for column in max(i - 1, 0)..<max(min(i + 2, columns), max(i - 1, 0)) {
            result += members[starts[row * columns + column]..<starts[row * columns + column + 1]]
        } }
        return result
    }
}

/// Memory for several threads to write different parts of it.
private final class Cells<Value: BitwiseCopyable>: @unchecked Sendable {
    let base: UnsafeMutablePointer<Value>
    let count: Int
    init(_ value: Value, count: Int) {
        (base, self.count) = (.allocate(capacity: max(count, 1)), count)
        base.initialize(repeating: value, count: max(count, 1))
    }
    deinit { base.deallocate() }
    subscript(i: Int) -> Value {
        get { base[i] }
        set { base[i] = newValue }
    }
    func fill(_ value: Value) { base.update(repeating: value, count: count) }
    func copy(_ other: Cells) { base.update(from: other.base, count: count) }
}

/// On all the cores, by parts.
private func inParallel(_ count: Int, _ body: @Sendable (Range<Int>) -> Void) {
    let parts = min(count, 4 * ProcessInfo.processInfo.activeProcessorCount)
    DispatchQueue.concurrentPerform(iterations: parts) { body((count * $0 / parts)..<(count * ($0 + 1) / parts)) }
}

/// Changes the order of the values.
private func quickMedian(_ values: UnsafeMutablePointer<Double>, _ count: Int) -> Double {
    guard count > 0 else { return .nan }
    let middle = count / 2
    var low = 0, high = count - 1
    while low < high {
        let pivot = values[(low + high) / 2]
        var i = low, j = high
        while i <= j {
            while values[i] < pivot { i += 1 }
            while values[j] > pivot { j -= 1 }
            if i <= j {
                (values[i], values[j]) = (values[j], values[i])
                i += 1
                j -= 1
            }
        }
        if middle <= j { high = j } else if middle >= i { low = i } else { break }
    }
    guard count % 2 == 0 else { return values[middle] }
    var below = values[0]
    for i in 1..<middle where values[i] > below { below = values[i] }
    return (below + values[middle]) / 2
}

private func quickMedian(_ values: [Double]) -> Double {
    var values = values
    return values.withUnsafeMutableBufferPointer { $0.isEmpty ? .nan : quickMedian($0.baseAddress!, $0.count) }
}

/// Fits what is at each node to the pixels of the stars that fall there, never moving the pixels, and improves the positions of the stars by it, in turn.
/// Positions are in pixels from the middle of the first one.
private final class PSFBuilder: @unchecked Sendable {
    static let leastStars = 5
    /// Pixels to a term of the polynomial at each node.
    private static let leastPerTerm = 5, highestDegree = 3
    private static let margin = 2, rounds = 5

    let nodes: Int
    private let pixels: [Float], width, height: Int
    private let x, y, flux: [Double]
    /// All of them for the last ones, and those near for the rest.
    private var stars: [Int] = []
    private let fwhm: Double, size, perPixel: Int
    private let sampling, centre: Double
    /// Of a square around a star, with a margin to move it in.
    private let half, side, area: Int

    // Of the stars, a square after another
    private var raw: Cells<Double>, isDefined: Cells<Bool>, cut: Cells<Double>
    private var weights: [Double] = []

    // What is subtracted from around them
    private var sources: [Int] = [], places: [Int] = []
    private var stamps: Cells<Float>, fluxes: [Double] = []
    private var strips: [[Int]] = []
    private let cores: Cells<UInt8>, scene: Cells<Float>
    private static let strip = 64

    init(pixels: [Float], width: Int, height: Int, x: [Double], y: [Double], flux: [Double], chosen: [Int], fwhm: Double, size: Int, perPixel: Int) {
        (self.pixels, self.width, self.height, self.x, self.y, self.flux) = (pixels, width, height, x, y, flux)
        (self.fwhm, self.size, self.perPixel) = (fwhm, size, perPixel)
        nodes = size * perPixel | 1
        sampling = 1 / Double(perPixel)
        centre = Double(nodes - 1) / 2
        half = size / 2 + Self.margin
        side = 2 * half + 1
        area = side * side
        (cores, scene) = (Cells(0, count: width * height), Cells(0, count: width * height))
        (raw, isDefined, cut, stamps) = (Cells(0, count: 0), Cells(false, count: 0), Cells(0, count: 0), Cells(0, count: 0))
        cutOut(chosen)
        findSources()
    }

    private func cutOut(_ chosen: [Int]) {
        let inner = size / 2
        stars = chosen.filter { i in
            let cx = Int(x[i].rounded()), cy = Int(y[i].rounded())
            guard cx >= inner, cy >= inner, cx + inner < width, cy + inner < height else { return false }
            var bad = 0
            for py in (cy - inner)...(cy + inner) { for px in (cx - inner)...(cx + inner) where !pixels[py * width + px].isFinite { bad += 1 } }
            return Double(bad) <= 0.1 * Double(size * size)
        }
        (raw, isDefined, cut) = (Cells(0, count: stars.count * area), Cells(false, count: stars.count * area), Cells(0, count: stars.count * area))
        for (s, i) in stars.enumerated() {
            let left = Int(x[i].rounded()) - half, bottom = Int(y[i].rounded()) - half
            for py in max(bottom, 0)..<min(bottom + side, height) { for px in max(left, 0)..<min(left + side, width) {
                let value = pixels[py * width + px], at = s * area + (py - bottom) * side + px - left
                if value.isFinite { (raw[at], isDefined[at]) = (Double(value), true) }
            } }
        }
        let usual = median(stars.map { flux[$0] })
        // Fainter ones have more noise
        weights = stars.map { min(max(flux[$0] / usual, 0.3), 5) }
    }

    // MARK: Building

    struct Star {
        let source: Int
        let flux, residual: Double
        let isUsed: Bool
    }

    func build(degree: Int?) throws -> (degree: Int, planes: [Double], stars: [Star]) {
        guard stars.count >= Self.leastStars else { throw FITSError("Only \(stars.count) stars are good enough for the PSF, and at least \(Self.leastStars) are needed") }
        let highest = (0...Self.highestDegree).last { stars.count >= Self.leastPerTerm * PSF.count(degree: $0) * perPixel * perPixel } ?? 0
        if let degree { return try build(of: min(degree, highest), choosing: false) }
        let first = try build(of: highest, choosing: true)
        // The positions of the stars were found by the highest one
        return first.degree == highest ? first : try build(of: first.degree, choosing: false)
    }

    private func terms(degree: Int, of sources: [Int]) -> [[Double]] {
        sources.map { PSF.terms(2 * x[$0] / Double(width) - 1, 2 * y[$0] / Double(height) - 1, degree: degree) }
    }

    private func build(of degree: Int, choosing: Bool) throws -> (degree: Int, planes: [Double], stars: [Star]) {
        let terms = terms(degree: degree, of: stars), all = Array(stars.indices)
        subtractOthers(by: nil, terms: [])
        var shifts = stars.map { (x: x[$0] - x[$0].rounded(), y: y[$0] - y[$0].rounded()) }
        let start = shifts
        var norms = [Double](repeating: 0, count: stars.count), solution: Solution?, samples = Samples(self, shifts)
        for s in all {
            for at in samples.range(s) where samples.isValid[at] { norms[s] += cut[at] }
            if !(norms[s] > 0) { norms[s] = flux[stars[s]] }
        }

        for round in 0...Self.rounds {
            if round > 0, let solution { subtractOthers(by: SplinePlanes(solution.planes, nodes: nodes), terms: self.terms(degree: degree, of: sources)) }
            samples = Samples(self, shifts)
            samples.fill(from: cut, norms: norms, scale: sampling * sampling)
            solution = try solve(samples, norms, all, terms, from: solution?.planes)
            guard round < Self.rounds, let solution else { break }

            var fits = offsets(samples, solution, terms)
            // Those common to the stars are the same as moving the PSF itself
            let known = all.filter { fits[$0] != nil && solution.keeps[$0] }
            if known.count > terms[0].count {
                for axis in 0..<2 {
                    let values = known.map { axis == 0 ? fits[$0]!.x : fits[$0]!.y }, common = Self.polynomial(known.map { terms[$0] }, values)
                    for s in all where fits[s] != nil {
                        let value = zip(terms[s], common).reduce(0) { $0 + $1.0 * $1.1 }
                        if axis == 0 { fits[s]!.x -= value } else { fits[s]!.y -= value }
                    }
                }
            }
            var steps = 0.0, moved = shifts
            for s in all {
                guard let fit = fits[s] else { continue }
                func next(_ now: Double, _ start: Double, _ step: Double) -> Double { start + min(max(now + min(max(step, -0.5), 0.5) - start, -1), 1) }
                moved[s] = (next(shifts[s].x, start[s].x, fit.x), next(shifts[s].y, start[s].y, fit.y))
                if solution.keeps[s] { steps += pow(moved[s].x - shifts[s].x, 2) + pow(moved[s].y - shifts[s].y, 2) }
            }
            if round > 0, known.isEmpty || (steps / Double(known.count)).squareRoot() < 0.005 { break }
            shifts = moved
            for s in all { if let fit = fits[s] { norms[s] *= fit.flux } }
        }
        guard let solution else { throw FITSError("Cannot find the PSF") }

        var chosen = degree
        if choosing, degree > 0 { chosen = try choose(samples, norms, solution, upTo: degree) }
        if chosen != degree { return (chosen, [], []) }
        let results = all.map { s -> Star in
            var sum = 0.0, count = 0, peak = 0.0
            for at in samples.range(s) where samples.isValid[at] && samples.radius(at) < fwhm {
                sum += pow(solution.residuals[at], 2)
                count += 1
                peak = max(peak, samples.values[at] - solution.residuals[at])
            }
            return Star(source: stars[s], flux: norms[s], residual: peak > 0 ? (sum / Double(max(count, 1))).squareRoot() / peak : .nan, isUsed: solution.keeps[s])
        }
        return (degree, tapered(solution, samples), results)
    }

    /// Of least squares.
    private static func polynomial(_ terms: [[Double]], _ values: [Double]) -> [Double] {
        let count = terms[0].count
        var matrix = [Double](repeating: 0, count: count * count), vector = [Double](repeating: 0, count: count)
        for (its, value) in zip(terms, values) { for k in 0..<count {
            vector[k] += its[k] * value
            for l in 0...k { matrix[k * count + l] += its[k] * its[l] }
        } }
        matrix.withUnsafeMutableBufferPointer { matrix in vector.withUnsafeMutableBufferPointer { solve(matrix.baseAddress!, $0.baseAddress!, count) } }
        return vector
    }

    /// Of a symmetric matrix, by the lower half of it. The result is in the place of the vector.
    private static func solve(_ matrix: UnsafeMutablePointer<Double>, _ vector: UnsafeMutablePointer<Double>, _ count: Int) {
        for i in 0..<count {
            matrix[i * count + i] += 1e-6
            for j in 0...i {
                var sum = matrix[i * count + j]
                for k in 0..<j { sum -= matrix[i * count + k] * matrix[j * count + k] }
                matrix[i * count + j] = i == j ? max(sum, 1e-12).squareRoot() : sum / matrix[j * count + j]
            }
        }
        for i in 0..<count {
            for k in 0..<i { vector[i] -= matrix[i * count + k] * vector[k] }
            vector[i] /= matrix[i * count + i]
        }
        for i in stride(from: count - 1, through: 0, by: -1) {
            for k in (i + 1)..<max(count, i + 1) { vector[i] -= matrix[k * count + i] * vector[k] }
            vector[i] /= matrix[i * count + i]
        }
    }

    // MARK: Pixels of the stars

    /// All the pixels of a star are at the same place between the nodes, so what is needed to know of one is of all.
    private final class Samples: @unchecked Sendable {
        let side, area, half: Int, perPixel: Int
        let shifts: [(x: Double, y: Double)]
        /// Of the first pixel, in nodes, and the pixels that are within the grid.
        var first: [(x: Double, y: Double)] = [], inside: [(x: Range<Int>, y: Range<Int>)] = []
        let values: Cells<Double>, isValid: Cells<Bool>

        init(_ builder: PSFBuilder, _ shifts: [(x: Double, y: Double)]) {
            (side, area, half, perPixel, self.shifts) = (builder.side, builder.area, builder.half, builder.perPixel, shifts)
            (values, isValid) = (Cells(0, count: shifts.count * builder.area), Cells(false, count: shifts.count * builder.area))
            for (s, shift) in shifts.enumerated() {
                let its = builder.place(shift)
                first.append(its.first)
                inside.append(its.inside)
                for j in its.inside.y { for i in its.inside.x {
                    let at = s * area + j * side + i
                    isValid[at] = builder.isDefined[at]
                } }
            }
        }

        func range(_ s: Int) -> Range<Int> { (s * area)..<((s + 1) * area) }

        func fill(from cut: Cells<Double>, norms: [Double], scale: Double) {
            for s in shifts.indices { for at in range(s) where isValid[at] { values[at] = cut[at] * scale / norms[s] } }
        }

        /// Pixels from the star.
        func radius(_ at: Int) -> Double {
            let (s, its) = at.quotientAndRemainder(dividingBy: area)
            return hypot(Double(its % side - half) - shifts[s].x, Double(its / side - half) - shifts[s].y)
        }
    }

    private func place(_ shift: (x: Double, y: Double)) -> (first: (x: Double, y: Double), inside: (x: Range<Int>, y: Range<Int>)) {
        func along(_ shift: Double) -> (Double, Range<Int>) {
            let first = (-Double(half) - shift) * Double(perPixel) + centre, last = Double(nodes - 1)
            let low = max(Int((-first / Double(perPixel)).rounded(.up)), 0), high = min(Int(((last - first) / Double(perPixel)).rounded(.down)), side - 1)
            return (first, low..<max(high + 1, low))
        }
        let x = along(shift.x), y = along(shift.y)
        return ((x.0, y.0), (x.1, y.1))
    }

    /// Values of a PSF at the pixels of a star, and their derivatives by the position in pixels.
    /// - Parameter grid: Of the splines, for this star.
    private func evaluate(_ grid: UnsafePointer<Double>, _ side: Int, _ first: (x: Double, y: Double), _ inside: (x: Range<Int>, y: Range<Int>), _ rows: UnsafeMutablePointer<Double>,
                          _ result: UnsafeMutablePointer<Double>, _ slopes: (x: UnsafeMutablePointer<Double>, y: UnsafeMutablePointer<Double>)? = nil) {
        guard !inside.x.isEmpty, !inside.y.isEmpty else { return }
        let size = self.side, step = perPixel, margin = SplinePlanes.margin
        let left = Int(first.x.rounded(.down)), bottom = Int(first.y.rounded(.down))
        let (wx, dx) = SplinePlanes.weights(first.x - Double(left)), (wy, dy) = SplinePlanes.weights(first.y - Double(bottom))
        let from = bottom + inside.y.lowerBound * step - 1 + margin, to = min(bottom + (inside.y.upperBound - 1) * step + 2 + margin, side - 1)
        func along(_ weights: SIMD4<Double>) {
            let (a, b, c, d) = (weights[0], weights[1], weights[2], weights[3])
            for row in from...to {
                let source = grid + row * side + left - 1 + margin, target = rows + (row - from) * size
                for i in inside.x {
                    let at = i * step
                    target[i] = a * source[at] + b * source[at + 1] + c * source[at + 2] + (d == 0 ? 0 : d * source[at + 3])
                }
            }
        }
        func across(_ weights: SIMD4<Double>, _ result: UnsafeMutablePointer<Double>, _ scale: Double) {
            let (a, b, c, d) = (weights[0] * scale, weights[1] * scale, weights[2] * scale, weights[3] * scale)
            for j in inside.y {
                let source = rows + (bottom + j * step - 1 + margin - from) * size, target = result + j * size
                for i in inside.x { target[i] = a * source[i] + b * source[i + size] + c * source[i + 2 * size] + (d == 0 ? 0 : d * source[i + 3 * size]) }
            }
        }
        along(wx)
        across(wy, result, 1)
        guard let slopes else { return }
        across(dy, slopes.y, Double(step))
        along(dx)
        across(wy, slopes.x, Double(step))
    }

    // MARK: Solving

    private struct Solution {
        var planes: [Double]
        /// Stars, and pixels.
        var keeps: [Bool]
        let isFitted: Cells<Bool>
        let residuals: Cells<Double>
    }

    /// Finds the polynomial of each node, throwing out stars and pixels that are far from the rest.
    /// - Parameter which: Of the stars to use, the others being left out of everything.
    private func solve(_ samples: Samples, _ norms: [Double], _ which: [Int], _ terms: [[Double]], from start: [Double]?) throws -> Solution {
        let count = terms[0].count, all = nodes * nodes, side = side, area = area, perPixel = perPixel, nodes = nodes
        var planes = start ?? [Double](repeating: 0, count: count * all), hasModel = start != nil
        var keeps = [Bool](repeating: false, count: stars.count)
        for s in which { keeps[s] = true }
        let fitted = Cells(false, count: stars.count * area), residuals = Cells(0.0, count: stars.count * area)
        fitted.copy(samples.isValid)
        let offsets = samples.first.map { (x: Int($0.x.rounded()), y: Int($0.y.rounded())) }
        let correction = Cells(0.0, count: count * all), valid = which.reduce(0) { sum, s in sum + samples.range(s).count { samples.isValid[$0] } }
        let flatTerms = Cells(0.0, count: stars.count * count)
        for (s, its) in terms.enumerated() { for k in 0..<count { flatTerms[s * count + k] = its[k] } }

        for _ in 0..<30 {
            try Task.checkCancellation()
            residualsOf(planes, samples, which, terms, into: residuals)
            var kept = keeps
            let deviations: [Double], light: Double
            if hasModel {
                let spreads = Cells(0.0, count: stars.count)
                inParallel(which.count) { part in
                    for s in which[part] {
                        var sum = 0.0, used = 0
                        for at in samples.range(s) where fitted[at] {
                            sum += residuals[at] * residuals[at]
                            used += 1
                        }
                        spreads[s] = (sum / Double(max(used, 1))).squareRoot()
                    }
                }
                // Of all of them: by those kept, they would go one after another, as the rest is fitted better without each
                let known = which.map { spreads[$0] }, usual = quickMedian(known), spread = 1.4826 * quickMedian(known.map { abs($0 - usual) })
                if spread > 1e-15 {
                    for s in which { kept[s] = spreads[s] < usual + max(3 * spread, usual) }
                    if kept.count(where: { $0 }) < count { kept = keeps }
                }
                (deviations, light) = noise(samples, residuals, fitted, keeps, norms, which)
            } else {
                (deviations, light) = ([], 0)
            }

            let before = keeps, after = kept, isKnown = hasModel, changes = Cells(0, count: nodes), squares = Cells(0.0, count: nodes)
            inParallel(nodes) { part in
                let values = UnsafeMutablePointer<Double>.allocate(capacity: which.count), places = UnsafeMutablePointer<(star: Int, at: Int, z: Double)>.allocate(capacity: which.count)
                let matrix = UnsafeMutablePointer<Double>.allocate(capacity: count * count), vector = UnsafeMutablePointer<Double>.allocate(capacity: count)
                defer {
                    values.deallocate()
                    places.deallocate()
                    matrix.deallocate()
                    vector.deallocate()
                }
                for row in part {
                    // Those with pixels in this row of nodes
                    let here = which.compactMap { s -> (Int, Int)? in
                        let (j, rest) = (row - offsets[s].y).quotientAndRemainder(dividingBy: perPixel)
                        return rest == 0 && samples.inside[s].y.contains(j) ? (s, s * area + j * side) : nil
                    }
                    for column in 0..<nodes {
                        var found = 0, used = 0
                        for (s, line) in here {
                            let (i, rest) = (column - offsets[s].x).quotientAndRemainder(dividingBy: perPixel), at = line + i
                            guard rest == 0, samples.inside[s].x.contains(i), samples.isValid[at] else { continue }
                            var z = 0.0
                            if isKnown {
                                let residual = residuals[at], variance = deviations[s] * deviations[s] + light * max(samples.values[at] - residual, 0) / norms[s]
                                z = residual / variance.squareRoot()
                                if fitted[at], after[s], z.isFinite {
                                    values[used] = z
                                    used += 1
                                }
                            }
                            places[found] = (s, at, z)
                            found += 1
                        }
                        if isKnown {
                            let isEnough = used >= max(5, count + 1), usual = quickMedian(values, used)
                            for i in 0..<used { values[i] = abs(values[i] - usual) }
                            // Not less than the noise, that they are to
                            let limit = 3 * max(1.4826 * quickMedian(values, used), 1)
                            for i in 0..<found {
                                let (s, at, z) = places[i], isGood = !(isEnough && abs(z - usual) > limit)
                                if (fitted[at] && before[s]) != (isGood && after[s]) { changes[row] += 1 }
                                fitted[at] = isGood
                            }
                        }
                        matrix.update(repeating: 0, count: count * count)
                        vector.update(repeating: 0, count: count)
                        for i in 0..<found {
                            let (s, at, _) = places[i]
                            guard after[s], fitted[at] else { continue }
                            let weight = self.weights[s] * self.weights[s], its = flatTerms.base + s * count
                            for k in 0..<count {
                                let value = weight * its[k]
                                vector[k] += value * residuals[at]
                                for l in 0...k { matrix[k * count + l] += value * its[l] }
                            }
                        }
                        // Smaller steps where the terms are hardly told apart, or they would grow without end. What is left is for the next ones
                        let damping = 0.02 * matrix[0]
                        for k in 0..<count { matrix[k * count + k] += damping }
                        Self.solve(matrix, vector, count)
                        for k in 0..<count {
                            correction[k * all + row * nodes + column] = vector[k]
                            squares[row] += vector[k] * vector[k]
                        }
                    }
                }
            }
            keeps = kept
            for i in planes.indices { planes[i] += correction[i] }
            let changed = (0..<nodes).reduce(0) { $0 + changes[$1] }, typical = ((0..<nodes).reduce(0) { $0 + squares[$1] } / Double(all)).squareRoot()
            let peak = planes[0..<all].reduce(0) { max($0, abs($1)) }
            // Not the largest one, as a pixel may go in and out forever
            if hasModel, Double(changed) <= 1e-3 * Double(valid), typical < 2e-4 * peak { break }
            hasModel = true
        }
        residualsOf(planes, samples, which, terms, into: residuals)
        return Solution(planes: planes, keeps: keeps, isFitted: fitted, residuals: residuals)
    }

    private func residualsOf(_ planes: [Double], _ samples: Samples, _ which: [Int], _ terms: [[Double]], into residuals: Cells<Double>) {
        let spline = SplinePlanes(planes, nodes: nodes)
        forStars(which.count, spline) { i, grid, rows in
            let s = which[i], result = residuals.base + s * self.area
            spline.combine(terms[s], into: grid)
            result.update(repeating: 0, count: self.area)
            self.evaluate(grid, spline.side, samples.first[s], samples.inside[s], rows, result)
            for at in 0..<self.area { result[at] = samples.values[s * self.area + at] - result[at] }
        }
    }

    /// With memory for the grid of each, and for the rows of it.
    private func forStars(_ count: Int, _ spline: SplinePlanes, _ body: @Sendable (Int, UnsafeMutablePointer<Double>, UnsafeMutablePointer<Double>) -> Void) {
        let side = side
        inParallel(count) { part in
            let grid = UnsafeMutablePointer<Double>.allocate(capacity: spline.side * spline.side), rows = UnsafeMutablePointer<Double>.allocate(capacity: (spline.side + 4) * side)
            grid.initialize(repeating: 0, count: spline.side * spline.side)
            rows.initialize(repeating: 0, count: (spline.side + 4) * side)
            defer {
                grid.deallocate()
                rows.deallocate()
            }
            for i in part { body(i, grid, rows) }
        }
    }

    /// Deviations of the pixels of each star far from it, and what the variance grows by with its light.
    private func noise(_ samples: Samples, _ residuals: Cells<Double>, _ fitted: Cells<Bool>, _ keeps: [Bool], _ norms: [Double], _ which: [Int]) -> ([Double], Double) {
        let deviations = Cells(Double.nan, count: stars.count), area = area
        let peaks = Cells(0.0, count: stars.count)
        inParallel(which.count) { part in
            let values = UnsafeMutablePointer<Double>.allocate(capacity: area)
            defer { values.deallocate() }
            for s in which[part] {
                var count = 0
                for at in samples.range(s) where samples.isValid[at] {
                    peaks[s] = max(peaks[s], (samples.values[at] - residuals[at]) / norms[s])
                    if fitted[at] {
                        values[count] = residuals[at]
                        count += 1
                    }
                }
                let usual = quickMedian(values, count)
                for i in 0..<count { values[i] = abs(values[i] - usual) }
                let deviation = 1.4826 * quickMedian(values, count)
                deviations[s] = deviation > 0 ? deviation : .nan
            }
        }
        let limit = 0.1 * which.reduce(0) { max($0, peaks[$1]) }
        var ratios: [Double] = []
        for s in which where keeps[s] && peaks[s] > limit && deviations[s].isFinite {
            for at in samples.range(s) where fitted[at] {
                let light = (samples.values[at] - residuals[at]) / norms[s]
                // The median of a squared deviate is 0.455 of its variance
                if light > limit { ratios.append((residuals[at] * residuals[at] / 0.455 - deviations[s] * deviations[s]) / light) }
            }
        }
        let light = quickMedian(ratios)
        return ((0..<stars.count).map { deviations[$0] }, light > 0 ? light : 0)
    }

    // MARK: Fitting the stars

    /// Light and shift of each star by the PSF, from its core. Nil where they cannot be found.
    private func offsets(_ samples: Samples, _ solution: Solution, _ terms: [[Double]], of which: [Int]? = nil, isFitted: Cells<Bool>? = nil,
                         _ score: (@Sendable (_ star: Int, _ at: Int, _ residual: Double) -> Void)? = nil) -> [(flux: Double, x: Double, y: Double)?] {
        let spline = SplinePlanes(solution.planes, nodes: nodes), which = which ?? Array(stars.indices), isFitted = isFitted ?? solution.isFitted
        let all = nodes * nodes, sums = (0..<terms[0].count).map { k in solution.planes[(k * all)..<((k + 1) * all)].reduce(0, +) }
        let results = Cells((flux: Double.nan, x: 0.0, y: 0.0), count: stars.count), area = area
        forStars(which.count, spline) { i, grid, rows in
            let s = which[i], first = s * area
            spline.combine(terms[s], into: grid)
            var model = [Double](repeating: 0, count: 3 * area)
            model.withUnsafeMutableBufferPointer { model in
                let model = model.baseAddress!
                self.evaluate(grid, spline.side, samples.first[s], samples.inside[s], rows, model, (model + area, model + 2 * area))
                let total = zip(terms[s], sums).reduce(0) { $0 + $1.0 * $1.1 }
                for at in 0..<area { (model[at], model[area + at], model[2 * area + at]) = (model[at] / total, -model[area + at] / total, -model[2 * area + at] / total) }
                let core = (0..<area).filter { isFitted[first + $0] && samples.radius(first + $0) < 2 * self.fwhm }
                guard core.count >= 6 else { return }
                // The columns are of very different scales
                let scales = (0..<3).map { k in core.reduce(0) { $0 + pow(model[k * area + $1], 2) }.squareRoot() }
                guard scales.allSatisfy({ $0 > 0 && $0.isFinite }) else { return }
                var matrix = [Double](repeating: 0, count: 9), vector = [Double](repeating: 0, count: 3)
                for at in core { for k in 0..<3 {
                    let value = model[k * area + at] / scales[k]
                    vector[k] += value * samples.values[first + at]
                    for l in 0...k { matrix[k * 3 + l] += value * model[l * area + at] / scales[l] }
                } }
                Self.solve(&matrix, &vector, 3)
                for k in 0..<3 { vector[k] /= scales[k] }
                guard vector.allSatisfy(\.isFinite), vector[0] > 0 else { return }
                results[s] = (vector[0], vector[1] / vector[0], vector[2] / vector[0])
                if let score { for at in core { score(s, first + at, samples.values[first + at] - vector[0] * model[at] - vector[1] * model[area + at] - vector[2] * model[2 * area + at]) } }
            }
        }
        return stars.indices.map { results[$0].flux.isNaN ? nil : results[$0] }
    }

    // MARK: Degree

    /// By how well those found from a part of the stars fit the others: the lowest one that is not certainly worse than the best.
    private func choose(_ samples: Samples, _ norms: [Double], _ last: Solution, upTo highest: Int) throws -> Int {
        let all = Array(stars.indices), parts = 4, (deviations, light) = noise(samples, last.residuals, last.isFitted, last.keeps, norms, all)
        // Only the cores are compared, so there is no need for the rest
        let cores = Samples(self, samples.shifts)
        for at in 0..<stars.count * area {
            cores.values[at] = samples.values[at]
            cores.isValid[at] = samples.isValid[at] && samples.radius(at) < 2 * fwhm + 2
        }
        // Each part is all over the image
        let part = stars.map { i in min(Int(x[i] / Double(width) * 4), 3) + 2 * min(Int(y[i] / Double(height) * 4), 3) }.map { $0 % parts }
        var scores: [[Double]] = []
        for degree in 0...highest {
            let terms = terms(degree: degree, of: stars), count = terms[0].count
            var start = [Double](repeating: 0, count: count * nodes * nodes)
            start.replaceSubrange(0..<nodes * nodes, with: last.planes[0..<nodes * nodes])
            let whole = try solve(cores, norms, all, terms, from: start)
            var its = [Double](repeating: .nan, count: stars.count)
            for fold in 0..<parts {
                let others = all.filter { part[$0] != fold }, tested = all.filter { part[$0] == fold && last.keeps[$0] }
                guard !tested.isEmpty, others.count >= 2 * count else { continue }
                let solution = try solve(cores, norms, others, terms, from: whole.planes), sums = Cells((sum: 0.0, count: 0), count: stars.count)
                _ = offsets(samples, solution, terms, of: tested, isFitted: last.isFitted) { s, at, residual in
                    let variance = deviations[s] * deviations[s] + light * max(samples.values[at] - last.residuals[at], 0) / norms[s]
                    if variance > 0 { sums[s] = (sums[s].sum + min(residual * residual / variance, 9), sums[s].count + 1) }
                }
                for s in tested where sums[s].count > 0 { its[s] = sums[s].sum / Double(sums[s].count) }
            }
            scores.append(its)
        }
        let known = all.filter { s in scores.allSatisfy { $0[s].isFinite } }
        guard known.count >= 10 else { return 0 }
        let means = scores.map { its in known.reduce(0) { $0 + its[$1] } / Double(known.count) }, best = means.indices.min { means[$0] < means[$1] }!
        return means.indices.first { degree in
            let differences = known.map { scores[degree][$0] - scores[best][$0] }, mean = means[degree] - means[best]
            return mean <= (differences.reduce(0) { $0 + pow($1 - mean, 2) }).squareRoot() / Double(known.count)
        } ?? best
    }

    // MARK: Wings

    /// Where the median of the values is not seen over the noise any more.
    static func end(_ radii: [Double], _ values: [Double], from least: Double, to most: Double) -> Double? {
        let bin = 0.5
        var bins = [[Double]](repeating: [], count: Int((radii.max() ?? 0) / bin) + 1)
        for (radius, value) in zip(radii, values) { bins[Int(radius / bin)].append(value) }
        for (i, values) in bins.enumerated() {
            let radius = (Double(i) + 0.5) * bin
            guard radius > least, radius < most, values.count >= 5 else { continue }
            let usual = quickMedian(values), error = 1.2533 * 1.4826 * quickMedian(values.map { abs($0 - usual) }) / Double(values.count).squareRoot()
            if !(usual > 3 * error) { return radius }
        }
        return nil
    }

    /// Without the noise far from the star, where there is no light, and with the sum of 1.
    private func tapered(_ solution: Solution, _ samples: Samples) -> [Double] {
        var planes = solution.planes, radii: [Double] = [], values: [Double] = []
        for s in stars.indices where solution.keeps[s] { for at in samples.range(s) where solution.isFitted[at] {
            radii.append(samples.radius(at))
            values.append(samples.values[at])
        } }
        let all = nodes * nodes, reach = centre * sampling, least = max(1.25 * fwhm, sampling)
        if let end = Self.end(radii, values, from: least, to: reach) {
            let start = min(max(end, least), max(least, reach - 2 * sampling))
            for i in 0..<all {
                let radius = hypot(Double(i % nodes) - centre, Double(i / nodes) - centre) * sampling
                guard radius > start || radius >= reach else { continue }
                let factor = radius >= reach ? 0 : (1 + cos(.pi * (radius - start) / (reach - start))) / 2
                for k in stride(from: i, to: planes.count, by: all) { planes[k] *= factor }
            }
        }
        // What is missing goes where the light is
        let light = planes[0..<all].map { max($0, 0) }, total = light.reduce(0, +)
        guard total > 0 else { return planes }
        for k in 0..<planes.count / all {
            let missing = ((k == 0 ? 1 : 0) - planes[(k * all)..<((k + 1) * all)].reduce(0, +)) / total
            for i in 0..<all { planes[k * all + i] += missing * light[i] }
        }
        return planes
    }

    // MARK: Other objects

    /// Those that may reach the stars, and those that may reach these.
    private func findSources() {
        let reach = 2 * (Double(half) * 2.0.squareRoot() + centre * sampling), stars = Set(self.stars)
        let near = PointCells(x: self.stars.map { x[$0] }, y: self.stars.map { y[$0] }, size: reach), own = self.stars
        sources = x.indices.filter { i in stars.contains(i) || near.near(x[i], y[i]).contains { hypot(x[own[$0]] - x[i], y[own[$0]] - y[i]) < reach } }.sorted { y[$0] < y[$1] }
        let places = Dictionary(uniqueKeysWithValues: sources.enumerated().map { ($1, $0) })
        self.places = self.stars.map { places[$0]! }
        stamps = Cells(0, count: sources.count * area)
        strips = [[Int]](repeating: [], count: (height + Self.strip - 1) / Self.strip)
        let core = Int(fwhm.rounded(.up))
        for (k, i) in sources.enumerated() {
            let cx = Int(x[i].rounded()), cy = Int(y[i].rounded()), low = max(cy - half, 0), high = min(cy + half, height - 1)
            if low <= high { for strip in (low / Self.strip)...(high / Self.strip) { strips[strip].append(k) } }
            for py in max(cy - core, 0)..<max(min(cy + core + 1, height), max(cy - core, 0)) { for px in max(cx - core, 0)..<max(min(cx + core + 1, width), max(cx - core, 0)) {
                let at = py * width + px
                if hypot(Double(px) - x[i], Double(py) - y[i]) < fwhm, pixels[at].isFinite, cores[at] < 255 { cores[at] += 1 }
            } }
        }
    }

    /// Puts the light of the sources into `scene`, having cleaned what was there around them.
    private func draw(_ fluxes: [Double]) {
        inParallel(strips.count) { part in
            for strip in part {
                let rows = (strip * Self.strip)..<min((strip + 1) * Self.strip, self.height)
                (self.scene.base + rows.lowerBound * self.width).update(repeating: 0, count: rows.count * self.width)
                for k in self.strips[strip] {
                    let flux = Float(fluxes[k])
                    self.forRows(of: k, in: rows) { target, stamp, count in
                        let scene = self.scene.base + target, stamp = self.stamps.base + stamp
                        for i in 0..<count { scene[i] += flux * stamp[i] }
                    }
                }
            }
        }
    }

    /// Where each row of the square of a source is in the image, and in the squares.
    private func forRows(of k: Int, in rows: Range<Int>, _ body: (_ image: Int, _ stamp: Int, _ count: Int) -> Void) {
        let i = sources[k], left = Int(x[i].rounded()) - half, bottom = Int(y[i].rounded()) - half
        let from = max(left, 0), to = min(left + side, width)
        guard from < to else { return }
        for row in max(bottom, rows.lowerBound)..<max(min(bottom + side, rows.upperBound), max(bottom, rows.lowerBound)) {
            body(row * width + from, k * area + (row - bottom) * side + from - left, to - from)
        }
    }

    /// Cuts the stars out again, without the light of all the others.
    /// - Parameter spline: Nil for what is known at first, when they are taken for Gaussians.
    private func subtractOthers(by spline: SplinePlanes?, terms: [[Double]]) {
        let sigma = fwhm / 2.3548
        if let spline {
            let scale = 1 / (sampling * sampling)
            forStars(sources.count, spline) { k, grid, rows in
                let i = self.sources[k], place = self.place((self.x[i] - self.x[i].rounded(), self.y[i] - self.y[i].rounded()))
                spline.combine(terms[k], into: grid)
                var values = [Double](repeating: 0, count: self.area)
                values.withUnsafeMutableBufferPointer { self.evaluate(grid, spline.side, place.first, place.inside, rows, $0.baseAddress!) }
                for at in 0..<self.area { self.stamps[k * self.area + at] = Float(values[at] * scale) }
            }
            fitFluxes()
        } else {
            fluxes = sources.map { flux[$0] }
            inParallel(sources.count) { part in
                for k in part {
                    let i = self.sources[k], dx = self.x[i] - self.x[i].rounded() + Double(self.half), dy = self.y[i] - self.y[i].rounded() + Double(self.half)
                    for at in 0..<self.area {
                        let r2 = pow(Double(at % self.side) - dx, 2) + pow(Double(at / self.side) - dy, 2)
                        self.stamps[k * self.area + at] = Float(exp(-r2 / (2 * sigma * sigma)) / (2 * .pi * sigma * sigma))
                    }
                }
            }
        }
        draw(fluxes)
        inParallel(stars.count) { part in
            for s in part {
                let k = self.places[s], own = Float(self.fluxes[k])
                for at in (s * self.area)..<((s + 1) * self.area) { self.cut[at] = self.raw[at] }
                self.forRows(of: k, in: 0..<self.height) { image, stamp, count in
                    let target = s * self.area + stamp - k * self.area
                    for i in 0..<count { self.cut[target + i] -= Double(self.scene[image + i] - own * self.stamps[stamp + i]) }
                }
            }
        }
    }

    /// Of all of them together, by the pixels of their cores, by the method of conjugate gradients.
    private func fitFluxes() {
        let count = sources.count
        /// Sums over the cores of each square with an image.
        func project(_ value: @Sendable @escaping (Int) -> Float) -> [Double] {
            let result = Cells(0.0, count: count)
            inParallel(count) { part in
                for k in part {
                    var sum = 0.0
                    self.forRows(of: k, in: 0..<self.height) { image, stamp, count in
                        for i in 0..<count where self.cores[image + i] > 0 { sum += Double(self.stamps[stamp + i] * value(image + i) * Float(self.cores[image + i])) }
                    }
                    result[k] = sum
                }
            }
            return (0..<count).map { result[$0] }
        }
        let squares = Cells(0.0, count: count)
        inParallel(count) { part in
            for k in part {
                self.forRows(of: k, in: 0..<self.height) { image, stamp, count in
                    for i in 0..<count where self.cores[image + i] > 0 { squares[k] += Double(self.stamps[stamp + i] * self.stamps[stamp + i]) * Double(self.cores[image + i]) }
                }
            }
        }
        let scales = (0..<count).map { squares[$0] > 1e-12 ? 1 / squares[$0] : 0 }
        // The noise is much more than what is left after a few steps
        draw(fluxes)
        var residual = project { self.pixels[$0] - self.scene[$0] }, direction = zip(residual, scales).map { $0 * $1 }
        var product = zip(residual, direction).reduce(0) { $0 + $1.0 * $1.1 }
        let whole = zip(project { self.pixels[$0] }, scales).reduce(0) { $0 + $1.0 * $1.0 * $1.1 }
        for _ in 0..<40 where product > 1e-10 * whole {
            draw(direction)
            let image = project { self.scene[$0] }, curvature = zip(direction, image).reduce(0) { $0 + $1.0 * $1.1 }
            guard curvature > 0 else { break }
            let step = product / curvature
            for k in 0..<count {
                fluxes[k] += step * direction[k]
                residual[k] -= step * image[k]
            }
            let next = zip(residual, scales).reduce(0) { $0 + $1.0 * $1.0 * $1.1 }
            for k in 0..<count { direction[k] = residual[k] * scales[k] + next / product * direction[k] }
            product = next
        }
    }
}
