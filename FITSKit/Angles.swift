import Foundation

/// An angle written as text.
struct AngleText: Equatable {
    enum Unit { case none, hours, degrees }

    /// As it is written, in hours or in degrees.
    let value: Double
    /// What the text itself says.
    let unit: Unit
    /// Whether it has minutes, and not just a number.
    let isSexagesimal: Bool

    /// Understands 10:00:36.5, 10 00 36.5, 10h00m36.5s, -02d12m00s, +02°12′00″, 10:00.6 and just numbers.
    init?(_ text: String) {
        // Seconds of arc may also be two single quotes
        let text = text.replacing("''", with: "\"")
        var rest = text.unicodeScalars.drop { $0 == " " }[...]
        while rest.last == " " { rest.removeLast() }
        var isNegative = false
        if let sign = rest.first, "+-−".unicodeScalars.contains(sign) {
            isNegative = sign != "+"
            rest.removeFirst()
        }
        let marks: [[Unicode.Scalar]] = [["h", "H", "d", "D", "°", "º"], ["m", "M", "'", "′", "’"], ["s", "S", "\"", "″", "”"]]
        var parts: [Double] = [], unit = Unit.none, isMarked = false
        while !rest.isEmpty {
            guard parts.count < 3 else { return nil }
            let digits = rest.prefix { ("0"..."9").contains($0) || $0 == "." }
            // Only the last part may have a fraction
            guard digits.first != ".", let number = Double(String(digits)), parts.isEmpty || number < 60 || number == 60 else { return nil }
            parts.append(number)
            rest = rest.dropFirst(digits.count)
            if rest.isEmpty { break }
            guard !digits.contains(".") || marks[parts.count - 1].contains(rest.first!) else { return nil }
            let isSpaced = rest.first == " "
            rest = rest.drop { $0 == " " }
            guard let mark = rest.first else { return nil }
            if marks[parts.count - 1].contains(mark) {
                if parts.count == 1 { unit = "hH".unicodeScalars.contains(mark) ? .hours : .degrees }
                isMarked = true
                rest.removeFirst()
            } else if mark == ":", parts.count < 3 {
                rest.removeFirst()
                guard !rest.isEmpty else { return nil }
            } else if !isSpaced {
                return nil
            }
            rest = rest.drop { $0 == " " }
            if digits.contains("."), !rest.isEmpty { return nil }
        }
        guard !parts.isEmpty else { return nil }
        let sum = parts[0] + (parts.count > 1 ? parts[1] / 60 : 0) + (parts.count > 2 ? parts[2] / 3600 : 0)
        value = isNegative ? -sum : sum
        self.unit = unit
        isSexagesimal = parts.count > 1 || isMarked
    }
}

extension FITSFile {
    /// The angles in a column of text, in degrees. Those that cannot be understood are undefined.
    ///
    /// - Parameter isRightAscension: Whether they are in hours when nothing says otherwise.
    public func readAngles(_ column: FITSColumn, of hdu: FITSHDU, isRightAscension: Bool) throws -> [Double] {
        guard case .table(let count, _) = hdu.content else { return [] }
        try select(hdu)
        let angles = (0..<count).map { AngleText(cellText(column, of: hdu, row: $0)) }
        // VizieR has "h:m:s" and "d:m:s", with the quotes
        let unit = (column.unit ?? "").lowercased().drop { $0 == "\"" }
        let isInHours = unit.hasPrefix("h") || isRightAscension && !unit.hasPrefix("d")
            && !angles.contains { $0.map { $0.isSexagesimal && $0.unit == .none && abs($0.value) > 24 } ?? false }
        return angles.map { angle in
            guard let angle else { return .nan }
            switch angle.unit {
            case .hours: return angle.value * 15
            case .degrees: return angle.value
            case .none: return angle.value * ((angle.isSexagesimal ? isInHours : unit.hasPrefix("h")) ? 15 : 1)
            }
        }
    }
}
