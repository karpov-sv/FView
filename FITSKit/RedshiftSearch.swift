import Foundation

/// Finds what redshift makes the lines found in a spectrum those that objects of some kind have.
public enum RedshiftSearch {
    public enum Kind: String, CaseIterable, Sendable { case star, galaxy, quasar }

    public struct Match: Sendable, Equatable {
        public let kind: Kind
        /// As observed.
        public let redshift: LineFit.Value
        /// How many of the lines it explains, and of how many: the strongest ones there, up to `most`.
        public let count, total: Int
        /// The logarithm of how much better it explains them than chance.
        public let score: Double
        /// Those of `SpectralLines` with the lines explained.
        public let groups: Set<String>
    }

    /// Of the lines compared. In detailed spectra the weak ones are of anything.
    private static let most = 40
    /// For stars, which have to agree by chance in a range hundreds of times smaller than that of the others.
    private static let preference = 2.0
    /// Redshifts of stars.
    private static let near = -0.004...0.004

    /// A line of an object, with how strong it usually is.
    private struct Line {
        let wavelength, strength: Double
        let isEmission: Bool
        let group: String
        /// Those are never broad.
        var isForbidden = false
    }

    /// A line of the spectrum, by its vacuum wavelength.
    private struct Seen {
        let wavelength, error, width, strength: Double
        let isEmission: Bool
        /// How far from it, in the logarithm of the wavelength, the line of the object may be.
        var spread: Double { (pow(error / wavelength, 2) + pow(0.15 * width / wavelength, 2) + 2.5e-7).squareRoot() }
        var isBroad: Bool { width / wavelength > 0.007 }
    }

    // Wavelengths as in `SpectralLines`, blends at their middle
    private static let balmer: [(Double, Double)] = [(6562.79, 10), (4861.32, 8), (4340.46, 6), (4101.73, 5), (3970.07, 4), (3889.05, 3), (3835.38, 2)]
    private static let calcium: [(Double, Double)] = [(3933.66, 8), (3968.47, 7), (8498.02, 3), (8542.09, 6), (8662.14, 5)]

    private static func lines(_ kind: Kind) -> [Line] {
        func some(_ group: String, _ isEmission: Bool, _ lines: [(Double, Double)], forbidden: Bool = false) -> [Line] {
            lines.map { Line(wavelength: SpectralLines.vacuum($0.0), strength: $0.1, isEmission: isEmission, group: group, isForbidden: forbidden) }
        }
        let recombination: [(Double, Double)] = [(6562.79, 10), (4861.32, 4), (4340.46, 2), (4101.73, 1), (12818.08, 1.5), (10938.09, 1), (18751, 3)]
        let forbidden: [(Double, Double)] = [
            (3727.4, 6), (3868.76, 1), (4363.21, 0.3), (4958.91, 2.5), (5006.84, 7), (6300.30, 0.6), (6548.05, 1.5), (6583.45, 4), (6716.44, 2), (6730.82, 1.6),
            (7135.79, 0.4), (9068.6, 0.8), (9530.6, 2),
        ]
        switch kind {
        case .star:
            return some("H", false, balmer) + some("Metals", false, calcium + [(5172.7, 4), (5183.6, 3), (4226.73, 2), (5892.9, 4), (7773.4, 1), (4481.2, 2), (5018.44, 1), (5169.03, 1.5), (6347.11, 1.5), (6371.37, 1)])
                + some("He", false, [(4026.19, 1), (4471.48, 1.5), (4685.68, 1), (5875.62, 1.5), (6678.15, 1)]) + some("H", true, balmer.map { ($0.0, $0.1 / 3) }) + some("Metals", true, [(3933.66, 1.5), (3968.47, 1.5)])
        case .galaxy:
            return some("H", true, recombination + [(1215.67, 2)]) + some("Nebular", true, forbidden, forbidden: true) + some("He", true, [(5875.62, 0.6)])
                + some("Metals", false, calcium + [(5175.4, 5), (5892.9, 4), (5268, 2)]) + some("H", false, balmer.dropFirst().map { ($0.0, $0.1 / 2) })
        case .quasar:
            return some("H", true, [(1215.67, 10)] + recombination.map { ($0.0, $0.1 * 0.8) }) + some("Nebular", true, forbidden.map { ($0.0, $0.1 / 3) }, forbidden: true)
                + some("Metals", true, [(1240.8, 2), (1397.8, 2), (1549.05, 7), (2798.5, 6)]) + some("Nebular", true, [(1908.2, 4)]) + some("He", true, [(1640.42, 0.7), (5875.62, 0.6)])
                + some("Metals", false, [(1549.05, 1), (2798.5, 1)])
        }
    }

    /// The best first.
    /// - Parameter range: Of the spectrum.
    public static func matches(_ fits: [LineFit], range: ClosedRange<Double>, unit: String, isVacuum: Bool, limit: Int = 5) -> [Match] {
        guard let scale = SpectralLines.units[unit] else { return [] }
        func vacuum(_ x: Double) -> Double { isVacuum ? x / scale : SpectralLines.vacuum(x / scale) }
        let seen = fits.compactMap { fit -> Seen? in
            guard fit.center.value > 0, fit.flux.error > 0, fit.flux.value != 0, fit.center.error.isFinite else { return nil }
            let line = Seen(wavelength: vacuum(fit.center.value), error: fit.center.error / scale, width: fit.fwhm.value / scale, strength: abs(fit.flux.value / fit.flux.error), isEmission: fit.amplitude.value > 0)
            // What is left of the brightest line of the sky
            return line.isEmission && !line.isBroad && abs(line.wavelength - SpectralLines.vacuum(5577.34)) < 5 ? nil : line
        }.sorted { $0.strength > $1.strength }
        guard !seen.isEmpty, range.lowerBound > 0 else { return [] }
        let ends = vacuum(range.lowerBound)...vacuum(range.upperBound)
        let bands = SpectralLines.all.flatMap(\.bands).map { SpectralLines.vacuum($0.range.lowerBound)...SpectralLines.vacuum($0.range.upperBound) }

        var found: [Match] = []
        for kind in Kind.allCases {
            let lines = lines(kind), limits = kind == .star ? near : kind == .galaxy ? -0.002...7.0 : 0.0...7.5
            var tried = Set<Int>()
            for start in seen.prefix(15) {
                for line in lines where line.isEmission == start.isEmission {
                    var shift = start.wavelength / line.wavelength, best: Match?
                    // Those closer than this are the same
                    guard limits.contains(shift - 1), tried.insert(Int((log(shift) * 3000).rounded())).inserted else { continue }
                    for _ in 0..<3 {
                        guard let match = score(seen, lines, kind, shift: shift, ends: ends, bands: bands), limits.contains(match.redshift.value) else { break }
                        if match.score > best?.score ?? -.infinity { best = match }
                        shift = 1 + match.redshift.value
                    }
                    if let best, best.score > (kind == .star ? preference : 0) { found.append(best) }
                }
            }
        }
        var result: [Match] = []
        let best = found.map(\.score).max() ?? 0
        // Those much worse are of no interest
        for match in found.sorted(by: { $0.score > $1.score }) where result.count < limit && match.score > best - 5 {
            if result.allSatisfy({ abs(log((1 + $0.redshift.value) / (1 + match.redshift.value))) > 0.003 }) { result.append(match) }
        }
        return result
    }

    private static func score(_ seen: [Seen], _ lines: [Line], _ kind: Kind, shift: Double, ends: ClosedRange<Double>, bands: [ClosedRange<Double>]) -> Match? {
        let there = lines.filter { ends.contains($0.wavelength * shift) }
        guard !there.isEmpty else { return nil }
        // Of all of them, for one line alone to be more likely a strong one
        let total = lines.reduce(0) { $0 + $1.strength.squareRoot() }, known = lines.map(\.wavelength)
        // Nothing is known of lines out of there
        let low = max(ends.lowerBound, known.min()! * shift * 0.99), high = min(ends.upperBound, known.max()! * shift * 1.01), span = log(high / low)
        var sum = kind == .star ? preference : 0.0, matched: [(seen: Seen, line: Int)] = [], chances: [(weight: Double, value: Double)] = []
        let compared = seen.filter { $0.wavelength >= low && $0.wavelength <= high }.prefix(most)
        for one in compared {
            var chance = 0.0, closest: (line: Int, chance: Double)?
            for (i, line) in there.enumerated() where line.isEmission == one.isEmission {
                let away = log(one.wavelength / (line.wavelength * shift)) / one.spread
                guard abs(away) < 4 else { continue }
                var its = line.strength.squareRoot() / total * exp(-away * away / 2) / (one.spread * (2 * Double.pi).squareRoot())
                if one.isBroad, line.isForbidden || kind == .galaxy && line.isEmission { its /= 20 }
                // And those of quasars are, with a narrow part at most
                if !one.isBroad, kind == .quasar, line.isEmission, !line.isForbidden { its /= 4 }
                chance += its
                if abs(away) < 3, its > closest?.chance ?? 0 { closest = (i, its) }
            }
            // Those hardly seen tell less
            chances.append((min(one.strength / 20, 1).squareRoot(), chance * span))
            if let closest { matched.append((one, closest.line)) }
        }
        guard !matched.isEmpty else { return nil }
        // Any line may be of something else, and in detailed spectra most of them are: as many as suits the rest best, though that is less likely
        var most = -Double.infinity
        for other in [0.3, 0.45, 0.6, 0.75, 0.85, 0.92, 0.96] {
            var its = log((1 - other) / 0.7)
            for (weight, value) in chances { its += weight * log(other + (1 - other) * value) }
            most = max(most, its)
        }
        sum += most

        // Lines that should have been seen, by the strongest of those that are
        for isEmission in [true, false] {
            guard let reference = matched.filter({ $0.seen.isEmission == isEmission }).max(by: { $0.seen.strength < $1.seen.strength }) else { continue }
            let scale = reference.seen.strength / there[reference.line].strength
            for (i, line) in there.enumerated() where line.isEmission == isEmission && !matched.contains(where: { $0.line == i }) {
                let place = line.wavelength * shift
                if bands.contains(where: { $0.contains(place) }) || seen.contains(where: { abs($0.wavelength - place) < $0.width }) { continue }
                sum -= min(log(1 + scale * line.strength / 15), 3) * line.strength / 10
            }
        }
        let values = matched.map { one, line -> LineFit.Value in
            let ratio = one.wavelength / there[line].wavelength
            // Broad lines are often moved by themselves
            return LineFit.Value(value: ratio - 1, error: ratio * (pow(one.error / one.wavelength, 2) + pow((one.isBroad ? 0.15 : 0.03) * one.width / one.wavelength, 2)).squareRoot())
        }
        // Some are there by chance, or are of the gas on the way
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        let middle = median(values.map(\.value)), scatter = median(values.map { abs($0.value - middle) })
        let agreed = values.count < 5 ? values : values.filter { abs($0.value - middle) <= 4 * max(scatter, $0.error) }
        let redshift = LineFit.Value.mean(agreed) ?? agreed[0]
        // A star with few of its lines seen may be more like a galaxy
        let isStar = kind == .galaxy && near.contains(redshift.value) && matched.allSatisfy { !$0.seen.isEmission }
        return Match(kind: isStar ? .star : kind, redshift: redshift, count: matched.count, total: compared.count, score: sum, groups: Set(matched.map { there[$0.line].group }))
    }
}

extension Plot {
    /// The redshifts that may explain the lines, the best first. None if the axis is not of wavelength.
    public func redshifts(of fits: [LineFit]) -> [RedshiftSearch.Match] {
        let xs = series.flatMap(\.x).filter(\.isFinite)
        guard let unit = wavelengthUnit, let low = xs.min(), let high = xs.max(), low < high else { return [] }
        return RedshiftSearch.matches(fits, range: low...high, unit: unit, isVacuum: isVacuum)
    }
}
