import Foundation

/// Numbers to be typed in, with a dot as everywhere here, or with a comma: the style of the system takes only one of them, and ignores what follows the other.
public struct DecimalStyle: ParseableFormatStyle, ParseStrategy {
    let digits: Int

    public init(digits: Int) { self.digits = digits }

    public var parseStrategy: DecimalStyle { self }

    public func format(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...digits)).grouping(.never).locale(Locale(identifier: "en_US_POSIX")))
    }

    public func parse(_ text: String) throws -> Double {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces).replacing(",", with: ".")), value.isFinite else { throw FITSError("Not a number") }
        return value
    }
}
