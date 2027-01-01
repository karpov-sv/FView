import Foundation

/// Conditions for filters made of ranges of values, or of some of them.
public enum RangeFilter {
    /// That a column is within a range, as `MAG >= 17.5 && MAG <= 18`, with no more digits than make sense for its width.
    /// Nil if there are no whole numbers in it for a column that has only those.
    public static func condition(_ column: String, in range: ClosedRange<Double>, isOfIntegers: Bool) -> String? {
        let name = name(column)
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

    private static func name(_ column: String) -> String {
        // T and F alone are true and false
        column.wholeMatch(of: #/[A-Za-z_][A-Za-z0-9_.]*/#) != nil && !["T", "F"].contains(column.uppercased()) ? column : "$\(column)$"
    }

    /// That a column of text has one of the values. Nil if one of them cannot be written in a filter.
    public static func condition(_ column: FITSColumn, isAnyOf values: [String]) -> String? {
        let name = name(column.name), parts = values.compactMap { value -> String? in
            if column.isLogical { return value == "T" ? name : "!" + name }
            guard let quote = ["'", "\""].first(where: { !value.contains($0) }) else { return nil }
            return "\(name) == \(quote)\(value)\(quote)"
        }
        guard !parts.isEmpty, parts.count == values.count else { return nil }
        return parts.count == 1 ? parts[0] : "(" + parts.joined(separator: " || ") + ")"
    }

    /// Whether anything else joined to it would be taken only for a part of it.
    private static func hasAlternatives(_ filter: String) -> Bool {
        var depth = 0
        for match in filter.matches(of: #/'[^']*'|"[^"]*"|\$[^$]*\$|[()]|\|\|/#) {
            switch match.0 {
            case "(": depth += 1
            case ")": depth -= 1
            case "||" where depth == 0: return true
            default: break
            }
        }
        return false
    }

    /// Adds a condition to a filter, or puts it in place of an older one if that is still there.
    public static func adding(_ condition: String, to filter: String, insteadOf old: String?) -> String {
        if filter.isEmpty { return condition }
        if let old, let found = filter.range(of: old) {
            // It may be the beginning of a longer number by now, or the end of a longer name
            let before = filter[..<found.lowerBound].last, after = filter[found.upperBound...].first
            if before.map({ " (".contains($0) }) ?? true, after.map({ " )".contains($0) }) ?? true { return filter.replacingCharacters(in: found, with: condition) }
        }
        return (hasAlternatives(filter) ? "(\(filter))" : filter) + " && " + condition
    }
}
