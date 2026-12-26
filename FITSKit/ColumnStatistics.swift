import CFITSIO
import Foundation

/// Of the values in a column of numbers.
public struct ColumnStatistics: Sendable {
    public let values: ImageStatistics
    /// As text, for long integers to be exact. Empty if there are no values.
    public let minimum, maximum: String
}

extension FITSFile {
    /// - Parameter passing: Which of the rows to take. Nil for all.
    public func statistics(of column: FITSColumn, in hdu: FITSHDU, rows passing: [Bool]? = nil) throws -> ColumnStatistics {
        guard case .table(let count, _) = hdu.content else { throw FITSError("Not a table") }
        func taken<T>(_ values: [T]) -> [T] { passing.map { passing in zip(values, passing).lazy.filter(\.1).map(\.0) } ?? values }
        let values: [Double], ends: (low: String, high: String)?
        if column.typeCode == TLONGLONG {
            let integers = taken(try readIntegers(column, of: hdu, count: count)), known = integers.lazy.compactMap { $0 }
            values = integers.map { $0.map(Double.init) ?? .nan }
            ends = known.min().flatMap { low in known.max().map { ("\(low)", "\($0)") } }
        } else {
            values = taken(try readValues(column, of: hdu))
            ends = nil
        }
        var statistics = ImageStatistics(plane: 0, width: 1, height: values.count)
        statistics.add(values, first: 0)
        statistics.finish()
        func text(_ value: Double?) -> String {
            guard let value else { return "" }
            return !column.isReal && value == value.rounded() ? String(format: "%.0f", value) : column.typeCode == TFLOAT ? "\(Float(value))" : "\(value)"
        }
        return ColumnStatistics(values: statistics, minimum: ends?.low ?? text(statistics.minimum?.value), maximum: ends?.high ?? text(statistics.maximum?.value))
    }
}
