import CFITSIO
import Foundation

extension FITSColumn {
    public var isText: Bool { abs(typeCode) == TSTRING }
    /// Whether a cell has a single value, for the rows to be ordered by it.
    public var isScalar: Bool { !isVariableLength && (isText || repeatCount == 1) }
    /// Whether the values are not whole numbers, which are more often identifiers and flags.
    public var isReal: Bool { [TFLOAT, TDOUBLE].contains(typeCode) }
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
        if column.isTextList {
            let texts = readTexts(column, of: hdu, row: row)
            return texts.prefix(Self.elementsShown).joined(separator: ", ") + (texts.count > Self.elementsShown ? ", … [\(texts.count)]" : "")
        }
        if column.isText { return cellText(column, of: hdu, row: row) }
        guard let length = try? cellLength(column, of: hdu, row: row), length > 0 else { return "" }
        if column.isBinary, isConverted { return "[\(length) bytes]" }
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

    /// Which of the rows satisfy an expression in the syntax of CFITSIO: MAG < 18 && DEC > 0. Undefined values satisfy nothing.
    public func rows(of hdu: FITSHDU, matching expression: String) throws -> [Bool] {
        guard case .table(let count, let columns) = hdu.content, count > 0 else { return [] }
        if let rows = try rowsByInteger(hdu, count: count, columns: columns, expression) { return rows }
        return try evaluate(Self.quoted(expression, columns), on: hdu, count: count)
    }

    /// Puts dollars around the names of columns that CFITSIO would not take for names otherwise, as those with dots.
    /// Names with signs in them are left as they are, as B-V may be a difference too.
    private static func quoted(_ expression: String, _ columns: [FITSColumn]) -> String {
        let names = Set(columns.map { $0.name.lowercased() })
        // Strings, what is in dollars already and keywords of the header stay the same
        return expression.replacing(#/'[^']*'|"[^"]*"|\$[^$]*\$|#?[\p{L}\p{N}_.]+/#) { match in
            let word = String(match.0)
            guard names.contains(word.lowercased()), Double(word) == nil, word.wholeMatch(of: #/[A-Za-z_][A-Za-z0-9_]*/#) == nil else { return word }
            return "$" + word + "$"
        }
    }

    /// CFITSIO compares integers of 64 bits as floating point, and would find the neighbours of a long identifier too.
    private func rowsByInteger(_ hdu: FITSHDU, count: Int, columns: [FITSColumn], _ expression: String) throws -> [Bool]? {
        // Not the digits of a name, of a fraction or of a string
        let bare = expression.replacing(#/'[^']*'|"[^"]*"/#, with: "")
        let isLong = bare.matches(of: #/(?:^|[^\w.])(\d{16,})(?![\w.])/#).contains { (Double($0.1) ?? 0) > 9_007_199_254_740_992 }
        guard isLong else { return nil }
        guard let match = expression.wholeMatch(of: #/\s*\$?([^\s$=<>!]+)\$?\s*(==|=|!=|<=|>=|<|>)\s*(-?\d+)\s*/#),
              let column = columns.first(where: { $0.name.caseInsensitiveCompare(String(match.1)) == .orderedSame }),
              column.typeCode == TLONGLONG, column.isScalar, let number = Int64(match.3) else {
            throw FITSError("Integers this long can only be compared alone, as in SOURCE_ID == 4611686018427387905")
        }
        return try readIntegers(column, of: hdu, count: count).map { value in
            guard let value else { return false }
            switch match.2 {
            case "!=": return value != number
            case "<": return value < number
            case "<=": return value <= number
            case ">": return value > number
            case ">=": return value >= number
            default: return value == number
            }
        }
    }

    /// All the values of a column with one in a cell.
    public func readValues(_ column: FITSColumn, of hdu: FITSHDU) throws -> [Double] {
        guard case .table(let count, _) = hdu.content else { return [] }
        return try readColumn(column, of: hdu, count: count)
    }
}
