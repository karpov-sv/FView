import Foundation

/// Services with tables to be asked in ADQL, by the Table Access Protocol: what to send to them, and what they answer.
public enum TAP {
    public struct Service: Identifiable, Sendable {
        public let id, name: String
    }

    public static let common = [
        Service(id: "https://dc.g-vo.org/tap", name: "GAVO, Heidelberg"),
        Service(id: "https://gea.esac.esa.int/tap-server/tap", name: "Gaia Archive, ESA"),
        Service(id: "https://simbad.cds.unistra.fr/simbad/sim-tap", name: "SIMBAD, CDS"),
        Service(id: "https://tapvizier.cds.unistra.fr/TAPVizieR/tap", name: "VizieR, CDS"),
        Service(id: "https://heasarc.gsfc.nasa.gov/xamin/vo/tap", name: "HEASARC, NASA"),
        Service(id: "https://irsa.ipac.caltech.edu/TAP", name: "IRSA, IPAC"),
        Service(id: "https://mast.stsci.edu/vo-tap/api/v0.1/ps1dr2", name: "Pan-STARRS DR2, MAST"),
        Service(id: "https://mast.stsci.edu/vo-tap/api/v0.1/tic", name: "TESS Input Catalogue, MAST"),
        Service(id: "https://mast.stsci.edu/vo-tap/api/v0.1/caom", name: "Observations, MAST"),
        Service(id: "https://archive.eso.org/tap_obs", name: "Observations, ESO"),
        Service(id: "https://archive.eso.org/tap_cat", name: "Catalogues, ESO"),
        Service(id: "https://ws.cadc-ccda.hia-iha.nrc-cnrc.gc.ca/argus", name: "Observations, CADC"),
        Service(id: "https://datalab.noirlab.edu/tap", name: "Data Lab, NOIRLab"),
    ]

    /// Of a service given by hand.
    public static func address(_ text: String) -> URL? {
        var text = text.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("/") { text.removeLast() }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()), url.host()?.isEmpty == false else { return nil }
        return url
    }

    // MARK: What there is

    public struct Table: Identifiable, Hashable, Sendable {
        /// As the service has it, which may be with quotes.
        public let name, about: String
        public var id: String { name }
    }

    public struct Column: Identifiable, Hashable, Sendable {
        public let name, unit, ucd, about: String
        public var id: String { name }
    }

    public static let tablesQuery = "SELECT table_name, description FROM TAP_SCHEMA.tables"

    public static func columnsQuery(_ table: String) -> String {
        "SELECT column_name, unit, ucd, description FROM TAP_SCHEMA.columns WHERE table_name = '\(table.replacing("'", with: "''"))'"
    }

    public static func tables(_ data: Data) throws -> [Table] {
        try rows(data, ["table_name", "description"]).map { Table(name: $0[0], about: $0[1]) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func columns(_ data: Data) throws -> [Column] {
        try rows(data, ["column_name", "unit", "ucd", "description"]).map { Column(name: $0[0], unit: $0[1], ucd: $0[2], about: $0[3]) }
    }

    /// Texts of some columns, with the first one never being empty or repeated.
    private static func rows(_ data: Data, _ names: [String]) throws -> [[String]] {
        guard let table = try parse(data).first else { throw VizieR.Failure("The service does not tell what it has") }
        let columns = names.map { name in table.columns.first { $0.name.lowercased() == name }?.texts ?? [] }
        var known = Set<String>()
        return columns[0].indices.compactMap { i in
            let row = columns.map { i < $0.count ? $0[i].split(whereSeparator: \.isWhitespace).joined(separator: " ") : "" }
            return row[0].isEmpty || !known.insert(row[0]).inserted ? nil : row
        }
    }

    // MARK: Queries

    /// Words of ADQL that are likely to be names of columns.
    private static let reserved: Set<String> = ["abs", "area", "avg", "box", "circle", "class", "count", "date", "day", "distance", "end", "exp", "floor", "group", "hour", "in", "key", "language", "level", "log",
                                                "max", "min", "minute", "mod", "month", "name", "names", "order", "point", "position", "power", "region", "round", "second", "section", "size", "sum", "table", "time",
                                                "timestamp", "top", "type", "user", "value", "values", "year", "zone"]

    /// A name of a column as it has to be in a query.
    static func quoted(_ name: String) -> String {
        if name.hasPrefix("\"") || name.wholeMatch(of: /[A-Za-z][A-Za-z0-9_]*/) != nil && !reserved.contains(name.lowercased()) { return name }
        return "\"" + name.replacing("\"", with: "\"\"") + "\""
    }

    private static func quoted(table name: String) -> String {
        name.contains("\"") || name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*/) != nil ? name : "\"" + name + "\""
    }

    /// Those with the main position on the sky, by what they are said to be, and then by their names.
    static func position(in columns: [Column]) -> (ra: String, dec: String)? {
        for (ra, dec) in [("pos.eq.ra;meta.main", "pos.eq.dec;meta.main"), ("pos_eq_ra_main", "pos_eq_dec_main")] {
            if let x = columns.first(where: { $0.ucd.lowercased() == ra }), let y = columns.first(where: { $0.ucd.lowercased() == dec }) { return (x.name, y.name) }
        }
        for (ra, dec) in PositionKind.sky.pairs(isEquatorial: true) {
            if let x = columns.first(where: { $0.name.uppercased() == ra }), let y = columns.first(where: { $0.name.uppercased() == dec }) { return (x.name, y.name) }
        }
        if let x = columns.first(where: { $0.ucd.lowercased() == "pos.eq.ra" }), let y = columns.first(where: { $0.ucd.lowercased() == "pos.eq.dec" }) { return (x.name, y.name) }
        return nil
    }

    /// For what is in a table around a place, to start with.
    /// - Parameter chosen: Names of the columns. Empty for all of them.
    public static func query(_ table: String, columns: [Column], chosen: Set<String> = [], region: SkyRegion?) -> String {
        let names = columns.filter { chosen.contains($0.name) }.map { quoted($0.name) }
        var query = "SELECT \(names.isEmpty ? "*" : names.joined(separator: ", "))\nFROM \(quoted(table: table))"
        if let region, let (ra, dec) = position(in: columns) {
            let circle = [region.ra, region.dec, region.radius].map { String(format: "%.6f", $0) }.joined(separator: ", ")
            query += "\nWHERE 1 = CONTAINS(\n  POINT('ICRS', \(quoted(ra)), \(quoted(dec))),\n  CIRCLE('ICRS', \(circle)))"
        }
        return query
    }

    /// Of the first table in a query, for what it gives.
    public static func name(of query: String) -> String {
        let plain = query.replacing(/--[^\n]*/, with: "")
        guard let match = plain.firstMatch(of: /(?i)\bFROM\s+((?:"[^"]+"|[A-Za-z_][\w]*)(?:\.(?:"[^"]+"|[A-Za-z_][\w]*))*)/) else { return "Query" }
        return String(match.1).replacing("\"", with: "")
    }

    // MARK: Requests

    private static func form(_ url: URL, _ items: [(String, String)]) -> URLRequest {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._")
        let texts = items.map { name, value -> String in name + "=" + (value.addingPercentEncoding(withAllowedCharacters: plain) ?? "") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(texts.joined(separator: "&").utf8)
        return request
    }

    /// - Parameter isJob: Whether to make a job of it, to be started then, instead of waiting for the answer.
    public static func request(_ query: String, to service: URL, limit: Int, isJob: Bool) -> URLRequest {
        form(service.appending(path: isJob ? "async" : "sync"), [("REQUEST", "doQuery"), ("LANG", "ADQL"), ("FORMAT", "votable"), ("MAXREC", String(limit)), ("QUERY", query)])
    }

    /// Some services do not start a job when it is made, even if asked to.
    public static func start(_ job: URL) -> URLRequest { form(job.appending(path: "phase"), [("PHASE", "RUN")]) }

    public static func delete(_ job: URL) -> URLRequest {
        var request = URLRequest(url: job)
        request.httpMethod = "DELETE"
        return request
    }

    /// An address given by the service, which may think that it is not a secure one.
    public static func link(_ text: String, from base: URL) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: base)?.absoluteURL, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(parts.scheme?.lowercased()) else { return nil }
        if base.scheme?.lowercased() == "https", parts.scheme?.lowercased() == "http", parts.host == base.host() { (parts.scheme, parts.port) = ("https", nil) }
        return parts.url
    }

    public struct Job {
        public enum State { case waiting, running, done, failed }
        public let state: State
        public let problem: String?
        /// Where the answer is, once it is done.
        public let result: URL
    }

    public static func job(_ data: Data, at url: URL) throws -> Job {
        let text = String(decoding: data, as: UTF8.self)
        guard let phase = text.firstMatch(of: /<(?:\w+:)?phase\b[^>]*>\s*(\w+)/)?.1 else { throw VizieR.Failure("The service does not tell how the query goes") }
        let state: Job.State = switch phase.uppercased() {
        case "COMPLETED": .done
        case "ERROR", "ABORTED", "ARCHIVED": .failed
        case "EXECUTING": .running
        default: .waiting
        }
        var problem: String?
        if state == .failed {
            problem = text.firstMatch(of: /(?s)<(?:\w+:)?message\b[^>]*>(.*?)<\/(?:\w+:)?message>/).map { clean(String($0.1)) }
            if problem?.isEmpty != false { problem = phase.uppercased() == "ERROR" ? "The query has failed" : "The service has stopped the query" }
        }
        let given = text.firstMatch(of: /<(?:\w+:)?result\b[^>]*?[\s:]href\s*=\s*["']([^"']+)["']/).flatMap { link(decoded(String($0.1)), from: url) }
        return Job(state: state, problem: problem, result: given ?? url.appending(path: "results/result"))
    }

    // MARK: Answers

    /// Without the marks of XML, and on one line.
    private static func clean(_ text: String) -> String {
        decoded(text.replacing(/<!\[CDATA\[|\]\]>/, with: "")).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func decoded(_ text: String) -> String {
        text.replacing(/&(#x[0-9A-Fa-f]{1,6}|#[0-9]{1,7}|quot|lt|gt|apos|amp);/) { match -> String in
            switch match.1 {
            case "quot": return "\""
            case "lt": return "<"
            case "gt": return ">"
            case "apos": return "'"
            case "amp": return "&"
            default:
                let code = match.1.hasPrefix("#x") ? UInt32(match.1.dropFirst(2), radix: 16) : UInt32(match.1.dropFirst())
                return code.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? ""
            }
        }
    }

    /// What it says of the query: before the table, and after it if something went wrong later.
    private static func statuses(_ data: Data) -> [(value: String, message: String)] {
        let ends = data.count > 200_000 ? [data.prefix(100_000), data.suffix(100_000)] : [data]
        return ends.flatMap { part in
            String(decoding: part, as: UTF8.self).matches(of: /(?s)<(?:\w+:)?INFO\b([^>]*?)(?:\/>|>(.*?)<\/(?:\w+:)?INFO>)/).compactMap { match in
                guard match.1.firstMatch(of: /name\s*=\s*["']QUERY_STATUS["']/) != nil, let value = match.1.firstMatch(of: /value\s*=\s*["'](\w+)["']/)?.1 else { return nil }
                return (value.uppercased(), clean(String(match.2 ?? "")))
            }
        }
    }

    /// What went wrong, if that is what the answer is of.
    public static func problem(_ data: Data) -> String? {
        statuses(data).first { $0.value == "ERROR" }.map { $0.message.isEmpty ? "The query has failed" : $0.message }
    }

    private static func parse(_ data: Data) throws -> [NewTable] {
        guard data.prefix(4000).range(of: Data("VOTABLE".utf8)) != nil else { throw VizieR.Failure("The answer of the service is not a table") }
        if let problem = problem(data) { throw VizieR.Failure(problem) }
        guard data.suffix(400).range(of: Data("VOTABLE>".utf8)) != nil else { throw VizieR.Failure("The answer of the service is not complete") }
        var bytes = [UInt8](data)
        bytes.append(0)
        return try bytes.withUnsafeBufferPointer { try VOTable.read(Bytes(rebasing: $0.dropLast())) }
    }

    /// - Parameter limit: The rows asked for, as not all services tell that there are more.
    public static func read(_ data: Data, name: String, limit: Int) throws -> VizieR.Answer {
        let tables = try parse(data).filter { ($0.columns.first?.rowCount ?? 0) > 0 }
        let count = tables.reduce(0) { $0 + ($1.columns.first?.rowCount ?? 0) }
        let file = tables.isEmpty ? nil : try FITSFile(tables: tables, name: name.replacing("/", with: "_"))
        return VizieR.Answer(file: file, count: count, isCut: count >= limit || statuses(data).contains { $0.value == "OVERFLOW" }, problem: nil)
    }
}
