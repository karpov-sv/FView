import CFITSIO
import Foundation

/// The files that rows of a table can be saved to.
public enum TableFormat: String, CaseIterable, Sendable {
    case fits, csv
}

/// Text with commas between the values.
public enum CSV {
    public static func text(_ rows: [[String]]) -> String { rows.map { $0.map(quoted).joined(separator: ",") + "\n" }.joined() }

    /// With no more digits than the value has, which may be one of 32 bits. Empty for undefined ones.
    public static func text(_ value: Double) -> String { value.isNaN ? "" : Double(Float(value)) == value ? "\(Float(value))" : "\(value)" }

    static func quoted(_ text: String) -> String {
        // By bytes, as a line end of two characters is a single one in Swift
        guard text.utf8.contains(where: { [44, 34, 10, 13].contains($0) }) || text.first == " " || text.last == " " else { return text }
        return "\"" + text.replacing("\"", with: "\"\"") + "\""
    }
}

/// Names for files that are saved together.
public enum FileNames {
    /// With numbers added to those that are there already, or are repeated.
    public static func free(_ names: [String], isTaken: (String) -> Bool) -> [String] {
        var used = Set<String>()
        return names.map { name in
            let parts = name as NSString, end = parts.pathExtension.isEmpty ? "" : "." + parts.pathExtension
            var new = name, number = 2
            // They are the same to the disk whatever the case of the letters is
            while used.contains(new.lowercased()) || isTaken(new) { (new, number) = ("\(parts.deletingPathExtension) \(number)\(end)", number + 1) }
            used.insert(new.lowercased())
            return new
        }
    }
}

extension FITSFile {
    /// Rows, or bytes, to take at a time.
    private static let rowsTaken = 10_000, bytesTaken = 1 << 23

    /// Saves rows of a table in the order given, or all of them if there is none.
    ///
    /// - Parameters:
    ///   - chosen: Numbers of the columns to save. Nil for all.
    ///   - note: How the rows were selected, for the history in the header.
    public func save(_ hdu: FITSHDU, rows: [Int]?, columns chosen: Set<Int>? = nil, to url: URL, as format: TableFormat, note: String? = nil) throws {
        guard case .table(let count, let all) = hdu.content else { throw FITSError("Not a table") }
        let columns = all.filter { chosen?.contains($0.index) ?? true }
        guard !columns.isEmpty || all.isEmpty else { throw FITSError("There are no columns to save") }
        try select(hdu)
        // In a damaged file there may be any number of them
        guard let table = fptr?.pointee.Fptr.pointee, count == 0 || table.rowlength > 0 && count <= Int(size / table.rowlength) else {
            throw FITSError("The table is not complete")
        }
        let rows = rows ?? Array(0..<count)
        try replace(url) { new in
            switch format {
            case .fits: try saveFITS(hdu, columns, of: all.map(\.index), rows, to: new, note: note)
            case .csv: try saveCSV(hdu, columns, rows, to: new)
            }
        }
    }

    /// Saves the whole file with all its HDUs: byte by byte if it is a FITS file as it is, or else as what it was unpacked or converted to.
    public func save(to url: URL) throws {
        try replace(url) { new in
            if let memory, let bytes = memory.address.pointee { return try Data(bytesNoCopy: bytes, count: memory.size.pointee, deallocator: .none).write(to: new) }
            if !isConverted, let file = try? FileHandle(forReadingFrom: self.url), (try? file.read(upToCount: 9)) == Data("SIMPLE  =".utf8) {
                return try FileManager.default.copyItem(at: self.url, to: new)
            }
            var out: UnsafeMutablePointer<fitsfile>?
            try check { ffdkinit(&out, new.path, &$0) }
            var isClosed = false
            defer {
                var status: Int32 = 0
                if !isClosed { ffclos(out, &status) }
                ffcmsg()
            }
            try check { ffcpfl(fptr, out, 1, 1, 1, &$0) }
            isClosed = true
            try check { ffclos(out, &$0) }
        }
    }

    func replace(_ url: URL, _ write: (URL) throws -> Void) throws {
        guard url.resolvingSymlinksInPath().standardizedFileURL != self.url.resolvingSymlinksInPath().standardizedFileURL else {
            throw FITSError("This is the file that it is from. Choose another name")
        }
        let files = FileManager.default
        // The file there was, if any, stays until the new one is complete
        let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? files.removeItem(at: folder) }
        let new = folder.appendingPathComponent("new")
        try write(new)
        if files.fileExists(atPath: url.path) { _ = try files.replaceItemAt(url, withItemAt: new) } else { try files.moveItem(at: new, to: url) }
    }

    /// Rows that go one after another in the file, to be read together.
    private static func runs(_ rows: ArraySlice<Int>) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        for row in rows {
            if let last = runs.last, last.upperBound == row { runs[runs.count - 1] = last.lowerBound..<(row + 1) } else { runs.append(row..<(row + 1)) }
        }
        return runs
    }

    // MARK: FITS

    /// Copies the rows as they are in the file, byte by byte, with the header of the table.
    private func saveFITS(_ hdu: FITSHDU, _ columns: [FITSColumn], of all: [Int], _ rows: [Int], to url: URL, note: String?) throws {
        var out: UnsafeMutablePointer<fitsfile>?
        try check { ffdkinit(&out, url.path, &$0) }
        var isClosed = false
        defer {
            var status: Int32 = 0
            if !isClosed { ffclos(out, &status) }
            ffcmsg()
        }
        if !isConverted, let first = hdus.first, first.index != hdu.index, !first.hasData {
            try select(first)
            try check { ffcphd(fptr, out, &$0) }
        } else {
            try check { ffcrim(out, BYTE_IMG, 0, nil, &$0) }
        }
        try select(hdu)
        try check { ffcphd(fptr, out, &$0) }
        // These would not be true any more
        for key in ["THEAP", "CHECKSUM", "DATASUM"] {
            var status: Int32 = 0
            ffdkey(out, key, &status)
            ffcmsg()
        }
        if let note {
            let plain = String(String.UnicodeScalarView(note.unicodeScalars.map { (32..<127).contains($0.value) ? $0 : "?" }))
            try check { ffphis(out, plain, &$0) }
        }
        try check { ffmkyj(out, "NAXIS2", Int64(rows.count), nil, &$0) }
        try check { ffmkyj(out, "PCOUNT", 0, nil, &$0) }
        guard let table = fptr?.pointee.Fptr.pointee else { throw FITSError("Not a table") }
        let isWhole = columns.count == all.count
        if !isWhole { try removeColumns(all, of: hdu, but: columns, from: out, rows: rows.count) }
        try check { ffrdef(out, &$0) }

        let stride = Int(table.rowlength), heapStart = Int(table.heapstart)
        /// Where the columns are in the rows, and where they go. Nil if these are the same.
        let places: [(from: Int, to: Int, count: Int)]? = try isWhole ? nil : {
            guard let new = out?.pointee.Fptr.pointee, Int(new.tfield) == columns.count else { throw FITSError("The columns cannot be saved") }
            let starts = (0..<Int(table.tfield)).map { Int(table.tableptr[$0].tbcol) } + [stride], ends = (0..<columns.count).map { Int(new.tableptr[$0].tbcol) } + [Int(new.rowlength)]
            return try columns.enumerated().map { i, column in
                let place = (starts[column.index - 1], ends[i], min(starts[column.index] - starts[column.index - 1], ends[i + 1] - ends[i]))
                guard place.0 >= 0, place.1 >= 0, place.2 >= 0, place.0 + place.2 <= stride else { throw FITSError("The table is damaged") }
                return place
            }
        }()
        let newStride = isWhole ? stride : Int(out?.pointee.Fptr.pointee.rowlength ?? 0), blank: UInt8 = table.hdutype == ASCII_TBL ? 32 : 0
        /// Those with their values in the heap: where in the row it is told, whether in 64 bits, and how many bits a value takes.
        let listed: [(offset: Int, isLong: Bool, bits: Int)] = try columns.filter(\.isVariableLength).map { column in
            let type = column.format.uppercased().drop { $0.isNumber }.prefix(2)
            guard type.count == 2, let last = type.last,
                  let bits = ["X": 1, "L": 8, "A": 8, "B": 8, "S": 8, "I": 16, "U": 16, "J": 32, "V": 32, "E": 32, "K": 64, "W": 64, "D": 64, "C": 64, "M": 128][last] else {
                throw FITSError("The format of the column \(column.name) is not known")
            }
            return (Int(table.tableptr[column.index - 1].tbcol), type.first == "Q", bits)
        }

        var heap: [(start: Int, count: Int)] = [], heapSize = 0, done = 0
        let taken = max(1, Self.bytesTaken / max(stride, 1))
        while done < rows.count {
            let part = rows[done..<min(done + taken, rows.count)]
            var bytes = [UInt8](repeating: 0, count: part.count * stride)
            try bytes.withUnsafeMutableBufferPointer { bytes in
                var at = 0
                for run in Self.runs(part) {
                    try check { ffgtbb(fptr, Int64(run.lowerBound + 1), 1, Int64(run.count * stride), bytes.baseAddress! + at, &$0) }
                    at += run.count * stride
                }
                let raw = UnsafeMutableRawBufferPointer(bytes)
                for row in 0..<part.count {
                    for (offset, isLong, bits) in listed {
                        let place = row * stride + offset
                        func load(_ i: Int) -> Int {
                            isLong ? Int(Int64(bigEndian: raw.loadUnaligned(fromByteOffset: place + 8 * i, as: Int64.self)))
                                : Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: place + 4 * i, as: UInt32.self)))
                        }
                        let count = load(0), start = load(1), (all, isOver) = count.multipliedReportingOverflow(by: bits)
                        guard count >= 0, start >= 0, !isOver, all < Int.max - 8, start < Int(table.heapsize) || count == 0 else { throw FITSError("The table is damaged") }
                        let size = (all + 7) / 8, new = size > 0 ? heapSize : 0
                        guard size <= Int(table.heapsize) - start || size == 0 else { throw FITSError("The table is damaged") }
                        if isLong { raw.storeBytes(of: Int64(new).bigEndian, toByteOffset: place + 8, as: Int64.self) } else {
                            guard new <= Int(Int32.max) else { throw FITSError("There is too much in the lists of the table for its format") }
                            raw.storeBytes(of: UInt32(new).bigEndian, toByteOffset: place + 4, as: UInt32.self)
                        }
                        guard size > 0 else { continue }
                        // What was together stays together
                        if let last = heap.last, last.start + last.count == start { heap[heap.count - 1].count += size } else { heap.append((start, size)) }
                        heapSize += size
                    }
                }
                guard let places else { return try check { ffptbb(out, Int64(done + 1), 1, Int64(bytes.count), bytes.baseAddress!, &$0) } }
                var packed = [UInt8](repeating: blank, count: part.count * newStride)
                packed.withUnsafeMutableBytes { packed in
                    for row in 0..<part.count {
                        for (from, to, count) in places where count > 0 {
                            packed.baseAddress!.advanced(by: row * newStride + to).copyMemory(from: raw.baseAddress! + row * stride + from, byteCount: count)
                        }
                    }
                }
                try check { ffptbb(out, Int64(done + 1), 1, Int64(packed.count), &packed, &$0) }
            }
            done += part.count
        }

        if heapSize > 0 {
            try check { ffmkyj(out, "PCOUNT", Int64(heapSize), nil, &$0) }
            try check { ffrdef(out, &$0) }
            var buffer = [UInt8](repeating: 0, count: Self.bytesTaken), filled = 0, written = rows.count * newStride
            func flush() throws {
                guard filled > 0 else { return }
                try check { ffpextn(out, Int64(written), Int64(filled), &buffer, &$0) }
                written += filled
                filled = 0
            }
            for (start, count) in heap {
                var at = 0
                while at < count {
                    if filled == buffer.count { try flush() }
                    let size = min(count - at, buffer.count - filled)
                    try buffer.withUnsafeMutableBufferPointer { buffer in
                        try check { ffgextn(fptr, Int64(heapStart + start + at), Int64(size), buffer.baseAddress! + filled, &$0) }
                    }
                    at += size
                    filled += size
                }
            }
            try flush()
        }
        isClosed = true
        try check { ffclos(out, &$0) }
    }

    /// Takes them out of the header, before there are any rows, which would have to be moved.
    private func removeColumns(_ all: [Int], of hdu: FITSHDU, but columns: [FITSColumn], from out: UnsafeMutablePointer<fitsfile>?, rows: Int) throws {
        try check { ffmkyj(out, "NAXIS2", 0, nil, &$0) }
        try check { ffrdef(out, &$0) }
        let kept = Set(columns.map(\.index))
        for index in all.reversed() where !kept.contains(index) { try check { ffdcol(out, Int32(index), &$0) } }
        // CFITSIO knows only the keywords of the standard
        for name in ["TCOMM", "TUCD", "TUTYP", "TDESC"] {
            var new = 0
            for index in all {
                if kept.contains(index) { new += 1 }
                guard !kept.contains(index) || new != index, hdu.header.cards.contains(where: { $0.key == "\(name)\(index)" }) else { continue }
                var status: Int32 = 0
                if kept.contains(index) { ffmnam(out, "\(name)\(index)", "\(name)\(new)", &status) } else { ffdkey(out, "\(name)\(index)", &status) }
                if status != 0 { ffcmsg() }
            }
        }
        try check { ffmkyj(out, "NAXIS2", Int64(rows), nil, &$0) }
    }

    // MARK: CSV

    /// Writes the values in full, with lists as those of JSON. What is undefined is left empty, and files in the cells are left out.
    private func saveCSV(_ hdu: FITSHDU, _ columns: [FITSColumn], _ rows: [Int], to url: URL) throws {
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        let columns = columns.filter { !(isConverted && $0.isBinary) }
        guard !columns.isEmpty else { throw FITSError("There is nothing in the table to be written as text") }
        try file.write(contentsOf: Data(CSV.text([columns.map(\.name)]).utf8))
        var done = 0
        while done < rows.count {
            let part = rows[done..<min(done + Self.rowsTaken, rows.count)], runs = Self.runs(part)
            let cells = try columns.map { column in try runs.flatMap { try values(column, of: hdu, rows: $0) } }
            var text = ""
            for row in 0..<part.count {
                for (i, column) in cells.enumerated() {
                    if i > 0 { text += "," }
                    text += column[row]
                }
                text += "\n"
            }
            try file.write(contentsOf: Data(text.utf8))
            done += part.count
        }
    }

    private static func quotedInList(_ text: String) -> String {
        // Undefined ones are kept as empty
        text.isEmpty ? "null" : (try? JSONEncoder().encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    private func values(_ column: FITSColumn, of hdu: FITSHDU, rows: Range<Int>) throws -> [String] {
        if column.isScalar, !column.isTextList { return try elements(column, of: hdu, row: rows.lowerBound, count: rows.count, isList: false) }
        return try rows.map { CSV.quoted(try list(column, of: hdu, row: $0)) }
    }

    /// All that is in a cell with a list. Empty if there is nothing.
    private func list(_ column: FITSColumn, of hdu: FITSHDU, row: Int) throws -> String {
        if column.isTextList {
            let texts = readTexts(column, of: hdu, row: row)
            return texts.isEmpty ? "" : "[" + texts.map(Self.quotedInList).joined(separator: ", ") + "]"
        }
        let count = try cellLength(column, of: hdu, row: row)
        if abs(column.typeCode) == TBIT {
            // They come by eight
            return String((0..<((count + 7) / 8)).map { elementText(column, row: row, element: $0) }.joined().prefix(count))
        }
        return count == 0 ? "" : "[" + (try elements(column, of: hdu, row: row, count: count, isList: true)).joined(separator: ", ") + "]"
    }

    /// Cells of a column to be used elsewhere: as they are shown, but with the whole of the lists.
    public func readWhole(_ column: FITSColumn, of hdu: FITSHDU, rows: [Int]) throws -> [String] {
        if !column.isTextList, column.isScalar || column.isText || column.isBinary && isConverted { return try readText(hdu, columns: [column], rows: rows)[0] }
        try select(hdu)
        return try rows.map { try list(column, of: hdu, row: $0) }
    }

    /// Values one after another: of a list, or of a column with one in each cell.
    private func elements(_ column: FITSColumn, of hdu: FITSHDU, row: Int, count: Int, isList: Bool) throws -> [String] {
        let undefined = isList ? "null" : "", type = abs(column.typeCode)
        if type == TFLOAT || type == TDOUBLE {
            return try readColumn(column, of: hdu, row: row, count: count).map { $0.isNaN ? undefined : type == TFLOAT ? "\(Float($0))" : "\($0)" }
        }
        // The longest unsigned ones have no place among these
        if column.isNumeric, type != TULONGLONG { return try readIntegers(column, of: hdu, row: row, count: count).map { $0.map(String.init) ?? undefined } }
        try select(hdu)
        // Not to be found in any text
        let mark = "\u{1}"
        return (0..<count).map { i in
            let text = elementText(column, row: isList ? row : row + i, element: isList ? i : 0, undefined: mark)
            if text == mark { return undefined }
            if type == TLOGICAL { return text == "T" ? "true" : "false" }
            return column.isNumeric ? text : isList ? Self.quotedInList(text) : CSV.quoted(text)
        }
    }
}
