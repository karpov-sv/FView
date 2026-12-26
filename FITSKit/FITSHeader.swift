import CFITSIO
import Foundation

public struct FITSCard: Sendable {
    /// The whole 80 character record.
    public let raw: String
    /// The CONTINUE records after it, whose text is in the value and the comment too.
    public let continuations: [String]
    public let key: String
    /// Nil for commentary records, whose text is all in `comment`.
    public let value: String?
    public let comment: String

    init(_ raw: String) {
        self.raw = raw
        continuations = []
        // Back to the bytes of the file, never more than the 80 CFITSIO has room for
        var bytes = raw.utf8.count <= 80 ? Array(raw.utf8CString)
            : raw.unicodeScalars.prefix(80).map { CChar(truncatingIfNeeded: $0.value) } + [0]
        var status: Int32 = 0, length: Int32 = 0
        key = cString(Int(FLEN_KEYWORD)) { ffgknm(&bytes, $0, &length, &status) }

        var comment = ""
        status = 0
        let value = cString(Int(FLEN_VALUE)) { value in
            comment = cString(Int(FLEN_COMMENT)) { ffpsvc(&bytes, value, $0, &status) }
        }
        if status != 0 { ffcmsg() }

        if status != 0 || ["COMMENT", "HISTORY", ""].contains(key) || (value.isEmpty && !raw.dropFirst(8).hasPrefix("=")) {
            self.value = nil
            self.comment = String(raw.dropFirst(min(8, max(key.count, 8)))).trimmingTrailingSpaces()
        } else {
            self.value = Self.unquote(value)
            self.comment = comment.trimmingCharacters(in: .whitespaces)
        }
    }

    private init(raw: String, continuations: [String], key: String, value: String, comment: String) {
        (self.raw, self.continuations, self.key, self.value, self.comment) = (raw, continuations, key, value, comment)
    }

    /// This record with the text of a following CONTINUE one added, if that is what it is.
    func continued(by next: FITSCard) -> FITSCard? {
        guard next.key == "CONTINUE", let value = value, value.hasSuffix("&"), raw.contains("'") else { return nil }
        let text = next.raw.dropFirst(8).drop { $0 == " " }
        guard text.first == "'" else { return nil }

        // Up to the closing quote, as doubled ones are a part of the text
        var end = text.index(after: text.startIndex)
        while end < text.endIndex {
            if text[end] == "'" {
                let after = text.index(after: end)
                guard after < text.endIndex, text[after] == "'" else { break }
                end = after
            }
            end = text.index(after: end)
        }
        let quoted = end < text.endIndex ? text[...end] : text[...]
        let note = text[quoted.endIndex...].drop { $0 == " " || $0 == "/" }.trimmingCharacters(in: .whitespaces)
        return FITSCard(raw: raw, continuations: continuations + [next.raw], key: key, value: value.dropLast() + Self.unquote(String(quoted)),
                        comment: [comment, note].filter { !$0.isEmpty }.joined(separator: " "))
    }

    private static func unquote(_ value: String) -> String {
        guard value.hasPrefix("'"), value.count >= 2 else { return value.trimmingCharacters(in: .whitespaces) }
        let inner = value.dropFirst().dropLast(value.hasSuffix("'") ? 1 : 0)
        return String(inner).replacingOccurrences(of: "''", with: "'").trimmingTrailingSpaces()
    }
}

extension String {
    func trimmingTrailingSpaces() -> String {
        var view = Substring(self)
        while view.last == " " { view.removeLast() }
        return String(view)
    }
}

public struct FITSHeader: Sendable {
    /// The records, with long strings split over several of them put together.
    public let cards: [FITSCard]
    /// Number of the records as they are in the file.
    public let recordCount: Int
    private let index: [String: Int]

    init(cards: [FITSCard]) {
        recordCount = cards.count
        var joined: [FITSCard] = []
        for card in cards {
            if let whole = joined.last?.continued(by: card) {
                joined[joined.count - 1] = whole
            } else {
                joined.append(card)
            }
        }
        self.cards = joined
        index = Dictionary(joined.enumerated().map { ($1.key.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The value of a keyword as text; nil when absent or blank.
    public func string(_ key: String) -> String? {
        guard let i = index[key], let value = cards[i].value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The value of a keyword as a number, also when it is written as a string.
    public func double(_ key: String) -> Double? {
        guard let text = string(key) else { return nil }
        return Double(text.uppercased().replacingOccurrences(of: "D", with: "E"))
    }

    /// The text IRAF keeps split over WATj_001, WATj_002...
    func irafAttributes(_ axis: Int) -> String {
        // The 68 characters of a full record matter: its trailing spaces may separate words
        var text = ""
        for i in 1...999 {
            guard let position = index[String(format: "WAT%d_%03d", axis, i)],
                  let value = cards[position].value else { break }
            let full = cards[position].raw.count >= 80 && cards[position].raw.hasSuffix("'")
            text += full ? value.padding(toLength: max(68, value.count), withPad: " ", startingAt: 0) : value
        }
        return text
    }
}

/// A name reduced to lowercase words joined by underscores.
func normalizeName(_ name: String) -> String {
    name.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "_")
}
