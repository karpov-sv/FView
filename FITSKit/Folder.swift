import Foundation

/// Values of a column in one or in several files, before it is known what the column is to be like.
struct ColumnParts {
    let name: String
    private(set) var meaning: Parquet.Meaning
    private var values: Parquet.Values
    /// Whether the entries are defined: 0 or 1. In lists it is 0 for an empty one, 1 for an undefined item and 2 for a defined one.
    private var defined: [UInt8]
    /// Of lists, 0 for the first item and 1 for the others.
    private var repeated: [UInt8]
    private var isList: Bool
    private var rowCount: Int
    private var known: TextTable.Listed?

    init(name: String, _ meaning: Parquet.Meaning, _ values: Parquet.Values, defined: [UInt8], repeated: [UInt8],
         highest: (defined: Int, repeated: Int, listed: Int), rowCount: Int, known: TextTable.Listed?) throws {
        (self.name, self.meaning, self.values, self.rowCount, self.known) = (name, meaning, values, rowCount, known)
        isList = highest.repeated > 0
        if isList {
            self.defined = defined.map { $0 == highest.defined ? 2 : $0 >= highest.listed ? 1 : 0 }
            self.repeated = repeated.map { $0 == 0 ? 0 : 1 }
        } else {
            self.defined = highest.defined == 0 ? [UInt8](repeating: 1, count: rowCount) : defined.map { $0 == highest.defined ? 1 : 0 }
            self.repeated = []
        }
        guard isList ? self.repeated.count == self.defined.count && self.repeated.first ?? 0 == 0 && self.repeated.lazy.filter({ $0 == 0 }).count == rowCount
                : self.defined.count == rowCount else { throw FITSError("The file is damaged") }
    }

    /// Adds rows of a file without this column.
    mutating func addUndefined(_ count: Int) {
        defined.append(contentsOf: repeatElement(0, count: count))
        if isList { repeated.append(contentsOf: repeatElement(0, count: count)) }
        rowCount += count
    }

    /// Adds the rows of another file, where the column may be of another type.
    mutating func append(_ other: ColumnParts) {
        var other = other
        if isList != other.isList { if isList { other.makeLists() } else { makeLists() } }
        if other.values.count > 0 {
            // Without any values it does not matter of what type these would be
            let common = values.count == 0 ? other.meaning : Self.common(meaning, other.meaning)
            convert(to: common)
            other.convert(to: common)
            values.append(other.values)
        }
        defined.append(contentsOf: other.defined)
        repeated.append(contentsOf: other.repeated)
        rowCount += other.rowCount
        known = known ?? other.known
    }

    private mutating func makeLists() {
        isList = true
        repeated = [UInt8](repeating: 0, count: defined.count)
        for i in defined.indices { defined[i] *= 2 }
    }

    private static func common(_ a: Parquet.Meaning, _ b: Parquet.Meaning) -> Parquet.Meaning {
        if a == b { return a }
        switch (a, b) {
        case (.integer(64, false), .integer), (.integer, .integer(64, false)): return .text
        case (.integer, .integer): return .integer(bits: 64, isSigned: true)
        case (.text, .unknown), (.unknown, .text): return .unknown
        default: return a.isNumber && b.isNumber ? .real : .text
        }
    }

    private mutating func convert(to new: Parquet.Meaning) {
        guard new != meaning, values.count > 0 else {
            meaning = new
            return
        }
        var converted = Parquet.Values()
        switch (meaning, new) {
        case (.text, .unknown): converted = values
        case (.integer, .integer): converted.integers = values.integers.map { Parquet.integer($0, meaning) }
        case (.integer, .real): converted.reals = values.integers.map { Double(Parquet.integer($0, meaning)) }
        case (_, .real): converted.reals = (0..<values.count).map { Parquet.real(values, $0, meaning) }
        default:
            let texts = Parquet.Texts(meaning, values)
            for i in 0..<values.count { converted.append(texts[i]) }
        }
        values = converted
        meaning = new
    }

    func column(keepsLists: Bool) throws -> NewColumn {
        try Parquet.column(name: name, meaning, values, defined: defined, repeated: repeated, highest: isList ? (2, 1, 1) : (1, 0, 0),
                           rowCount: rowCount, known: known, keepsLists: keepsLists)
    }

    /// Puts together the parts of a table, by the names of their columns.
    static func joined(_ tables: [(rowCount: Int, columns: [ColumnParts])], keepsLists: Bool) throws -> [NewColumn] {
        var names: [String] = [], places: [String: Int] = [:]
        let found = tables.map { table in
            Dictionary(table.columns.enumerated().map { ($0.element.name, $0.offset) }, uniquingKeysWith: { a, _ in a })
        }
        for table in tables {
            for column in table.columns where places[column.name] == nil {
                places[column.name] = names.count
                names.append(column.name)
            }
        }
        return try concurrently(names.count) { i in
            var result: ColumnParts?, before = 0
            for (table, found) in zip(tables, found) {
                if let place = found[names[i]] {
                    let part = table.columns[place]
                    if result == nil, before > 0 {
                        // Those of the files before go first
                        result = part.isList ? try ColumnParts(name: part.name, part.meaning, .init(), defined: [UInt8](repeating: 0, count: before), repeated: [UInt8](repeating: 0, count: before), highest: (2, 1, 1), rowCount: before, known: nil)
                            : try ColumnParts(name: part.name, part.meaning, .init(), defined: [UInt8](repeating: 0, count: before), repeated: [], highest: (1, 0, 0), rowCount: before, known: nil)
                    }
                    if result == nil { result = part } else { result?.append(part) }
                } else if result != nil { result?.addUndefined(table.rowCount) } else { before += table.rowCount }
            }
            return try result!.column(keepsLists: keepsLists)
        }
    }
}

/// The results of what is done many times over, by all the processors.
func concurrently<T>(_ count: Int, _ body: (Int) throws -> T) throws -> [T] {
    var results = [Result<T, Error>?](repeating: nil, count: count)
    results.withUnsafeMutableBufferPointer { results in
        // Each is written by one thread only
        nonisolated(unsafe) let results = results
        nonisolated(unsafe) let body = body
        DispatchQueue.concurrentPerform(iterations: count) { i in results[i] = Result { try body(i) } }
    }
    return try results.map { try $0!.get() }
}

/// The files of Parquet or of Avro in a folder, whichever there are more of, as a single table.
///
/// These are the parts that a table was written in, or alerts one by one. They may differ in their columns.
func readFolder(_ url: URL) throws -> NewTable {
    var files: [String: [(url: URL, size: Int)]] = [:], seen = 0
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
    let all = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants])
    while let file = all?.nextObject() as? URL {
        seen += 1
        guard seen < 500_000 else { throw FITSError("There are too many files in this folder") }
        let type = file.pathExtension.lowercased(), kind = type == "avro" ? "Avro" : ["parquet", "parq", "pq"].contains(type) ? "Parquet" : nil
        // Those of the programs that wrote them, and not of the data, start with an underscore
        guard let kind, !file.lastPathComponent.hasPrefix("_"), let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
        files[kind, default: []].append((file, values.fileSize ?? 0))
    }
    guard let (kind, found) = files.max(by: { ($0.value.count, $0.key) < ($1.value.count, $1.key) }) else {
        throw FITSError("There are no Parquet or Avro files in this folder")
    }
    let sizes = found.reduce(0.0) { $0 + Double($1.size) }
    guard sizes < Double(ProcessInfo.processInfo.physicalMemory) / 2 else {
        throw FITSError("The files in this folder are too large to be opened together: \(Int(sizes / 1e9)) GB")
    }
    let sorted = found.map(\.url).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

    var failed: [(url: URL, error: Error)] = []
    let columns = try kind == "Avro" ? Avro.readParts(sorted, &failed) : Parquet.readParts(sorted, &failed)
    if let first = failed.first, failed.count == sorted.count { throw first.error }
    var table = NewTable(name: url.deletingPathExtension().lastPathComponent, columns: columns)
    if let first = failed.first {
        table.problem = "\(failed.count) of \(sorted.count) files could not be read, as \(first.url.lastPathComponent): \(first.error.localizedDescription)"
    }
    return table
}
