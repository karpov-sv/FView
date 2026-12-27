import Foundation

/// Reads the tables of a VOTable file, with the data either as text or in one of the binary forms.
struct VOTable {
    private struct Field {
        let name: String
        let type: String
        let unit: String?
        var comment: String?
        var null: Int64?
        /// Values in a cell, all of them together. Nil if it differs.
        let count: Int?

        var isText: Bool { type == "char" || type == "unicodeChar" }

        func column() -> NewColumn {
            let kind: NewColumn.Kind
            switch type {
            case "unsignedByte", "short", "int", "long": kind = .integer
            case "float", "floatComplex": kind = .float
            case "double", "doubleComplex": kind = .real
            case "boolean", "bit": kind = .logical
            default: kind = .text
            }
            guard let count, count > 0 || kind == .text else {
                return NewColumn(name: name, unit: unit, comment: comment, kind: kind == .logical ? .integer : kind, isList: kind != .text, null: null)
            }
            return NewColumn(name: name, unit: unit, comment: comment, kind: kind, count: type.hasSuffix("Complex") ? 2 * count : count, null: null)
        }
    }

    private enum Token {
        case open(Bytes, attributes: Bytes, isEmpty: Bool)
        case close(Bytes)
        case text(Bytes, isLiteral: Bool)
    }

    private let bytes: Bytes
    private var position = 0

    /// - Parameter bytes: The whole file, with a zero after it.
    static func read(_ bytes: Bytes) throws -> [NewTable] {
        var reader = VOTable(bytes: bytes)
        return try reader.read()
    }

    private init(bytes: Bytes) { self.bytes = bytes }

    private mutating func read() throws -> [NewTable] {
        var tables: [NewTable] = [], fields: [Field] = [], columns: [NewColumn] = []
        var name = "", isInField = false, isDescription = false, next = 0
        var cell: [UInt8] = [], direct: Bytes?, isInCell = false, isBinary2 = false, failure = ""
        while let token = nextToken() {
            switch token {
            case .open(let tag, let attributes, let isEmpty):
                if equals(tag, "TD") {
                    (direct, isInCell) = (nil, !isEmpty)
                    cell.removeAll(keepingCapacity: true)
                    if isEmpty, next < columns.count {
                        columns[next].appendUndefined()
                        next += 1
                    }
                } else if equals(tag, "TR") {
                    next = 0
                } else if equals(tag, "TABLE") {
                    name = attribute("name", attributes) ?? attribute("ID", attributes) ?? ""
                    (fields, columns) = ([], [])
                } else if equals(tag, "FIELD") {
                    fields.append(try field(attributes, number: fields.count + 1))
                    isInField = !isEmpty
                } else if equals(tag, "VALUES"), isInField, !fields.isEmpty {
                    fields[fields.count - 1].null = attribute("null", attributes).flatMap { Int64($0) }
                } else if equals(tag, "DESCRIPTION") {
                    isDescription = isInField && !isEmpty
                } else if equals(tag, "DATA") {
                    columns = fields.map { $0.column() }
                } else if equals(tag, "BINARY") || equals(tag, "BINARY2") {
                    isBinary2 = tag.count == 7
                } else if equals(tag, "STREAM"), !isEmpty || attribute("href", attributes) != nil {
                    if attribute("href", attributes) != nil { throw FITSError("The data of this table are in another file") }
                    try readStream(fields, columns, isBinary2: isBinary2, encoding: attribute("encoding", attributes))
                } else if equals(tag, "FITS") {
                    throw FITSError("VOTables with a FITS file in them cannot be opened")
                } else if equals(tag, "INFO"), attribute("name", attributes) == "QUERY_STATUS", attribute("value", attributes) == "ERROR" {
                    failure = "This is a report of an error, and not a table"
                }
            case .close(let tag):
                if equals(tag, "TD"), isInCell {
                    isInCell = false
                    if next < columns.count {
                        if let direct { append(trimmed(direct), fields[next], columns[next]) } else {
                            cell.append(0)
                            cell.withUnsafeBufferPointer { append(trimmed(Bytes(rebasing: $0.dropLast())), fields[next], columns[next]) }
                        }
                        next += 1
                    }
                } else if equals(tag, "TR") {
                    while next < columns.count {
                        columns[next].appendUndefined()
                        next += 1
                    }
                } else if equals(tag, "FIELD") {
                    isInField = false
                } else if equals(tag, "DESCRIPTION") {
                    isDescription = false
                } else if equals(tag, "TABLE"), !fields.isEmpty {
                    if columns.isEmpty { columns = fields.map { $0.column() } }
                    tables.append(NewTable(name: name.isEmpty ? "Table \(tables.count + 1)" : name, columns: columns))
                }
            case .text(let text, let isLiteral):
                if isInCell {
                    if direct == nil, cell.isEmpty, isLiteral || !text.contains(38) { direct = text } else {
                        if let direct { cell.append(contentsOf: direct) }
                        direct = nil
                        cell.append(contentsOf: isLiteral ? Array(text) : Self.decoded(text))
                    }
                } else if isDescription, !fields.isEmpty {
                    let old = fields[fields.count - 1].comment ?? ""
                    fields[fields.count - 1].comment = old + String(decoding: Self.decoded(text), as: UTF8.self).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                }
            }
        }
        guard !tables.isEmpty else { throw FITSError(failure.isEmpty ? "There are no tables in this file" : failure) }
        return tables
    }

    private func field(_ attributes: Bytes, number: Int) throws -> Field {
        // "8", "*", "8*" or "2x3"; without it there is a single value
        let size = attribute("arraysize", attributes)
        // Not more than there may be in the whole file as bits, but for empty tables
        let most = max(1_000_000, 8 * bytes.count)
        var count: Int? = size?.contains("*") == true ? nil : 1
        for length in size?.split(separator: "x") ?? [] where count != nil {
            let (product, isOver) = count!.multipliedReportingOverflow(by: max(0, Int(length) ?? 0))
            guard !isOver, product <= most else { throw FITSError("The cells of this table are too large") }
            count = product
        }
        return Field(name: attribute("name", attributes) ?? attribute("ID", attributes) ?? "col\(number)", type: attribute("datatype", attributes) ?? "char",
                     unit: attribute("unit", attributes), count: count)
    }

    private func append(_ text: Bytes, _ field: Field, _ column: NewColumn) {
        if column.isList {
            for value in text.split(whereSeparator: isSpace) {
                let value = Bytes(rebasing: value)
                if field.type == "boolean" { column.append(parseLogical(value).map { $0 ? 1 : 0 }) } else { column.append(parsing: value) }
            }
            column.endList()
            return
        }
        guard column.count > 1 else {
            column.append(parsing: text)
            return
        }
        let values = text.split(whereSeparator: isSpace)
        guard values.count == column.count else {
            column.appendUndefined()
            return
        }
        for value in values { column.append(parsing: Bytes(rebasing: value)) }
    }

    // MARK: Binary data

    private mutating func readStream(_ fields: [Field], _ columns: [NewColumn], isBinary2: Bool, encoding: String?) throws {
        guard encoding == nil || encoding == "base64" else { throw FITSError("Data with the encoding \(encoding ?? "") cannot be read") }
        guard case .text(let text, _) = nextToken() else { return }
        guard !fields.isEmpty, columns.count == fields.count else { throw FITSError("The data of the table are not in their place") }
        guard let data = Data(base64Encoded: Data(buffer: text), options: .ignoreUnknownCharacters) else { throw FITSError("The data of the table are damaged") }
        try data.withUnsafeBytes { data in
            var at = 0
            func take(_ count: Int) throws -> UnsafeRawBufferPointer {
                guard count >= 0, count <= data.count - at else { throw FITSError("The data of the table end too early") }
                defer { at += count }
                return UnsafeRawBufferPointer(rebasing: data[at..<(at + count)])
            }
            while at < data.count {
                let start = at
                let undefined = isBinary2 ? try take((fields.count + 7) / 8) : nil
                for (i, field) in fields.enumerated() {
                    let count = try field.count ?? Int(take(4).loadUnaligned(as: UInt32.self).bigEndian)
                    let size = Self.sizes[field.type] ?? 1
                    let cell = try take(field.type == "bit" ? (count + 7) / 8 : count * size)
                    if let undefined, undefined[i / 8] & (128 >> UInt8(i % 8)) != 0 { columns[i].appendUndefined() } else { Self.append(cell, field, count, columns[i]) }
                }
                // There would be no end of them
                guard at > start else { throw FITSError("The rows of the table are empty") }
            }
        }
    }

    private static let sizes = ["short": 2, "int": 4, "long": 8, "unicodeChar": 2, "float": 4, "double": 8, "floatComplex": 8, "doubleComplex": 16]

    private static func append(_ cell: UnsafeRawBufferPointer, _ field: Field, _ count: Int, _ column: NewColumn) {
        if field.isText {
            if field.type == "char" {
                column.append(text: withoutPadding(cell.prefix { $0 != 0 }))
            } else {
                let units = (0..<count).map { cell.loadUnaligned(fromByteOffset: 2 * $0, as: UInt16.self).bigEndian }.prefix { $0 != 0 }
                column.append(text: withoutPadding(String(decoding: units, as: UTF16.self).utf8))
            }
            return
        }
        func integer(_ i: Int) -> Int64 {
            switch field.type {
            case "short": return Int64(Int16(bitPattern: cell.loadUnaligned(fromByteOffset: 2 * i, as: UInt16.self).bigEndian))
            case "int": return Int64(Int32(bitPattern: cell.loadUnaligned(fromByteOffset: 4 * i, as: UInt32.self).bigEndian))
            case "long": return Int64(bitPattern: cell.loadUnaligned(fromByteOffset: 8 * i, as: UInt64.self).bigEndian)
            default: return Int64(cell[i])
            }
        }
        func float(_ i: Int) -> Float { Float(bitPattern: cell.loadUnaligned(fromByteOffset: 4 * i, as: UInt32.self).bigEndian) }
        func double(_ i: Int) -> Double { Double(bitPattern: cell.loadUnaligned(fromByteOffset: 8 * i, as: UInt64.self).bigEndian) }
        /// Nil if it is neither.
        func logical(_ i: Int) -> Bool? {
            // Those writing a single bit do not agree on which one it is
            if field.type == "bit" { return count == 1 ? cell[0] != 0 : cell[i / 8] & (128 >> UInt8(i % 8)) != 0 }
            return [84, 116, 49].contains(cell[i]) ? true : [70, 102, 48].contains(cell[i]) ? false : nil
        }
        let values = field.type.hasSuffix("Complex") ? 2 * count : count
        switch (field.type, column.kind == .text) {
        case ("float", false), ("floatComplex", false): for i in 0..<values { column.append(Double(float(i))) }
        case ("double", false), ("doubleComplex", false): for i in 0..<values { column.append(double(i)) }
        case ("boolean", false), ("bit", false): for i in 0..<values { column.append(logical(i).map { $0 ? 1 : 0 }) }
        case (_, false): for i in 0..<values { column.append(integer(i)) }
        case (_, true): column.append(text: (0..<values).map { "\(integer($0))" }.joined(separator: " ").utf8)
        }
        if column.isList { column.endList() }
    }

    private static func withoutPadding(_ text: some BidirectionalCollection<UInt8>) -> some Collection<UInt8> {
        text.prefix(upTo: text.lastIndex { $0 != 32 }.map(text.index(after:)) ?? text.startIndex)
    }

    // MARK: XML

    private func find(_ byte: UInt8, from start: Int) -> Int? {
        guard start < bytes.count, let base = bytes.baseAddress, let found = memchr(base + start, Int32(byte), bytes.count - start) else { return nil }
        return UnsafeRawPointer(found) - UnsafeRawPointer(base)
    }

    private func starts(_ text: StaticString, at position: Int) -> Bool {
        position + text.utf8CodeUnitCount <= bytes.count && memcmp(bytes.baseAddress! + position, text.utf8Start, text.utf8CodeUnitCount) == 0
    }

    /// The position after a text, or the end of the file.
    private func after(_ text: StaticString, from start: Int) -> Int {
        var i = start
        while let found = find(text.utf8Start.pointee, from: i) {
            if starts(text, at: found) { return found + text.utf8CodeUnitCount }
            i = found + 1
        }
        return bytes.count
    }

    private func slice(_ start: Int, _ end: Int) -> Bytes { Bytes(rebasing: bytes[start..<max(start, end)]) }

    private mutating func nextToken() -> Token? {
        while position < bytes.count {
            let start = position
            guard bytes[start] == UInt8(ascii: "<") else {
                position = find(UInt8(ascii: "<"), from: start) ?? bytes.count
                return .text(slice(start, position), isLiteral: false)
            }
            if starts("<!--", at: start) {
                position = after("-->", from: start + 4)
                continue
            }
            if starts("<![CDATA[", at: start) {
                position = after("]]>", from: start + 9)
                return .text(slice(start + 9, position - 3), isLiteral: true)
            }
            // A sign may also be in an attribute
            var end = start + 1, quote: UInt8 = 0
            while end < bytes.count, quote != 0 || bytes[end] != UInt8(ascii: ">") {
                if quote != 0 { if bytes[end] == quote { quote = 0 } } else if bytes[end] == 34 || bytes[end] == 39 { quote = bytes[end] }
                end += 1
            }
            position = min(end + 1, bytes.count)
            guard start + 1 < end, bytes[start + 1] != UInt8(ascii: "?"), bytes[start + 1] != UInt8(ascii: "!") else { continue }
            let isClosing = bytes[start + 1] == UInt8(ascii: "/"), isEmpty = !isClosing && bytes[end - 1] == UInt8(ascii: "/")
            var first = start + (isClosing ? 2 : 1), last = first
            while last < end, !isSpace(bytes[last]), bytes[last] != UInt8(ascii: "/") {
                // Names may have a prefix
                if bytes[last] == UInt8(ascii: ":") { first = last + 1 }
                last += 1
            }
            let name = slice(first, last)
            return isClosing ? .close(name) : .open(name, attributes: slice(last, isEmpty ? end - 1 : end), isEmpty: isEmpty)
        }
        return nil
    }

    private func attribute(_ name: String, _ attributes: Bytes) -> String? {
        var i = 0
        while i < attributes.count {
            while i < attributes.count, isSpace(attributes[i]) { i += 1 }
            let start = i
            while i < attributes.count, attributes[i] != UInt8(ascii: "=") { i += 1 }
            let key = String(decoding: attributes[start..<i], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            while i < attributes.count, attributes[i] != 34, attributes[i] != 39 { i += 1 }
            guard i < attributes.count else { return nil }
            let quote = attributes[i], first = i + 1
            i = first
            while i < attributes.count, attributes[i] != quote { i += 1 }
            if key == name { return String(decoding: Self.decoded(Bytes(rebasing: attributes[first..<i])), as: UTF8.self) }
            i += 1
        }
        return nil
    }

    private static func decoded(_ text: Bytes) -> [UInt8] {
        guard text.contains(38) else { return Array(text) }
        let string = String(decoding: text, as: UTF8.self).replacing(#/&(#x?)?(\w+);/#) { match -> String in
            if let sign = match.1 { return UInt32(match.2, radix: sign == "#x" ? 16 : 10).flatMap(Unicode.Scalar.init).map { String($0) } ?? "" }
            return ["lt": "<", "gt": ">", "amp": "&", "quot": "\"", "apos": "'"][match.2] ?? String(match.0)
        }
        return Array(string.utf8)
    }
}
