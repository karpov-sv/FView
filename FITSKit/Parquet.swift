import Foundation

/// Reads the tables of Parquet files.
///
/// Fields of structures become columns of their own. Lists that are of the same length everywhere become arrays.
struct Parquet {
    /// How the values are to be understood.
    enum Meaning: Equatable {
        case integer(bits: Int, isSigned: Bool), real, float, half, logical, text, unknown, bytes, date, timestamp(perSecond: Int64), decimal(scale: Int), oldTimestamp

        var isNumber: Bool {
            switch self {
            case .integer, .real, .float, .half, .decimal: return true
            default: return false
            }
        }
    }

    /// A column with values.
    private struct Leaf {
        let path: [String], name: String
        /// Of the values as they are stored: 0 for logical, 1, 2, 3 for integers of 32, 64 and 96 bits, 4 and 5 for real, 6 for bytes, 7 for bytes of the same length.
        let type: Int
        let length: Int
        let meaning: Meaning
        /// The highest levels of definition and of repetition, and that of definition for the innermost list to have something in it.
        let defined, repeated, listed: Int
    }

    /// Values as they are stored, the undefined ones left out.
    struct Values {
        var integers: [Int64] = []
        var reals: [Double] = []
        var bytes: [UInt8] = [], ends: [Int] = []

        var count: Int { integers.count + reals.count + ends.count }

        func slice(_ i: Int) -> ArraySlice<UInt8> { bytes[(i == 0 ? 0 : ends[i - 1])..<ends[i]] }

        mutating func append(_ slice: some Sequence<UInt8>) {
            bytes.append(contentsOf: slice)
            ends.append(bytes.count)
        }

        mutating func append(_ other: Values) {
            integers.append(contentsOf: other.integers)
            reals.append(contentsOf: other.reals)
            let start = bytes.count
            bytes.append(contentsOf: other.bytes)
            ends.append(contentsOf: other.ends.lazy.map { $0 + start })
        }
    }

    private static let damaged = FITSError("The Parquet file is damaged")

    private let bytes: Bytes
    private var leaves: [Leaf] = []
    private var schema: [Thrift] = []
    private var groups: [Thrift] = []
    private var rowCount = 0
    /// Units and descriptions.
    private var known: [String: TextTable.Listed] = [:]

    static func read(_ bytes: Bytes, name: String) throws -> NewTable {
        let reader = try Parquet(bytes: bytes)
        return NewTable(name: name, columns: try concurrently(reader.leaves.count) { i in
            let leaf = reader.leaves[i], (values, defined, repeated) = try reader.readValues(i)
            return try column(name: leaf.name, leaf.meaning, values, defined: defined, repeated: repeated, highest: (leaf.defined, leaf.repeated, leaf.listed),
                              rowCount: reader.rowCount, known: reader.known[leaf.name])
        })
    }

    /// The same of several files. Those that cannot be read are left out.
    static func readParts(_ files: [URL], _ failed: inout [(url: URL, error: Error)]) throws -> [NewColumn] {
        var tables: [(rowCount: Int, columns: [ColumnParts])] = []
        for file in files {
            do {
                let data = try Data(contentsOf: file, options: .alwaysMapped)
                tables.append(try data.withUnsafeBytes { data in
                    let reader = try Parquet(bytes: data.bindMemory(to: UInt8.self))
                    return (reader.rowCount, try concurrently(reader.leaves.count) { i in
                        let leaf = reader.leaves[i], (values, defined, repeated) = try reader.readValues(i)
                        return try ColumnParts(name: leaf.name, leaf.meaning, values, defined: defined, repeated: repeated,
                                               highest: (leaf.defined, leaf.repeated, leaf.listed), rowCount: reader.rowCount, known: reader.known[leaf.name])
                    })
                })
            } catch { failed.append((file, error)) }
        }
        return try ColumnParts.joined(tables, keepsLists: false)
    }

    private init(bytes: Bytes) throws {
        self.bytes = bytes
        let count = bytes.count
        guard count > 12, bytes[(count - 4)...].elementsEqual("PAR1".utf8) else { throw FITSError("The Parquet file is not complete, or is encrypted") }
        let length = Int(try load(bytes, count - 8, as: UInt32.self))
        guard length <= count - 12 else { throw Self.damaged }
        var at = count - 8 - length
        let file = try Thrift.read(Bytes(rebasing: bytes[..<(count - 8)]), &at)
        schema = file[2].list
        guard !schema.isEmpty else { throw Self.damaged }
        var next = 1
        for _ in 0..<max(schema[0][5].integer ?? 0, 0) { try addLeaves(&next, path: [], names: [], defined: 0, repeated: 0, listed: 0) }
        (rowCount, groups) = (file[3].integer ?? 0, file[4].list)
        guard rowCount >= 0, groups.reduce(0, { $0 &+ ($1[3].integer ?? 0) }) == rowCount, groups.allSatisfy({ $0[3].integer ?? 0 >= 0 }) else { throw Self.damaged }
        guard rowCount.multipliedReportingOverflow(by: 8 * max(leaves.count, 1)).partialValue < ProcessInfo.processInfo.physicalMemory,
              !rowCount.multipliedReportingOverflow(by: 8 * max(leaves.count, 1)).overflow else {
            throw FITSError("The table is too large to be opened: \(rowCount) rows × \(leaves.count) columns")
        }

        // Units and descriptions, as astropy puts them there
        if let text = file[5].list.first(where: { $0[1].text == "table_meta_yaml" })?[2].text {
            known = Dictionary(TextTable.listed(text.components(separatedBy: "\n")).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }

    // MARK: Schema

    private mutating func addLeaves(_ next: inout Int, path: [String], names: [String], defined: Int, repeated: Int, listed: Int,
                                    isUnnamed: Bool = false, depth: Int = 0) throws {
        guard next < schema.count, depth < 40 else { throw Self.damaged }
        let node = schema[next], name = node[4].text ?? "", children = node[5].integer ?? 0
        next += 1
        guard children >= 0 else { throw Self.damaged }
        let path = path + [name], names = isUnnamed ? names : names + [name]
        let isRepeated = node[3].integer == 2, defined = defined + (node[3].integer ?? 0 > 0 ? 1 : 0), repeated = repeated + (isRepeated ? 1 : 0)
        let listed = isRepeated ? defined : listed
        guard children == 0 else {
            let converted = node[6].integer, isList = converted == 3 || node[10].has(3), isMap = converted == 1 || converted == 2 || node[10].has(2)
            for _ in 0..<children {
                guard next < schema.count else { throw Self.damaged }
                let child = schema[next], isWrapper = (isList || isMap) && child[3].integer == 2
                // The names between that of the list and those in its elements tell nothing
                let isElement = isUnnamed && isRepeated && children == 1 && ["element", "item", "array_element", "array"].contains(child[4].text)
                try addLeaves(&next, path: path, names: names, defined: defined, repeated: repeated, listed: listed,
                              isUnnamed: isWrapper || isElement, depth: depth + 1)
            }
            return
        }
        guard let type = node[1].integer, (0...7).contains(type) else { throw Self.damaged }
        leaves.append(Leaf(path: path, name: names.joined(separator: "."), type: type, length: node[2].integer ?? 0, meaning: Self.meaning(node, type),
                           defined: defined, repeated: repeated, listed: listed))
    }

    private static func meaning(_ node: Thrift, _ type: Int) -> Meaning {
        let logical = node[10], converted = node[6].integer
        switch type {
        case 0: return .logical
        case 1, 2:
            if logical.has(5) || converted == 5 { return .decimal(scale: logical[5][1].integer ?? node[7].integer ?? 0) }
            if logical.has(6) || converted == 6 { return .date }
            if logical.has(8) { return .timestamp(perSecond: logical[8][2].has(1) ? 1000 : logical[8][2].has(2) ? 1_000_000 : 1_000_000_000) }
            if converted == 9 { return .timestamp(perSecond: 1000) }
            if converted == 10 { return .timestamp(perSecond: 1_000_000) }
            if logical.has(10) { 
                let bits = logical[10][1].integer ?? 64
                return .integer(bits: [8, 16, 32].contains(bits) ? bits : 64, isSigned: logical[10][2].integer != 0)
            }
            if let converted, (11...14).contains(converted) { return .integer(bits: 8 << (converted - 11), isSigned: false) }
            return .integer(bits: type == 1 ? 32 : 64, isSigned: true)
        case 3: return .oldTimestamp
        case 4: return .float
        case 5: return .real
        default:
            if logical.has(5) || converted == 5 { return .decimal(scale: logical[5][1].integer ?? node[7].integer ?? 0) }
            if logical.has(15) { return .half }
            return logical.has(14) || type == 7 ? .bytes : logical.has(1) || logical.has(4) || logical.has(12) || [0, 4, 19].contains(converted) ? .text : .unknown
        }
    }

    // MARK: Columns

    private func readValues(_ number: Int) throws -> (Values, defined: [UInt8], repeated: [UInt8]) {
        let leaf = leaves[number]
        var values = Values(), defined: [UInt8] = [], repeated: [UInt8] = []
        for group in groups {
            guard number < group[1].list.count else { throw Self.damaged }
            let chunk = group[1].list[number]
            guard chunk[1].text == nil else { throw FITSError("The data of this Parquet file are in other files") }
            try readChunk(chunk[3], leaf, rows: group[3].integer ?? 0, &values, &defined, &repeated)
        }
        return (values, defined, repeated)
    }

    /// Makes a column of the values and of their levels, which tell what is undefined and where the lists start.
    ///
    /// - Parameter keepsLists: Whether lists are to be such even if they all have the same length.
    static func column(name: String, _ meaning: Meaning, _ values: Values, defined: [UInt8], repeated: [UInt8], highest: (defined: Int, repeated: Int, listed: Int),
                       rowCount: Int, known: TextTable.Listed?, keepsLists: Bool = false) throws -> NewColumn {
        let entries = highest.defined > 0 ? defined.count : values.count
        guard highest.repeated > 0 ? repeated.first ?? 0 == 0 && repeated.lazy.filter({ $0 == 0 }).count == rowCount : entries == rowCount else { throw Self.damaged }

        let texts = Texts(meaning, values), kind = texts.isBinary ? .bytes : Self.kind(meaning, values)
        func new(_ kind: NewColumn.Kind, count: Int = 1, isList: Bool = false) -> NewColumn {
            NewColumn(name: name, unit: known?.unit, comment: known?.comment, kind: kind, count: count, isList: isList)
        }
        func append(_ i: Int, to column: NewColumn) {
            switch column.kind {
            case .text: column.append(text: texts[i])
            case .bytes: column.append(bytes: values.slice(i))
            case .integer, .logical: column.append(Self.integer(values.integers[i], meaning))
            case .real, .float: column.append(Self.real(values, i, meaning))
            }
        }
        var i = 0
        // Lists with no more than one value in any of them are just values
        if highest.repeated == 0 || !keepsLists && repeated.count == rowCount {
            let column = new(kind)
            for k in 0..<rowCount {
                if highest.defined == 0 || defined[k] == highest.defined {
                    append(i, to: column)
                    i += 1
                } else {
                    column.appendUndefined()
                }
            }
            return column
        }

        // Where the lists start, and whether they are all of the same length
        var starts = repeated.indices.filter { repeated[$0] == 0 }
        starts.append(repeated.count)
        let length = rowCount > 0 ? starts[1] - starts[0] : 0
        let isRegular = !keepsLists && kind != .text && kind != .bytes && (2...1000).contains(length) && defined.allSatisfy { $0 >= highest.listed }
            && zip(starts, starts.dropFirst()).allSatisfy { $1 - $0 == length }
        if isRegular {
            let column = new(kind, count: length)
            for level in defined {
                if level == highest.defined {
                    append(i, to: column)
                    i += 1
                } else {
                    switch kind {
                    case .real, .float: column.append(.nan)
                    default: column.append(nil)
                    }
                }
            }
            return column
        }
        let isText = kind == .text || kind == .bytes, column = new(isText ? .text : kind == .logical ? .integer : kind, isList: true)
        for (start, end) in zip(starts, starts.dropFirst()) {
            var list: [[UInt8]] = []
            for level in defined[start..<end] where level >= highest.listed {
                let isDefined = level == highest.defined
                if isText { list.append(isDefined ? texts[i] : []) } else if isDefined { append(i, to: column) } else {
                    column.append(parsing: Bytes(start: nil, count: 0))
                }
                if isDefined { i += 1 }
            }
            if isText { column.append(list: list) } else { column.endList() }
        }
        return column
    }

    private static func kind(_ meaning: Meaning, _ values: Values) -> NewColumn.Kind {
        switch meaning {
        // The largest ones have no place among the signed
        case .integer(let bits, let isSigned): return bits == 64 && !isSigned && values.integers.contains { $0 < 0 } ? .text : .integer
        case .real, .decimal: return .real
        case .float, .half: return .float
        case .logical: return .logical
        case .text, .unknown, .bytes, .date, .timestamp, .oldTimestamp: return .text
        }
    }

    static func integer(_ value: Int64, _ meaning: Meaning) -> Int64 {
        if case .integer(let bits, false) = meaning, bits < 64 { return value & (1 << Int64(bits) - 1) }
        return value
    }

    static func real(_ values: Values, _ i: Int, _ meaning: Meaning) -> Double {
        switch meaning {
        case .decimal(let scale):
            guard values.integers.isEmpty else { return Double(values.integers[i]) / pow(10, Double(scale)) }
            let slice = values.slice(i)
            let sum = slice.reduce(0.0) { $0 * 256 + Double($1) }
            return (slice.first ?? 0 > 127 ? sum - pow(256, Double(slice.count)) : sum) / pow(10, Double(scale))
        case .half:
            let slice = Array(values.slice(i))
            guard slice.count == 2 else { return .nan }
            let bits = Int(slice[0]) | Int(slice[1]) << 8, exponent = bits >> 10 & 31, fraction = Double(bits & 1023) / 1024
            let size = exponent == 31 ? (fraction == 0 ? .infinity : .nan) : exponent == 0 ? fraction * pow(2, -14) : (1 + fraction) * pow(2, Double(exponent - 15))
            return bits >> 15 == 0 ? size : -size
        default: return values.reals[i]
        }
    }

    /// The values as text.
    struct Texts {
        let meaning: Meaning, values: Values
        /// Of seconds, as many as all the times need.
        private var digits = 0
        /// Whether what is not told to be text is not.
        private(set) var isBinary = false

        init(_ meaning: Meaning, _ values: Values) {
            self.meaning = meaning
            self.values = values
            if case .timestamp(let perSecond) = meaning {
                while digits < 9, Self.power(digits) < perSecond, values.integers.contains(where: { $0 % (perSecond / Self.power(digits)) != 0 }) { digits += 3 }
            }
            if case .oldTimestamp = meaning { digits = 6 }
            // Not all of those writing texts say so
            if case .unknown = meaning {
                isBinary = values.bytes.contains { $0 < 32 && !isSpace($0) } || String(bytes: values.bytes, encoding: .utf8) == nil
            }
        }

        private static func power(_ digits: Int) -> Int64 { (0..<digits).reduce(1) { value, _ in value * 10 } }

        subscript(i: Int) -> [UInt8] {
            switch meaning {
            case .text: return Array(values.slice(i))
            case .unknown: return isBinary ? Array("[\(values.slice(i).count) bytes]".utf8) : Array(values.slice(i))
            case .bytes: return Array(values.slice(i).map { String(format: "%02x", $0) }.joined().utf8)
            case .integer(let bits, let isSigned):
                let value = values.integers[i]
                return Array((bits == 64 && !isSigned ? "\(UInt64(bitPattern: value))" : "\(Parquet.integer(value, meaning))").utf8)
            case .logical: return Array((values.integers[i] != 0 ? "T" : "F").utf8)
            case .real, .decimal: return Array("\(Parquet.real(values, i, meaning))".utf8)
            case .float, .half: return Array("\(Float(Parquet.real(values, i, meaning)))".utf8)
            case .date: return Array(Self.date(Int(values.integers[i])).utf8)
            case .timestamp(let perSecond):
                let value = values.integers[i], seconds = value.dividedFloor(by: perSecond)
                return Array(time(seconds, (value &- seconds &* perSecond) * (1_000_000_000 / perSecond)).utf8)
            case .oldTimestamp:
                // Nanoseconds of the day, which some write as negative ones, and the day as a Julian one
                let slice = Array(values.slice(i))
                guard slice.count == 12 else { return [] }
                let nanoseconds = Int64(bitPattern: slice[..<8].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }), seconds = nanoseconds.dividedFloor(by: 1_000_000_000), day = slice[8...].reversed().reduce(Int64(0)) { $0 << 8 | Int64($1) }
                return Array(time((day - 2_440_588) * 86400 + seconds, nanoseconds &- seconds &* 1_000_000_000).utf8)
            }
        }

        private func time(_ seconds: Int64, _ nanoseconds: Int64) -> String {
            let day = seconds.dividedFloor(by: 86400), rest = Int(seconds - day * 86400)
            func two(_ value: Int) -> String { value < 10 ? "0\(value)" : "\(value)" }
            var text = Self.date(Int(day)) + "T" + two(rest / 3600) + ":" + two(rest / 60 % 60) + ":" + two(rest % 60)
            if digits > 0 {
                let fraction = String(nanoseconds / Self.power(9 - digits))
                text += "." + String(repeating: "0", count: digits - fraction.count) + fraction
            }
            return text
        }

        /// Of days since 1970. Nothing for those that cannot be real.
        private static func date(_ days: Int) -> String {
            guard days.magnitude < 1 << 40 else { return "" }
            let shifted = days + 719_468, era = shifted.dividedFloor(by: 146_097), day = shifted - era * 146_097
            let year = (day - day / 1460 + day / 36524 - day / 146_096) / 365, rest = day - (365 * year + year / 4 - year / 100)
            let part = (5 * rest + 2) / 153, month = part < 10 ? part + 3 : part - 9
            return String(format: "%04d-%02d-%02d", year + era * 400 + (month <= 2 ? 1 : 0), month, rest - (153 * part + 2) / 5 + 1)
        }
    }

    // MARK: Pages

    private func readChunk(_ chunk: Thrift, _ leaf: Leaf, rows: Int, _ values: inout Values, _ defined: inout [UInt8], _ repeated: inout [UInt8]) throws {
        guard let total = chunk[5].integer, var at = chunk[9].integer, chunk[1].integer == leaf.type, leaf.repeated > 0 || total == rows else { throw Self.damaged }
        if let first = chunk[11].integer, first > 0 { at = min(at, first) }
        guard let codec = ParquetCodec(rawValue: chunk[4].integer ?? 0) else { throw FITSError("The compression of this Parquet file is not known") }
        var dictionary = Values(), done = 0
        // Some runs of the same value take next to nothing, and could go on forever in a damaged file
        let largest = leaf.repeated > 0 ? 1 << 28 : rows
        while done < total {
            let header = try Thrift.read(bytes, &at)
            guard let size = header[2].integer, let packed = header[3].integer, size >= 0, packed >= 0, packed <= bytes.count - at else { throw Self.damaged }
            let data = Bytes(rebasing: bytes[at..<(at + packed)])
            at += packed
            switch header[1].integer {
            case 2:
                try codec.decompress(data, size: size).withUnsafeBufferPointer { try readPlain($0, leaf, count: header[7][1].integer ?? 0, &dictionary) }
            case 0:
                let page = header[5]
                guard let count = page[1].integer, count >= 0, count <= total - done, count <= largest, let encoding = page[2].integer else { throw Self.damaged }
                try codec.decompress(data, size: size).withUnsafeBufferPointer { data in
                    var start = 0
                    func levels(_ highest: Int, _ encoding: Int?) throws -> [UInt8] {
                        guard highest > 0 else { return [] }
                        guard encoding == 3 else { throw FITSError("The encoding of this Parquet file is too old") }
                        let length = Int(try load(data, start, as: UInt32.self))
                        guard length <= data.count - start - 4 else { throw Self.damaged }
                        defer { start += 4 + length }
                        return try readRuns(Bytes(rebasing: data[(start + 4)..<(start + 4 + length)]), width: highest.usedBits, count: count).map { UInt8(truncatingIfNeeded: $0) }
                    }
                    repeated += try levels(leaf.repeated, page[4].integer)
                    let new = try levels(leaf.defined, page[3].integer)
                    defined += new
                    let present = leaf.defined > 0 ? new.lazy.filter { $0 == leaf.defined }.count : count
                    try readValues(Bytes(rebasing: data[start...]), leaf, encoding, count: present, dictionary, &values)
                }
                done += count
            case 3:
                let page = header[8]
                guard let count = page[1].integer, count >= 0, count <= total - done, count <= largest, let encoding = page[4].integer, let first = page[6].integer, let second = page[5].integer,
                      first >= 0, second >= 0, first <= packed, second <= packed, first + second <= min(packed, size) else { throw Self.damaged }
                if leaf.repeated > 0 {
                    repeated += try readRuns(Bytes(rebasing: data[..<first]), width: leaf.repeated.usedBits, count: count).map { UInt8(truncatingIfNeeded: $0) }
                }
                var present = count
                if leaf.defined > 0 {
                    let new = try readRuns(Bytes(rebasing: data[first..<(first + second)]), width: leaf.defined.usedBits, count: count).map { UInt8(truncatingIfNeeded: $0) }
                    defined += new
                    present = new.lazy.filter { $0 == leaf.defined }.count
                }
                let rest = Bytes(rebasing: data[(first + second)...])
                let used = page[7].integer == 0 ? ParquetCodec.none : codec
                // With nothing but undefined values there may be nothing at all
                if present > 0 {
                    try used.decompress(rest, size: size - first - second).withUnsafeBufferPointer { try readValues($0, leaf, encoding, count: present, dictionary, &values) }
                }
                done += count
            default: break
            }
        }
    }

    private func readValues(_ data: Bytes, _ leaf: Leaf, _ encoding: Int, count: Int, _ dictionary: Values, _ values: inout Values) throws {
        guard count > 0 else { return }
        switch encoding {
        case 0: try readPlain(data, leaf, count: count, &values)
        case 2, 8:
            guard let width = data.first.map(Int.init), width <= 32 else { throw Self.damaged }
            let indices = try readRuns(Bytes(rebasing: data[1...]), width: width, count: count), size = UInt32(dictionary.count)
            guard indices.allSatisfy({ $0 < size }) else { throw Self.damaged }
            if !dictionary.integers.isEmpty { for i in indices { values.integers.append(dictionary.integers[Int(i)]) } }
            else if !dictionary.reals.isEmpty { for i in indices { values.reals.append(dictionary.reals[Int(i)]) } }
            else { for i in indices { values.append(dictionary.slice(Int(i))) } }
        case 3 where leaf.type == 0:
            let length = Int(try load(data, 0, as: UInt32.self))
            guard length <= data.count - 4 else { throw Self.damaged }
            values.integers += try readRuns(Bytes(rebasing: data[4..<(4 + length)]), width: 1, count: count).map { Int64($0) }
        case 5 where leaf.type == 1 || leaf.type == 2:
            var at = 0
            values.integers += try readDeltas(data, &at, count: count, isShort: leaf.type == 1)
        case 6 where leaf.type == 6:
            var at = 0
            let lengths = try readDeltas(data, &at, count: count, isShort: true)
            for length in lengths {
                guard length >= 0, length <= data.count - at else { throw Self.damaged }
                values.append(data[at..<(at + Int(length))])
                at += Int(length)
            }
        case 7 where leaf.type >= 6:
            var at = 0, last: [UInt8] = []
            let prefixes = try readDeltas(data, &at, count: count, isShort: true), lengths = try readDeltas(data, &at, count: count, isShort: true)
            for (prefix, length) in zip(prefixes, lengths) {
                guard prefix >= 0, prefix <= last.count, length >= 0, length <= data.count - at else { throw Self.damaged }
                last.removeSubrange(Int(prefix)...)
                last.append(contentsOf: data[at..<(at + Int(length))])
                at += Int(length)
                values.append(last)
            }
        case 9:
            let width = [0, 4, 8, 0, 4, 8, 0, leaf.length][leaf.type]
            guard width > 0, width <= data.count, count <= data.count / width else { throw Self.damaged }
            var whole = [UInt8](repeating: 0, count: count * width)
            for k in 0..<width { for i in 0..<count { whole[i * width + k] = data[k * count + i] } }
            try whole.withUnsafeBufferPointer { try readPlain($0, leaf, count: count, &values) }
        default: throw FITSError("The encoding \(encoding) of Parquet files is not known")
        }
    }

    private func readPlain(_ data: Bytes, _ leaf: Leaf, count: Int, _ values: inout Values) throws {
        let width = [0, 4, 8, 12, 4, 8, 0, leaf.length][leaf.type]
        guard count >= 0, count <= 8 * data.count, width == 0 || count <= data.count / width, leaf.type != 7 || width > 0 else { throw Self.damaged }
        guard count > 0, let base = data.baseAddress.map({ UnsafeRawPointer($0) }) else { return }
        switch leaf.type {
        case 0:
            guard count <= 8 * data.count else { throw Self.damaged }
            for i in 0..<count { values.integers.append(Int64(data[i >> 3] >> UInt8(i & 7) & 1)) }
        case 1: for i in 0..<count { values.integers.append(Int64(base.loadUnaligned(fromByteOffset: 4 * i, as: Int32.self))) }
        case 2: for i in 0..<count { values.integers.append(base.loadUnaligned(fromByteOffset: 8 * i, as: Int64.self)) }
        case 4: for i in 0..<count { values.reals.append(Double(base.loadUnaligned(fromByteOffset: 4 * i, as: Float.self))) }
        case 5: for i in 0..<count { values.reals.append(base.loadUnaligned(fromByteOffset: 8 * i, as: Double.self)) }
        case 6:
            var at = 0
            for _ in 0..<count {
                let length = Int(try load(data, at, as: UInt32.self))
                guard length <= data.count - at - 4 else { throw Self.damaged }
                values.append(data[(at + 4)..<(at + 4 + length)])
                at += 4 + length
            }
        default: for i in 0..<count { values.append(data[(i * width)..<((i + 1) * width)]) }
        }
    }

    /// Runs of the same number, in turns with numbers packed by their bits.
    private func readRuns(_ data: Bytes, width: Int, count: Int) throws -> [UInt32] {
        var result: [UInt32] = [], at = 0
        result.reserveCapacity(count)
        while result.count < count {
            let header = Int(truncatingIfNeeded: try readVariable(data, &at)), left = count - result.count
            guard header >= 0 else { throw Self.damaged }
            if header & 1 == 0 {
                let size = (width + 7) / 8
                guard size <= data.count - at, header > 0 else { throw Self.damaged }
                let value = (0..<size).reduce(UInt32(0)) { $0 | UInt32(data[at + $1]) << UInt32(8 * $1) }
                at += size
                result.append(contentsOf: repeatElement(value, count: min(header >> 1, left)))
            } else {
                // Groups of eight, of which the last one may be cut short
                let groups = header >> 1, some = groups > left / 8 ? left : groups * 8
                guard groups > 0, (some * width + 7) / 8 <= data.count - at else { throw Self.damaged }
                let mask = UInt64(1) << UInt64(width) - 1
                for i in 0..<some { result.append(UInt32(truncatingIfNeeded: bits(data, 8 * at + i * width) & mask)) }
                at = min(data.count, at + min(groups, data.count) * width)
            }
        }
        return result
    }

    /// At least 57 bits starting from one, or those that there are.
    @inline(__always)
    private func bits(_ data: Bytes, _ bit: Int) -> UInt64 {
        let first = bit >> 3
        if first + 8 <= data.count { return UnsafeRawPointer(data.baseAddress! + first).loadUnaligned(as: UInt64.self) >> UInt64(bit & 7) }
        var value: UInt64 = 0
        for k in first..<max(first, data.count) { value |= UInt64(data[k]) << UInt64(8 * (k - first)) }
        return value >> UInt64(bit & 7)
    }

    private func readDeltas(_ data: Bytes, _ at: inout Int, count: Int, isShort: Bool) throws -> [Int64] {
        func signed(_ value: UInt64) -> Int64 { Int64(bitPattern: value >> 1) ^ -Int64(bitPattern: value & 1) }
        let block = try readVariable(data, &at), parts = try readVariable(data, &at), total = try readVariable(data, &at)
        guard parts > 0, parts <= 1 << 16, block <= 1 << 30, block % parts == 0, block / parts % 8 == 0, block > 0, total == count else { throw Self.damaged }
        let part = Int(block / parts)
        var value = signed(try readVariable(data, &at)), result: [Int64] = []
        result.reserveCapacity(count)
        if total > 0, count > 0 { result.append(value) }
        while result.count < Int(total) {
            let least = signed(try readVariable(data, &at))
            guard Int(parts) <= data.count - at else { throw Self.damaged }
            let widths = Array(data[at..<(at + Int(parts))])
            at += Int(parts)
            for width in widths.map(Int.init) where result.count < Int(total) {
                let some = min(part, Int(total) - result.count)
                guard width <= 64, (some * width + 7) / 8 <= data.count - at else { throw Self.damaged }
                for i in 0..<some {
                    let bit = 8 * at + i * width
                    var delta: UInt64 = 0
                    if width > 0 {
                        delta = bits(data, bit)
                        // What does not fit into eight bytes from there
                        let got = 64 - bit & 7
                        if width > got { delta |= bits(data, bit + got) << UInt64(got) }
                        if width < 64 { delta &= 1 << UInt64(width) - 1 }
                    }
                    value = value &+ least &+ Int64(bitPattern: delta)
                    if isShort { value = Int64(Int32(truncatingIfNeeded: value)) }
                    result.append(value)
                }
                at = min(data.count, at + part * width / 8)
            }
        }
        return Array(result.prefix(count))
    }
}

/// A structure in the compact protocol of Thrift, which the headers of Parquet are written in.
private indirect enum Thrift {
    case nothing, integer(Int64), bytes(Bytes), several([Thrift]), structure([(id: Int, value: Thrift)])

    subscript(id: Int) -> Thrift {
        if case .structure(let fields) = self { return fields.first { $0.id == id }?.value ?? .nothing }
        return .nothing
    }

    func has(_ id: Int) -> Bool { if case .structure(let fields) = self { return fields.contains { $0.id == id } } else { return false } }
    var integer: Int? { if case .integer(let value) = self { return Int(value) } else { return nil } }
    var text: String? { if case .bytes(let bytes) = self { return String(decoding: bytes, as: UTF8.self) } else { return nil } }
    var list: [Thrift] { if case .several(let list) = self { return list } else { return [] } }

    static func read(_ data: Bytes, _ at: inout Int) throws -> Thrift { try read(data, &at, type: 12, depth: 0) }

    private static func read(_ data: Bytes, _ at: inout Int, type: UInt8, depth: Int, isElement: Bool = false) throws -> Thrift {
        let damaged = FITSError("The Parquet file is damaged")
        func byte() throws -> UInt8 {
            guard at >= 0, at < data.count else { throw damaged }
            defer { at += 1 }
            return data[at]
        }
        func number() throws -> Int64 {
            let value = try readVariable(data, &at)
            return Int64(bitPattern: value >> 1) ^ -Int64(bitPattern: value & 1)
        }
        func skip(_ count: UInt64) throws -> Bytes {
            guard count <= data.count - at else { throw damaged }
            defer { at += Int(count) }
            return Bytes(rebasing: data[at..<(at + Int(count))])
        }
        guard depth < 50 else { throw damaged }
        switch type {
        case 1, 2: return .integer(isElement ? (try byte()) == 1 ? 1 : 0 : type == 1 ? 1 : 0)
        case 3: return .integer(Int64(Int8(bitPattern: try byte())))
        case 4, 5, 6: return .integer(try number())
        case 7: return .bytes(try skip(8))
        case 8: return .bytes(try skip(readVariable(data, &at)))
        case 9, 10:
            let header = try byte(), count = header >> 4 == 15 ? try readVariable(data, &at) : UInt64(header >> 4)
            guard count <= data.count - at else { throw damaged }
            return .several(try (0..<Int(count)).map { _ in try read(data, &at, type: header & 15, depth: depth + 1, isElement: true) })
        case 11:
            let count = try readVariable(data, &at)
            guard count <= data.count - at else { throw damaged }
            let types = count > 0 ? try byte() : 0
            for _ in 0..<count {
                _ = try read(data, &at, type: types >> 4, depth: depth + 1, isElement: true)
                _ = try read(data, &at, type: types & 15, depth: depth + 1, isElement: true)
            }
            return .nothing
        case 12:
            var fields: [(id: Int, value: Thrift)] = [], id = 0
            while true {
                let header = try byte()
                if header == 0 { return .structure(fields) }
                id = header >> 4 == 0 ? Int(try number()) : id &+ Int(header >> 4)
                fields.append((id, try read(data, &at, type: header & 15, depth: depth + 1)))
            }
        case 13: return .bytes(try skip(16))
        default: throw damaged
        }
    }
}

/// Seven bits in a byte, the lowest ones first.
private func readVariable(_ data: Bytes, _ at: inout Int) throws -> UInt64 {
    var value: UInt64 = 0
    for shift in stride(from: UInt64(0), to: 70, by: 7) {
        guard at >= 0, at < data.count else { break }
        value |= UInt64(data[at] & 0x7f) << shift
        at += 1
        if data[at - 1] < 0x80 { return value }
    }
    throw FITSError("The Parquet file is damaged")
}

private func load<T: FixedWidthInteger>(_ data: Bytes, _ at: Int, as type: T.Type) throws -> T {
    guard at >= 0, at + MemoryLayout<T>.size <= data.count else { throw FITSError("The Parquet file is damaged") }
    return UnsafeRawPointer(data.baseAddress! + at).loadUnaligned(as: T.self)
}

private extension Int {
    /// Bits for the numbers up to this one.
    var usedBits: Int { Int.bitWidth - leadingZeroBitCount }
}

private extension BinaryInteger {
    func dividedFloor(by other: Self) -> Self { self / other - (self % other < 0 ? 1 : 0) }
}
