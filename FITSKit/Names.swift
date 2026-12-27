import Foundation

/// Services that know where objects are by their names.
public enum NameService: String, CaseIterable, Sendable {
    /// Of CDS, which asks SIMBAD, NED and VizieR.
    case sesame
    /// Which has what SIMBAD and NED answered before, for when they are down.
    case mast
    case ned

    public struct Object: Equatable, Sendable {
        /// As it is called there, which may be another of its names.
        public let name: String
        public let type: String?
        public let ra, dec: Double

        /// Nil if this cannot be a position.
        init?(name: String, type: String?, ra: Double, dec: Double) {
            guard (0...360).contains(ra), abs(dec) <= 90 else { return nil }
            // Names of SIMBAD are padded, and those that are not of a catalogue are marked
            let words = name.split(separator: " ")
            self.name = words.drop { $0 == "NAME" }.joined(separator: " ")
            (self.type, self.ra, self.dec) = (type?.isEmpty == true ? nil : type, ra, dec)
        }
    }

    public var title: String {
        switch self {
        case .sesame: "Sesame"
        case .mast: "MAST"
        case .ned: "NED"
        }
    }

    /// Whether a text is to be looked for, instead of being a position with a mistake.
    public static func isName(_ text: String) -> Bool { SkyRegion.position(text) == nil && text.contains(where: \.isLetter) }

    public func url(_ name: String) -> URL {
        let name = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let text = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics.intersection(.init(charactersIn: "\u{0}"..."\u{7f}"))) ?? ""
        switch self {
        case .sesame: return URL(string: "https://cds.unistra.fr/cgi-bin/nph-sesame/-oI/SNV?\(text)")!
        case .mast: return URL(string: "https://mastresolver.stsci.edu/Santa-war/query?name=\(text)&outputFormat=json")!
        case .ned: return URL(string: "https://ned.ipac.caltech.edu/srs/ObjectLookup?name=\(text)")!
        }
    }

    /// Nil if the name is not known.
    public func read(_ data: Data) throws -> Object? {
        func decoded<T: Decodable>(_ type: T.Type) throws -> T {
            guard let answer = try? JSONDecoder().decode(type, from: data) else { throw VizieR.Failure("The answer is not understood") }
            return answer
        }
        switch self {
        case .sesame: return try Self.sesame(String(decoding: data, as: UTF8.self))
        case .mast:
            struct Answer: Decodable {
                struct Object: Decodable { let canonicalName: String?, searchString: String?, objectType: String?, ra: Double, decl: Double }
                let resolvedCoordinate: [Object]
            }
            return try decoded(Answer.self).resolvedCoordinate.first.flatMap {
                Object(name: $0.canonicalName ?? $0.searchString ?? "", type: $0.objectType, ra: $0.ra, dec: $0.decl)
            }
        case .ned:
            struct Answer: Decodable {
                struct Preferred: Decodable {
                    struct Position: Decodable { let RA: Double?, Dec: Double? }
                    struct Kind: Decodable { let Value: String? }
                    let Name: String?, Position: Position?, ObjType: Kind?
                }
                let ResultCode: Int, Preferred: Preferred?
            }
            guard let found = try decoded(Answer.self).Preferred, let ra = found.Position?.RA, let dec = found.Position?.Dec else { return nil }
            return Object(name: found.Name ?? "", type: found.ObjType?.Value, ra: ra, dec: dec)
        }
    }

    /// Lines with a letter for what is in them, one service after another.
    private static func sesame(_ text: String) throws -> Object? {
        let lines = text.split(whereSeparator: \.isNewline)
        // Pages with errors come as if all was well
        guard lines.contains(where: { $0.hasPrefix("#") }) else { throw VizieR.Failure("The answer is not understood") }
        guard let first = lines.firstIndex(where: { $0.hasPrefix("%J ") }) else { return nil }
        let numbers = lines[first].dropFirst(3).split(separator: " ").prefix(2).compactMap { Double($0) }
        guard numbers.count == 2 else { throw VizieR.Failure("The answer is not understood") }
        // Of the same service
        let start = lines[..<first].lastIndex { $0.hasPrefix("#=") } ?? 0, end = lines[first...].firstIndex { $0.hasPrefix("#") } ?? lines.endIndex
        func value(_ key: String) -> String? { lines[start..<end].first { $0.hasPrefix(key + " ") }.map { $0.dropFirst(key.count).trimmingCharacters(in: .whitespaces) } }
        return Object(name: value("%I.0") ?? "", type: value("%C.0"), ra: numbers[0], dec: numbers[1])
    }
}
