/// Lines to mark on spectra, by the kind of object that has them.
public struct SpectralLines: Sendable {
    public let name: String
    /// Wavelengths in Angstroms: in air, or in vacuum below 2000.
    let lines: [(label: String, wavelength: Double)]
    /// Absorption of the atmosphere, in the same wavelengths.
    let bands: [(label: String, range: ClosedRange<Double>)]

    /// Those of the sky, and of lamps, do not move with the object.
    public let isSky: Bool

    public init(name: String, isSky: Bool = false, lines: [(label: String, wavelength: Double)], bands: [(label: String, range: ClosedRange<Double>)] = []) {
        self.name = name
        self.isSky = isSky
        self.lines = lines
        self.bands = bands
    }

    /// In km/s.
    public static let lightSpeed = 299_792.458

    /// Units of wavelength, for one Angstrom.
    static let units = ["Å": 1, "nm": 0.1, "µm": 1e-4, "m": 1e-10]

    /// The lines in a given unit, at a redshift. Nil if the unit is not one of wavelength.
    public func positions(unit: String, isVacuum: Bool, redshift: Double) -> [(label: String, position: Double)]? {
        guard let scale = Self.units[unit] else { return nil }
        return lines.map { ($0.label, place($0.wavelength, isVacuum: isVacuum, redshift: redshift) * scale) }
    }

    /// The same for the bands.
    public func ranges(unit: String, isVacuum: Bool, redshift: Double) -> [(label: String, range: ClosedRange<Double>)]? {
        guard let scale = Self.units[unit] else { return nil }
        func place(_ wavelength: Double) -> Double { self.place(wavelength, isVacuum: isVacuum, redshift: redshift) * scale }
        return bands.map { ($0.label, place($0.range.lowerBound)...place($0.range.upperBound)) }
    }

    private func place(_ wavelength: Double, isVacuum: Bool, redshift: Double) -> Double {
        guard !isSky, redshift != 0 else { return isVacuum ? Self.vacuum(wavelength) : wavelength }
        // Light is redshifted in vacuum, wherever it is measured then
        let position = Self.vacuum(wavelength) * (1 + redshift)
        return isVacuum ? position : Self.air(position)
    }

    /// One of them.
    public struct Line: Hashable, Sendable {
        public let group, label: String
        /// As in the list.
        public let wavelength: Double
        /// Whether it stays where it is, whatever the redshift.
        public let isSky: Bool

        /// Where it is at rest.
        public func position(unit: String, isVacuum: Bool) -> Double? { SpectralLines.units[unit].map { (isVacuum ? SpectralLines.vacuum(wavelength) : wavelength) * $0 } }

        /// What brings it to a position measured.
        public func redshift(at position: LineFit.Value, unit: String, isVacuum: Bool) -> LineFit.Value? {
            guard let scale = SpectralLines.units[unit], position.value > 0 else { return nil }
            let measured = position.value / scale, ratio = (isVacuum ? measured : SpectralLines.vacuum(measured)) / SpectralLines.vacuum(wavelength)
            return LineFit.Value(value: ratio - 1, error: ratio * position.error / position.value)
        }
    }

    public var all: [Line] { lines.map { Line(group: name, label: $0.label, wavelength: $0.wavelength, isSky: isSky) } }

    /// What lines fitted together are: for each the closest of those that are in the range when moved by the redshift, but not the same for two of them,
    /// unless they are at the same place, as a narrow one over a broad one.
    /// - Parameter known: What is known already.
    public static func identify(_ fits: [LineFit], known: [Line?], of groups: [SpectralLines], unit: String, isVacuum: Bool, redshift: Double) -> [Line?] {
        let there = groups.flatMap { group in zip(group.all, group.positions(unit: unit, isVacuum: isVacuum, redshift: redshift) ?? []).map { (line: $0, position: $1.position) } }
        var result = known
        let pairs = fits.indices.filter { known[$0] == nil }.flatMap { i in
            there.filter { line in
                // The range of those found by themselves is not chosen
                fits[i].range.contains(line.position) && (fits[i].level == nil || abs(line.position - fits[i].center.value) < fits[i].fwhm.value)
            }.map { (fit: i, line: $0.line, distance: abs($0.position - fits[i].center.value)) }
        }
        for pair in pairs.sorted(by: { $0.distance < $1.distance }) where result[pair.fit] == nil {
            let fit = fits[pair.fit]
            let isFree = fits.indices.allSatisfy { result[$0] != pair.line || abs(fits[$0].center.value - fit.center.value) < max(fits[$0].fwhm.value, fit.fwhm.value) / 4 }
            if isFree { result[pair.fit] = pair.line }
        }
        return result
    }

    /// Morton (2000), as used by VALD.
    static func vacuum(_ air: Double) -> Double {
        guard air >= 2000 else { return air }
        let s = 1e8 / (air * air)
        return air * (1 + 0.00008336624212083 + 0.02408926869968 / (130.1065924522 - s) + 0.0001599740894897 / (38.92568793293 - s))
    }

    static func air(_ vacuum: Double) -> Double {
        guard vacuum >= Self.vacuum(2000) else { return vacuum }
        // The ratio hardly changes on the way
        var air = vacuum
        for _ in 0..<3 { air = vacuum / (Self.vacuum(max(air, 2000)) / max(air, 2000)) }
        return air
    }

    public static let all = [
        SpectralLines(name: "H", lines: [
            ("Lyα", 1215.67), ("H8", 3889.05), ("Hε", 3970.07), ("Hδ", 4101.73), ("Hγ", 4340.46), ("Hβ", 4861.32),
            ("Hα", 6562.79), ("Pa12", 8750.47), ("Pa11", 8862.78), ("Pa10", 9014.91), ("Pa9", 9229.01), ("Paε", 9545.97),
            ("Paδ", 10049.37), ("Paγ", 10938.09), ("Paβ", 12818.08), ("Br12", 16407.2), ("Br11", 16806.5), ("Br10", 17362.1),
            ("Brγ", 21655.3),
        ]),
        SpectralLines(name: "He", lines: [
            ("He II", 1640.42), ("He I", 3888.65), ("He I", 4026.19), ("He II", 4199.83), ("He I", 4471.48),
            ("He II", 4541.59), ("He II", 4685.68), ("He I", 4921.93), ("He I", 5015.68), ("He II", 5411.52),
            ("He I", 5875.62), ("He I", 6678.15), ("He I", 7065.19), ("He I", 7281.35), ("He II", 10123.6),
            ("He I", 10830.3), ("He I", 20581.3),
        ]),
        SpectralLines(name: "Metals", lines: [
            ("N V", 1238.82), ("Si IV", 1393.76), ("C IV", 1548.19), ("Mg II", 2795.53), ("Ca K", 3933.66),
            ("Ca H", 3968.47), ("Ca I", 4226.73), ("N III", 4640.64), ("C III", 4647.42), ("Mg b", 5167.32),
            ("Mg b", 5172.68), ("Mg b", 5183.60), ("Fe II", 5018.44), ("Fe II", 5169.03), ("C III", 5695.92),
            ("C IV", 5801.33), ("C IV", 5811.98), ("Na D", 5889.95), ("Na D", 5895.92), ("Si II", 6347.11),
            ("Si II", 6371.37), ("Li I", 6707.8), ("O I", 7771.94), ("O I", 8446.36), ("Ca II", 8498.02), ("Ca II", 8542.09),
            ("Ca II", 8662.14),
        ]),
        SpectralLines(name: "Nebular", lines: [
            ("C III]", 1908.73), ("[O II]", 3726.03), ("[O II]", 3728.82), ("[Ne III]", 3868.76), ("[O III]", 4363.21),
            ("[O III]", 4958.91), ("[O III]", 5006.84), ("[N II]", 5754.59), ("[O I]", 6300.30), ("[O I]", 6363.78),
            ("[N II]", 6548.05), ("[N II]", 6583.45), ("[S II]", 6716.44), ("[S II]", 6730.82), ("[Ar III]", 7135.79),
            ("[S III]", 9068.6), ("[S III]", 9530.6), ("[Fe II]", 12566.8), ("[Fe II]", 16435.5),
        ]),
        SpectralLines(name: "Sky", isSky: true, lines: [
            ("Hg", 4358.34), ("Hg", 5460.74), ("O I", 5577.34), ("Na", 5889.95), ("O I", 6300.30), ("O I", 6363.78),
        ], bands: [
            // Table 1 of Buton et al. (2013), for a resolution of 3 Å
            ("O₂ γ", 6270.2...6331.7), ("O₂ B", 6862.1...6964.6), ("H₂O", 7143.3...7398.2), ("O₂ A", 7585.8...7703.0),
            ("H₂O", 8083.9...8420.8), ("H₂O", 8916.0...9929.8),
        ]),
    ]
}
