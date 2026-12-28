import Foundation

/// A round star over a flat background: a Moffat profile, or a Gaussian one where the data do not tell the difference.
public struct StarFit: Sendable {
    public let amplitude, fwhm, background: Double
    /// Of the Moffat profile: the smaller, the stronger are the wings. Infinite for the Gaussian.
    public let beta: Double

    public func value(at radius: Double) -> Double {
        background + amplitude * Self.shape(4 * radius * radius / (fwhm * fwhm), inverseBeta: 1 / beta)
    }

    /// One at the centre and a half where the argument, the square of the radius in units of a half of FWHM, is one.
    private static func shape(_ square: Double, inverseBeta: Double) -> Double {
        inverseBeta < 0.001 ? exp(-log(2.0) * square) : pow(1 + square * (pow(2, inverseBeta) - 1), -1 / inverseBeta)
    }

    /// Fits the values at given distances from the centre. Nil if there is nothing to see in them.
    init?(radii: [Double], values: [Double], maxRadius: Double) {
        guard radii.count > 7 else { return nil }
        let n = Double(radii.count), mean = values.reduce(0, +) / n
        let offsets = values.map { $0 - mean }, squares = radii.map { 4 * $0 * $0 }, total = offsets.reduce(0) { $0 + $1 * $1 }

        // For a given shape the rest is linear, so that only the shape has to be searched for
        func solve(_ fwhm: Double, _ inverseBeta: Double) -> (amplitude: Double, background: Double, residual: Double) {
            var g = 0.0, gg = 0.0, gv = 0.0
            for (r, v) in zip(squares, offsets) {
                let e = Self.shape(r / (fwhm * fwhm), inverseBeta: inverseBeta)
                g += e; gg += e * e; gv += e * v
            }
            let spread = gg - g * g / n
            guard spread > 1e-12 else { return (0, 0, total) }
            // The offsets have a zero mean
            let amplitude = gv / spread
            return (amplitude, -amplitude * g / n, total - amplitude * gv)
        }
        /// The minimum between two points, by the golden section.
        func minimum(_ low: Double, _ high: Double, steps: Int, _ value: (Double) -> Double) -> Double {
            let golden = (5.0.squareRoot() - 1) / 2
            var a = low, b = high, c = b - golden * (b - a), d = a + golden * (b - a), atC = value(c), atD = value(d)
            for _ in 0..<steps {
                if atC < atD {
                    (b, d, atD) = (d, c, atC)
                    c = b - golden * (b - a)
                    atC = value(c)
                } else {
                    (a, c, atC) = (c, d, atD)
                    d = a + golden * (b - a)
                    atD = value(d)
                }
            }
            return (a + b) / 2
        }

        // Logarithms of the width
        let low = log(0.7), high = log(max(2.4 * maxRadius, 2)), count = 30, step = (high - low) / Double(count)
        let coarse = (0...count).map { solve(exp(low + Double($0) * step), 0).residual }
        let best = coarse.indices.min { coarse[$0] < coarse[$1] }!
        guard best > 0, best < count else { return nil }
        let start = low + Double(best) * step
        let gaussian = exp(minimum(start - step, start + step, steps: 20) { solve(exp($0), 0).residual })

        func width(_ inverseBeta: Double) -> Double {
            exp(minimum(log(gaussian) - 1, log(gaussian) + 0.5, steps: 15) { solve(exp($0), inverseBeta).residual })
        }
        let inverseBeta = minimum(0.02, 0.95, steps: 10) { solve(width($0), $0).residual }
        let moffat = width(inverseBeta)

        var result = solve(gaussian, 0), other = solve(moffat, inverseBeta)
        // One more parameter always fits somewhat better: ask for four sigmas
        let isMoffat = result.residual - other.residual > 16 * max(other.residual, 0) / (n - 5)
        if isMoffat { swap(&result, &other) }
        fwhm = isMoffat ? moffat : gaussian
        beta = isMoffat ? 1 / inverseBeta : .infinity
        amplitude = result.amplitude
        background = result.background + mean
        // Five sigmas better than no source at all
        guard amplitude > 0, total - result.residual > 25 * max(result.residual, 0) / (n - 3) else { return nil }
    }
}

/// Pixels around a point by their distance from it.
public struct RadialProfile: Sendable {
    /// In pixels from the corner of the image.
    public let center: CGPoint
    /// Whether the centre is that of a source, and not the point asked for.
    public let isCentered: Bool
    /// The pixels: where their centres are, how far from the centre, and the values. Only some of them if there are too many to draw.
    public let pixels: [CGPoint]
    public let radii, values: [Double]
    /// Medians over rings.
    public let medianRadii, medians: [Double]
    public let fit: StarFit?

    /// By ring, for the few pixels of the core to be there however large the circle is.
    private static let maxPixelsShown = 200
    private static let maxPixelsFitted = 100

    /// - Parameter reach: How far from the point a source may be. Nil to take the point as it is.
    init(_ box: PixelBox, around point: CGPoint, radius: Double, reach: Double?) {
        let source = reach.flatMap { box.source(near: point, radius: radius, reach: $0) }
        center = source ?? point
        isCentered = source != nil

        var found: [(pixel: CGPoint, radius: Double, value: Double)] = []
        box.forEach(within: radius, of: center) { found.append(($0, $1, $2)) }
        func thinned(_ ring: [Int], to count: Int) -> [Int] {
            ring.count <= count ? ring : (0..<count).map { ring[$0 * ring.count / count] }
        }

        let width = max(1, radius / 50)
        var rings = [[Int]](repeating: [], count: Int(radius / width) + 1)
        for i in found.indices { rings[Int(found[i].radius / width)].append(i) }
        var medianRadii: [Double] = [], medians: [Double] = [], shown: [Int] = [], fitted: [Int] = []
        for ring in rings where !ring.isEmpty {
            let middle = median(ring.map { found[$0].value })
            medianRadii.append(median(ring.map { found[$0].radius }))
            medians.append(middle)
            // The neighbours are not to spoil the fit. Rings of a few pixels are too small to tell
            let scatter = 1.4826 * median(ring.map { abs(found[$0].value - middle) })
            let good = ring.count < 12 || scatter == 0 ? ring : ring.filter { abs(found[$0].value - middle) < 5 * scatter }
            fitted += thinned(good, to: Self.maxPixelsFitted)
            shown += thinned(ring, to: Self.maxPixelsShown)
        }
        pixels = shown.map { found[$0].pixel }
        radii = shown.map { found[$0].radius }
        values = shown.map { found[$0].value }
        self.medianRadii = medianRadii
        self.medians = medians

        fit = StarFit(radii: fitted.map { found[$0].radius }, values: fitted.map { found[$0].value }, maxRadius: radius)
    }
}

func median(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return .nan }
    let sorted = values.sorted(), middle = sorted.count / 2
    return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
}

/// A part of an image in memory.
struct PixelBox {
    /// Of the first pixel in the image, from 0.
    let x, y: Int
    let width, height: Int
    let values: [Double]

    /// By the indices in the image; undefined outside of the box.
    subscript(column: Int, row: Int) -> Double {
        let i = column - x, j = row - y
        return i >= 0 && j >= 0 && i < width && j < height ? values[j * width + i] : .nan
    }

    /// Goes over the defined pixels, given the positions of their centres and the distances.
    func forEach(from inner: Double = 0, within radius: Double, of center: CGPoint, _ body: (CGPoint, Double, Double) -> Void) {
        let cx = Double(center.x), cy = Double(center.y)
        let left = max(x, Int((cx - radius - 0.5).rounded(.up))), right = min(x + width - 1, Int((cx + radius - 0.5).rounded(.down)))
        let bottom = max(y, Int((cy - radius - 0.5).rounded(.up))), top = min(y + height - 1, Int((cy + radius - 0.5).rounded(.down)))
        guard left <= right, bottom <= top else { return }
        for row in bottom...top {
            for column in left...right {
                let px = Double(column) + 0.5, py = Double(row) + 0.5, r = hypot(px - cx, py - cy), value = self[column, row]
                if r >= inner, r <= radius, value.isFinite { body(CGPoint(x: px, y: py), r, value) }
            }
        }
    }

    // MARK: Centring

    /// The centre of a source at the point, or else of the brightest one within the reach. Nil if none is clearly there.
    func source(near point: CGPoint, radius: Double, reach: Double) -> CGPoint? {
        guard let start = background(around: point, radius: radius),
              let peak = peak(near: point, reach: reach, background: start, noise: smoothedNoise(around: point, radius: radius)),
              // The one measured around the point may have the source itself in it
              let level = background(around: peak, radius: radius)
        else { return nil }

        // Positions weighted by a Gaussian as wide as the source, as in XWIN_IMAGE of SExtractor:
        // the neighbours and the errors of the background, which are far from the centre, do not matter then
        let sigma = halfWidth(around: peak, radius: radius, background: level) / (2 * log(2.0)).squareRoot()
        var center = peak
        for _ in 0..<100 {
            var sum = 0.0, sumX = 0.0, sumY = 0.0
            forEach(within: 4 * sigma, of: center) { pixel, r, value in
                let weight = exp(-r * r / (2 * sigma * sigma)) * (value - level)
                sum += weight
                sumX += weight * Double(pixel.x - center.x)
                sumY += weight * Double(pixel.y - center.y)
            }
            guard sum > 0 else { return nil }
            // Twice, as the weights pull towards the previous centre
            let dx = 2 * sumX / sum, dy = 2 * sumY / sum
            center = CGPoint(x: center.x + dx, y: center.y + dy)
            // Gone to something else
            guard hypot(center.x - peak.x, center.y - peak.y) < max(2, 2 * sigma) else { return nil }
            if hypot(dx, dy) < 1e-4 { return center }
        }
        return nil
    }

    /// From a ring just outside of the radius.
    private func background(around center: CGPoint, radius: Double) -> Double? {
        var ring: [Double] = []
        forEach(from: radius, within: 1.5 * radius + 1, of: center) { ring.append($2) }
        if ring.count < 10 { ring = values.filter(\.isFinite) }
        return ring.isEmpty ? nil : median(ring)
    }

    /// Scatter of the smoothed values in the same ring. It cannot be told from that of the pixels:
    /// in images resampled or stacked the neighbours are not independent, and smoothing reduces the noise less.
    private func smoothedNoise(around center: CGPoint, radius: Double) -> Double {
        var ring: [CGPoint] = []
        forEach(from: radius, within: 1.5 * radius + 1, of: center) { pixel, _, _ in ring.append(pixel) }
        if ring.count < 10 { forEach(within: Double(width + height) + 1.5 * radius, of: center) { pixel, _, _ in ring.append(pixel) } }
        let sample = stride(from: 0, to: ring.count, by: max(1, ring.count / 3000)).map { smoothed(Int(ring[$0].x), Int(ring[$0].y)) }
        let level = median(sample)
        return 1.4826 * median(sample.map { abs($0 - level) })
    }

    /// The pixel with its neighbours, for the noise to matter less.
    private func smoothed(_ column: Int, _ row: Int) -> Double {
        var sum = 0.0, weights = 0.0
        for j in -1...1 {
            for i in -1...1 {
                let value = self[column + i, row + j], weight = Double((2 - abs(i)) * (2 - abs(j)))
                if value.isFinite { sum += weight * value; weights += weight }
            }
        }
        return weights > 0 ? sum / weights : .nan
    }

    private func peak(near point: CGPoint, reach: Double, background: Double, noise: Double) -> CGPoint? {
        func isSource(_ value: Double) -> Bool { value - background > 5 * noise }
        func isNear(_ column: Int, _ row: Int) -> Bool {
            hypot(Double(column) + 0.5 - Double(point.x), Double(row) + 0.5 - Double(point.y)) <= reach + 1
        }

        // Uphill from the point first, for a faint source to be preferred to a brighter one near it
        var column = Int(point.x), row = Int(point.y), value = smoothed(column, row)
        while value.isFinite, isNear(column, row) {
            var next = (column, row, value)
            for j in -1...1 {
                for i in -1...1 {
                    let other = smoothed(column + i, row + j)
                    if other > next.2 { next = (column + i, row + j, other) }
                }
            }
            guard next.2 > value else { break }
            (column, row, value) = next
        }
        if isSource(value), isNear(column, row) { return CGPoint(x: Double(column) + 0.5, y: Double(row) + 0.5) }

        var best: (pixel: CGPoint, value: Double)?
        forEach(within: reach, of: point) { pixel, _, _ in
            let value = smoothed(Int(pixel.x), Int(pixel.y))
            if value > best?.value ?? -.infinity { best = (pixel, value) }
        }
        return best.flatMap { isSource($0.value) ? $0.pixel : nil }
    }

    /// The radius where the source falls to a half of its peak.
    private func halfWidth(around center: CGPoint, radius: Double, background: Double) -> Double {
        var sums = [Double](repeating: 0, count: Int(radius) + 1), counts = sums
        forEach(within: radius, of: center) { _, r, value in
            // Around whole numbers, as the peak is at a centre of a pixel
            let ring = min(Int(r.rounded()), sums.count - 1)
            sums[ring] += value - background
            counts[ring] += 1
        }
        let profile = zip(sums, counts).map { $1 > 0 ? $0 / $1 : .nan }
        guard let top = profile.first, top > 0, let i = profile.indices.dropFirst().first(where: { profile[$0] < top / 2 }) else {
            return max(1, min(2, radius / 2))
        }
        let before = profile[i - 1]
        return max(0.7, Double(i - 1) + (before.isFinite ? (before - top / 2) / (before - profile[i]) : 0.5))
    }
}

extension FITSFile {
    /// - Parameter reach: How far from the point to look for a source to be centred on. Nil to take the point as it is.
    public func readRadialProfile(_ hdu: FITSHDU, plane: Int, around point: CGPoint, radius: Double, reach: Double?,
                                  corrected correction: ImageCorrection? = nil) throws -> RadialProfile {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { throw FITSError("Not an image") }
        // With the ring for the background, wherever the centre ends up
        let half = (reach ?? 0) + 1.5 * radius + 4
        let left = max(0, Int(Double(point.x) - half)), right = min(axes[0], Int(Double(point.x) + half) + 1)
        let bottom = max(0, Int(Double(point.y) - half)), top = min(axes[1], Int(Double(point.y) + half) + 1)
        guard left < right, bottom < top else { throw FITSError("Outside of the image") }
        var pixels = [Double](repeating: .nan, count: (right - left) * (top - bottom))
        try select(hdu)
        try readRectangle(axes, plane: plane, x: left, y: bottom, width: right - left, height: top - bottom, into: &pixels, corrected: correction)
        let box = PixelBox(x: left, y: bottom, width: right - left, height: top - bottom, values: pixels)
        return RadialProfile(box, around: point, radius: radius, reach: reach)
    }

    /// The light in a circle, as that of the objects detected: of the pixels before smoothing, without the background around.
    ///
    /// - Parameters:
    ///   - gain: Electrons per unit, for the noise of the light itself. Nil or zero if not known.
    public func readAperture(_ hdu: FITSHDU, plane: Int, around center: CGPoint, radius: Double, gain: Double?, corrected correction: ImageCorrection? = nil) throws -> AperturePhotometry? {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { throw FITSError("Not an image") }
        let half = AperturePhotometry.outer * radius + 2, x = Double(center.x), y = Double(center.y)
        let left = max(0, Int(x - half)), right = min(axes[0], Int(x + half) + 1), bottom = max(0, Int(y - half)), top = min(axes[1], Int(y + half) + 1)
        guard left < right, bottom < top else { return nil }
        var plain = correction
        plain?.smoothing = .none
        var pixels = [Double](repeating: .nan, count: (right - left) * (top - bottom))
        try select(hdu)
        try readRectangle(axes, plane: plane, x: left, y: bottom, width: right - left, height: top - bottom, into: &pixels, corrected: plain)
        return AperturePhotometry(PixelBox(x: left, y: bottom, width: right - left, height: top - bottom, values: pixels), around: center, radius: radius, gain: gain)
    }
}

/// The light in a circle.
public struct AperturePhotometry: Sendable, Equatable {
    /// Without the background, which is that of a pixel.
    public let flux, error, background: Double
    /// The ring for the background, in radii of the circle.
    static let inner = 2.5, outer = 4.0
    /// Parts of the side of a pixel to be in the circle or out of it.
    private static let parts = 10

    /// The background around, with its deviation and the count of the pixels.
    static func ring(_ box: PixelBox, around center: CGPoint, radius: Double) -> (level: Double, scatter: Double, count: Int)? {
        var ring: [Double] = []
        box.forEach(within: outer * radius, of: center) { _, distance, value in if distance >= inner * radius, value.isFinite { ring.append(value) } }
        guard ring.count >= 10 else { return nil }
        // Without the neighbours
        var middle = median(ring), scatter = 1.4826 * median(ring.map { abs($0 - middle) })
        for _ in 0..<3 where scatter > 0 {
            ring = ring.filter { abs($0 - middle) < 3 * scatter }
            middle = median(ring)
            scatter = 1.4826 * median(ring.map { abs($0 - middle) })
        }
        return (middle, scatter, ring.count)
    }

    /// Nil if some of the pixels are missing.
    init?(_ box: PixelBox, around center: CGPoint, radius: Double, gain: Double?) {
        guard let (middle, scatter, count) = Self.ring(box, around: center, radius: radius) else { return nil }
        let x = Double(center.x), y = Double(center.y)
        var sum = 0.0, area = 0.0
        for row in Int((y - radius).rounded(.down))...Int((y + radius).rounded(.down)) {
            for column in Int((x - radius).rounded(.down))...Int((x + radius).rounded(.down)) {
                var inside = 0
                for i in 0..<Self.parts * Self.parts {
                    let dx = Double(column) + (Double(i % Self.parts) + 0.5) / Double(Self.parts) - x, dy = Double(row) + (Double(i / Self.parts) + 0.5) / Double(Self.parts) - y
                    if dx * dx + dy * dy <= radius * radius { inside += 1 }
                }
                guard inside > 0 else { continue }
                guard column >= box.x, row >= box.y, column < box.x + box.width, row < box.y + box.height, box[column, row].isFinite else { return nil }
                let part = Double(inside) / Double(Self.parts * Self.parts)
                sum += part * box[column, row]
                area += part
            }
        }
        let light = sum - area * middle, own = gain.map { $0 > 0 ? max(light, 0) / $0 : 0 } ?? 0
        (flux, background) = (light, middle)
        error = (area * scatter * scatter + own + pow(area * scatter, 2) / Double(count)).squareRoot()
    }
}
