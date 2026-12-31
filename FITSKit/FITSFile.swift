import CFITSIO
import Foundation

public struct FITSError: LocalizedError {
    public let message: String
    public var errorDescription: String? { message }

    init(_ message: String) { self.message = message }

    init(status: Int32) {
        let text = cString(Int(FLEN_STATUS)) { ffgerr(status, $0) }
        self.message = "\(text) (CFITSIO status \(status))"
        ffcmsg()
    }
}

/// Runs a C function filling a character buffer, and returns what it wrote.
func cString(_ capacity: Int, _ body: (UnsafeMutablePointer<CChar>) -> Void) -> String {
    var buffer = [CChar](repeating: 0, count: capacity + 1)
    buffer.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
    // Headers should be ASCII, but not all are
    return String(validatingUTF8: buffer)
        ?? String(String.UnicodeScalarView(buffer.prefix { $0 != 0 }.map { Unicode.Scalar(UInt8(bitPattern: $0)) }))
}

public struct FITSColumn: Sendable {
    public let index: Int
    public let name: String
    public let format: String
    public let unit: String?
    let typeCode: Int32
    /// Number of elements in a cell; 0 for variable-length columns.
    public let repeatCount: Int

    var isVariableLength: Bool { typeCode < 0 }

    var isNumeric: Bool {
        [TBYTE, TSBYTE, TSHORT, TUSHORT, TINT, TUINT, TLONG, TULONG,
         TLONGLONG, TULONGLONG, TFLOAT, TDOUBLE].contains(abs(typeCode))
    }

    var normalizedName: String { normalizeName(name) }
}

public struct FITSHDU: Sendable {
    public enum Content: Sendable {
        /// Axis lengths, in FITS order (NAXIS1 first).
        case image(axes: [Int], bitpix: Int)
        case table(rows: Int, columns: [FITSColumn])
    }

    /// Zero based, as in astropy and ds9.
    public let index: Int
    public let header: FITSHeader
    public let content: Content
    /// The column that the planes of an image are in the cells of, in a table that is seen as one. It has the number of the table then.
    var cells: FITSColumn?

    public var name: String? { header.string("EXTNAME") ?? (index == 0 ? "PRIMARY" : nil) }

    public var hasData: Bool {
        switch content {
        case .image(let axes, _): return !axes.isEmpty && !axes.contains(0)
        case .table(let rows, let columns): return rows > 0 && !columns.isEmpty
        }
    }
}

/// A part of an image, reduced to a displayable size. The first row is the bottom one.
public struct FITSPlane: Sendable {
    public let width: Int
    public let height: Int
    public let pixels: [Float]
    public let binning: Int
    public let planeIndex: Int
    public let planeCount: Int
    /// Whether a part of the image could not be read.
    public let isIncomplete: Bool
    /// Those of its pixels that the automatic cuts are to be of. Nil for all.
    var section: (x: Range<Int>, y: Range<Int>)?

    /// Pixels of a part of the image, given in its full resolution.
    func part(x: Range<Int>, y: Range<Int>) -> FITSPlane {
        let columns = (x.lowerBound / binning)..<min((x.upperBound + binning - 1) / binning, width)
        let rows = (y.lowerBound / binning)..<min((y.upperBound + binning - 1) / binning, height)
        return FITSPlane(width: columns.count, height: rows.count, pixels: rows.flatMap { pixels[($0 * width + columns.lowerBound)..<($0 * width + columns.upperBound)] },
                         binning: binning, planeIndex: planeIndex, planeCount: planeCount, isIncomplete: isIncomplete,
                         section: section.flatMap { section in
                             let x = section.x.clamped(to: columns), y = section.y.clamped(to: rows)
                             guard !x.isEmpty, !y.isEmpty else { return nil }
                             return ((x.lowerBound - columns.lowerBound)..<(x.upperBound - columns.lowerBound), (y.lowerBound - rows.lowerBound)..<(y.upperBound - rows.lowerBound))
                         })
    }
}

/// The part of an image that is of the sky, and not of the overscan or the edges of the detector.
struct DataSection {
    let x, y: Range<Int>
    private let width, height: Int

    /// From DATASEC, as `[31:4126,12:4107]`. Nil if there is none, or if it makes no sense for the image, as when that was trimmed or binned later.
    init?(_ header: FITSHeader, axes: [Int]) {
        guard axes.count >= 2, let text = header.string("DATASEC")?.filter({ !$0.isWhitespace }), text.hasPrefix("["), text.hasSuffix("]") else { return nil }
        let parts = text.dropFirst().dropLast().split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == axes.count || parts.count == 2 else { return nil }
        let ranges = zip(parts, axes).prefix(2).compactMap { part, length -> Range<Int>? in
            let ends = part.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
            // They go backwards if the image is flipped
            guard ends.count == 2, let a = ends[0], let b = ends[1], min(a, b) >= 1, max(a, b) <= length else { return nil }
            return (min(a, b) - 1)..<max(a, b)
        }
        guard ranges.count == 2 else { return nil }
        (x, y, width, height) = (ranges[0], ranges[1], axes[0], axes[1])
    }

    /// In the pixels of a part of the image that begins at a point and is averaged by `binning`: only those that are all inside. Nil if there are none.
    func averaged(fromX left: Int = 0, y bottom: Int = 0, width columns: Int, height rows: Int, binning: Int) -> (x: Range<Int>, y: Range<Int>)? {
        func averaged(_ range: Range<Int>, of length: Int, from start: Int, count: Int) -> Range<Int>? {
            let low = (max(range.lowerBound - start, 0) + binning - 1) / binning
            // The last ones of the image may be of fewer pixels
            let high = range.upperBound == length ? count : min(max(range.upperBound - start, 0) / binning, count)
            return low < high ? low..<high : nil
        }
        guard let x = averaged(x, of: width, from: left, count: columns), let y = averaged(y, of: height, from: bottom, count: rows) else { return nil }
        return (x, y)
    }
}

/// Read-only access to a FITS file. Not thread safe: use an instance from one thread at a time.
public final class FITSFile {
    /// Not optional for CFITSIO, whatever its manual says: it crashes on undefined values without it.
    var anyNull: Int32 = 0
    /// Of the HDU selected.
    private var cells: FITSColumn?
    private(set) var fptr: UnsafeMutablePointer<fitsfile>?
    public let url: URL
    /// Whether it was of another format: the HDUs and their headers are then made up, the first one being empty.
    public let isConverted: Bool
    /// The HDUs read, which may be fewer than `hduCount`.
    public private(set) var hdus: [FITSHDU] = []
    public private(set) var hduCount = 0
    /// What stopped the reading of further HDUs, for a truncated or damaged file.
    public private(set) var problem: String?

    /// Of a file that is in the memory, which CFITSIO has to find in the same places.
    private(set) var memory: (address: UnsafeMutablePointer<UnsafeMutableRawPointer?>, size: UnsafeMutablePointer<Int>)?

    /// A file that is in the memory already.
    init(data: Data, name: String) throws {
        url = URL(fileURLWithPath: name)
        isConverted = false
        let address = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 1), size = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: max(data.count, 1), alignment: 16)
        data.copyBytes(to: bytes)
        address.initialize(to: bytes.baseAddress)
        size.initialize(to: data.count)
        memory = (address, size)
        var status: Int32 = 0
        ffomem(&fptr, "memory", READONLY, address, size, 0, nil, &status)
        guard status == 0 else { throw FITSError(status: status) }
        try readHDUs(maxHDUs: .max)
    }

    /// Of tables made here.
    init(tables: [NewTable], name: String) throws {
        url = URL(fileURLWithPath: name)
        isConverted = true
        fptr = try makeFITS(tables)
        try readHDUs(maxHDUs: .max)
    }

    public init(url: URL, maxHDUs: Int = .max) throws {
        self.url = url
        var status: Int32 = 0
        let tables = try readOtherFormat(url)
        isConverted = tables != nil
        if let tables {
            fptr = try makeFITS(tables)
        } else {
            // Unlike ffopen, this takes the path literally, with no [filter] syntax in it
            ffdkopn(&fptr, url.path, READONLY, &status)
        }
        guard status == 0 else { throw FITSError(status: status) }
        try readHDUs(maxHDUs: maxHDUs)
        problem = problem ?? tables?.lazy.compactMap(\.problem).first
    }

    private func readHDUs(maxHDUs: Int) throws {
        var total: Int32 = 0, status: Int32 = 0
        ffthdu(fptr, &total, &status)
        if status != 0 {
            problem = FITSError(status: status).message
        }
        hduCount = Int(total)

        while hdus.count < min(maxHDUs, max(hduCount, 1)) {
            do {
                hdus.append(try readHDU(hdus.count))
            } catch {
                guard !hdus.isEmpty else {
                    close()
                    throw error
                }
                problem = error.localizedDescription
                break
            }
        }
    }

    deinit {
        close()
        memory?.address.pointee?.deallocate()
        memory?.address.deallocate()
        memory?.size.deallocate()
    }

    private func close() {
        guard fptr != nil else { return }
        var status: Int32 = 0
        ffclos(fptr, &status)
        fptr = nil
        ffcmsg()
    }

    func check(_ body: (inout Int32) -> Void) throws {
        var status: Int32 = 0
        body(&status)
        if status != 0 { throw FITSError(status: status) }
    }

    func select(_ hdu: FITSHDU) throws {
        try check { ffmahd(fptr, Int32(hdu.index + 1), nil, &$0) }
        cells = hdu.cells
    }

    /// Consecutive pixels of the selected image, from the first one, counted from 1. Those from cells are to be within a plane.
    private func readPixels(_ type: Int32, from first: [Int], axes: [Int], count: Int, null: UnsafeMutableRawPointer, into values: UnsafeMutableRawPointer) throws {
        if let cells {
            try check { ffgcv(fptr, type, Int32(cells.index), Int64(first[2]), Int64((first[1] - 1) * axes[0] + first[0]), Int64(count), null, values, &anyNull, &$0) }
        } else {
            var first = first.map(Int64.init)
            try check { ffgpxvll(fptr, type, &first, Int64(count), null, values, &anyNull, &$0) }
        }
    }

    private func readHDU(_ index: Int) throws -> FITSHDU {
        var type: Int32 = 0
        try check { ffmahd(fptr, Int32(index + 1), &type, &$0) }

        var count: Int32 = 0, more: Int32 = 0
        try check { ffghsp(fptr, &count, &more, &$0) }
        var cards: [FITSCard] = []
        cards.reserveCapacity(Int(count))
        for i in stride(from: Int32(1), through: count, by: 1) {
            var status: Int32 = 0
            let raw = cString(Int(FLEN_CARD)) { ffgrec(fptr, i, $0, &status) }
            if status == 0 { cards.append(FITSCard(raw)) } else { ffcmsg() }
        }
        let header = FITSHeader(cards: cards)

        if type == IMAGE_HDU {
            var bitpix: Int32 = 0, naxis: Int32 = 0
            try check { ffgidt(fptr, &bitpix, &$0) }
            try check { ffgidm(fptr, &naxis, &$0) }
            var axes = [Int64](repeating: 0, count: Int(naxis))
            if naxis > 0 {
                try check { ffgiszll(fptr, naxis, &axes, &$0) }
            }
            return FITSHDU(index: index, header: header,
                           content: .image(axes: axes.map(Int.init), bitpix: Int(bitpix)))
        }

        var rows: Int64 = 0, ncols: Int32 = 0
        try check { ffgnrwll(fptr, &rows, &$0) }
        try check { ffgncl(fptr, &ncols, &$0) }
        var columns: [FITSColumn] = []
        for i in stride(from: Int32(1), through: ncols, by: 1) {
            var code: Int32 = 0, repeats: Int64 = 0, width: Int64 = 0
            try check { ffeqtyll(fptr, i, &code, &repeats, &width, &$0) }
            columns.append(FITSColumn(
                index: Int(i),
                name: header.string("TTYPE\(i)") ?? "col\(i)",
                format: header.string("TFORM\(i)") ?? "",
                unit: header.string("TUNIT\(i)"),
                typeCode: code,
                repeatCount: code < 0 ? 0 : Int(repeats)))
        }
        return FITSHDU(index: index, header: header, content: .table(rows: Int(rows), columns: columns))
    }

    // MARK: Data

    /// Consecutive pixels along the first axis, with undefined ones as NaN.
    func readPixels(_ hdu: FITSHDU, start: [Int], count: Int) throws -> [Double] {
        try select(hdu)
        guard case .image(let axes, _) = hdu.content else { throw FITSError("Not an image") }
        var null = Double.nan
        var values = [Double](repeating: .nan, count: count)
        try readPixels(TDOUBLE, from: start, axes: axes, count: count, null: &null, into: &values)
        return values
    }

    /// Elements of a column, in consecutive cells, with undefined ones as NaN.
    func readColumn(_ column: FITSColumn, of hdu: FITSHDU, row: Int = 0, count: Int) throws -> [Double] {
        guard count > 0 else { return [] }
        try select(hdu)
        var values = [Double](repeating: .nan, count: count)
        try check {
            ffgcvd(fptr, Int32(column.index), Int64(row + 1), 1, Int64(count), .nan, &values, &anyNull, &$0)
        }
        return values
    }

    func readBytes(_ column: FITSColumn, of hdu: FITSHDU, row: Int, count: Int) throws -> [UInt8] {
        try select(hdu)
        var values = [UInt8](repeating: 0, count: count)
        try check { ffgcvb(fptr, Int32(column.index), Int64(row + 1), 1, Int64(count), 0, &values, &anyNull, &$0) }
        return values
    }

    /// The first elements of the cells as they are, with undefined ones as nil.
    func readIntegers(_ column: FITSColumn, of hdu: FITSHDU, row: Int = 0, count: Int) throws -> [Int64?] {
        guard count > 0 else { return [] }
        try select(hdu)
        var values = [Int64](repeating: 0, count: count), flags = [CChar](repeating: 0, count: count)
        try check { ffgcfjj(fptr, Int32(column.index), Int64(row + 1), 1, Int64(count), &values, &flags, &anyNull, &$0) }
        return zip(values, flags).map { $1 == 0 ? $0 : nil }
    }

    /// Whether the rows satisfy an expression, in the syntax of CFITSIO.
    func evaluate(_ expression: String, on hdu: FITSHDU, count: Int) throws -> [Bool] {
        try select(hdu)
        ffcmsg()
        var good = 0, results = [CChar](repeating: 0, count: count), status: Int32 = 0
        _ = expression.withCString { fffrow(fptr, UnsafeMutablePointer(mutating: $0), 1, count, &good, &results, &status) }
        guard status == 0 else {
            // The first message says what is wrong, better than the status does
            var found: Int32 = 0
            let text = cString(Int(FLEN_ERRMSG)) { found = ffgmsg($0) }
            throw found != 0 && !text.isEmpty ? FITSError(text) : FITSError(status: status)
        }
        return results.map { $0 == 1 }
    }

    /// Of the file in bytes, with nothing compressed.
    var size: Int64 { fptr?.pointee.Fptr.pointee.logfilesize ?? 0 }

    /// Number of elements in a given cell, for variable-length columns too.
    func cellLength(_ column: FITSColumn, of hdu: FITSHDU, row: Int) throws -> Int {
        guard column.isVariableLength else { return column.repeatCount }
        try select(hdu)
        var length: Int64 = 0, offset: Int64 = 0
        try check { ffgdesll(fptr, Int32(column.index), Int64(row + 1), &length, &offset, &$0) }
        // In a damaged file it may be anything
        guard length <= size * 8 else { throw FITSError("The table is damaged") }
        return max(Int(length), 0)
    }

    /// The value of a scalar cell as text, or the number of elements in an array one.
    func cellText(_ column: FITSColumn, of hdu: FITSHDU, row: Int) -> String {
        let isText = abs(column.typeCode) == TSTRING
        if !isText && column.repeatCount != 1 {
            let length = (try? cellLength(column, of: hdu, row: row)) ?? 0
            return "[\(length)]"
        }
        guard (try? select(hdu)) != nil else { return "" }
        return elementText(column, row: row, element: 0)
    }

    /// An element of a cell as text, the HDU being selected already.
    func elementText(_ column: FITSColumn, row: Int, element: Int, undefined: String = "-") -> String {
        let isText = abs(column.typeCode) == TSTRING
        var status: Int32 = 0, length: Int64 = 0, offset: Int64 = 0
        if isText, column.isVariableLength { ffgdesll(fptr, Int32(column.index), Int64(row + 1), &length, &offset, &status) }
        guard length <= size else { return "" }
        let capacity = max(Int(FLEN_VALUE), isText ? max(column.repeatCount, Int(length)) : 0) + 1
        let text = cString(capacity) { buffer in
            var pointer: UnsafeMutablePointer<CChar>? = buffer
            var null = Array(undefined.utf8CString)
            ffgcvs(fptr, Int32(column.index), Int64(row + 1), Int64(element + 1), 1, &null, &pointer, &anyNull, &status)
        }
        if status != 0 {
            ffcmsg()
            return ""
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// The image, or a plane of a cube, the middle one unless told otherwise, averaged down to at most `maxSize` pixels a side.
    ///
    /// Reads strip by strip, so the memory taken does not depend on the image size. Past
    /// `pixelBudget` only some of the rows go into the average, to bound the time as well.
    public func readPlane(_ hdu: FITSHDU, maxSize: Int, plane wanted: Int? = nil, pixelBudget: Int = 60_000_000,
                          corrected correction: ImageCorrection? = nil) throws -> FITSPlane {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2, hdu.hasData else {
            throw FITSError("Not an image")
        }
        let nx = axes[0], ny = axes[1]
        let planes = axes.dropFirst(2).reduce(1, *)
        let plane = min(max(wanted ?? planes / 2, 0), planes - 1)
        var start = [1, 1]
        var rest = plane
        for length in axes.dropFirst(2) {
            start.append(rest % length + 1)
            rest /= length
        }

        let bin = max(1, (max(nx, ny) + maxSize - 1) / maxSize)
        let width = (nx + bin - 1) / bin, height = (ny + bin - 1) / bin
        let rowsUsed = min(bin, max(1, pixelBudget / (nx * height)))
        let binsPerRead = rowsUsed == bin ? max(1, 500_000 / (nx * bin)) : 1

        try select(hdu)
        var pixels = [Float](repeating: .nan, count: width * height)
        var buffer = [Float](repeating: 0, count: nx * rowsUsed * binsPerRead)
        var null = Float.nan
        var isIncomplete = false

        for firstBin in stride(from: 0, to: height, by: binsPerRead) {
            let firstRow = firstBin * bin
            let rows = min(rowsUsed * binsPerRead, ny - firstRow)
            start[1] = firstRow + 1
            do {
                if let correction, correction.smoothing != .none {
                    try readRectangle(axes, plane: plane, x: 0, y: firstRow, width: nx, height: rows, into: &buffer, corrected: correction, readsAround: rowsUsed == bin)
                } else {
                    try readPixels(TFLOAT, from: start, axes: axes, count: nx * rows, null: &null, into: &buffer)
                    if let correction { buffer.withUnsafeMutableBufferPointer { correction.apply(to: $0, x: 0, y: firstRow, width: nx, height: rows) } }
                }
            } catch {
                // What a truncated file still has is worth showing
                guard firstBin > 0 else { throw error }
                isIncomplete = true
                break
            }

            buffer.withUnsafeBufferPointer { source in
                for out in firstBin..<min(firstBin + binsPerRead, height) {
                    let from = (out - firstBin) * bin
                    let to = min(from + rowsUsed, rows)
                    for x in 0..<width {
                        var sum: Float = 0, count: Float = 0
                        for row in from..<to {
                            for i in (row * nx + x * bin)..<(row * nx + min((x + 1) * bin, nx)) {
                                let value = source[i]
                                if value.isFinite { sum += value; count += 1 }
                            }
                        }
                        if count > 0 { pixels[out * width + x] = sum / count }
                    }
                }
            }
        }
        return FITSPlane(width: width, height: height, pixels: pixels, binning: bin,
                         planeIndex: plane, planeCount: planes, isIncomplete: isIncomplete,
                         section: DataSection(hdu.header, axes: axes)?.averaged(width: width, height: height, binning: bin))
    }

    /// A rectangle of a plane at a given binning, which `x` and `y` are multiples of. The size is in binned pixels.
    ///
    /// As in `readPlane`, only some of the rows are averaged past the budget.
    public func readTile(_ hdu: FITSHDU, plane: Int, x: Int, y: Int, width: Int, height: Int, binning bin: Int,
                         pixelBudget: Int = 4_000_000, corrected correction: ImageCorrection? = nil) throws -> [Float] {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { throw FITSError("Not an image") }
        let columns = min(width * bin, axes[0] - x)
        let rowsUsed = min(bin, max(1, pixelBudget / (columns * height)))
        // Whole tiles at once if all their rows are used, as compressed images are slow to read in pieces
        let binsPerRead = rowsUsed == bin ? height : 1

        try select(hdu)
        var pixels = [Float](repeating: .nan, count: width * height)
        var buffer = [Float](repeating: .nan, count: columns * rowsUsed * binsPerRead)
        for firstBin in stride(from: 0, to: height, by: binsPerRead) {
            let firstRow = y + firstBin * bin
            let rows = min(rowsUsed * binsPerRead, axes[1] - firstRow)
            guard rows > 0 else { break }
            try readRectangle(axes, plane: plane, x: x, y: firstRow, width: columns, height: rows, into: &buffer, corrected: correction, readsAround: rowsUsed == bin)
            for out in firstBin..<min(firstBin + binsPerRead, height) {
                let from = (out - firstBin) * bin, to = min(from + rowsUsed, rows)
                guard from < to else { break }
                buffer.withUnsafeBufferPointer { source in
                    for column in 0..<width where column * bin < columns {
                        var sum: Float = 0, count: Float = 0
                        for row in from..<to {
                            for i in (row * columns + column * bin)..<(row * columns + min((column + 1) * bin, columns)) {
                                let value = source[i]
                                if value.isFinite { sum += value; count += 1 }
                            }
                        }
                        if count > 0 { pixels[out * width + column] = sum / count }
                    }
                }
            }
        }
        return pixels
    }

    /// A part of the plane that `overview` is of, reduced to the same size at most, for the cuts to be of what is seen when zoomed in.
    public func readPart(_ hdu: FITSHDU, x: Range<Int>, y: Range<Int>, of overview: FITSPlane, maxSize: Int,
                         corrected correction: ImageCorrection? = nil) -> FITSPlane {
        let bin = max(1, (max(x.count, y.count) + maxSize - 1) / maxSize)
        let width = (x.count + bin - 1) / bin, height = (y.count + bin - 1) / bin
        // Not read again if it would be no better, nor if it cannot be
        guard bin < overview.binning, let pixels = try? readTile(hdu, plane: overview.planeIndex, x: x.lowerBound, y: y.lowerBound,
                                                                 width: width, height: height, binning: bin, corrected: correction) else { return overview.part(x: x, y: y) }
        var section: DataSection?
        if case .image(let axes, _) = hdu.content { section = DataSection(hdu.header, axes: axes) }
        return FITSPlane(width: width, height: height, pixels: pixels, binning: bin, planeIndex: overview.planeIndex,
                         planeCount: overview.planeCount, isIncomplete: false,
                         section: section?.averaged(fromX: x.lowerBound, y: y.lowerBound, width: width, height: height, binning: bin))
    }

    /// Full resolution pixels of the selected HDU, as `Float` or `Double`.
    /// - Parameter readsAround: Whether the rows above and below are read too, for the smoothing to be exact. Not worth it if only some rows are averaged.
    func readRectangle<T: BinaryFloatingPoint & BitwiseCopyable>(_ axes: [Int], plane: Int, x: Int, y: Int, width: Int, height: Int,
                                               into buffer: inout [T], corrected correction: ImageCorrection? = nil, readsAround: Bool = true) throws {
        if var correction, correction.smoothing != .none {
            let smoothing = correction.smoothing, to = (x: x..<(x + width), y: y..<(y + height))
            let from = (x: smoothing.source(of: to.x, from: correction.x.lowerBound, in: 0..<axes[0]),
                        y: readsAround ? smoothing.source(of: to.y, from: correction.y.lowerBound, in: 0..<axes[1]) : to.y)
            correction.smoothing = .none
            var source = [T](repeating: .nan, count: from.x.count * from.y.count)
            try readRectangle(axes, plane: plane, x: from.x.lowerBound, y: from.y.lowerBound, width: from.x.count, height: from.y.count, into: &source, corrected: correction)
            source.withUnsafeBufferPointer { source in
                buffer.withUnsafeMutableBufferPointer { smoothing.apply(source, from: from, into: $0, to: to, kept: (correction.x, correction.y)) }
            }
            return
        }
        var first = [x + 1, y + 1], last = [x + width, y + height], step = [Int](repeating: 1, count: axes.count)
        var rest = plane
        for length in axes.dropFirst(2) {
            first.append(rest % length + 1)
            last.append(rest % length + 1)
            rest /= length
        }
        var null = T.nan
        let type = T.self == Double.self ? TDOUBLE : TFLOAT
        if cells != nil {
            try buffer.withUnsafeMutableBufferPointer { buffer in
                for row in 0..<height {
                    first[1] = y + row + 1
                    try readPixels(type, from: first, axes: axes, count: width, null: &null, into: buffer.baseAddress! + row * width)
                }
            }
        } else {
            try check { ffgsv(fptr, type, &first, &last, &step, &null, &buffer, &anyNull, &$0) }
        }
        if let correction { buffer.withUnsafeMutableBufferPointer { correction.apply(to: $0, x: x, y: y, width: width, height: height) } }
    }

    /// The exact value of a pixel, counted from 0; NaN if undefined.
    public func readPixel(_ hdu: FITSHDU, plane: Int, x: Int, y: Int) throws -> Double {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { throw FITSError("Not an image") }
        var start = [x + 1, y + 1], rest = plane
        for length in axes.dropFirst(2) {
            start.append(rest % length + 1)
            rest /= length
        }
        return try readPixels(hdu, start: start, count: 1)[0]
    }

    /// The same after the corrections, and nil for one that is left out.
    public func readPixel(_ hdu: FITSHDU, plane: Int, x: Int, y: Int, corrected correction: ImageCorrection) throws -> Double? {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { throw FITSError("Not an image") }
        guard correction.x.contains(x), correction.y.contains(y) else { return nil }
        var pixel = [Double.nan]
        try select(hdu)
        try readRectangle(axes, plane: plane, x: x, y: y, width: 1, height: 1, into: &pixel, corrected: correction)
        return pixel[0]
    }
}
