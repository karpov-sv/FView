import CFITSIO
import Foundation

extension FITSColumn {
    public var isText: Bool { abs(typeCode) == TSTRING }
    /// Whether a cell has a single value, for the rows to be ordered by it.
    public var isScalar: Bool { !isVariableLength && (isText || repeatCount == 1) }
    /// Whether the values look best aligned to the right.
    public var isNumber: Bool { isNumeric && isScalar }
}

extension FITSFile {
    /// Elements of an array shown in its cell.
    private static let elementsShown = 3

    /// The cells as text, by columns.
    public func readText(_ hdu: FITSHDU, columns: [FITSColumn], rows: [Int]) throws -> [[String]] {
        try select(hdu)
        let hasFormat = columns.map { hdu.header.string("TDISP\($0.index)") != nil }
        var result = columns.map { _ in [String]() }
        // The file goes by rows
        for row in rows {
            for (i, column) in columns.enumerated() {
                result[i].append(text(column, of: hdu, row: row, hasFormat: hasFormat[i]))
            }
        }
        return result
    }

    private func text(_ column: FITSColumn, of hdu: FITSHDU, row: Int, hasFormat: Bool) -> String {
        if column.isText { return cellText(column, of: hdu, row: row) }
        guard let length = try? cellLength(column, of: hdu, row: row), length > 0 else { return "" }
        let isReal = [TFLOAT, TDOUBLE].contains(abs(column.typeCode)) && !hasFormat
        let shown = min(length, Self.elementsShown)
        var parts: [String]
        if isReal {
            // CFITSIO would show either too many digits or too few
            guard let values = try? readColumn(column, of: hdu, row: row, count: shown) else { return "" }
            parts = values.map { abs(column.typeCode) == TFLOAT ? "\(Float($0))" : "\($0)" }
        } else {
            parts = (0..<shown).map { elementText(column, row: row, element: $0) }
        }
        if length == 1 { return parts[0] }
        if parts.contains("") { return "[\(length)]" }
        return parts.joined(separator: ", ") + (length > shown ? ", … [\(length)]" : "")
    }

    /// Rows from the lowest value to the highest, or the other way, with the undefined ones at the end. Equal ones stay as in the file.
    public func order(of hdu: FITSHDU, by column: FITSColumn, ascending: Bool) throws -> [Int] {
        guard case .table(let count, _) = hdu.content else { return [] }
        func sorted<T: Comparable>(_ values: [T], isDefined: (T) -> Bool = { _ in true }) -> [Int] {
            let rows = values.indices.filter { isDefined(values[$0]) }
            return rows.sorted { a, b in
                if values[a] == values[b] { return a < b }
                return (values[a] < values[b]) == ascending
            } + values.indices.filter { !isDefined(values[$0]) }
        }
        switch column.typeCode {
        case TLONGLONG:
            // Identifiers may be too long for floating point
            let values = try readIntegers(column, of: hdu, count: count)
            return sorted(values.map { $0 ?? .min }, isDefined: { $0 != .min })
        case _ where column.isNumeric:
            return sorted(try readColumn(column, of: hdu, count: count), isDefined: { !$0.isNaN })
        default:
            try select(hdu)
            return sorted((0..<count).map { cellText(column, of: hdu, row: $0) }, isDefined: { !$0.isEmpty })
        }
    }
}
