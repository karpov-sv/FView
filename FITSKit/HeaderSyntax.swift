import Foundation

/// The parts of a record of a header, to be shown in different colours.
public enum HeaderSyntax {
    public enum Part: Sendable { case keyword, commentaryKeyword, sign, value, comment }

    /// - Parameter record: As it is in the file. Spaces around the parts may be in none of them.
    public static func parts(of record: String) -> [(part: Part, range: Range<String.Index>)] {
        let name = record.index(record.startIndex, offsetBy: 8, limitedBy: record.endIndex) ?? record.endIndex
        let keyword = record[..<name].trimmingCharacters(in: .whitespaces)
        var start = name, parts: [(Part, Range<String.Index>)] = []
        if keyword == "HIERARCH", let sign = record.firstIndex(of: "=") {
            start = record.index(after: sign)
            parts = [(.keyword, record.startIndex..<sign), (.sign, sign..<start)]
        } else if !["COMMENT", "HISTORY", ""].contains(keyword), record[name...].hasPrefix("=") {
            start = record.index(after: name)
            parts = [(.keyword, record.startIndex..<name), (.sign, name..<start)]
        } else if keyword == "CONTINUE" {
            parts = [(.keyword, record.startIndex..<name)]
        } else {
            return [(.commentaryKeyword, record.startIndex..<name), (.comment, name..<record.endIndex)].filter { !$0.1.isEmpty }
        }

        // A slash in quotes is of the value, and a doubled quote does not end it
        var isQuoted = false
        let slash = record[start...].firstIndex { character in
            if character == "'" { isQuoted.toggle() }
            return character == "/" && !isQuoted
        } ?? record.endIndex
        parts += [(.value, start..<slash), (.comment, slash..<record.endIndex)]
        return parts.filter { !$0.1.isEmpty }
    }
}
