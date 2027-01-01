import Foundation

/// Conditions for filters made of ranges of values.
public enum RangeFilter {
    /// That a column is within a range, as `MAG >= 17.5 && MAG <= 18`, with no more digits than make sense for its width.
    /// Nil if there are no whole numbers in it for a column that has only those.
    public static func condition(_ column: String, in range: ClosedRange<Double>, isOfIntegers: Bool) -> String? {
        // T and F alone are true and false
        let isPlain = column.wholeMatch(of: #/[A-Za-z_][A-Za-z0-9_.]*/#) != nil && !["T", "F"].contains(column.uppercased()), name = isPlain ? column : "$\(column)$"
        if isOfIntegers {
            let low = range.lowerBound.rounded(.up), high = range.upperBound.rounded(.down)
            guard low <= high else { return nil }
            return low == high ? String(format: "%@ == %.0f", name, low) : String(format: "%@ >= %.0f && %@ <= %.0f", name, low, name, high)
        }
        let width = range.upperBound - range.lowerBound
        func text(_ value: Double) -> String {
            guard value != 0, width > 0 else { return "\(value)" }
            // A range over many orders has one of the ends much smaller than the width
            let digits = 2 - Int(floor(log10(min(width, abs(value)))))
            guard digits < 15, abs(value) < 1e15 else { return "\(value)" }
            let unit = pow(10, Double(abs(digits))), rounded = digits >= 0 ? (value * unit).rounded() / unit : (value / unit).rounded() * unit
            return String(format: "%.\(max(digits, 0))f", rounded)
        }
        return "\(name) >= \(text(range.lowerBound)) && \(name) <= \(text(range.upperBound))"
    }

    /// Adds a condition to a filter, or puts it in place of an older one if that is still there.
    public static func adding(_ condition: String, to filter: String, insteadOf old: String?) -> String {
        if filter.isEmpty { return condition }
        if let old, let found = filter.range(of: old) {
            // It may be the beginning of a longer number by now, or the end of a longer name
            let before = filter[..<found.lowerBound].last, after = filter[found.upperBound...].first
            if before.map({ " (".contains($0) }) ?? true, after.map({ " )".contains($0) }) ?? true { return filter.replacingCharacters(in: found, with: condition) }
        }
        return (filter.contains("||") ? "(\(filter))" : filter) + " && " + condition
    }
}
