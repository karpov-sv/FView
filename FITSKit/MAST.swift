import Foundation
import zlib

/// Light curves and pixels of TESS in the archive at MAST: what there is for a position, and where to get it.
public enum MAST {
    public struct Product: Identifiable, Hashable, Sendable {
        public enum Kind: Hashable, Sendable { case lightCurve, transits, pixels, cutout }
        public let kind: Kind
        /// Who made it, as SPOC or QLP.
        public let pipeline: String
        /// The last one, for a search for transits over several of them.
        public let sector: Int
        /// In seconds, from one to the next. Nil if it is not known.
        public let exposure: Double?
        /// The star that it is of, and how far it is from the position, in arcseconds.
        public let star: String?
        public let distance: Double?
        /// When it was observed, as modified Julian dates.
        public fileprivate(set) var time: ClosedRange<Double>?
        /// The camera and the CCD.
        public fileprivate(set) var place: String?
        /// The address in the archive.
        let uri: String
        public var dates: String? {
            time.map { time in
                let style = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()
                let days = [time.lowerBound, time.upperBound].map { Date(timeIntervalSince1970: ($0 - 40587) * 86400).formatted(style) }
                return days[0] == days[1] ? days[0] : days.joined(separator: " – ")
            }
        }
        public var id: String { uri }
        public var sectors: String {
            guard kind == .transits, let match = name.firstMatch(of: /-s([0-9]{4})-s([0-9]{4})-/), let first = Int(match.1), let last = Int(match.2), first < last else { return "Sector \(sector)" }
            return "Sectors \(first)–\(last)"
        }
        public var name: String { uri.split(separator: "/").last.map(String.init) ?? uri }

        public var url: URL? {
            var parts = URLComponents(string: "https://mast.stsci.edu/api/v0.1/Download/file")!
            parts.queryItems = [URLQueryItem(name: "uri", value: uri)]
            return kind == .cutout ? nil : parts.url
        }
    }

    public struct Section: Identifiable, Sendable {
        public let name: String
        public let products: [Product]
        public var id: String { name }
    }

    /// The size of a pixel of TESS, in arcseconds: stars that are closer are not told apart.
    public static let pixel = 21.0

    // MARK: What there is

    /// - Parameter radius: In arcseconds.
    public static func search(ra: Double, dec: Double, radius: Double = pixel) -> URL {
        invoke("Mast.Caom.Filtered.Position", ["columns": "*", "position": String(format: "%.6f, %.6f, %.6f", ra, dec, radius / 3600),
                                               "filters": [["paramName": "obs_collection", "values": ["TESS", "HLSP"]], ["paramName": "dataproduct_type", "values": ["timeseries"]]]])
    }

    private static func invoke(_ service: String, _ parameters: [String: Any]) -> URL {
        let request: [String: Any] = ["service": service, "format": "json", "pagesize": 5000, "page": 1, "params": parameters]
        var parts = URLComponents(string: "https://mast.stsci.edu/api/v0/invoke")!
        parts.queryItems = [URLQueryItem(name: "request", value: String(decoding: (try? JSONSerialization.data(withJSONObject: request, options: .sortedKeys)) ?? Data(), as: UTF8.self))]
        return parts.url!
    }

    /// Nil if it is still being looked for, and is to be asked for again.
    private static func rows(_ data: Data) throws -> [[String: Any]]? {
        guard let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw VizieR.Failure("MAST has given no answer") }
        let status = answer["status"] as? String
        if status == "EXECUTING" { return nil }
        guard status == "COMPLETE", let rows = answer["data"] as? [[String: Any]] else { throw VizieR.Failure((answer["msg"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "MAST could not find it") }
        return rows
    }

    /// Nil as there.
    public static func products(_ data: Data) throws -> [Product]? {
        guard let rows = try rows(data) else { return nil }
        var known = Set<String>()
        return rows.flatMap { row -> [Product] in
            guard let uri = row["dataURL"] as? String, uri.hasPrefix("mast:"), let pipeline = row["provenance_name"] as? String, let sector = (row["sequence_number"] as? NSNumber)?.intValue,
                  [".fits", ".fits.gz"].contains(where: uri.hasSuffix), row["project"] as? String ?? "TESS" == "TESS" else { return [] }
            let exposure = (row["t_exptime"] as? NSNumber)?.doubleValue, star = (row["target_name"] as? String).map { $0.allSatisfy(\.isNumber) ? "TIC \($0)" : $0 }, distance = (row["distance"] as? NSNumber)?.doubleValue
            func product(_ kind: Product.Kind, _ uri: String) -> Product { Product(kind: kind, pipeline: pipeline, sector: sector, exposure: exposure, star: star, distance: distance, time: time(row), uri: uri) }
            if uri.hasSuffix("_dvt.fits") { return [product(.transits, uri)] }
            var found = [product(.lightCurve, uri)]
            // Next to them, but not told of
            if pipeline == "SPOC" || pipeline == "TESS-SPOC", let end = ["_lc.fits", "-lc.fits"].first(where: uri.hasSuffix) { found.append(product(.pixels, uri.dropLast(end.count) + end.replacing("lc", with: "tp"))) }
            return found
        }.filter { known.insert($0.uri).inserted }
    }

    public static func sectors(ra: Double, dec: Double) -> URL { cut("sector", ra, dec, [("radius", "0")]) }

    private static func time(_ row: [String: Any]) -> ClosedRange<Double>? {
        guard let start = (row["t_min"] as? NSNumber)?.doubleValue, let end = (row["t_max"] as? NSNumber)?.doubleValue, (0...1e6).contains(start), (start...1e6).contains(end) else { return nil }
        return start...end
    }

    /// Parts of the full images around the position, that can be cut out.
    /// - Parameter images: What MAST tells about these images, asked for by `images(of:)`. Nil if it does not.
    public static func cutouts(_ data: Data, images: Data? = nil) throws -> [Product] {
        let known = Dictionary((images.flatMap { try? rows($0) } ?? []).compactMap { row in (row["obs_id"] as? String).map { ($0, row) } }, uniquingKeysWith: { first, _ in first })
        var sectors = Set<Int>()
        return try parts(data).filter { sectors.insert($0.sector).inserted }.sorted { $0.sector < $1.sector }.map { part in
            let row = known[part.name]
            // They tell the time without that lost to the cosmic rays and the readout
            let exposure = (row?["t_exptime"] as? NSNumber).map { ($0.doubleValue / 0.792 / 10).rounded() * 10 }
            return Product(kind: .cutout, pipeline: "TESScut", sector: part.sector, exposure: exposure, star: nil, distance: nil, time: row.flatMap(time), place: part.place, uri: "TESScut \(part.sector)")
        }
    }

    private static func parts(_ data: Data) throws -> [(name: String, sector: Int, place: String?)] {
        guard let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let rows = answer["results"] as? [[String: Any]] else { throw VizieR.Failure("TESScut has given no answer") }
        return rows.compactMap { row in
            guard let sector = (row["sector"] as? String).flatMap({ Int($0) }) else { return nil }
            let place = (row["camera"] as? String).flatMap { camera in (row["ccd"] as? String).map { "camera \(camera), CCD \($0)" } }
            return (row["sectorName"] as? String ?? "", sector, place)
        }
    }

    /// Asks for the dates and the exposures of the full images that the cutouts are of. Nil if there are none.
    public static func images(of data: Data) -> URL? {
        guard let names = try? parts(data).map(\.name).filter({ !$0.isEmpty }), !names.isEmpty else { return nil }
        return invoke("Mast.Caom.Filtered", ["columns": "*", "filters": [["paramName": "obs_collection", "values": ["TESS"]], ["paramName": "dataproduct_type", "values": ["image"]], ["paramName": "obs_id", "values": names]]])
    }

    /// With the best known pipelines first, and the pixels last.
    public static func sections(_ products: [Product]) -> [Section] {
        let first = ["SPOC", "TESS-SPOC", "QLP", "TGLC", "GSFC-ELEANOR-LITE"]
        func order(_ product: Product) -> Int { (product.kind == .lightCurve ? 0 : product.kind == .transits ? 100 : product.kind == .pixels ? 200 : 300) + (first.firstIndex(of: product.pipeline) ?? first.count) }
        /// The nearest star first, and then by the time.
        func key(_ product: Product) -> (Int, String, Int, Double, String) { (Int(((product.distance ?? 0) * 10).rounded()), product.star ?? "", product.sector, product.exposure ?? 0, product.uri) }
        let groups = Dictionary(grouping: products) { $0.kind == .cutout ? "Cutouts of the full images (TESScut)" : $0.pipeline + ($0.kind == .pixels ? ", target pixels" : $0.kind == .transits ? ", searches for transits" : "") }
        return groups.map { name, its in
            Section(name: name, products: its.sorted { key($0) < key($1) })
        }.sorted { (order($0.products[0]), $0.name) < (order($1.products[0]), $1.name) }
    }

    // MARK: Getting it

    /// - Parameter size: In pixels, for a side.
    public static func cutout(_ product: Product, ra: Double, dec: Double, size: Int) -> URL {
        cut("astrocut", ra, dec, [("x", "\(size)"), ("y", "\(size)"), ("units", "px"), ("sector", "\(product.sector)")])
    }

    private static func cut(_ what: String, _ ra: Double, _ dec: Double, _ items: [(String, String)]) -> URL {
        var parts = URLComponents(string: "https://mast.stsci.edu/tesscut/api/v0.1/" + what)!
        parts.queryItems = ([("ra", String(format: "%.6f", ra)), ("dec", String(format: "%.6f", dec))] + items).map { URLQueryItem(name: $0.0, value: $0.1) }
        return parts.url!
    }

    /// The file itself, or those that are in an archive of them.
    public static func read(_ data: Data, name: String) throws -> [FITSFile] {
        if data.starts(with: Data("SIMPLE  =".utf8)) { return [try FITSFile(data: data, name: name)] }
        if data.starts(with: [0x50, 0x4b]) {
            let files = try unzip(data).filter { $0.name.hasSuffix(".fits") }.map { try FITSFile(data: $0.data, name: ($0.name as NSString).lastPathComponent) }
            if !files.isEmpty { return files }
        }
        let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        throw VizieR.Failure((answer?["msg"] as? String) ?? "The answer is not a FITS file")
    }

    /// The files in a ZIP archive, by the list at its end.
    static func unzip(_ data: Data) throws -> [(name: String, data: Data)] {
        let bytes = [UInt8](data), damaged = FITSError("The archive is damaged")
        func number(_ at: Int, _ count: Int) throws -> Int {
            guard at >= 0, at + count <= bytes.count else { throw damaged }
            return (0..<count).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) }
        }
        // It may have a comment after it
        guard bytes.count >= 22, let end = stride(from: bytes.count - 22, through: max(0, bytes.count - 22 - 65535), by: -1).first(where: { bytes[$0] == 0x50 && bytes[$0 + 1] == 0x4b && bytes[$0 + 2] == 5 && bytes[$0 + 3] == 6 }) else { throw damaged }
        var at = try number(end + 16, 4), files: [(name: String, data: Data)] = []
        for _ in 0..<(try number(end + 10, 2)) {
            guard try number(at, 4) == 0x02014b50 else { throw damaged }
            let method = try number(at + 10, 2), packed = try number(at + 20, 4), size = try number(at + 24, 4), length = try number(at + 28, 2), local = try number(at + 42, 4)
            guard at + 46 + length <= bytes.count, try number(local, 4) == 0x04034b50 else { throw damaged }
            let name = String(decoding: bytes[(at + 46)..<(at + 46 + length)], as: UTF8.self), start = local + 30 + (try number(local + 26, 2)) + (try number(local + 28, 2))
            // Nothing is packed better than a thousand times
            guard start + packed <= bytes.count, size <= packed * 1100 + 1000 else { throw damaged }
            switch method {
            case 0: files.append((name, Data(bytes[start..<(start + packed)])))
            case 8:
                guard let unpacked = inflated(bytes[start..<(start + packed)], size: size) else { throw damaged }
                files.append((name, unpacked))
            default: throw FITSError("The archive is packed in an unknown way")
            }
            at += 46 + length + (try number(at + 30, 2)) + (try number(at + 32, 2))
        }
        return files
    }

    /// Nil if it is not of that size.
    private static func inflated(_ packed: ArraySlice<UInt8>, size: Int) -> Data? {
        guard size > 0 else { return Data() }
        var stream = z_stream(), result = Data(count: size), packed = Array(packed)
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        let isWhole = packed.withUnsafeMutableBufferPointer { source in
            result.withUnsafeMutableBytes { target -> Bool in
                stream.next_in = source.baseAddress
                stream.avail_in = uInt(source.count)
                stream.next_out = target.bindMemory(to: UInt8.self).baseAddress
                stream.avail_out = uInt(size)
                return inflate(&stream, Z_FINISH) == Z_STREAM_END && stream.avail_out == 0
            }
        }
        return isWhole ? result : nil
    }
}
