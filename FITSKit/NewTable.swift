import CFITSIO
import Foundation

/// A piece of a file being parsed. The byte after it can always be read, and is no part of a number.
typealias Bytes = UnsafeBufferPointer<UInt8>

/// A table from a file of another format, on its way to become a FITS one.
struct NewTable {
    var name: String
    var columns: [NewColumn]
    /// Of the header, besides those of the columns.
    var cards: [FITSCard] = []
    /// What was not as expected.
    var problem: String?
}

final class NewColumn {
    enum Kind { case integer, real, float, logical, text, bytes }

    private static let longestText = 10_000
    /// Of a list of them, which takes only as much place as it needs.
    private static let longestTexts = 28_000

    let name: String
    let unit: String?
    let comment: String?
    let kind: Kind
    /// Values in a cell; always one for a text.
    let count: Int
    /// Whether there may be any number of values in a cell. These are not to be logical.
    let isList: Bool
    /// The value that the file has for undefined ones.
    let null: Int64?
    /// Of integers, and of logical values as 0 or 1. The undefined ones are the lowest possible.
    private var integers: [Int64] = []
    private var reals: [Double] = []
    /// Of all the texts together, and where each of them ends. For lists of numbers it is where these end.
    private var text: [UInt8] = [], ends: [Int] = []

    init(name: String, unit: String? = nil, comment: String? = nil, kind: Kind, count: Int = 1, isList: Bool = false, null: Int64? = nil) {
        self.name = name
        self.unit = unit
        self.comment = comment
        self.kind = kind
        self.count = kind == .text || kind == .bytes || isList ? 1 : count
        self.isList = isList
        self.null = null
    }

    // MARK: Values

    func append(_ value: Int64?) { integers.append(value == null ? .min : value ?? .min) }
    func append(_ value: Double) { reals.append(value) }

    func append(text bytes: some Sequence<UInt8>) {
        let start = text.count
        text.append(contentsOf: bytes)
        // CFITSIO reads nothing from the columns wider than some 32 thousand
        if text.count - start > Self.longestText {
            var end = start + Self.longestText
            // Not in the middle of a character
            while end > start, text[end] & 0xc0 == 0x80 { end -= 1 }
            text.removeSubrange(end...)
            text.append(contentsOf: "...".utf8)
        }
        ends.append(text.count)
    }

    /// Ends a list, of the numbers added since the last one.
    func endList() { ends.append(max(integers.count, reals.count)) }

    func append(list: [[UInt8]]) {
        let start = text.count
        for (i, item) in list.enumerated() {
            guard text.count - start + item.count < Self.longestTexts else { break }
            if i > 0 { text.append(10) }
            text.append(contentsOf: item.lazy.map { $0 == 10 || $0 == 0 ? 32 : $0 })
        }
        ends.append(text.count)
    }

    func append(bytes: some Sequence<UInt8>) {
        text.append(contentsOf: bytes)
        ends.append(text.count)
    }

    /// A single value as it is written, undefined if it cannot be understood.
    func append(parsing bytes: Bytes) {
        switch kind {
        case .integer: append(parseInteger(bytes))
        case .real, .float: append(parseReal(bytes) ?? .nan)
        case .logical: append(parseLogical(bytes).map { $0 ? 1 : 0 })
        case .text: append(text: bytes)
        case .bytes: append(bytes: bytes)
        }
    }

    /// An undefined cell.
    func appendUndefined() {
        if isList, kind != .text { return endList() }
        switch kind {
        case .integer, .logical: integers.append(contentsOf: repeatElement(.min, count: count))
        case .real, .float: reals.append(contentsOf: repeatElement(.nan, count: count))
        case .text, .bytes: ends.append(text.count)
        }
    }

    /// All of them, if it is a column of texts.
    var texts: [String] {
        guard kind == .text else { return [] }
        var start = 0
        return ends.map { end in
            defer { start = end }
            return String(decoding: text[start..<end], as: UTF8.self)
        }
    }

    // MARK: Writing

    var rowCount: Int { (isInHeap || kind == .text ? ends.count : max(integers.count, reals.count)) / count }

    /// How it is in the binary table: the format, bytes in a cell and what stands for undefined integers.
    struct Layout {
        let format: String
        let width: Int
        var null: Int64?
    }

    /// Whether the rows only tell where the values are.
    var isInHeap: Bool { isList || kind == .bytes }

    var layout: Layout {
        if isInHeap { return heapLayout }
        switch kind {
        case .real: return Layout(format: "\(count)D", width: 8 * count)
        case .float: return Layout(format: "\(count)E", width: 4 * count)
        case .logical: return Layout(format: "\(count)L", width: count)
        case .integer:
            let hasNull = integers.contains(.min)
            return isShort ? Layout(format: "\(count)J", width: 4 * count, null: hasNull ? Int64(Int32.min) : nil)
                : Layout(format: "\(count)K", width: 8 * count, null: hasNull ? .min : nil)
        case .text, .bytes: return Layout(format: "\(max(longest, 1))A", width: max(longest, 1))
        }
    }

    private var isShort: Bool { integers.allSatisfy { $0 == .min || $0 > Int64(Int32.min) && $0 <= Int64(Int32.max) } }

    private var longest: Int {
        var longest = 0, start = 0
        for end in ends {
            longest = max(longest, end - start)
            start = end
        }
        return longest
    }

    private var heapLayout: Layout {
        let type: String, null: Int64?
        switch kind {
        case .integer, .logical:
            type = isShort ? "J" : "K"
            null = !integers.contains(.min) ? nil : isShort ? Int64(Int32.min) : .min
        case .real: (type, null) = ("D", nil)
        case .float: (type, null) = ("E", nil)
        case .text: (type, null) = ("A", nil)
        case .bytes: (type, null) = ("B", nil)
        }
        return Layout(format: "1Q\(type)(\(longest))", width: 16, null: null)
    }

    /// In bytes, of all the rows.
    var heapSize: Int {
        guard isInHeap else { return 0 }
        return elementSize * (kind == .text || kind == .bytes ? text.count : max(integers.count, reals.count))
    }

    private var elementSize: Int {
        switch kind {
        case .text, .bytes: return 1
        case .float: return 4
        case .real: return 8
        case .integer, .logical: return isShort ? 4 : 8
        }
    }

    /// Takes the values out, as they are in the heap.
    func heap() -> [UInt8] {
        func store<T>(_ values: some Sequence<T>, size: Int, count: Int) -> [UInt8] {
            [UInt8](unsafeUninitializedCapacity: size * count) { buffer, filled in
                let bytes = UnsafeMutableRawBufferPointer(buffer)
                for (i, value) in values.enumerated() { bytes.storeBytes(of: value, toByteOffset: i * size, as: T.self) }
                filled = size * count
            }
        }
        defer { (integers, reals, text) = ([], [], []) }
        switch kind {
        case .text, .bytes: return text
        case .real: return store(reals.lazy.map { $0.bitPattern.bigEndian }, size: 8, count: reals.count)
        case .float: return store(reals.lazy.map { Float($0).bitPattern.bigEndian }, size: 4, count: reals.count)
        case .integer, .logical:
            return isShort ? store(integers.lazy.map { ($0 == .min ? .min : Int32($0)).bigEndian }, size: 4, count: integers.count)
                : store(integers.lazy.map { $0.bigEndian }, size: 8, count: integers.count)
        }
    }

    /// Puts where the values are in the rows: how many, and from which byte of the heap.
    func fillPlaces(_ rows: UnsafeMutableRawBufferPointer, at offset: Int, stride: Int, from first: Int) {
        let size = elementSize
        var start = 0
        for (row, end) in ends.enumerated() where end > start {
            rows.storeBytes(of: Int64(end - start).bigEndian, toByteOffset: row * stride + offset, as: Int64.self)
            rows.storeBytes(of: Int64(first + start * size).bigEndian, toByteOffset: row * stride + offset + 8, as: Int64.self)
            start = end
        }
    }

    /// Puts the values in their places in the rows, which are all zeros before.
    func fill(_ rows: UnsafeMutableRawBufferPointer, at offset: Int, stride: Int, _ layout: Layout) {
        // The values are not to be mapped by key paths, which are many times slower
        func store<T>(_ values: some Sequence<T>, size: Int) {
            for (i, value) in values.enumerated() {
                rows.storeBytes(of: value, toByteOffset: i / count * stride + offset + i % count * size, as: T.self)
            }
        }
        switch kind {
        case .real: store(reals.lazy.map { $0.bitPattern.bigEndian }, size: 8)
        case .float: store(reals.lazy.map { Float($0).bitPattern.bigEndian }, size: 4)
        case .logical: store(integers.lazy.map { $0 == .min ? 0 : $0 == 0 ? UInt8(ascii: "F") : UInt8(ascii: "T") }, size: 1)
        case .integer where layout.width == 4 * count: store(integers.lazy.map { ($0 == .min ? .min : Int32($0)).bigEndian }, size: 4)
        case .integer: store(integers.lazy.map { $0.bigEndian }, size: 8)
        case .bytes: break
        case .text:
            text.withUnsafeBytes { text in
                var start = 0
                for (row, end) in ends.enumerated() {
                    if end > start {
                        UnsafeMutableRawBufferPointer(rebasing: rows[(row * stride + offset)...]).copyMemory(from: UnsafeRawBufferPointer(rebasing: text[start..<end]))
                    }
                    start = end
                }
            }
        }
    }
}

/// Makes a FITS file in memory, for the tables to be used as any others.
func makeFITS(_ tables: [NewTable]) throws -> UnsafeMutablePointer<fitsfile>? {
    var fptr: UnsafeMutablePointer<fitsfile>?, status: Int32 = 0
    ffinit(&fptr, "mem://", &status)
    /// The headers can have nothing but ASCII.
    func plain(_ text: String, _ length: Int = 68) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.prefix(length).map { (32..<127).contains($0.value) ? $0 : "?" }))
    }
    for table in tables {
        guard (1...999).contains(table.columns.count) else {
            ffclos(fptr, &status)
            throw FITSError(table.columns.isEmpty ? "There are no columns in the table" : "There are too many columns in the table: \(table.columns.count)")
        }
        let layouts = table.columns.map(\.layout), stride = layouts.reduce(0) { $0 + $1.width }, count = table.columns[0].rowCount
        func pointers(_ strings: [String]) -> [UnsafeMutablePointer<CChar>?] { strings.map { strdup($0) } }
        var names = pointers(table.columns.map { plain($0.name) }), formats = pointers(layouts.map(\.format))
        var units = pointers(table.columns.map { plain($0.unit ?? "") })
        ffcrtb(fptr, BINARY_TBL, Int64(count), Int32(names.count), &names, &formats, &units, plain(table.name), &status)
        for pointer in names + formats + units { free(pointer) }
        for (i, column) in table.columns.enumerated() {
            if let null = layouts[i].null { ffpkyj(fptr, "TNULL\(i + 1)", null, nil, &status) }
            if let comment = column.comment, !comment.isEmpty { ffpkys(fptr, "TCOMM\(i + 1)", plain(comment), nil, &status) }
        }
        for card in table.cards { ffprec(fptr, card.raw, &status) }
        let heapSizes = table.columns.map(\.heapSize), heapSize = heapSizes.reduce(0, +)
        ffmkyj(fptr, "PCOUNT", Int64(heapSize), nil, &status)
        ffrdef(fptr, &status)
        guard count > 0 else { continue }
        // The cells of a column all take as much as its longest text
        guard Double(count) * Double(stride) + Double(heapSize) < Double(ProcessInfo.processInfo.physicalMemory) else {
            ffclos(fptr, &status)
            throw FITSError("The table is too large to be opened: \(count) rows of \(stride) bytes")
        }
        var rows = [UInt8](repeating: 0, count: count * stride)
        rows.withUnsafeMutableBytes { rows in
            var offset = 0, first = 0
            for (i, column) in table.columns.enumerated() {
                if column.isInHeap { column.fillPlaces(rows, at: offset, stride: stride, from: first) } else { column.fill(rows, at: offset, stride: stride, layouts[i]) }
                offset += layouts[i].width
                first += heapSizes[i]
            }
        }
        ffptbb(fptr, 1, 1, Int64(rows.count), &rows, &status)
        // The heap goes right after the rows
        var first = rows.count
        for (i, column) in table.columns.enumerated() where heapSizes[i] > 0 {
            var heap = column.heap()
            ffpextn(fptr, Int64(first), Int64(heap.count), &heap, &status)
            first += heapSizes[i]
        }
    }
    guard status == 0 else {
        let error = FITSError(status: status)
        status = 0
        ffclos(fptr, &status)
        throw error
    }
    return fptr
}

// MARK: Parsing of values

func isSpace(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 || byte == 10 || byte == 13 }

func trimmed(_ bytes: Bytes) -> Bytes {
    var start = 0, end = bytes.count
    while start < end, isSpace(bytes[start]) { start += 1 }
    while end > start, isSpace(bytes[end - 1]) { end -= 1 }
    return Bytes(rebasing: bytes[start..<end])
}

func equals(_ bytes: Bytes, _ text: StaticString) -> Bool {
    bytes.count == text.utf8CodeUnitCount && strncasecmp(UnsafeRawPointer(bytes.baseAddress!).assumingMemoryBound(to: CChar.self),
                                                         UnsafeRawPointer(text.utf8Start).assumingMemoryBound(to: CChar.self), bytes.count) == 0
}

/// The ways that undefined values are written in.
func isUndefined(_ bytes: Bytes) -> Bool {
    guard bytes.count > 0 else { return true }
    guard bytes.count <= 4, !(48...57).contains(bytes[0]) else { return false }
    return equals(bytes, "nan") || equals(bytes, "null") || equals(bytes, "none") || equals(bytes, "na") || equals(bytes, "n/a")
        || equals(bytes, "--") || equals(bytes, "-") || equals(bytes, "\\N")
}

func isWhole(_ bytes: Bytes) -> Bool {
    let digits = bytes.first == 45 || bytes.first == 43 ? bytes.dropFirst() : bytes[...]
    return !digits.isEmpty && digits.allSatisfy { (48...57).contains($0) }
}

func parseInteger(_ bytes: Bytes) -> Int64? {
    guard isWhole(bytes) else { return nil }
    let isNegative = bytes[0] == 45
    var value: Int64 = 0
    for byte in bytes where byte >= 48 {
        let (tens, isLong) = value.multipliedReportingOverflow(by: 10)
        let (sum, isOver) = isNegative ? tens.subtractingReportingOverflow(Int64(byte - 48)) : tens.addingReportingOverflow(Int64(byte - 48))
        if isLong || isOver { return nil }
        value = sum
    }
    // The lowest one stands for undefined
    return value == .min ? nil : value
}

func parseReal(_ bytes: Bytes) -> Double? {
    guard let start = bytes.baseAddress, bytes.count > 0, !isSpace(bytes[0]) else { return nil }
    // Neither is a number here, whatever strtod says
    if bytes.count > 1, bytes[1] | 32 == 120 || bytes.count > 2 && bytes[2] | 32 == 120 { return nil }
    return start.withMemoryRebound(to: CChar.self, capacity: bytes.count + 1) { text in
        var end: UnsafeMutablePointer<CChar>?
        let value = strtod(text, &end)
        return end == UnsafeMutablePointer(mutating: text + bytes.count) ? value : nil
    }
}

func parseLogical(_ bytes: Bytes) -> Bool? {
    if equals(bytes, "true") || equals(bytes, "t") || equals(bytes, "1") { return true }
    if equals(bytes, "false") || equals(bytes, "f") || equals(bytes, "0") { return false }
    return nil
}
