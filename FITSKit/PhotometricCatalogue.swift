import Foundation

/// Bands of the usual photometric systems.
public enum PhotometricBand: String, CaseIterable, Identifiable, Sendable {
    // Johnson-Cousins
    case U, B, V, R, I
    // Pan-STARRS, besides the first one, which is of SDSS
    case u, g, r, i, z, y
    // Gaia
    case G, BP, RP
    // 2MASS
    case J, H, Ks

    public var id: String { rawValue }

    public var system: String {
        switch self {
        case .U, .B, .V, .R, .I: "Johnson–Cousins"
        case .u: "SDSS"
        case .g, .r, .i, .z, .y: "Pan-STARRS"
        case .G, .BP, .RP: "Gaia"
        case .J, .H, .Ks: "2MASS"
        }
    }

    public var isVega: Bool { ![.u, .g, .r, .i, .z, .y].contains(self) }

    /// The bands whose difference is the colour to be used with it.
    public var colour: (PhotometricBand, PhotometricBand) {
        switch self {
        case .U, .B, .V, .R, .I: (.B, .V)
        case .u, .g, .r, .i: (.g, .r)
        case .z, .y: (.r, .i)
        case .G, .BP, .RP: (.BP, .RP)
        case .J, .H, .Ks: (.J, .Ks)
        }
    }

    public var colourName: String { "\(colour.0.rawValue) − \(colour.1.rawValue)" }

    /// By the name of a filter in a header. Nil if it is not a known one.
    public init?(filter name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        if let band = PhotometricBand(rawValue: name) { self = band; return }
        switch name {
        case "Rc": self = .R
        case "Ic", "I'": self = .I
        case "K": self = .Ks
        default:
            let plain = name.hasSuffix("'") ? String(name.dropLast()) : name
            for band in [PhotometricBand.u, .g, .r, .i, .z, .y] {
                let b = band.rawValue, large = b.uppercased()
                let known = [b, "sdss" + b, "SDSS " + b, "SDSS-" + b, "Sloan-" + b, "sloan" + b, "Sloan " + b, "S" + b, "S" + large, "s" + large, large + "_Sloan", "ZTF_" + b]
                if known.contains(plain) { self = band; return }
            }
            return nil
        }
    }

    /// What the header says of the filter, and nil if it says nothing.
    public static func filter(in header: FITSHeader, primary: FITSHeader?) -> String? {
        for header in [header, primary].compactMap({ $0 }) {
            for key in ["FILTER", "FILTERS", "CAMFILT"] {
                if let name = header.string(key) { return name }
            }
        }
        return nil
    }
}

/// Stars with their magnitudes in some of the bands. Not a number where unknown.
public struct ReferenceStars: Sendable {
    public struct Magnitudes: Sendable {
        public var values, errors: [Double]
    }
    public var ra, dec: [Double]
    public var bands: [PhotometricBand: Magnitudes] = [:]
    public var count: Int { ra.count }
}

/// Catalogues to calibrate by.
public enum PhotometricCatalogue: String, CaseIterable, Identifiable, Sendable {
    case synthetic, panstarrs, skymapper, sdss, gaia, twomass

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .synthetic: "Gaia DR3 synthetic"
        case .panstarrs: "Pan-STARRS DR1"
        case .skymapper: "SkyMapper DR4"
        case .sdss: "SDSS DR16"
        case .gaia: "Gaia DR3"
        case .twomass: "2MASS"
        }
    }

    /// Those that it has, or that can be found from what it has.
    public var bands: [PhotometricBand] {
        switch self {
        case .synthetic: [.U, .B, .V, .R, .I, .u, .g, .r, .i, .z, .y]
        case .panstarrs, .skymapper: [.B, .V, .R, .I, .g, .r, .i, .z, .y]
        case .sdss: [.u, .g, .r, .i, .z]
        case .gaia: [.G, .BP, .RP]
        case .twomass: [.J, .H, .Ks]
        }
    }

    /// Those to use for a band at a declination: the next ones are for where the first one has no stars.
    public static func choices(for band: PhotometricBand, dec: Double) -> [PhotometricCatalogue] {
        switch band {
        case .U, .B, .V, .R, .I: [.synthetic]
        case .u: [.sdss, .synthetic]
        case .g, .r, .i, .z, .y: dec < -30 ? [.skymapper] : [.panstarrs]
        case .G, .BP, .RP: [.gaia]
        case .J, .H, .Ks: [.twomass]
        }
    }

    // MARK: Asking for it

    private var vizier: (id: String, ra: String, dec: String, limit: String) {
        switch self {
        case .synthetic: ("I/360/syntphot", "RA_ICRS", "DE_ICRS", "rmag")
        case .panstarrs: ("II/349/ps1", "RAJ2000", "DEJ2000", "rmag")
        case .skymapper: ("II/379/smssdr4", "RAICRS", "DEICRS", "rPSF")
        case .sdss: ("V/154/sdss16", "RA_ICRS", "DE_ICRS", "rmag")
        // At the epoch of 2016, which is closer to that of most images
        case .gaia: ("I/355/gaiadr3", "RA_ICRS", "DE_ICRS", "Gmag")
        case .twomass: ("II/246/out", "RAJ2000", "DEJ2000", "Jmag")
        }
    }

    /// Of the magnitudes as they are there, by the names used here, and of their errors or else of the fluxes.
    private var columns: [(name: String, magnitude: String, error: String?, flux: String?)] {
        switch self {
        case .synthetic: ["U", "B", "V", "R", "I", "u", "g", "r", "i", "z", "y"].map { ($0, $0 + "mag", nil, "F" + $0) }
        case .panstarrs: ["g", "r", "i", "z", "y"].map { ($0, $0 + "mag", "e_" + $0 + "mag", nil) }
        case .skymapper: ["g", "r", "i", "z"].map { ($0, $0 + "PSF", "e_" + $0 + "PSF", nil) }
        case .sdss: ["u", "g", "r", "i", "z"].map { ($0, $0 + "mag", "e_" + $0 + "mag", nil) }
        case .gaia: ["G", "BP", "RP"].map { ($0, $0 + "mag", nil, "F" + $0) }
        case .twomass: [("J", "Jmag", "e_Jmag", nil), ("H", "Hmag", "e_Hmag", nil), ("Ks", "Kmag", "e_Kmag", nil)]
        }
    }

    /// - Parameters:
    ///   - depth: The faintest magnitude, about in the middle of the optical range.
    ///   - limit: The most stars. The brightest ones are given then.
    public func query(_ region: SkyRegion, depth: Double, limit: Int) throws -> VizieR.Query {
        let its = vizier
        var names = [its.ra, its.dec]
        for column in columns { names += [column.magnitude] + (column.error.map { [$0] } ?? []) + (column.flux.map { [$0, "e_" + $0] } ?? []) }
        // Not the galaxies, which it tells from the stars
        let conditions = "\(its.limit)<\(depth)" + (self == .sdss ? ", class=6" : "")
        return try VizieR.Query(catalogue: its.id, region: region, constraints: conditions, limit: limit, columns: names, order: its.limit, title: name)
    }

    /// Another service that has the same, for when VizieR does not: a query in ADQL. Nil if there is none for such a region.
    public func fallback(_ region: SkyRegion, depth: Double) -> (service: String, query: String)? {
        let circle = String(format: "CIRCLE('ICRS', %.6f, %.6f, %.6f)", region.ra, region.dec, region.radius)
        switch self {
        case .panstarrs where region.radius <= 0.25:
            // Names there are in any case, and so are they given back
            let names = ["g", "r", "i", "z", "y"].map { "\($0)MeanPSFMag, \($0)MeanPSFMagErr" }.joined(separator: ", ")
            return ("https://mast.stsci.edu/vo-tap/api/v0.1/ps1dr2", """
                SELECT raMean, decMean, \(names) FROM dbo.MeanObjectView
                WHERE 1 = CONTAINS(POINT('ICRS', raMean, decMean), \(circle)) AND nDetections >= 3 AND rMeanPSFMag > 0 AND rMeanPSFMag < \(depth)
                """)
        case .synthetic:
            let names = Self.archived.map { "s.\($0.1)_mag, s.\($0.1)_flux, s.\($0.1)_flux_error" }.joined(separator: ", ")
            return ("https://gea.esac.esa.int/tap-server/tap", """
                SELECT g.ra, g.dec, \(names) FROM gaiadr3.gaia_source AS g JOIN gaiadr3.synthetic_photometry_gspc AS s ON g.source_id = s.source_id
                WHERE 1 = CONTAINS(POINT('ICRS', g.ra, g.dec), \(circle)) AND s.r_sdss_mag < \(depth)
                """)
        default: return nil
        }
    }

    /// Names in the archive of ESA.
    private static let archived = [("U", "u_jkc"), ("B", "b_jkc"), ("V", "v_jkc"), ("R", "r_jkc"), ("I", "i_jkc"),
                                   ("u", "u_sdss"), ("g", "g_sdss"), ("r", "r_sdss"), ("i", "i_sdss"), ("z", "z_sdss"), ("y", "y_ps1")]

    // MARK: Reading

    /// The stars of an answer, with the magnitudes in the common systems.
    /// - Parameter isFallback: Whether it is that of the other service.
    public func stars(in file: FITSFile, isFallback: Bool = false) throws -> ReferenceStars {
        guard let hdu = file.hdus.last, case .table(_, let table) = hdu.content else { throw VizieR.Failure("There is no table in the answer") }
        func read(_ name: String) throws -> [Double]? {
            // The case matters: there are both U and u
            guard let column = table.first(where: { $0.name == name }) ?? (isFallback ? table.first { $0.name.lowercased() == name.lowercased() } : nil) else { return nil }
            return try file.readValues(column, of: hdu)
        }
        let its = vizier, isArchive = isFallback && self == .synthetic
        guard let ra = try read(isArchive ? "ra" : isFallback ? "raMean" : its.ra), let dec = try read(isArchive ? "dec" : isFallback ? "decMean" : its.dec) else {
            throw VizieR.Failure("There are no positions in the answer")
        }
        let names = !isFallback ? columns : isArchive ? Self.archived.map { ($0.0, $0.1 + "_mag", nil, $0.1 + "_flux") }
            : ["g", "r", "i", "z", "y"].map { ($0, $0 + "MeanPSFMag", $0 + "MeanPSFMagErr", nil) }
        var found: [String: ReferenceStars.Magnitudes] = [:]
        for column in names {
            guard var values = try read(column.magnitude) else { continue }
            var errors = try column.error.flatMap(read)
            if let flux = column.flux, let fluxes = try read(flux), let deviations = try read(isArchive ? flux + "_error" : "e_" + flux) {
                errors = zip(fluxes, deviations).map { $0 > 0 ? 2.5 / log(10) * $1 / $0 : .nan }
            }
            // Where there is none, MAST has -999
            for i in values.indices where values[i] < -90 { values[i] = .nan }
            found[column.name] = .init(values: values, errors: errors ?? [Double](repeating: .nan, count: values.count))
        }
        guard !found.isEmpty else { throw VizieR.Failure("There are no magnitudes in the answer") }
        var stars = ReferenceStars(ra: ra, dec: dec)
        stars.bands = converted(found)
        return stars
    }

    /// Those of Sloan are brought to Pan-STARRS, besides u.
    func converted(_ found: [String: ReferenceStars.Magnitudes]) -> [PhotometricBand: ReferenceStars.Magnitudes] {
        var result: [PhotometricBand: ReferenceStars.Magnitudes] = [:]
        for (name, magnitudes) in found { if let band = PhotometricBand(rawValue: name) { result[band] = magnitudes } }
        /// The band with polynomials of g - r and r - i added, the highest power first.
        func add(_ band: PhotometricBand, from name: String, _ first: [Double], _ second: [Double] = []) {
            guard let base = found[name], let g = found["g"]?.values, let r = found["r"]?.values, second.isEmpty || found["i"] != nil else { return }
            let i = found["i"]?.values ?? []
            func value(_ polynomial: [Double], _ x: Double) -> Double { polynomial.reduce(0) { $0 * x + $1 } }
            let values = base.values.indices.map { n in base.values[n] + value(first, g[n] - r[n]) + (second.isEmpty ? 0 : value(second, r[n] - i[n])) }
            result[band] = .init(values: values, errors: base.errors)
        }
        // The fits are those of STDPipe: to the standards of Landolt and Stetson as given by Pancino et al. (2022), 2022A&A...664A.109P
        switch self {
        case .synthetic:
            add(.g, from: "g", [-0.030414391501015867, -0.09960002492299584, -0.002910024005294562])
            add(.r, from: "r", [-0.009566553708653305, 0.014924591443344211, -0.003928147919030857])
            add(.i, from: "i", [-0.010802807724098494, 0.01124900218746879, 0.01274293783734852])
            add(.z, from: "z", [-0.0031896767661109523, 0.06537983414287968, 0.007695587806229381])
        case .panstarrs:
            add(.B, from: "g", [0.10339527794499666, -0.492149523946056, 1.2093816061394638, 0.061925048331498395], [-0.2571974580267897, 0.9211495207523038, -0.8243222108864755, 0.0619250483314976])
            add(.V, from: "g", [-0.011452922062676726, -9.949308251868327e-05, -0.4650511584366353, -0.007076854914511554], [0.012749150754020416, 0.057554580469724864, -0.09019328095355343, -0.007076854914511329])
            add(.R, from: "r", [0.004905242602502597, -0.046545625824660514, 0.07830702317352654, -0.08438139204305026], [-0.07782426914647306, 0.14090289318728444, -0.3634922073369279, -0.08438139204305031])
            add(.I, from: "i", [-0.02239162647929074, 0.04401240100377888, -0.038500349283596795, -0.19509051168348646], [0.014586929059030904, -0.025228407778416825, -0.21476143248697746, -0.19509051168348637])
        case .skymapper:
            add(.g, from: "g", [-0.07715320986152466, 0.2694597282089696, 0.04069379065128178, 0.01396290714542747], [0.026097008342026252, -0.14040957287568073, 0.133647539780504, 0.013962907145427432])
            add(.r, from: "r", [0.08779280979185472, -0.23257704629617004, 0.1890698144343673, -0.008125550119663026], [-0.06273832689338121, 0.21909317812693613, -0.23340488268623696, -0.00812555011966309])
            add(.i, from: "i", [0.03553380678975111, -0.021174189684500792, -0.028159666883815007, 0.0009748746568893062], [0.00911922467970264, -0.0362286983251751, 0.1403094994141109, 0.0009748746568892609])
            add(.z, from: "z", [0.08071260245520126, -0.051693023216670575, -0.0739439627982131, -0.0020460270205769223], [0.09720715174271254, -0.32063637962189184, 0.37918283208242526, -0.0020460270205769305])
            add(.y, from: "z", [0.038781034592287725, -0.11040188064275973, 0.08235396198116865, 0.006980454415779221], [-0.0649739656901001, 0.205320995228645, -0.28233276303592, 0.006980454415779424])
            add(.B, from: "g", [-0.22773918482205113, 0.1818124624962873, 1.0021365492384895, 0.10762635377473588], [-0.004034933919297649, 0.08214592357213418, -0.07535454054888649, 0.10762635377473558])
            add(.V, from: "g", [-0.02545732895304914, 0.03256423830249228, -0.33074199873567045, -0.002938730214382037], [-0.007342074336918033, 0.08255055271047995, -0.14349325478829064, -0.0029387302143822])
            add(.R, from: "r", [0.07296699439306827, -0.1943702618426095, 0.15375263988851387, -0.08547735652048871], [-0.07378125129406726, 0.18462924970775316, -0.40720945890364135, -0.08547735652048903])
            add(.I, from: "i", [-0.00925391710305653, 0.046223960182760516, -0.06889215990613289, -0.19321699685334734], [0.01197866152020802, -0.044370062623186206, -0.05231484699406009, -0.19321699685334745])
        case .sdss:
            // To the AB system: https://www.sdss4.org/dr16/algorithms/fluxcal/#SDSStoAB
            if var u = result[.u] {
                u.values = u.values.map { $0 - 0.04 }
                result[.u] = u
            }
            // The others as those above, which are of the same system: the fits have the shift to AB in them
            let same = PhotometricCatalogue.synthetic.converted(found)
            for band in [PhotometricBand.g, .r, .i, .z] { result[band] = same[band] }
        case .gaia, .twomass: break
        }
        return result
    }

    /// The columns of any table to calibrate by: the magnitude, its error and the two for the colour. By their names, as far as these tell.
    public static func columns(for band: PhotometricBand?, in columns: [FITSColumn]) -> (magnitude: Int?, error: Int?, first: Int?, second: Int?) {
        func index(_ name: String) -> Int? {
            if let i = columns.firstIndex(where: { $0.name == name && $0.isScalarNumber }) { return i }
            // With U and u there, the wrong one would be taken
            let same = columns.indices.filter { columns[$0].name.lowercased() == name.lowercased() && columns[$0].isScalarNumber }
            return same.count == 1 ? same[0] : nil
        }
        func magnitude(_ band: PhotometricBand) -> Int? {
            let b = band.rawValue
            var names = [b + "mag", b + "_mag", "mag_" + b, "mag" + b, b + "PSF", b + "MeanPSFMag", b + "ap3", "phot_\(b)_mean_mag", b]
            if band == .Ks { names += ["Kmag", "K"] }
            // A name in the other case would be of another band
            return names.lazy.compactMap(index).first { b.count > 1 || columns[$0].name.contains(b) || columns[$0].name.hasPrefix("phot_") }
        }
        guard let band, let found = magnitude(band) else { return (nil, nil, nil, nil) }
        let name = columns[found].name, colour = band.colour
        let error = ["e_" + name, "err_" + name, name + "_error", name + "_err", name + "err", name + "Err", "d" + name].lazy.compactMap(index).first
        let first = magnitude(colour.0), second = magnitude(colour.1)
        return (found, error, second == nil ? nil : first, first == nil ? nil : second)
    }
}

extension FITSColumn {
    /// Whether it has one number in a cell.
    public var isScalarNumber: Bool { isNumeric && !isVariableLength && repeatCount == 1 }
}
