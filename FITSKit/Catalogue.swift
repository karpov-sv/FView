import Foundation

/// What the positions of a catalogue are.
public enum PositionKind: String, CaseIterable, Sendable {
    /// Longitudes and latitudes of the same system as in the image.
    case sky
    /// Pixels with the centre of the first one at 1, as FITS has it, or at 0.
    case pixels, pixelsFromZero

    /// Usual names of the columns with such positions, the better ones first.
    func pairs(isEquatorial: Bool) -> [(String, String)] {
        switch self {
        case .sky where isEquatorial:
            // Those of ICRS are for the epoch of the catalogue, and the ones computed by VizieR for 2000, when what moves was further away
            return [("RA", "DEC"), ("RA_ICRS", "DE_ICRS"), ("RA_ICRS", "DEC_ICRS"), ("RAJ2000", "DEJ2000"), ("RAJ2000", "DECJ2000"),
                     ("RA_J2000", "DEC_J2000"), ("ALPHAWIN_J2000", "DELTAWIN_J2000"), ("ALPHA_J2000", "DELTA_J2000"),
                     ("ALPHAPSF_J2000", "DELTAPSF_J2000"), ("ALPHAPEAK_J2000", "DELTAPEAK_J2000"), ("ALPHAWIN_SKY", "DELTAWIN_SKY"),
                     ("ALPHA_SKY", "DELTA_SKY"), ("XWIN_WORLD", "YWIN_WORLD"), ("X_WORLD", "Y_WORLD"), ("RADEG", "DEDEG"), ("RADEG", "DECDEG"),
                     ("RA_DEG", "DEC_DEG"), ("RAMEAN", "DECMEAN"), ("RASTACK", "DECSTACK"), ("S_RA", "S_DEC"), ("RA_OBJ", "DEC_OBJ"),
                     ("ALPHA", "DELTA"), ("RA_TARG", "DEC_TARG"), ("INDEX_RA", "INDEX_DEC"), ("FIELD_RA", "FIELD_DEC"),
                     ("RA.ICRS", "DE.ICRS"), ("RA_HMS", "DEC_DMS"), ("RAHMS", "DECDMS"), ("RA_STR", "DEC_STR"), ("RASTR", "DECSTR")]
        case .sky:
            return [("GLON", "GLAT"), ("ELON", "ELAT"), ("L", "B")]
        case .pixels:
            return [("XWIN_IMAGE", "YWIN_IMAGE"), ("X_IMAGE", "Y_IMAGE"), ("X_IMAGE_DBL", "Y_IMAGE_DBL"), ("XPSF_IMAGE", "YPSF_IMAGE"),
                     ("XPEAK_IMAGE", "YPEAK_IMAGE"), ("FIELD_X", "FIELD_Y"), ("X", "Y")]
        case .pixelsFromZero:
            // Of photutils
            return [("XCENTROID", "YCENTROID"), ("X_CENTROID", "Y_CENTROID"), ("XCENTER", "YCENTER"), ("X_FIT", "Y_FIT"), ("X", "Y")]
        }
    }

    /// VizieR has an underscore before those it has computed.
    private static func plain(_ name: String) -> Substring { name.uppercased().drop { $0 == "_" } }

    /// Those that tell something of an object besides where it is: neither coordinates nor errors, unless there is nothing else.
    public static func descriptive(_ columns: [FITSColumn]) -> [FITSColumn] {
        let places = Set([true, false].flatMap { PositionKind.sky.pairs(isEquatorial: $0) }.flatMap { [$0.0, $0.1] })
        let scalar = columns.filter(\.isScalar)
        let best = scalar.filter { column in
            let name = plain(column.name)
            return !places.contains(String(name)) && !name.hasPrefix("E_") && !name.contains("ERR")
        }
        return best.isEmpty ? scalar : best
    }

    /// The columns with such positions, by their names: indices of them.
    public func columns(in columns: [FITSColumn], isEquatorial: Bool = true) -> (x: Int, y: Int)? {
        let pairs = pairs(isEquatorial: isEquatorial)
        let names = columns.map { Self.plain($0.name) }
        // Text is taken only for angles, and if there are no numbers
        for isText in self == .sky ? [false, true] : [false] {
            for pair in pairs {
                if let x = names.firstIndex(of: pair.0[...]), let y = names.firstIndex(of: pair.1[...]),
                   columns[x].isText || columns[y].isText ? isText : !isText { return (x, y) }
            }
        }
        return nil
    }
}

/// The positions of a catalogue that are in an image.
public struct CatalogueMarks: Sendable {
    /// Tells one set from another.
    public let id = UUID()
    /// In pixels from the corner of the image.
    public private(set) var points: [SIMD2<Float>] = []
    /// Rows of the table, from 0.
    public private(set) var rows: [Int] = []

    /// - Parameters:
    ///   - units: Those of the columns. Degrees unless these say otherwise.
    ///   - passing: Whether to take each row, or nil for all of them.
    ///   - sky: Coordinates of the image, needed for the positions on the sky only.
    public init(x: [Double], y: [Double], units: (x: String?, y: String?) = (nil, nil), kind: PositionKind, passing: [Bool]? = nil,
                sky: SkyCoordinates?, width: Int, height: Int) {
        let scale = (x: Self.degrees(units.x), y: Self.degrees(units.y)), first = kind == .pixelsFromZero ? 0.0 : 1.0
        for i in 0..<min(x.count, y.count) where passing?[i] ?? true {
            guard x[i].isFinite, y[i].isFinite else { continue }
            var at = (x: x[i] - first + 0.5, y: y[i] - first + 0.5)
            if kind == .sky {
                guard let pixel = sky?.pixel(longitude: x[i] * scale.x, latitude: y[i] * scale.y, width: width, height: height) else { continue }
                at = (pixel.x - 0.5, pixel.y - 0.5)
            }
            guard at.x >= 0, at.y >= 0, at.x <= Double(width), at.y <= Double(height) else { continue }
            points.append([Float(at.x), Float(at.y)])
            rows.append(i)
        }
    }

    /// In a unit of angles.
    public static func degrees(_ unit: String?) -> Double {
        let unit = unit?.lowercased() ?? ""
        return unit.hasPrefix("rad") ? 180 / .pi : unit.hasPrefix("h") ? 15 : unit.hasPrefix("arcsec") ? 1 / 3600 : unit.hasPrefix("arcmin") ? 1 / 60 : 1
    }

    /// Those of the given rows.
    public func indices(of selected: IndexSet) -> [Int] {
        selected.isEmpty ? [] : rows.indices.filter { selected.contains(rows[$0]) }
    }

    /// The closest one, if there is any near enough.
    public func nearest(to point: CGPoint, within reach: Double) -> Int? {
        let at = SIMD2(Float(point.x), Float(point.y))
        var best: Int?, least = Float(reach * reach)
        for (i, point) in points.enumerated() {
            let d = point - at, square = d.x * d.x + d.y * d.y
            if square <= least { (best, least) = (i, square) }
        }
        return best
    }
}
