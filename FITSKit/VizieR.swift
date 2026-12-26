import Foundation

/// A circle on the sky, in degrees of ICRS.
public struct SkyRegion: Equatable, Sendable {
    public let ra, dec, radius: Double
    public init(ra: Double, dec: Double, radius: Double) { (self.ra, self.dec, self.radius) = (ra, dec, radius) }

    /// Understands 10:00:36.5 +02:12:00, 10 00 36.5 +02 12 00, 10h00m36.5s -02d12m00s and just degrees.
    public static func position(_ text: String) -> (ra: Double, dec: Double)? {
        let parts = text.replacing(",", with: " ").split(whereSeparator: \.isWhitespace).map(String.init)
        // The sign tells where the second one starts, and without it they are of the same length
        let signed = parts.indices.dropFirst().first { "+-−".contains(parts[$0].first!) }
        guard let second = signed ?? (parts.count % 2 == 0 && !parts.isEmpty ? parts.count / 2 : nil),
              let ra = AngleText(parts[..<second].joined(separator: " ")), let dec = AngleText(parts[second...].joined(separator: " ")), dec.unit != .hours else { return nil }
        let isInHours = ra.unit == .hours || ra.unit == .none && ra.isSexagesimal, longitude = ra.value * (isInHours ? 15 : 1)
        guard (0...360).contains(longitude), abs(dec.value) <= 90 else { return nil }
        return (longitude, dec.value)
    }

    public var positionText: String { SkyCoordinates.sexagesimal(ra / 15, digits: 2, wrap: 24) + " " + SkyCoordinates.sexagesimal(dec, digits: 1, sign: true) }
}

extension SkyCoordinates {
    /// The circle around an image. Nil if its coordinates are of another system, or some of it is not on the sky.
    public func region(width: Int, height: Int) -> SkyRegion? {
        let w = Double(width), h = Double(height)
        guard equatorial, !isB1950, let middle = position(x: w / 2 + 0.5, y: h / 2 + 0.5) else { return nil }
        var radius = 0.0
        for i in 0...16 {
            let x = w * Double(i) / 16, y = h * Double(i) / 16
            for (x, y) in [(x, 0), (x, h), (0, y), (w, y)] {
                guard let at = position(x: x + 0.5, y: y + 0.5) else { return nil }
                radius = max(radius, Self.separation(middle, at))
            }
        }
        let ra = middle.longitude.truncatingRemainder(dividingBy: 360)
        return SkyRegion(ra: ra < 0 ? ra + 360 : ra, dec: middle.latitude, radius: radius)
    }
}

/// Catalogues of the VizieR service.
public enum VizieR {
    public struct Catalogue: Identifiable, Sendable {
        public let id, name, about: String
        /// The column with the brightness, for the brightest ones to be there if there are too many. With a minus if it is a flux.
        let order: String?
    }

    public static let common = [
        Catalogue(id: "I/355/gaiadr3", name: "Gaia DR3", about: "Positions, motions and G, BP, RP", order: "Gmag"),
        Catalogue(id: "II/349/ps1", name: "Pan-STARRS DR1", about: "grizy, north of −30°", order: "rmag"),
        Catalogue(id: "V/154/sdss16", name: "SDSS DR16", about: "ugriz and redshifts", order: "rmag"),
        Catalogue(id: "II/379/smssdr4", name: "SkyMapper DR4", about: "uvgriz, southern sky", order: "rPSF"),
        Catalogue(id: "II/371/des_dr2", name: "DES DR2", about: "Deep grizY, a part of the southern sky", order: "rmag"),
        Catalogue(id: "J/ApJ/867/105/refcat2", name: "ATLAS-REFCAT2", about: "Reference stars, griz to 19 mag", order: "rmag"),
        Catalogue(id: "II/336/apass9", name: "APASS DR9", about: "Reference stars, BV and gri to 17 mag", order: "Vmag"),
        Catalogue(id: "I/259/tyc2", name: "Tycho-2", about: "Bright stars, BT and VT", order: "VTmag"),
        Catalogue(id: "IV/39/tic82", name: "TESS Input Catalogue", about: "Stars and their parameters", order: "Tmag"),
        Catalogue(id: "II/246/out", name: "2MASS", about: "Near infrared, JHK", order: "Jmag"),
        Catalogue(id: "II/328/allwise", name: "AllWISE", about: "Infrared, W1 to W4", order: "W1mag"),
        Catalogue(id: "II/335/galex_ais", name: "GALEX", about: "Ultraviolet, FUV and NUV", order: "NUVmag"),
        Catalogue(id: "VIII/65/nvss", name: "NVSS", about: "Radio sources at 1.4 GHz", order: "-S1.4"),
        Catalogue(id: "B/vsx/vsx", name: "VSX", about: "Variable stars", order: nil),
        Catalogue(id: "VII/237/pgc", name: "HyperLEDA", about: "Galaxies and their sizes", order: nil),
        Catalogue(id: "VII/294/catalog", name: "Milliquas", about: "Quasars and active galaxies", order: nil),
    ]

    public enum Server: String, CaseIterable, Sendable {
        case strasbourg = "vizier.cds.unistra.fr", harvard = "vizier.cfa.harvard.edu", southAfrica = "vizier.idia.ac.za"
        public var name: String {
            switch self {
            case .strasbourg: "CDS, Strasbourg"
            case .harvard: "CfA, Harvard"
            case .southAfrica: "IDIA, South Africa"
            }
        }
    }

    public struct Failure: LocalizedError {
        public let message: String
        /// Whether another server would say the same.
        public let isMistake: Bool
        public var errorDescription: String? { message }
        public init(_ message: String, isMistake: Bool = false) { (self.message, self.isMistake) = (message, isMistake) }
    }

    /// What to ask for.
    public struct Query: Sendable {
        /// Of a table, or of a catalogue for all of its tables.
        public let catalogue: String
        let region: SkyRegion
        /// By column, as VizieR has them.
        let constraints: [(column: String, condition: String)]
        let limit: Int
        let hasAllColumns: Bool
        /// Those to ask for, if they are not to be the usual ones.
        let columns: [String]
        private let order, title: String?

        /// - Parameters:
        ///   - constraints: As in "Gmag<18, Plx>1".
        ///   - order: The column with the brightness, if it is not of the common ones.
        public init(catalogue: String, region: SkyRegion, constraints: String = "", limit: Int, hasAllColumns: Bool = false, columns: [String] = [], order: String? = nil, title: String? = nil) throws {
            self.catalogue = catalogue.trimmingCharacters(in: .whitespaces)
            guard !self.catalogue.isEmpty else { throw Failure("Choose a catalogue", isMistake: true) }
            (self.region, self.limit, self.hasAllColumns) = (region, limit, hasAllColumns)
            (self.columns, self.order, self.title) = (columns, order, title)
            var found: [(column: String, condition: String)] = []
            for part in constraints.split(whereSeparator: { $0 == "," || $0 == ";" }).map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
                guard let match = part.wholeMatch(of: /([^<>=!]+?)\s*(<=|>=|!=|==|=|<|>)\s*([^<>=!]+)/) else {
                    throw Failure("“\(part)” is not a condition like Gmag<18", isMistake: true)
                }
                let column = String(match.1), sign = String(match.2), condition = (sign == "=" || sign == "==" ? "" : sign) + match.3
                if let i = found.firstIndex(where: { $0.column == column }) { found[i].condition += " & " + condition } else { found.append((column, condition)) }
            }
            self.constraints = found
        }

        private var known: Catalogue? { VizieR.common.first { $0.id == catalogue } }
        public var name: String { title ?? known?.name ?? catalogue }
        /// Whether those left out would be the faintest ones.
        public var isOrdered: Bool { (order ?? known?.order) != nil }

        public func url(on server: Server) -> URL {
            var items = [("-source", catalogue), ("-c", String(format: "%.6f%+.6f", region.ra, region.dec)), ("-c.rm", String(format: "%.4f", region.radius * 60)),
                         ("-out.max", String(limit)), ("-out.add", "_RAJ2000,_DEJ2000"), ("-oc.form", "dec")]
            if hasAllColumns { items.append(("-out.all", "1")) }
            if !columns.isEmpty { items.append(("-out", columns.joined(separator: ","))) }
            if let order = order ?? known?.order { items.append(("-sort", order)) }
            items += constraints.map { ($0.column, $0.condition) }
            // A plus is a space there unless it is encoded
            let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._/")
            func encoded(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: plain) ?? "" }
            return URL(string: "https://\(server.rawValue)/viz-bin/votable?" + items.map { encoded($0.0) + "=" + encoded($0.1) }.joined(separator: "&"))!
        }
    }

    public struct Answer {
        /// Nil if there is nothing there.
        public let file: FITSFile?
        public let count: Int
        /// Whether there were more than asked for.
        public let isCut: Bool
        /// Of the server, which gave only a part of them.
        public let problem: String?
    }

    /// The server says what went wrong in the same way as it gives the tables.
    public static func read(_ data: Data, name: String) throws -> Answer {
        guard data.prefix(4000).range(of: Data("<VOTABLE".utf8)) != nil else { throw Failure("The server is not available") }
        let notes = notes(in: data)
        let errors = notes.filter { $0.name == "Error" && !$0.value.isEmpty && !$0.value.hasPrefix("--") && !$0.value.hasPrefix("Report from") }.map(\.value)
        // It gives the rows without the condition then
        if let wrong = notes.first(where: { $0.name == "Warning" && $0.value.hasPrefix("Bad col") }) { throw Failure("Wrong column or condition: \(wrong.value)", isMistake: true) }
        guard data.suffix(200).range(of: Data("</VOTABLE>".utf8)) != nil else { throw Failure("The answer of the server is not complete") }
        var bytes = [UInt8](data)
        bytes.append(0)
        var tables: [NewTable] = []
        if data.range(of: Data("<TABLE".utf8)) != nil {
            tables = try bytes.withUnsafeBufferPointer { try VOTable.read(Bytes(rebasing: $0.dropLast())) }.filter { ($0.columns.first?.rowCount ?? 0) > 0 }
        }
        let count = tables.reduce(0) { $0 + ($1.columns.first?.rowCount ?? 0) }
        // After the rows it may tell of errors that have nothing to do with them, so what matters is whether all that it has counted are there
        let matches = notes.filter { $0.name == "matches" }.compactMap { Int($0.value) }
        let isWhole = !matches.isEmpty && matches.reduce(0, +) == count
        let error = errors.first { $0.contains("interrupted") } ?? (isWhole ? nil : errors.first)
        if tables.isEmpty, let error { throw Failure(error, isMistake: error.hasPrefix("-sort column")) }
        let isCut = notes.contains { $0.name == "Warning" && $0.value.hasPrefix("truncated") }
        // A slash would be of a path
        let file = tables.isEmpty ? nil : try FITSFile(tables: tables, name: name.replacing("/", with: "_"))
        return Answer(file: file, count: count, isCut: isCut, problem: error)
    }

    private static func notes(in data: Data) -> [(name: String, value: String)] {
        var notes: [(String, String)] = [], start = data.startIndex
        while let tag = data.range(of: Data("<INFO".utf8), in: start..<data.endIndex) {
            guard let end = data[tag.upperBound...].firstIndex(of: UInt8(ascii: ">")) else { break }
            start = end
            guard let match = String(decoding: data[tag.upperBound..<end], as: UTF8.self).firstMatch(of: /name="([^"]*)"\s+value="([^"]*)"/) else { continue }
            var value = String(match.2)
            for (code, sign) in [("&quot;", "\""), ("&lt;", "<"), ("&gt;", ">"), ("&apos;", "'"), ("&amp;", "&")] { value = value.replacing(code, with: sign) }
            notes.append((String(match.1), value.trimmingCharacters(in: .whitespaces)))
        }
        return notes
    }
}
