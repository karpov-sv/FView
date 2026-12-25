import Foundation

/// Reads the tables of Avro files, as are the packets of alerts.
///
/// Fields of records become columns of their own, as in `Parquet`, which makes the columns here as well: the values are put down
/// in the way it has them. Lists always stay lists, for a file may have a single row.
struct Avro {
    /// Values of a column.
    private final class Leaf {
        let name: String, meaning: Parquet.Meaning, known: TextTable.Listed
        let defined, repeated, listed: Int
        var values = Parquet.Values()
        /// The levels of all the entries, the undefined ones too.
        var definedLevels: [UInt8] = [], repeatedLevels: [UInt8] = []

        init(name: String, comment: String?, meaning: Parquet.Meaning, defined: Int, repeated: Int, listed: Int) {
            (self.name, self.meaning, known) = (name, meaning, TextTable.Listed(number: 0, name: name, unit: nil, comment: comment))
            (self.defined, self.repeated, self.listed) = (defined, repeated, listed)
        }

        /// How much there was before the last file, to return to if it is damaged.
        private var mark = (integers: 0, reals: 0, bytes: 0, ends: 0, levels: 0)

        func setMark() { mark = (values.integers.count, values.reals.count, values.bytes.count, values.ends.count, definedLevels.count) }

        func returnToMark() {
            values.integers.removeSubrange(mark.integers...)
            values.reals.removeSubrange(mark.reals...)
            values.bytes.removeSubrange(mark.bytes...)
            values.ends.removeSubrange(mark.ends...)
            definedLevels.removeSubrange(mark.levels...)
            repeatedLevels.removeSubrange(mark.levels...)
        }

        func add(defined: Int, repeated: Int) {
            definedLevels.append(UInt8(defined))
            repeatedLevels.append(UInt8(repeated))
        }
    }

    private enum Storage { case logical, integer, float, real, bytes, fixed(Int), symbols([[UInt8]]) }

    private indirect enum Node {
        case nothing
        case value(Storage, Leaf)
        case record([Node])
        /// A map has a key before each of its values.
        case list(key: Leaf?, Node, leaves: [Leaf], repeated: Int)
        case union([(node: Node, leaves: [Leaf])])
    }

    private static let damaged = FITSError("The Avro file is damaged")
    private static let deepest = 40, mostNodes = 100_000
    private static let largestBlock = 1 << 30

    private var bytes = Bytes(start: nil, count: 0)
    private var at = 0
    private var leaves: [Leaf] = []
    /// Types with names, with the namespaces they are in.
    private var types: [String: (type: [String: Any], space: String)] = [:]
    private var nodeCount = 0
    private var schema: [UInt8] = []
    private var root = Node.nothing
    private var rowCount = 0

    static func read(_ bytes: Bytes, name: String) throws -> NewTable {
        var reader = Avro()
        _ = try reader.add(bytes)
        return NewTable(name: name, columns: try reader.leaves.map { leaf in
            try Parquet.column(name: leaf.name, leaf.meaning, leaf.values, defined: leaf.definedLevels, repeated: leaf.repeatedLevels,
                               highest: (leaf.defined, leaf.repeated, leaf.listed), rowCount: reader.rowCount, known: leaf.known, keepsLists: true)
        })
    }

    /// The same of several files. Those that cannot be read are left out.
    static func readParts(_ files: [URL], _ failed: inout [(url: URL, error: Error)]) throws -> [NewColumn] {
        // Of alerts there may be many thousands, each in a file
        let pieces = min(files.count, 4 * ProcessInfo.processInfo.activeProcessorCount)
        let results = try concurrently(pieces) { piece in
            var readers: [Avro] = [], failed: [(url: URL, error: Error)] = []
            for file in files[(files.count * piece / pieces)..<(files.count * (piece + 1) / pieces)] {
                do {
                    let data = try Data(contentsOf: file)
                    try data.withUnsafeBytes { data in
                        let bytes = data.bindMemory(to: UInt8.self)
                        guard bytes.starts(with: "Obj\u{1}".utf8) else { throw FITSError("This is not an Avro file with its schema") }
                        // Nearly always the schema is that of the last one
                        if let last = readers.indices.last, try readers[last].add(bytes) { return }
                        var reader = Avro()
                        _ = try reader.add(bytes)
                        readers.append(reader)
                    }
                } catch { failed.append((file, error)) }
            }
            let tables = try readers.map { reader in
                (rowCount: reader.rowCount, columns: try reader.leaves.map { leaf in
                    // They are not needed any more, and may take a lot
                    defer { leaf.values = .init() }
                    return try ColumnParts(name: leaf.name, leaf.meaning, leaf.values, defined: leaf.definedLevels, repeated: leaf.repeatedLevels,
                                           highest: (leaf.defined, leaf.repeated, leaf.listed), rowCount: reader.rowCount, known: leaf.known)
                })
            }
            return (tables: tables, failed: failed)
        }
        failed = results.flatMap(\.failed)
        return try ColumnParts.joined(results.flatMap(\.tables), keepsLists: true)
    }

    private init() {}

    /// Adds the rows of a file.
    ///
    /// - Returns: Whether they are of the same schema as those before. If not, they are not added.
    private mutating func add(_ file: Bytes) throws -> Bool {
        (bytes, at) = (file, 4)
        var header: [String: Bytes] = [:]
        while case let count = try blockCount(), count > 0 {
            for _ in 0..<count {
                let key = String(decoding: try slice(length()), as: UTF8.self)
                header[key] = try slice(length())
            }
        }
        let marker = try slice(16)
        guard let text = header["avro.schema"] else { throw Self.damaged }
        let codec = header["avro.codec"].map { String(decoding: $0, as: UTF8.self) } ?? "null"
        if schema.isEmpty {
            guard let json = try? JSONSerialization.jsonObject(with: Data(text), options: .fragmentsAllowed) else { throw Self.damaged }
            root = try node(json, space: "", path: [], comment: nil, defined: 0, repeated: 0, listed: 0, depth: 0)
            schema = Array(text)
        } else if !schema.elementsEqual(text) { return false }

        for leaf in leaves { leaf.setMark() }
        do { rowCount += try readRows(codec, marker) } catch {
            for leaf in leaves { leaf.returnToMark() }
            throw error
        }
        return true
    }

    private mutating func readRows(_ codec: String, _ marker: Bytes) throws -> Int {
        var rowCount = 0
        while at < bytes.count {
            let count = try length(), block = try slice(length())
            guard try slice(16).elementsEqual(marker) else { throw Self.damaged }
            let data = try Self.decompress(block, codec)
            try data.withUnsafeBufferPointer { data in
                // Rows without a single byte in them are of no use, and there could be any number of those
                guard count <= data.count else { throw Self.damaged }
                let file = (bytes, at)
                (bytes, at) = (data, 0)
                defer { (bytes, at) = file }
                for _ in 0..<count { try read(root, defined: 0, repeated: 0) }
                guard at == data.count else { throw Self.damaged }
            }
            rowCount += count
        }
        return rowCount
    }

    private static func decompress(_ block: Bytes, _ codec: String) throws -> [UInt8] {
        switch codec {
        case "null": return Array(block)
        case "deflate": return [UInt8](try decompressed(Data(block), atMost: largestBlock, isBare: true))
        case "snappy":
            // Its size goes first, and a checksum last
            guard block.count > 4 else { throw damaged }
            var size = 0
            for i in 0..<min(block.count, 5) {
                size |= Int(block[i] & 127) << (7 * i)
                if block[i] < 128 { break }
            }
            guard size <= largestBlock else { throw damaged }
            return try ParquetCodec.snappy.decompress(Bytes(rebasing: block.dropLast(4)), size: size)
        case "zstandard": return try decompressZstandard(block, atMost: largestBlock)
        default: throw FITSError("Avro files compressed by \(codec) cannot be opened")
        }
    }

    // MARK: Schema

    private mutating func node(_ schema: Any, space: String, path: [String], comment: String?, defined: Int, repeated: Int, listed: Int, depth: Int) throws -> Node {
        nodeCount += 1
        guard depth < Self.deepest else { throw FITSError("The records of this Avro file are nested too deep, or in themselves") }
        guard nodeCount < Self.mostNodes else { throw Self.damaged }
        func value(_ storage: Storage, _ meaning: Parquet.Meaning) -> Node {
            let leaf = Leaf(name: path.isEmpty ? "value" : path.joined(separator: "."), comment: comment, meaning: meaning, defined: defined, repeated: repeated, listed: listed)
            leaves.append(leaf)
            return .value(storage, leaf)
        }

        if let union = schema as? [Any] {
            let kinds = union.filter { $0 as? String != "null" }
            return .union(try union.map { branch in
                let first = leaves.count
                // Usually it is something or nothing. Of several things each has a column
                let name = kinds.count > 1 ? [(branch as? String) ?? ((branch as? [String: Any]).flatMap { ($0["name"] ?? $0["type"]) as? String }) ?? ""] : []
                let node = try node(branch, space: space, path: path + name, comment: comment, defined: defined + 1, repeated: repeated, listed: listed, depth: depth + 1)
                return (node, Array(leaves[first...]))
            })
        }

        let type = schema as? [String: Any] ?? [:]
        if let inner = type["type"], !(inner is String) {
            return try node(inner, space: space, path: path, comment: comment, defined: defined, repeated: repeated, listed: listed, depth: depth + 1)
        }
        guard let kind = schema as? String ?? type["type"] as? String else { throw Self.damaged }
        let logical = type["logicalType"] as? String, scale = type["scale"] as? Int ?? 0
        /// The name in full, and what those inside are in.
        func named() -> String {
            guard let name = type["name"] as? String else { return "" }
            if name.contains(".") { return name }
            let own = type["namespace"] as? String ?? space
            return own.isEmpty ? name : own + "." + name
        }
        func inside(_ name: String) -> String { name.lastIndex(of: ".").map { String(name[..<$0]) } ?? "" }

        switch kind {
        case "null": return .nothing
        case "boolean": return value(.logical, .logical)
        case "int", "long":
            switch logical {
            case "date": return value(.integer, .date)
            case "timestamp-millis", "local-timestamp-millis": return value(.integer, .timestamp(perSecond: 1000))
            case "timestamp-micros", "local-timestamp-micros": return value(.integer, .timestamp(perSecond: 1_000_000))
            case "timestamp-nanos", "local-timestamp-nanos": return value(.integer, .timestamp(perSecond: 1_000_000_000))
            default: return value(.integer, .integer(bits: kind == "int" ? 32 : 64, isSigned: true))
            }
        case "float": return value(.float, .float)
        case "double": return value(.real, .real)
        case "string": return value(.bytes, .text)
        case "bytes": return value(.bytes, logical == "decimal" ? .decimal(scale: scale) : .unknown)
        case "fixed":
            types[named()] = (type, space)
            guard let size = type["size"] as? Int, size >= 0 else { throw Self.damaged }
            return value(.fixed(size), logical == "decimal" ? .decimal(scale: scale) : .bytes)
        case "enum":
            types[named()] = (type, space)
            return value(.symbols((type["symbols"] as? [String] ?? []).map { Array($0.utf8) }), .text)
        case "array", "map":
            guard let items = type[kind == "array" ? "items" : "values"] else { throw Self.damaged }
            let first = leaves.count
            var key: Leaf?
            if kind == "map" {
                let leaf = Leaf(name: (path + ["key"]).joined(separator: "."), comment: comment, meaning: .text, defined: defined + 1, repeated: repeated + 1, listed: defined + 1)
                leaves.append(leaf)
                key = leaf
            }
            let item = try node(items, space: space, path: kind == "map" ? path + ["value"] : path, comment: comment, defined: defined + 1, repeated: repeated + 1, listed: defined + 1, depth: depth + 1)
            return .list(key: key, item, leaves: Array(leaves[first...]), repeated: repeated + 1)
        case "record", "error":
            let name = named()
            types[name] = (type, space)
            guard let fields = type["fields"] as? [[String: Any]] else { throw Self.damaged }
            return .record(try fields.map { field in
                guard let own = field["name"] as? String, let type = field["type"] else { throw Self.damaged }
                return try node(type, space: inside(name), path: path + [own], comment: field["doc"] as? String ?? comment, defined: defined, repeated: repeated, listed: listed, depth: depth + 1)
            })
        default:
            guard let known = types[space.isEmpty || kind.contains(".") ? kind : space + "." + kind] ?? types[kind] else {
                throw FITSError("The Avro file has an unknown type, \(kind)")
            }
            return try node(known.type, space: known.space, path: path, comment: comment, defined: defined, repeated: repeated, listed: listed, depth: depth + 1)
        }
    }

    // MARK: Values

    private mutating func read(_ node: Node, defined: Int, repeated: Int) throws {
        switch node {
        case .nothing: break
        case .value(let storage, let leaf):
            leaf.add(defined: defined, repeated: repeated)
            switch storage {
            case .logical: leaf.values.integers.append(try slice(1)[0] == 0 ? 0 : 1)
            case .integer: leaf.values.integers.append(try number())
            case .float: leaf.values.reals.append(Double(Float(bitPattern: UInt32(littleEndian: UnsafeRawBufferPointer(try slice(4)).loadUnaligned(as: UInt32.self)))))
            case .real: leaf.values.reals.append(Double(bitPattern: UInt64(littleEndian: UnsafeRawBufferPointer(try slice(8)).loadUnaligned(as: UInt64.self))))
            case .bytes: leaf.values.append(try slice(length()))
            case .fixed(let size): leaf.values.append(try slice(size))
            case .symbols(let symbols):
                let i = try length()
                guard i < symbols.count else { throw Self.damaged }
                leaf.values.append(symbols[i])
            }
        case .record(let fields): for field in fields { try read(field, defined: defined, repeated: repeated) }
        case .union(let branches):
            let chosen = try length()
            guard chosen < branches.count else { throw Self.damaged }
            for (i, branch) in branches.enumerated() {
                if i == chosen { try read(branch.node, defined: defined + 1, repeated: repeated) } else {
                    for leaf in branch.leaves { leaf.add(defined: defined, repeated: repeated) }
                }
            }
        case .list(let key, let item, let leaves, let level):
            var isFirst = true
            while case let count = try blockCount(), count > 0 {
                for _ in 0..<count {
                    let repeated = isFirst ? repeated : level
                    isFirst = false
                    if let key {
                        key.add(defined: defined + 1, repeated: repeated)
                        key.values.append(try slice(length()))
                    }
                    try read(item, defined: defined + 1, repeated: repeated)
                }
            }
            if isFirst { for leaf in leaves { leaf.add(defined: defined, repeated: repeated) } }
        }
    }

    /// Of the next items in a list, zero after the last of them.
    private mutating func blockCount() throws -> Int {
        var count = try number()
        if count < 0 {
            // The size in bytes follows, for those skipping it
            _ = try number()
            count = count == .min ? .max : -count
        }
        // Items take at least a byte each: more are not to be believed
        guard count <= bytes.count - at else { throw Self.damaged }
        return Int(count)
    }

    private mutating func length() throws -> Int {
        let value = try number()
        guard value >= 0 else { throw Self.damaged }
        return Int(value)
    }

    private mutating func slice(_ count: Int) throws -> Bytes {
        guard count <= bytes.count - at else { throw Self.damaged }
        defer { at += count }
        return Bytes(rebasing: bytes[at..<(at + count)])
    }

    /// Seven bits in each byte, with the sign in the lowest one of all.
    private mutating func number() throws -> Int64 {
        var value: UInt64 = 0, shift: UInt64 = 0
        while true {
            guard at < bytes.count, shift < 64 else { throw Self.damaged }
            let byte = bytes[at]
            at += 1
            value |= UInt64(byte & 127) << shift
            shift += 7
            if byte < 128 { break }
        }
        return Int64(bitPattern: value >> 1) ^ -Int64(bitPattern: value & 1)
    }
}
