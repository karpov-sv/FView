import Foundation

/// Reads tables of text: with commas, tabs or other characters between the values, or aligned with spaces.
///
/// The names of the columns are from the first line if it has no numbers, or from the comments before the data: the last of those,
/// or the lists that SExtractor and ECSV have.
struct TextTable {
    private struct Field {
        let start, end: Int
        /// Whether there are doubled quotes in it.
        var isEscaped = false
    }

    private static let space = UInt8(ascii: " "), quote = UInt8(ascii: "\"")

    private let bytes: Bytes
    private var delimiter = space

    /// A column in a list of them.
    struct Listed {
        let number: Int
        let name: String
        var unit: String?
        var comment: String?
        var isText = false
    }

    private struct Named {
        let name: String
        var unit: String?
        var comment: String?
        var isText = false
    }

    /// - Parameter bytes: The whole file, with a zero after it.
    static func read(_ bytes: Bytes, name: String, type: String) throws -> NewTable {
        var reader = TextTable(bytes: bytes)
        return try reader.read(name: name, type: type)
    }

    private init(bytes: Bytes) { self.bytes = bytes }

    private mutating func read(name: String, type: String) throws -> NewTable {
        let comments = comments()
        delimiter = findDelimiter(type, comments)
        // Where each of the first lines ends too, for the data to be read from after those that are not data
        var first: [(fields: [Field], end: Int)] = []
        scan { fields, end in
            first.append((fields, end))
            return first.count < 50
        }
        guard !first.isEmpty else { throw FITSError("There is no table in this file") }

        let listed = Self.extended(comments) ?? Self.sextractor(comments)
        let isExtended = Self.extended(comments) != nil
        let hasHeader = isExtended || !first[0].fields.contains { parseReal(content($0)) != nil }
        var names: [Named], start = 0
        if hasHeader {
            names = first[0].fields.map { Named(name: text($0)) }
            start = first[0].end
            // VizieR has units and a line of dashes after the names
            func isRule(_ i: Int) -> Bool {
                first.count > i && first[i].fields.contains { $0.end - $0.start > 1 } && first[i].fields.allSatisfy { content($0).allSatisfy { $0 == 45 } }
            }
            if let rule = [1, 2].first(where: isRule) {
                if rule == 2 { for (i, field) in first[1].fields.enumerated() where i < names.count { names[i].unit = text(field) } }
                start = first[rule].end
            }
            if let listed, isExtended {
                let known = Dictionary(listed.map { ($0.name, Named(name: $0.name, unit: $0.unit, comment: $0.comment, isText: $0.isText)) }, uniquingKeysWith: { a, _ in a })
                names = names.map { known[$0.name] ?? $0 }
            }
        } else {
            // As many as most of the lines have
            let counts = Dictionary(first.map { ($0.fields.count, 1) }, uniquingKeysWith: +)
            let count = counts.max { ($0.value, $0.key) < ($1.value, $1.key) }!.key
            names = listed.map { Self.expanded($0, to: count) } ?? commentedHeader(comments, count: count) ?? (1...count).map { Named(name: "col\($0)") }
        }
        for i in names.indices where names[i].name.isEmpty { names[i] = Named(name: "col\(i + 1)", unit: names[i].unit) }

        let kinds = findKinds(names, from: start)
        let columns = zip(names, kinds).map { NewColumn(name: $0.name, unit: $0.unit, comment: $0.comment, kind: $1) }
        var irregular = 0
        scan(from: start) { fields, _ in
            if fields.count < columns.count || fields.dropFirst(columns.count).contains(where: { $0.end > $0.start }) { irregular += 1 }
            for (i, column) in columns.enumerated() {
                guard i < fields.count else {
                    column.appendUndefined()
                    continue
                }
                if fields[i].isEscaped, column.kind == .text { column.append(text: unescaped(fields[i])) } else { column.append(parsing: content(fields[i])) }
            }
            return true
        }
        return NewTable(name: name, columns: columns,
                        problem: irregular == 0 ? nil : "\(irregular) line\(irregular == 1 ? " does" : "s do") not have \(columns.count) values")
    }

    // MARK: Lines

    private func content(_ field: Field) -> Bytes { Bytes(rebasing: bytes[field.start..<field.end]) }

    private func unescaped(_ field: Field) -> [UInt8] {
        var result: [UInt8] = [], isSecond = false
        for byte in content(field) {
            if byte == Self.quote, isSecond {
                isSecond = false
                continue
            }
            isSecond = byte == Self.quote
            result.append(byte)
        }
        return result
    }

    private func text(_ field: Field) -> String {
        String(decoding: field.isEscaped ? unescaped(field) : Array(content(field)), as: UTF8.self)
    }

    private func isLineEnd(_ byte: UInt8) -> Bool { byte == 10 || byte == 13 }

    /// Goes through the lines with something in them, except for the comments. Stops when told so.
    private func scan(from start: Int = 0, _ body: ([Field], _ end: Int) -> Bool) {
        let count = bytes.count, isAligned = delimiter == Self.space
        func isBlank(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 && delimiter != 9 }
        var i = start, fields: [Field] = []
        while i < count {
            while i < count, isBlank(bytes[i]) || isLineEnd(bytes[i]) { i += 1 }
            guard i < count else { return }
            if bytes[i] == UInt8(ascii: "#") {
                while i < count, !isLineEnd(bytes[i]) { i += 1 }
                continue
            }
            fields.removeAll(keepingCapacity: true)
            while true {
                while i < count, isBlank(bytes[i]) { i += 1 }
                if isAligned, i >= count || isLineEnd(bytes[i]) { break }
                if i < count, bytes[i] == Self.quote, let field = quoted(at: i) {
                    fields.append(field)
                    i = field.end + 1
                    // Anything between the quotes and the delimiter has no meaning
                    while i < count, !isLineEnd(bytes[i]), isAligned ? !isBlank(bytes[i]) : bytes[i] != delimiter { i += 1 }
                } else {
                    let first = i
                    while i < count, !isLineEnd(bytes[i]), isAligned ? !isBlank(bytes[i]) : bytes[i] != delimiter { i += 1 }
                    var last = i
                    while last > first, isBlank(bytes[last - 1]) { last -= 1 }
                    fields.append(Field(start: first, end: last))
                }
                if i >= count || isLineEnd(bytes[i]) { break }
                if !isAligned { i += 1 }
            }
            if !body(fields, i) { return }
        }
    }

    /// The text in quotes, which may have the delimiter and ends of lines in it. Nil if it does not end.
    private func quoted(at start: Int) -> Field? {
        var i = start + 1, isEscaped = false
        // A quote may also be just a quote
        let limit = min(bytes.count, start + 100_000)
        while i < limit {
            if bytes[i] == Self.quote {
                guard i + 1 < bytes.count, bytes[i + 1] == Self.quote else { return Field(start: start + 1, end: i, isEscaped: isEscaped) }
                isEscaped = true
                i += 1
            }
            i += 1
        }
        return nil
    }

    // MARK: Format

    private func findDelimiter(_ type: String, _ comments: [String]) -> UInt8 {
        let comma = UInt8(ascii: ","), others = [UInt8(ascii: ";"), UInt8(ascii: "|"), Self.space]
        if type == "ecsv" { return comments.contains { $0.hasPrefix("delimiter:") && $0.contains(",") } ? comma : Self.space }
        let candidates = type == "csv" ? [comma, 9] + others : [9, comma] + others
        // The first one that divides nearly all the lines into the same number of values
        return candidates.first { candidate in
            var reader = self, counts: [Int: Int] = [:], lines = 0
            reader.delimiter = candidate
            reader.scan { fields, _ in
                counts[fields.count, default: 0] += 1
                lines += 1
                return lines < 50
            }
            guard let most = counts.max(by: { $0.value < $1.value }) else { return false }
            return most.key > 1 && Double(most.value) >= 0.8 * Double(lines)
        } ?? (type == "csv" ? comma : Self.space)
    }

    private func findKinds(_ names: [Named], from start: Int) -> [NewColumn.Kind] {
        struct Guess { var isInteger = true, isReal = true, isLogical = true, isEmpty = true }
        var guesses = names.map { $0.isText ? Guess(isInteger: false, isReal: false, isLogical: false) : Guess() }
        scan(from: start) { fields, _ in
            for i in 0..<min(fields.count, guesses.count) where guesses[i].isReal || guesses[i].isLogical {
                let value = content(fields[i])
                if isUndefined(value) { continue }
                guesses[i].isEmpty = false
                if guesses[i].isLogical, !equals(value, "true"), !equals(value, "false") { guesses[i].isLogical = false }
                guard guesses[i].isReal else { continue }
                if isWhole(value) {
                    // Too long for a number: an identifier, to stay as it is
                    if guesses[i].isInteger, parseInteger(value) == nil { (guesses[i].isInteger, guesses[i].isReal) = (false, false) }
                } else {
                    guesses[i].isInteger = false
                    if parseReal(value) == nil { guesses[i].isReal = false }
                }
            }
            return true
        }
        return guesses.map { $0.isEmpty ? .text : $0.isInteger ? .integer : $0.isReal ? .real : $0.isLogical ? .logical : .text }
    }

    // MARK: Comments

    /// Those before the data, without the signs.
    private func comments() -> [String] {
        var result: [String] = [], i = 0
        while i < bytes.count {
            while i < bytes.count, isSpace(bytes[i]) { i += 1 }
            guard i < bytes.count, bytes[i] == UInt8(ascii: "#") else { break }
            let start = i + 1
            while i < bytes.count, !isLineEnd(bytes[i]) { i += 1 }
            result.append(String(decoding: bytes[start..<i], as: UTF8.self).trimmingCharacters(in: .whitespaces))
        }
        return result
    }

    /// The last comment, if it looks like names of that many columns.
    private func commentedHeader(_ comments: [String], count: Int) -> [Named]? {
        for comment in comments.reversed() where !comment.isEmpty {
            var line = Array(comment.utf8)
            line.append(0)
            let names = line.withUnsafeBufferPointer { line -> [Named]? in
                var reader = TextTable(bytes: Bytes(rebasing: line.dropLast())), result: [Named]?
                for delimiter in [delimiter, Self.space] where result == nil {
                    reader.delimiter = delimiter
                    reader.scan { fields, _ in
                        if fields.count == count, !fields.contains(where: { parseReal(reader.content($0)) != nil }) {
                            result = fields.map { Named(name: reader.text($0)) }
                        }
                        return false
                    }
                }
                return result
            }
            if let names { return names }
        }
        return nil
    }

    /// Of SExtractor: "1 NUMBER Running object number [unit]". Numbers left out are of the columns with several values.
    private static func sextractor(_ comments: [String]) -> [Listed]? {
        let found = comments.compactMap { comment -> Listed? in
            guard let match = comment.wholeMatch(of: #/(\d+)\s+([A-Za-z_]\S*)(?:\s.*?)?(?:\[([^\]]*)\])?\s*/#), let number = Int(match.1) else { return nil }
            return Listed(number: number, name: String(match.2), unit: match.3.map(String.init))
        }
        guard found.first?.number == 1, zip(found, found.dropFirst()).allSatisfy({ $0.number < $1.number }) else { return nil }
        return found
    }

    private static func expanded(_ listed: [Listed], to count: Int) -> [Named] {
        (1...count).map { number in
            guard let last = listed.last(where: { $0.number <= number }) else { return Named(name: "col\(number)") }
            return Named(name: number == last.number ? last.name : "\(last.name)_\(number - last.number)", unit: last.unit)
        }
    }

    /// Of ECSV: "- {name: ra, unit: deg, datatype: float64}".
    private static func extended(_ comments: [String]) -> [Listed]? {
        guard comments.first?.hasPrefix("%ECSV") == true else { return nil }
        return listed(comments)
    }

    /// The lines like that, of which the long ones may go on in the next line.
    static func listed(_ lines: [String]) -> [Listed] {
        var whole: [String] = []
        for line in lines {
            let text = line.trimmingCharacters(in: .whitespaces)
            if let last = whole.last, !last.hasSuffix("}") { whole[whole.count - 1] = last + " " + text } else if text.hasPrefix("- {") { whole.append(text) }
        }
        func value(_ key: String, _ line: String) -> String? {
            guard let match = line.firstMatch(of: try! Regex("[{,]\\s*\(key):\\s*(?:'([^']*)'|\"([^\"]*)\"|([^,}]*))")) else { return nil }
            return (1...3).lazy.compactMap { match.output[$0].substring }.first.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        return whole.enumerated().compactMap { i, line in
            value("name", line).map { Listed(number: i + 1, name: $0, unit: value("unit", line), comment: value("description", line), isText: value("datatype", line) == "string") }
        }
    }
}
