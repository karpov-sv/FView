import CFITSIO
import Foundation

/// A piece of a file being parsed. The byte after it can always be read, and is no part of a number.
typealias Bytes = UnsafeBufferPointer<UInt8>

/// A table from a file of another format, on its way to become a FITS one.
struct NewTable {
    var name: String
    var columns: [NewColumn]
    /// What was not as expected.
    var problem: String?
}

final class NewColumn {
    enum Kind { case integer, real, float, logical, text }

    private static let longestText = 10_000

    let name: String
    let unit: String?
    let comment: String?
    let kind: Kind
    /// Values in a cell; always one for a text.
    let count: Int
    /// The value that the file has for undefined ones.
    let null: Int64?
    /// Of integers, and of logical values as 0 or 1. The undefined ones are the lowest possible.
    private var integers: [Int64] = []
    private var reals: [Double] = []
    /// Of all the texts together, and where each of them ends.
    private var text: [UInt8] = [], ends: [Int] = []

    init(name: String, unit: String? = nil, comment: String? = nil, kind: Kind, count: Int = 1, null: Int64? = nil) {
        self.name = name
        self.unit = unit
        self.comment = comment
        self.kind = kind
        self.count = kind == .text ? 1 : count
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

    /// A single value as it is written, undefined if it cannot be understood.
    func append(parsing bytes: Bytes) {
        switch kind {
        case .integer: append(parseInteger(bytes))
        case .real, .float: append(parseReal(bytes) ?? .nan)
        case .logical: append(parseLogical(bytes).map { $0 ? 1 : 0 })
        case .text: append(text: bytes)
        }
    }

    /// An undefined cell.
    func appendUndefined() {
        switch kind {
        case .integer, .logical: integers.append(contentsOf: repeatElement(.min, count: count))
        case .real, .float: reals.append(contentsOf: repeatElement(.nan, count: count))
        case .text: ends.append(text.count)
        }
    }

    // MARK: Writing

    var rowCount: Int { (kind == .text ? ends.count : max(integers.count, reals.count)) / count }

    /// How it is in the binary table: the format, bytes in a cell and what stands for undefined integers.
    struct Layout {
        let format: String
        let width: Int
        var null: Int64?
    }

    var layout: Layout {
        switch kind {
        case .real: return Layout(format: "\(count)D", width: 8 * count)
        case .float: return Layout(format: "\(count)E", width: 4 * count)
        case .logical: return Layout(format: "\(count)L", width: count)
        case .integer:
            let hasNull = integers.contains(.min), defined = integers.lazy.filter { $0 != .min }
            let isShort = defined.allSatisfy { $0 > Int64(Int32.min) && $0 <= Int64(Int32.max) }
            return isShort ? Layout(format: "\(count)J", width: 4 * count, null: hasNull ? Int64(Int32.min) : nil)
                : Layout(format: "\(count)K", width: 8 * count, null: hasNull ? .min : nil)
        case .text:
            var longest = 1, start = 0
            for end in ends {
                longest = max(longest, end - start)
                start = end
            }
            return Layout(format: "\(longest)A", width: longest)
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
        ffrdef(fptr, &status)
        guard count > 0 else { continue }
        // The cells of a column all take as much as its longest text
        guard Double(count) * Double(stride) < Double(ProcessInfo.processInfo.physicalMemory) else {
            ffclos(fptr, &status)
            throw FITSError("The table is too large to be opened: \(count) rows of \(stride) bytes")
        }
        var rows = [UInt8](repeating: 0, count: count * stride)
        rows.withUnsafeMutableBytes { rows in
            var offset = 0
            for (column, layout) in zip(table.columns, layouts) {
                column.fill(rows, at: offset, stride: stride, layout)
                offset += layout.width
            }
        }
        ffptbb(fptr, 1, 1, Int64(rows.count), &rows, &status)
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
