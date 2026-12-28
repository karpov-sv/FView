import Foundation

/// How to find the zero point of an image.
public struct CalibrationOptions: Equatable, Sendable {
    /// What the magnitudes are measured by.
    public var photometry = Photometry.aperture
    public var usesColour = true
    /// To be used instead of finding it.
    public var fixedColour: Double?
    /// Of the polynomial that the zero point follows over the image.
    public var order = 0
    /// Whether to look for a flux that has to be added to all, as with a background not quite subtracted, and for a slope along the magnitudes.
    public var addsFlux = false, isNonlinear = false
    /// Magnitudes of the stars to use.
    public var brightest, faintest: Double?
    /// To match by, in arcseconds. Half of the FWHM unless given.
    public var radius: Double?
    public init() {}
}

/// Stars to calibrate by, with what is needed of them.
public struct CalibrationReference: Sendable {
    public var ra, dec: [Double]
    public var magnitudes, errors: [Double]
    /// Those that the colour is the difference of. Empty if there are none.
    public var first, second: [Double]

    /// - Parameter errors: Empty if they are not known, to be taken for exact.
    public init(ra: [Double], dec: [Double], magnitudes: [Double], errors: [Double] = [], first: [Double] = [], second: [Double] = []) {
        (self.ra, self.dec, self.magnitudes) = (ra, dec, magnitudes)
        self.errors = errors.isEmpty ? [Double](repeating: 0, count: ra.count) : errors
        (self.first, self.second) = first.isEmpty || second.isEmpty ? ([], []) : (first, second)
    }

    /// Nil if there are no such magnitudes.
    public init?(_ stars: ReferenceStars, band: PhotometricBand, colour: (PhotometricBand, PhotometricBand)? = nil) {
        guard let own = stars.bands[band] else { return nil }
        let colour = colour ?? band.colour
        self.init(ra: stars.ra, dec: stars.dec, magnitudes: own.values, errors: own.errors, first: stars.bands[colour.0]?.values ?? [], second: stars.bands[colour.1]?.values ?? [])
    }

    public var count: Int { ra.count }
    var hasColour: Bool { !first.isEmpty }
}

/// The zero point of an image: magnitudes of the catalogue are those measured, plus it, plus the colour term times the colour.
public struct Calibration: Sendable {
    public struct Star: Sendable {
        public enum State: Sendable { case used, clipped, masked }
        /// Of the object, from 0.
        public let row: Int
        /// In pixels, the first one being 1, and on the sky.
        public let x, y, ra, dec: Double
        /// Of the catalogue.
        public let magnitude, colour: Double
        /// What is measured with the zero point and the colour, minus that of the catalogue. And the error of the difference.
        public let residual, error: Double
        /// From the star of the catalogue, in arcseconds.
        public let separation: Double
        public let state: State
    }

    /// Tells one from another.
    public let id = UUID()
    /// Those matched, in the order of the objects.
    public let stars: [Star]
    /// Mean over the objects. Without the flux added, and in the middle of the magnitudes if there is a slope along them.
    public let zeroPoint, zeroPointError: Double
    /// The least and the largest one for the objects, if it is not the same over the image.
    public let range: ClosedRange<Double>?
    /// Nil if it is not used, and with no error if it was given.
    public let colourTerm, colourError: Double?
    /// What to add to the fluxes, and magnitudes for each magnitude. Nil if they were not looked for.
    public let addedFlux, nonlinearity: (value: Double, error: Double)?
    /// Deviation of the residuals of the stars used, and what is there besides the errors.
    public let scatter, intrinsicScatter: Double
    /// Of the polynomial, which may be lower than asked for.
    public let order: Int
    /// Median distance of the pairs, and the one that they were looked for within, in arcseconds.
    public let separation, radius: Double
    /// The magnitude of a star with the signal of five times the noise, without the colour term. Nil if the noise is not known.
    public let depth: Double?
    /// What it is for.
    public let photometry: Photometry
    /// What is to be kept in mind.
    public let notes: [String]
    let fit: Fit

    public func count(_ state: Star.State) -> Int { stars.count { $0.state == state } }

    /// Without the colour term.
    /// - Parameter magnitude: As measured, to have what depends on it too: what is to be added to it then.
    public func zeroPoint(x: Double, y: Double, magnitude: Double? = nil) -> (value: Double, error: Double) { fit.zeroPoint(x: x, y: y, magnitude: magnitude) }

    /// A magnitude as measured, brought to the system of the catalogue with the mean zero point.
    public func calibrated(_ magnitude: Double) -> Double { magnitude + zeroPoint + fit.shift(magnitude) }

    // MARK: Objects and stars

    /// - Parameters:
    ///   - scale: Of a pixel, in degrees.
    public init(_ found: DetectedObjects, by reference: CalibrationReference, scale: Double, options: CalibrationOptions = .init()) throws {
        let objects = found.objects.enumerated().filter { $0.element.sky != nil }
        guard !objects.isEmpty else { throw FITSError("The image has no coordinates in ICRS or J2000") }
        let width = found.width * scale
        guard width > 0, width.isFinite else { throw FITSError("The width of the objects is not known") }

        // Those that are one object in the image, and those with the light of others in the aperture
        var stars = reference.merged(within: 0.25 * width, widest: found.radius * scale).isolated(within: width, contamination: 0.1)
        if let brightest = options.brightest { stars = stars.filtered { stars.magnitudes[$0] >= brightest } }
        if let faintest = options.faintest { stars = stars.filtered { stars.magnitudes[$0] <= faintest } }
        guard stars.count > 0 else { throw FITSError("No stars of the catalogue are left to calibrate by") }

        let radius = options.radius.map { $0 / 3600 } ?? width / 2, photometry = options.photometry
        let points = SkyPoints(ra: objects.map { $0.element.sky(by: photometry)!.longitude }, dec: objects.map { $0.element.sky(by: photometry)!.latitude }), others = SkyPoints(ra: stars.ra, dec: stars.dec)
        let pairs = points.matches(others, within: radius)
        guard !pairs.isEmpty else { throw FITSError(String(format: "No objects within %.2g″ of the stars of the catalogue. The coordinates of the image may be wrong", radius * 3600)) }

        let its = pairs.map { objects[$0.0] }, lights = its.map { $0.element.light(by: photometry) }
        let magnitudes = pairs.map { stars.magnitudes[$0.1] }, colours = stars.hasColour ? pairs.map { stars.first[$0.1] - stars.second[$0.1] } : nil
        let fit = try Fit(magnitudes: lights.map(\.magnitude), errors: lights.map(\.magnitudeError), flags: its.map { $0.element.flags(by: photometry) }, x: its.map(\.element.x), y: its.map(\.element.y),
                          catalogue: magnitudes, catalogueErrors: pairs.map { stars.errors[$0.1] }, colours: colours, options: options)

        self.fit = fit
        self.photometry = photometry
        self.stars = its.indices.map { i in
            Star(row: its[i].offset, x: its[i].element.x, y: its[i].element.y, ra: its[i].element.sky!.longitude, dec: its[i].element.sky!.latitude, magnitude: magnitudes[i], colour: colours?[i] ?? .nan, residual: -fit.residuals[i], error: fit.errors[i], separation: pairs[i].2 * 3600,
                 state: fit.isUsed[i] ? .used : fit.isSound[i] ? .clipped : .masked)
        }
        let all = objects.map { fit.zeroPoint(x: $0.element.x, y: $0.element.y) }, values = all.map(\.value)
        zeroPoint = values.reduce(0, +) / Double(all.count)
        zeroPointError = all.reduce(0) { $0 + $1.error } / Double(all.count)
        range = fit.order > 0 ? values.min()!...values.max()! : nil
        (colourTerm, colourError, intrinsicScatter, order) = (fit.colour, fit.colourError, fit.intrinsic, fit.order)
        (addedFlux, nonlinearity) = (fit.addedFlux, fit.nonlinearity)
        let used = fit.residuals.indices.filter { fit.isUsed[$0] }.map { fit.residuals[$0] }, mean = used.reduce(0, +) / Double(used.count)
        scatter = (used.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(used.count)).squareRoot()
        separation = median(pairs.map(\.2)) * 3600
        self.radius = radius * 3600
        depth = found.noise(by: photometry).map { [zeroPoint] in
            let limit = -2.5 * log10($0.flux(ratio: 5))
            return limit + zeroPoint + fit.shift(limit)
        }

        var notes = fit.notes
        // By chance, the closest ones would be at 0.7 of it
        if separation > 0.5 * radius * 3600 { notes.append(String(format: "The stars are typically %.2g″ away from the objects: the coordinates of the image may be shifted", separation)) }
        if !fit.isCorrelated { notes.append("The magnitudes do not follow those of the catalogue: the coordinates of the image are probably wrong") }
        self.notes = notes
    }
}

extension Calibration {
    /// Of the stars matched, for them to be used as any other.
    public func table(name: String) throws -> FITSFile {
        func column(_ name: String, _ unit: String?, _ comment: String, isShort: Bool = true, _ value: (Star) -> Double) -> NewColumn {
            let column = NewColumn(name: name, unit: unit, comment: comment, kind: isShort ? .float : .real)
            for star in stars { column.append(value(star)) }
            return column
        }
        let state = NewColumn(name: "STATE", comment: "0: used, 1: clipped by the fit, 2: flagged, not good enough for it", kind: .integer)
        for star in stars { state.append(Int64(star.state == .used ? 0 : star.state == .clipped ? 1 : 2)) }
        return try FITSFile(tables: [NewTable(name: "CALIBRATION", columns: [
            column("X", "pix", "Centre, the first pixel being 1", isShort: false, \.x),
            column("Y", "pix", "Centre, the first pixel being 1", isShort: false, \.y),
            column("RA", "deg", "Of the object", isShort: false, \.ra),
            column("DEC", "deg", "Of the object", isShort: false, \.dec),
            column("MAG_REF", "mag", "Of the catalogue", \.magnitude),
            column("COLOR_REF", "mag", "Of the catalogue", \.colour),
            column("MAG_CAL", "mag", "Measured, with the zero point and the colour term") { $0.magnitude + $0.residual },
            column("RESIDUAL", "mag", "MAG_CAL without MAG_REF", \.residual),
            column("ERROR", "mag", "Of the residual", \.error),
            state,
        ])], name: name)
    }
}

extension Calibration {
    /// What can be seen over the image.
    public enum Quantity: String, CaseIterable, Sendable {
        /// The one of each star, and that of the fit.
        case zeroPoint, model, residual, separation
    }

    /// Medians of the stars used in cells of the image, a few of them in each.
    public struct Map: Sendable {
        public let columns, rows: Int
        /// By rows, from the bottom. Not a number where there are no stars.
        public let values: [Double]
    }

    public func map(of quantity: Quantity, width: Int, height: Int) -> Map {
        let used = stars.filter { $0.state == .used }, width = Double(max(width, 1)), height = Double(max(height, 1))
        // The fit is known everywhere
        let count = quantity == .model ? (order == 0 ? 1 : 1600) : max(Double(used.count) / 4, 1), side = (width * height / count).squareRoot()
        let columns = min(max(Int((width / side).rounded()), 1), 64), rows = min(max(Int((height / side).rounded()), 1), 64)
        if quantity == .model {
            let values = (0..<rows * columns).map { i in
                zeroPoint(x: (Double(i % columns) + 0.5) * width / Double(columns) + 0.5, y: (Double(i / columns) + 0.5) * height / Double(rows) + 0.5).value
            }
            return Map(columns: columns, rows: rows, values: values)
        }
        var cells = [[Double]](repeating: [], count: rows * columns)
        for star in used {
            let column = min(max(Int((star.x - 0.5) / width * Double(columns)), 0), columns - 1), row = min(max(Int((star.y - 0.5) / height * Double(rows)), 0), rows - 1)
            cells[row * columns + column].append(value(of: quantity, for: star))
        }
        return Map(columns: columns, rows: rows, values: cells.map(median))
    }

    public func value(of quantity: Quantity, for star: Star) -> Double {
        switch quantity {
        case .zeroPoint: zeroPoint(x: star.x, y: star.y).value - star.residual
        case .model: zeroPoint(x: star.x, y: star.y).value
        case .residual: star.residual
        case .separation: star.separation
        }
    }
}

/// Fluxes with the noise that an image has in a circle of one size, or under the PSF.
public struct ApertureNoise: Sendable {
    /// The square of the error is that of the noise of the background, and the light itself over the gain.
    let background, slope: Double

    /// The signal over the noise for a flux.
    public func ratio(flux: Double) -> Double { flux / (background + slope * flux).squareRoot() }

    /// The flux that is this many times its error.
    public func flux(ratio: Double) -> Double {
        let a = ratio * ratio * slope
        return (a + (a * a + 4 * ratio * ratio * background).squareRoot()) / 2
    }
}

extension DetectedObjects {
    /// Instrumental magnitudes, with the signal over the noise, and the positions: one for each object.
    public func measurements(by photometry: Photometry) -> [(magnitude: Double, ratio: Double, x: Double, y: Double)] {
        objects.map { object in
            let light = object.light(by: photometry)
            return (light.magnitude, light.flux / light.error, object.x, object.y)
        }
    }

    /// Nil if it is not known.
    public func noise(by photometry: Photometry) -> ApertureNoise? {
        // The square of the error is that of the noise of the background, and the light itself over the gain
        let known = objects.map { $0.light(by: photometry) }.filter { $0.flux > 0 && $0.error > 0 && $0.flux.isFinite && $0.error.isFinite }
        guard !known.isEmpty else { return nil }
        var noise = median(known.map { $0.error * $0.error }), slope = 0.0
        if let fit = RobustFit(known.map { [1 / ($0.error * $0.error), $0.flux / ($0.error * $0.error)] }, known.map { _ in 1 }), fit.parameters[0] > 0, fit.parameters[1] >= 0 {
            (noise, slope) = (fit.parameters[0], fit.parameters[1])
        }
        return ApertureNoise(background: noise, slope: slope)
    }
}

extension PhotometricCatalogue {
    /// The band that the filter is closer to, if the colour term says that it is not the one chosen.
    public func closest(to band: PhotometricBand, _ calibration: Calibration, _ found: DetectedObjects, by stars: ReferenceStars, scale: Double, options: CalibrationOptions) -> (band: PhotometricBand, colourTerm: Double)? {
        guard let term = calibration.colourTerm, calibration.colourError != nil, abs(term) > 0.5 else { return nil }
        func best(_ bands: [PhotometricBand]) -> (band: PhotometricBand, colourTerm: Double)? {
            let others = bands.compactMap { other -> (band: PhotometricBand, colourTerm: Double)? in
                guard let reference = CalibrationReference(stars, band: other), let its = try? Calibration(found, by: reference, scale: scale, options: options) else { return nil }
                return its.colourTerm.map { (other, $0) }
            }
            return others.min { abs($0.colourTerm) < abs($1.colourTerm) }.flatMap { abs($0.colourTerm) < abs(term) / 2 ? $0 : nil }
        }
        // The usual mistake is another band of the same system
        return best(bands.filter { $0 != band && $0.system == band.system }) ?? best(bands.filter { $0.system != band.system })
    }
}

// MARK: - Positions

/// Points on the sky, to find the close ones among them. Distances are in degrees.
struct SkyPoints {
    let vectors: [SIMD3<Double>]

    init(ra: [Double], dec: [Double]) {
        vectors = zip(ra, dec).map { ra, dec in
            let a = ra * .pi / 180, d = dec * .pi / 180
            return [cos(d) * cos(a), cos(d) * sin(a), sin(d)]
        }
    }

    private static func distance(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
        let d = a - b
        return 2 * asin(min((d * d).sum().squareRoot() / 2, 1)) * 180 / .pi
    }

    private struct Grid {
        let step: Double
        var cells: [SIMD3<Int32>: [Int]] = [:]

        init(_ vectors: [SIMD3<Double>], radius: Double) {
            // Of the straight line, with some room, and not too small for the numbers of cells
            step = max(radius * .pi / 180 * 1.0001, 1e-8)
            for (i, vector) in vectors.enumerated() where vector.x.isFinite && vector.z.isFinite { cells[cell(vector), default: []].append(i) }
        }

        func cell(_ vector: SIMD3<Double>) -> SIMD3<Int32> { SIMD3<Int32>((vector / step).rounded(.down)) }

        func around(_ vector: SIMD3<Double>, _ body: (Int) -> Void) {
            guard vector.x.isFinite, vector.z.isFinite else { return }
            let center = cell(vector)
            for x in Int32(-1)...1 { for y in Int32(-1)...1 { for z in Int32(-1)...1 {
                if let found = cells[center &+ [x, y, z]] { for i in found { body(i) } }
            } } }
        }
    }

    /// All the pairs closer than that, each of them once.
    func pairs(within radius: Double) -> [(Int, Int)] {
        let grid = Grid(vectors, radius: radius)
        var pairs: [(Int, Int)] = []
        for (i, vector) in vectors.enumerated() { grid.around(vector) { if $0 > i, Self.distance(vector, vectors[$0]) <= radius { pairs.append((i, $0)) } } }
        return pairs
    }

    /// Each point with at most one of the others, the closest ones first. In the order of the points.
    func matches(_ others: SkyPoints, within radius: Double) -> [(Int, Int, Double)] {
        let grid = Grid(others.vectors, radius: radius)
        var found: [(Int, Int, Double)] = []
        for (i, vector) in vectors.enumerated() {
            grid.around(vector) {
                let distance = Self.distance(vector, others.vectors[$0])
                if distance <= radius { found.append((i, $0, distance)) }
            }
        }
        found.sort { ($0.2, $0.0, $0.1) < ($1.2, $1.0, $1.1) }
        var own = Set<Int>(), other = Set<Int>()
        return found.filter { pair in
            guard !own.contains(pair.0), !other.contains(pair.1) else { return false }
            own.insert(pair.0)
            other.insert(pair.1)
            return true
        }
        .sorted { $0.0 < $1.0 }
    }

    /// Points in groups, those within a radius of each other being together, unless the group is wider than that.
    func groups(within radius: Double, widest: Double) -> [[Int]] {
        var parent = Array(vectors.indices)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i {
                parent[i] = parent[parent[i]]
                i = parent[i]
            }
            return i
        }
        for (a, b) in pairs(within: radius) {
            let (a, b) = (root(a), root(b))
            if a != b { parent[max(a, b)] = min(a, b) }
        }
        var chains: [Int: [Int]] = [:]
        for i in vectors.indices { chains[root(i), default: []].append(i) }
        return chains.keys.sorted().flatMap { split(chains[$0]!, widest: widest) }
    }

    /// Puts together the closest parts of a chain for as long as all of their points are close enough.
    private func split(_ chain: [Int], widest: Double) -> [[Int]] {
        guard chain.count > 1 else { return [chain] }
        // Too many to look through, as well as to be a single object
        guard chain.count <= 200 else { return chain.map { [$0] } }
        var groups = chain.map { [$0] }
        while groups.count > 1 {
            var best: (Int, Int, Double)?
            for i in groups.indices {
                for j in groups.indices where j > i {
                    let width = groups[i].reduce(0) { most, a in groups[j].reduce(most) { max($0, Self.distance(vectors[a], vectors[$1])) } }
                    if width <= widest, width < best?.2 ?? .infinity { best = (i, j, width) }
                }
            }
            guard let best else { break }
            groups[best.0] += groups.remove(at: best.1)
        }
        return groups
    }
}

extension CalibrationReference {
    private static func flux(_ magnitude: Double) -> Double { magnitude.isFinite ? pow(10, -0.4 * magnitude) : 0 }

    func filtered(_ isKept: (Int) -> Bool) -> CalibrationReference {
        let rows = (0..<count).filter(isKept)
        func taken(_ values: [Double]) -> [Double] { values.isEmpty ? [] : rows.map { values[$0] } }
        return CalibrationReference(ra: taken(ra), dec: taken(dec), magnitudes: taken(magnitudes), errors: taken(errors), first: taken(first), second: taken(second))
    }

    /// Stars too close to be told apart, as one with the light of all of them. If the light of any is not known, neither is that of all.
    func merged(within radius: Double, widest: Double) -> CalibrationReference {
        let points = SkyPoints(ra: ra, dec: dec), groups = points.groups(within: radius, widest: widest)
        guard groups.count < count else { return self }
        func sum(_ values: [Double], _ group: [Int]) -> Double {
            let fluxes = group.map { Self.flux(values[$0]) }
            return fluxes.contains(0) ? .nan : -2.5 * log10(fluxes.reduce(0, +))
        }
        var result = CalibrationReference(ra: [], dec: [], magnitudes: [])
        for group in groups {
            guard group.count > 1 else {
                let i = group[0]
                result.ra.append(ra[i])
                result.dec.append(dec[i])
                result.magnitudes.append(magnitudes[i])
                result.errors.append(errors[i])
                if hasColour {
                    result.first.append(first[i])
                    result.second.append(second[i])
                }
                continue
            }
            let fluxes = group.map { Self.flux(magnitudes[$0]) }, total = fluxes.reduce(0, +)
            var at = SIMD3<Double>.zero
            for (i, flux) in zip(group, fluxes) { at += points.vectors[i] * (total > 0 ? flux : 1) }
            let longitude = atan2(at.y, at.x) * 180 / .pi
            result.ra.append(longitude < 0 ? longitude + 360 : longitude)
            result.dec.append(atan2(at.z, (at.x * at.x + at.y * at.y).squareRoot()) * 180 / .pi)
            result.magnitudes.append(sum(magnitudes, group))
            result.errors.append(zip(group, fluxes).reduce(0) { $0 + pow($1.1 * errors[$1.0], 2) }.squareRoot() / total)
            if hasColour {
                result.first.append(sum(first, group))
                result.second.append(sum(second, group))
            }
        }
        return result
    }

    /// Without the stars whose neighbours have more than a part of their light, or an unknown one.
    func isolated(within radius: Double, contamination: Double) -> CalibrationReference {
        let fluxes = magnitudes.map(Self.flux)
        var around = [Double](repeating: 0, count: count), isUnknown = [Bool](repeating: false, count: count)
        for (a, b) in SkyPoints(ra: ra, dec: dec).pairs(within: radius) {
            around[a] += fluxes[b]
            around[b] += fluxes[a]
            if fluxes[b] == 0 { isUnknown[a] = true }
            if fluxes[a] == 0 { isUnknown[b] = true }
        }
        return filtered { fluxes[$0] > 0 && !isUnknown[$0] && around[$0] <= contamination * fluxes[$0] }
    }
}

// MARK: - Fit

extension Calibration {
    /// The model of STDPipe, `photometry.match`: a polynomial over the image and a colour term, found by robust least squares with the outliers thrown out.
    struct Fit: Sendable {
        let order: Int
        /// The polynomial, and then the flux added, the slope and the colour term, those that were looked for.
        let parameters: [Double]
        let covariance: [[Double]]
        let colour, colourError: Double?
        let addedFlux, nonlinearity: (value: Double, error: Double)?
        /// Besides the errors, and what these were multiplied by.
        let intrinsic, errorScale: Double
        /// Magnitudes of the catalogue minus those of the model, and their errors as given.
        let residuals, errors: [Double]
        /// Of those good enough to start with, and those left in the end.
        let isSound, isUsed: [Bool]
        /// Whether what was measured follows the catalogue.
        let isCorrelated: Bool
        let notes: [String]
        private let middle: (x: Double, y: Double)
        private let size: Double
        private let shape: Shape
        /// The middle of the magnitudes as measured, that the slope is from.
        private let middleMagnitude: Double

        /// What the model consists of.
        private struct Shape: Equatable {
            var order: Int
            var addsFlux, isNonlinear, hasColour: Bool
            /// Of the polynomial, and of all.
            var spatial: Int { (order + 1) * (order + 2) / 2 }
            var count: Int { spatial + (addsFlux ? 1 : 0) + (isNonlinear ? 1 : 0) + (hasColour ? 1 : 0) }
        }

        private static let threshold = 5.0, mostIterations = 10, mostIntrinsic = 0.01, leastPerParameter = 3

        /// Blended objects are taken too.
        private static let acceptedFlags = 1

        init(magnitudes: [Double], errors: [Double], flags: [Int], x: [Double], y: [Double], catalogue: [Double], catalogueErrors: [Double], colours: [Double]?, options: CalibrationOptions) throws {
            let rows = magnitudes.indices, count = magnitudes.count
            let middle = (x: x.reduce(0, +) / Double(count), y: y.reduce(0, +) / Double(count))
            let size = max(x.map { abs($0 - middle.x) }.max() ?? 1, y.map { abs($0 - middle.y) }.max() ?? 1, 1)
            var notes: [String] = []
            let fixed = options.usesColour ? options.fixedColour : nil
            let needsColour = options.usesColour && colours != nil

            let zero = rows.map { i in
                var value = catalogue[i] - magnitudes[i]
                if let fixed, let colours { value -= fixed * colours[i] }
                return value
            }
            let zeroErrors = rows.map { hypot(errors[$0], catalogueErrors[$0]) }
            let isSound = rows.map { i in
                zero[i].isFinite && zeroErrors[i].isFinite && zeroErrors[i] > 0 && flags[i] & ~Self.acceptedFlags == 0 && (!needsColour || colours![i].isFinite)
            }
            let sound = isSound.count { $0 }
            let middleMagnitude = median(rows.filter { isSound[$0] }.map { magnitudes[$0] })
            // Few stars would be followed instead of the image
            var shape = Shape(order: max(options.order, 0), addsFlux: options.addsFlux, isNonlinear: options.isNonlinear, hasColour: options.usesColour && fixed == nil && colours != nil)
            func isTooMuch() -> Bool { sound < Self.leastPerParameter * shape.count }
            while shape.order > 0, isTooMuch() { shape.order -= 1 }
            if shape.order < options.order { notes.append("Too few stars for the zero point to change over the image as asked") }
            if shape.addsFlux || shape.isNonlinear, isTooMuch() {
                (shape.addsFlux, shape.isNonlinear) = (false, false)
                notes.append("Too few stars for the flux to add or the non-linearity")
            }
            if shape.hasColour, isTooMuch() {
                shape.hasColour = false
                notes.append("Too few stars for the colour term")
            }

            var terms: [[Double]] = [], parameters: [Double] = [], covariance: [[Double]] = [], model: [Double] = []
            var isUsed = isSound, scale = 1.0, intrinsic = 0.0, noise = zeroErrors, fitScale = 1.0

            func attempt(_ shape: Shape) -> Bool {
                let used = rows.filter { isUsed[$0] }
                let its = rows.map { i in
                    Self.terms((x[i] - middle.x) / size, (y[i] - middle.y) / size, order: shape.order) + Self.terms(of: magnitudes[i], from: middleMagnitude, shape) + (shape.hasColour ? [colours![i]] : [])
                }
                guard let fit = RobustFit(used.map { i in its[i].map { $0 / noise[i] } }, used.map { zero[$0] / noise[$0] }) else { return false }
                (terms, parameters, covariance, fitScale) = (its, fit.parameters, fit.covariance, fit.scale)
                model = terms.map { zip($0, parameters).reduce(0) { $0 + $1.0 * $1.1 } }
                return true
            }

            func run() throws {
                let used = isUsed.count { $0 }
                guard used > shape.count else { throw FITSError("Only \(used) star\(used == 1 ? " is" : "s are") good enough, which is too few to calibrate by") }
                if attempt(shape) { return }
                // Some of it cannot be told from the rest, as with stars of the same colour, or on a line
                let parts: [(String, Bool, (inout Shape) -> Void)] = [
                    ("The stars are not spread enough for the zero point to change over the image", shape.order > 0, { $0.order = 0 }),
                    ("The colours of the stars are too similar for the colour term", shape.hasColour, { $0.hasColour = false }),
                    ("The magnitudes of the stars are too similar for the flux to add or the non-linearity", shape.addsFlux || shape.isNonlinear, { ($0.addsFlux, $0.isNonlinear) = (false, false) }),
                ].filter(\.1)
                // Without one of these, or else without several
                for (note, _, change) in parts {
                    var other = shape
                    change(&other)
                    if attempt(other) {
                        shape = other
                        notes.append(note)
                        return
                    }
                }
                for (note, _, change) in parts {
                    change(&shape)
                    notes.append(note)
                    if attempt(shape) { return }
                }
                throw FITSError("The zero point cannot be found")
            }

            var isSettled = false
            for _ in 0..<Self.mostIterations {
                let before = noise
                try run()
                // The errors are never taken for smaller than given
                if fitScale > 1e-6 { scale = max(scale * fitScale, 1) }
                let used = rows.filter { isUsed[$0] }
                intrinsic = Self.intrinsicScatter(used.map { zero[$0] - model[$0] }, used.map { zeroErrors[$0] * scale }, most: Self.mostIntrinsic)
                noise = zeroErrors.map { hypot($0 * scale, intrinsic) }
                let far = used.filter { abs(zero[$0] - model[$0]) >= Self.threshold * noise[$0] }
                if far.isEmpty {
                    isSettled = noise == before
                    break
                }
                for i in far { isUsed[i] = false }
            }
            if !isSettled {
                try run()
                let used = rows.filter { isUsed[$0] }
                intrinsic = Self.intrinsicScatter(used.map { zero[$0] - model[$0] }, used.map { zeroErrors[$0] * scale }, most: Self.mostIntrinsic)
            }

            (self.order, self.parameters, self.covariance, self.intrinsic, errorScale) = (shape.order, parameters, covariance, intrinsic, scale * fitScale)
            (self.shape, self.middleMagnitude) = (shape, middleMagnitude)
            func found(_ i: Int) -> (value: Double, error: Double) { (parameters[i], covariance[i][i].squareRoot()) }
            addedFlux = shape.addsFlux ? found(shape.spatial) : nil
            nonlinearity = shape.isNonlinear ? found(shape.spatial + (shape.addsFlux ? 1 : 0)) : nil
            colour = shape.hasColour ? parameters.last! : colours == nil ? nil : fixed
            colourError = shape.hasColour ? covariance.last!.last!.squareRoot() : nil
            residuals = rows.map { zero[$0] - model[$0] }
            (self.errors, self.isSound, self.isUsed, self.notes, self.middle, self.size) = (zeroErrors, isSound, isUsed, notes, middle, size)
            isCorrelated = Self.isCorrelated(rows.filter { isSound[$0] }.map { (magnitudes[$0] + model[$0], catalogue[$0]) })
        }

        private static func terms(_ x: Double, _ y: Double, order: Int) -> [Double] {
            var terms = [1.0]
            for degree in stride(from: 1, through: order, by: 1) { for j in 0...degree { terms.append(pow(x, Double(degree - j)) * pow(y, Double(j))) } }
            return terms
        }

        /// Of what depends on the magnitude: how the flux added changes it, for a small one, and how far it is from the middle.
        private static func terms(of magnitude: Double, from middle: Double, _ shape: Shape) -> [Double] {
            (shape.addsFlux ? [-2.5 / log(10) * pow(10, 0.4 * magnitude)] : []) + (shape.isNonlinear ? [magnitude - middle] : [])
        }

        /// What depends on the magnitude only.
        func shift(_ magnitude: Double) -> Double { zip(Self.terms(of: magnitude, from: middleMagnitude, shape), parameters[shape.spatial...]).reduce(0) { $0 + $1.0 * $1.1 } }

        func zeroPoint(x: Double, y: Double, magnitude: Double? = nil) -> (value: Double, error: Double) {
            let terms = Self.terms((x - middle.x) / size, (y - middle.y) / size, order: order) + (magnitude.map { Self.terms(of: $0, from: middleMagnitude, shape) } ?? [])
            var value = 0.0, variance = 0.0
            for (i, a) in terms.enumerated() {
                value += a * parameters[i]
                for (j, b) in terms.enumerated() { variance += a * b * covariance[i][j] }
            }
            return (value, max(variance, 0).squareRoot())
        }

        /// The most likely scatter besides the errors.
        static func intrinsicScatter(_ values: [Double], _ errors: [Double], most: Double) -> Double {
            guard values.count > 1 else { return 0 }
            func unlikeness(_ scatter: Double) -> Double {
                let variances = errors.map { max($0 * $0 + scatter * scatter, .ulpOfOne) }
                var weights = 0.0, sum = 0.0
                for (value, variance) in zip(values, variances) {
                    weights += 1 / variance
                    sum += value / variance
                }
                let mean = sum / weights
                return zip(values, variances).reduce(0) { $0 + pow($1.0 - mean, 2) / $1.1 + log($1.1) }
            }
            // By the golden section
            let part = (5.0.squareRoot() - 1) / 2
            var low = 0.0, high = most, a = high - part * (high - low), b = low + part * (high - low), fa = unlikeness(a), fb = unlikeness(b)
            while high - low > 1e-6 {
                if fa < fb {
                    (high, b, fb) = (b, a, fa)
                    a = high - part * (high - low)
                    fa = unlikeness(a)
                } else {
                    (low, a, fa) = (a, b, fb)
                    b = low + part * (high - low)
                    fb = unlikeness(b)
                }
            }
            return (low + high) / 2
        }

        /// Whether two sets follow each other more than they would by chance.
        private static func isCorrelated(_ pairs: [(Double, Double)]) -> Bool {
            // Too few to tell
            guard pairs.count > 4 else { return true }
            let n = Double(pairs.count), a = pairs.reduce(0) { $0 + $1.0 } / n, b = pairs.reduce(0) { $0 + $1.1 } / n
            var aa = 0.0, bb = 0.0, ab = 0.0
            for (x, y) in pairs {
                aa += (x - a) * (x - a)
                bb += (y - b) * (y - b)
                ab += (x - a) * (y - b)
            }
            guard aa > 0, bb > 0 else { return true }
            let correlation = min(max(ab / (aa * bb).squareRoot(), -0.999999), 0.999999)
            return correlation > 0 && erfc(atanh(correlation) * ((n - 3) / 2).squareRoot()) < 0.05
        }
    }
}

/// Least squares with the weights of Huber, as `RLM` of statsmodels does it.
struct RobustFit {
    let parameters: [Double]
    let covariance: [[Double]]
    /// Of the residuals.
    let scale: Double

    /// - Parameter terms: For each of the values, already divided by the errors. Nil if some of them cannot be told from the others.
    init?(_ terms: [[Double]], _ values: [Double]) {
        let limit = 1.345, count = values.count, size = terms.first?.count ?? 0
        guard count > size, size > 0 else { return nil }
        func residuals(_ parameters: [Double]) -> [Double] { zip(terms, values).map { terms, value in value - zip(terms, parameters).reduce(0) { $0 + $1.0 * $1.1 } } }
        func deviation(_ residuals: [Double]) -> Double { median(residuals.map(abs)) / 0.6744897501960817 }
        func deviance(_ residuals: [Double], _ scale: Double) -> Double {
            residuals.reduce(0) { sum, residual in
                let z = abs(residual / scale)
                return sum + (z <= limit ? z * z / 2 : limit * z - limit * limit / 2)
            }
        }
        guard let first = Self.solve(terms, values, weights: nil) else { return nil }
        var parameters = first.parameters, left = residuals(parameters), scale = deviation(left), last = deviance(left, scale)
        for _ in 1..<50 where scale > 0 {
            let weights = left.map { residual in min(1, limit / max(abs(residual / scale), 1e-300)) }
            guard let next = Self.solve(terms, values, weights: weights) else { return nil }
            parameters = next.parameters
            left = residuals(parameters)
            scale = deviation(left)
            let now = deviance(left, scale)
            defer { last = now }
            if abs(now - last) <= 1e-8 { break }
        }
        guard scale.isFinite else { return nil }
        (self.parameters, self.scale) = (parameters, scale)
        guard scale > 0 else {
            covariance = first.inverse.map { $0.map { _ in 0 } }
            return
        }
        let n = Double(count), relative = left.map { $0 / scale }
        let inside = Double(relative.count { abs($0) <= limit }) / n, sum = relative.reduce(0) { $0 + pow(min(max($1, -limit), limit), 2) }
        guard inside > 0 else { return nil }
        let k = 1 + Double(size) / n * (inside - inside * inside) / (inside * inside)
        let factor = k * k * sum / Double(count - size) * scale * scale / (inside * inside)
        covariance = first.inverse.map { $0.map { $0 * factor } }
    }

    /// The solution, and the inverse of the matrix of the normal equations.
    static func solve(_ terms: [[Double]], _ values: [Double], weights: [Double]?) -> (parameters: [Double], inverse: [[Double]])? {
        let size = terms[0].count
        var matrix = [[Double]](repeating: [Double](repeating: 0, count: size), count: size), right = [Double](repeating: 0, count: size)
        for (n, row) in terms.enumerated() {
            let weight = weights?[n] ?? 1
            for i in 0..<size {
                right[i] += weight * row[i] * values[n]
                for j in 0...i { matrix[i][j] += weight * row[i] * row[j] }
            }
        }
        // For the precision not to depend on the units
        let norms = (0..<size).map { matrix[$0][$0].squareRoot() }
        guard norms.allSatisfy({ $0 > 0 && $0.isFinite }) else { return nil }
        var lower = matrix
        for i in 0..<size {
            for j in 0...i {
                var sum = matrix[i][j] / norms[i] / norms[j]
                for k in 0..<j { sum -= lower[i][k] * lower[j][k] }
                if i == j {
                    guard sum > 1e-9 else { return nil }
                    lower[i][i] = sum.squareRoot()
                } else {
                    lower[i][j] = sum / lower[j][j]
                }
            }
        }
        func solution(_ right: [Double]) -> [Double] {
            var x = right
            for i in 0..<size {
                for k in 0..<i { x[i] -= lower[i][k] * x[k] }
                x[i] /= lower[i][i]
            }
            for i in stride(from: size - 1, through: 0, by: -1) {
                for k in stride(from: i + 1, to: size, by: 1) { x[i] -= lower[k][i] * x[k] }
                x[i] /= lower[i][i]
            }
            return x
        }
        let parameters = solution((0..<size).map { right[$0] / norms[$0] }).enumerated().map { $1 / norms[$0] }
        let inverse = (0..<size).map { i in solution((0..<size).map { $0 == i ? 1 : 0 }).enumerated().map { $1 / norms[i] / norms[$0] } }
        return (parameters, inverse)
    }
}
