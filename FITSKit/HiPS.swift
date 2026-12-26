import Foundation

/// Images of the sky surveys, cut out by the HiPS2FITS service of CDS, and the registry of these.
public enum HiPS {
    public struct Survey: Identifiable, Sendable {
        public let id, name: String
        /// Of a pixel, in degrees. Nil if it is not known.
        public var scale: Double?
    }

    public struct Group: Identifiable, Sendable {
        public let name: String
        public let surveys: [Survey]
        public var id: String { name }

        public init(name: String, surveys: [Survey]) { (self.name, self.surveys) = (name, surveys) }
    }

    public static let common: [Group] = {
        func bands(_ id: String, _ name: String, _ bands: [String]) -> [Survey] { bands.map { Survey(id: id + $0, name: name + " " + $0) } }
        return [
            Group(name: "Optical", surveys: bands("CDS/P/DSS2/", "DSS2", ["blue", "red", "NIR"]) + bands("CDS/P/PanSTARRS/DR1/", "Pan-STARRS", ["g", "r", "i", "z", "y"])
                + bands("CDS/P/SDSS9/", "SDSS", ["u", "g", "r", "i", "z"]) + bands("CDS/P/DESI-Legacy-Surveys/DR10/", "Legacy Surveys", ["g", "r", "i", "z"])
                + bands("CDS/P/DES-DR2/", "DES", ["g", "r", "i", "z", "Y"]) + bands("CDS/P/ZTF/DR7/", "ZTF", ["g", "r", "i"]) + [Survey(id: "CDS/P/Finkbeiner", name: "Hα, Finkbeiner")]),
            Group(name: "Infrared", surveys: bands("CDS/P/2MASS/", "2MASS", ["J", "H", "K"]) + bands("CDS/P/allWISE/", "AllWISE", ["W1", "W2", "W3", "W4"]) + bands("CDS/P/unWISE/", "unWISE", ["W1", "W2"])),
            Group(name: "Ultraviolet and X-rays", surveys: bands("CDS/P/GALEXGR6_7/", "GALEX", ["FUV", "NUV"]) + [Survey(id: "CDS/P/RASS", name: "ROSAT")]),
            Group(name: "Radio", surveys: [Survey(id: "CDS/P/NVSS", name: "NVSS, 1.4 GHz"), Survey(id: "CDS/P/SUMSS", name: "SUMSS, 843 MHz"), Survey(id: "NRAO/P/VLASS-Quicklook-MedianStack", name: "VLASS, 3 GHz")]),
        ]
    }()

    /// Short, for a file.
    public static func name(of id: String) -> String {
        common.lazy.flatMap(\.surveys).first { $0.id == id }?.name ?? id.split(separator: "/").drop { $0 == "CDS" || $0 == "P" }.joined(separator: " ")
    }

    /// The service makes nothing larger than fifty million pixels.
    public static let largest = 7000

    private static func url(_ address: String, _ items: [(String, String)]) -> URL {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._/")
        let query = items.map { name, value -> String in name + "=" + (value.addingPercentEncoding(withAllowedCharacters: plain) ?? "") }
        return URL(string: "https://alasky.cds.unistra.fr/\(address)?\(query.joined(separator: "&"))")!
    }

    // MARK: Registry

    /// For the surveys with something in a region, and with the values themselves and not only pictures.
    /// - Parameter id: Of the only one to ask about.
    public static func registry(of region: SkyRegion, id: String? = nil) -> URL {
        // An asterisk would be for any of them
        var items = [("expr", "dataproduct_type=image && hips_tile_format=*fits*")]
        if let id { items.append(("ID", id.replacing("*", with: ""))) }
        for (name, value) in [("RA", region.ra), ("DEC", region.dec), ("SR", region.radius)] { items.append((name, String(format: "%.6f", value))) }
        items += [("get", "record"), ("fmt", "json"), ("fields", "ID,obs_title,hips_order,hips_tile_width")]
        return url("MocServer/query", items)
    }

    public static func surveys(_ data: Data) throws -> [Survey] {
        guard let records = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw VizieR.Failure("The list of the surveys cannot be read") }
        func text(_ value: Any?) -> String? { value as? String ?? (value as? [String])?.first }
        var surveys: [Survey] = []
        for record in records {
            guard let id = text(record["ID"]) else { continue }
            var survey = Survey(id: id, name: text(record["obs_title"]) ?? name(of: id))
            // What it says of the size of the pixels is not always so
            let width = Double(text(record["hips_tile_width"]) ?? "") ?? 512
            if let order = Double(text(record["hips_order"]) ?? ""), order >= 0, order < 30, width > 0 {
                let tile = (Double.pi / 3).squareRoot() * 180 / Double.pi / pow(2, order)
                survey.scale = tile / width
            }
            surveys.append(survey)
        }
        return surveys.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: Images

    /// A square around a region, with the north up.
    public struct Request: Sendable {
        public let url: URL
        /// Of a side, in pixels.
        public let size: Int
        /// Of a pixel, in degrees.
        public let scale: Double
    }

    /// - Parameters:
    ///   - scale: Of the survey, as finer pixels would have nothing more in them.
    ///   - limit: The most pixels for a side.
    public static func request(_ id: String, region: SkyRegion, scale: Double?, limit: Int) throws -> Request {
        guard !id.isEmpty else { throw VizieR.Failure("Choose a survey", isMistake: true) }
        let side = 2 * region.radius, limit = min(max(limit, 100), largest)
        guard side <= 120 else { throw VizieR.Failure("The region is too large for an image", isMistake: true) }
        let size = scale.map { min(max(Int((side / $0).rounded(.up)), 100), limit) } ?? limit
        // A tangent plane goes to infinity
        let items = [("hips", id), ("width", String(size)), ("height", String(size)), ("fov", String(format: "%.7f", side)), ("projection", side > 40 ? "STG" : "TAN"), ("coordsys", "icrs"),
                     ("ra", String(format: "%.6f", region.ra)), ("dec", String(format: "%.6f", region.dec)), ("format", "fits")]
        return Request(url: url("hips-image-services/hips2fits", items), size: size, scale: side / Double(size))
    }

    /// The pixels of an image, for another one to have the same.
    public struct Grid: Sendable {
        enum Value: Sendable {
            case integer(Int), number(Double), text(String)
        }

        public let width, height: Int
        /// Of a pixel, in degrees.
        public let scale: Double
        /// The keywords for the coordinates, with the longitude always being the first.
        let items: [(key: String, value: Value)]

        /// Nil if its coordinates are not known, or are such that the service does not know them.
        public init?(_ header: FITSHeader, width: Int, height: Int) {
            guard let sky = SkyCoordinates(header) else { return nil }
            let first = ["RA", "GL"].contains { header.string("CTYPE1")?.uppercased().hasPrefix($0) == true } ? 1 : 2, second = 3 - first
            guard let type = header.string("CTYPE\(first)")?.uppercased(), !type.hasPrefix("ELON") else { return nil }
            (self.width, self.height) = (width, height)
            scale = abs(sky.matrix[0] * sky.matrix[3] - sky.matrix[1] * sky.matrix[2]).squareRoot()

            let hasSIP = !sky.a.isEmpty || !sky.b.isEmpty, code = sky.xi.isEmpty && sky.eta.isEmpty ? sky.projection : "TPV", ending = code + (hasSIP ? "-SIP" : "")
            var items: [(key: String, value: Value)] = [("WCSAXES", .integer(2))]
            items.append(("CTYPE1", .text((sky.equatorial ? "RA---" : "GLON-") + ending)))
            items.append(("CTYPE2", .text((sky.equatorial ? "DEC--" : "GLAT-") + ending)))
            for i in 0...1 {
                items += [("CUNIT\(i + 1)", .text("deg")), ("CRVAL\(i + 1)", .number(sky.center[i])), ("CRPIX\(i + 1)", .number(sky.pixel[i]))]
                for j in 0...1 { items.append(("CD\(i + 1)_\(j + 1)", .number(sky.matrix[2 * i + j]))) }
            }
            if let pole = header.double("LONPOLE") { items.append(("LONPOLE", .number(pole))) }
            if sky.equatorial {
                let system = (header.string("RADESYS") ?? header.string("RADECSYS") ?? "").uppercased(), equinox = header.double("EQUINOX") ?? header.double("EPOCH")
                let isKnown = ["ICRS", "FK5", "FK4", "FK4-NO-E"].contains(system)
                if isKnown { items.append(("RADESYS", .text(system))) }
                if let equinox, system != "ICRS" { items.append(("EQUINOX", .number(equinox))) }
            }
            if code == "TPV" || code == "ZPN" {
                for (axis, given) in [(1, first), (2, second)] where code == "TPV" || axis == 2 {
                    for n in 0..<(code == "TPV" ? 40 : 10) {
                        if let value = header.double("PV\(given)_\(n)") { items.append(("PV\(axis)_\(n)", .number(value))) }
                    }
                }
            }
            if hasSIP {
                for (name, terms) in [("A", sky.a), ("B", sky.b)] {
                    items.append((name + "_ORDER", .integer(max(terms.map { $0.i + $0.j }.max() ?? 0, 2))))
                    for term in terms { items.append(("\(name)_\(term.i)_\(term.j)", .number(term.c))) }
                }
            }
            guard items.allSatisfy({ if case .number(let value) = $0.value { return value.isFinite } else { return true } }) else { return nil }
            self.items = items
        }

        /// As the service takes it.
        var json: String {
            let size: [(key: String, value: Value)] = [("NAXIS", .integer(2)), ("NAXIS1", .integer(width)), ("NAXIS2", .integer(height))]
            let texts = (size + items).map { item -> String in
                switch item.value {
                case .integer(let value): return "\"\(item.key)\":\(value)"
                case .number(let value): return "\"\(item.key)\":\(value)"
                case .text(let value): return "\"\(item.key)\":\"\(value)\""
                }
            }
            return "{" + texts.joined(separator: ",") + "}"
        }

        private var cards: [String] {
            items.map { item in
                let key = item.key.padding(toLength: 8, withPad: " ", startingAt: 0) + "= "
                var value: String
                switch item.value {
                case .integer(let number): value = String(number)
                case .number(let number): value = "\(number)".uppercased()
                case .text(let text): value = "'" + text.padding(toLength: max(text.count, 8), withPad: " ", startingAt: 0) + "'"
                }
                if !value.hasPrefix("'") { value = String(repeating: " ", count: max(20 - value.count, 0)) + value }
                return (key + value).padding(toLength: 80, withPad: " ", startingAt: 0)
            }
        }

        /// Puts the coordinates in the header of an answer: it has them in another form, and with no SIP terms, though the pixels are by these.
        func applied(to data: Data) throws -> Data {
            let data = Data(data)
            var kept: [Data] = [], at = 0
            let end = Data("END     ".utf8)
            while true {
                guard at + 80 <= data.count else { throw VizieR.Failure("The answer is not an image") }
                let card = data[at..<at + 80]
                at += 80
                if card.starts(with: end) { break }
                let key = String(decoding: card.prefix(8), as: UTF8.self).trimmingCharacters(in: .whitespaces)
                if key.wholeMatch(of: /WCSAXES|(CTYPE|CUNIT|CRVAL|CRPIX|CDELT|CROTA)\d|(CD|PC|PV)\d_\d+|(A|B|AP|BP)_(ORDER|\d_\d)|LONPOLE|LATPOLE|RADESYS|EQUINOX/) == nil { kept.append(Data(card)) }
            }
            let start = (at + 2879) / 2880 * 2880
            var header = kept.reduce(Data(), +) + Data((cards.joined() + "END").utf8)
            header += Data(repeating: 0x20, count: (2880 - header.count % 2880) % 2880)
            return header + data.dropFirst(start)
        }
    }

    public static func request(_ id: String, grid: Grid) throws -> URL {
        guard !id.isEmpty else { throw VizieR.Failure("Choose a survey", isMistake: true) }
        guard grid.width * grid.height <= 50_000_000 else {
            throw VizieR.Failure("The image has \(grid.width) × \(grid.height) pixels, and the service makes no more than 50 million", isMistake: true)
        }
        return url("hips-image-services/hips2fits", [("hips", id), ("wcs", grid.json), ("format", "fits")])
    }

    /// What the service says when it makes no image.
    public static func problem(_ data: Data) -> String? {
        guard let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let title = answer["title"] as? String else { return nil }
        return (answer["description"] as? String) ?? title
    }

    /// - Parameter grid: The pixels asked for, if they were.
    public static func read(_ data: Data, name: String, grid: Grid? = nil) throws -> FITSFile {
        guard data.starts(with: Data("SIMPLE  =".utf8)) else { throw VizieR.Failure(problem(data) ?? "The answer is not an image") }
        let file = try FITSFile(data: grid?.applied(to: data) ?? data, name: name.replacing("/", with: "_"))
        guard let hdu = file.hdus.first, case .image = hdu.content, hdu.hasData else { throw VizieR.Failure("The answer is not an image") }
        if let grid, case .image(let axes, _) = hdu.content, axes != [grid.width, grid.height] { throw VizieR.Failure("The answer is of another size") }
        // Where the survey was not, it is undefined, or all the same if the values are integers
        let pixels = try file.readPlane(hdu, maxSize: 2048).pixels, first = pixels.first { $0.isFinite }
        guard let first, pixels.contains(where: { $0.isFinite && $0 != first }) else { throw VizieR.Failure("The survey has nothing here") }
        return file
    }
}
