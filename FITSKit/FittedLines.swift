import Foundation

/// Lines fitted in a spectrum or a light curve, with what they are.
public struct FittedLines: Sendable, Equatable {
    public struct Item: Sendable, Equatable {
        public let fit: LineFit
        public let line: SpectralLines.Line?
        public let redshift: LineFit.Value?
        /// Number of the spectrum in the file, from 0.
        public let series: Int

        public init(fit: LineFit, line: SpectralLines.Line?, redshift: LineFit.Value?, series: Int) {
            (self.fit, self.line, self.redshift, self.series) = (fit, line, redshift, series)
        }
    }

    public let items: [Item]
    /// Of wavelength. Nil if it is not known, or for light curves.
    let unit: String?
    let isVacuum: Bool
    /// Of the Earth, in km/s, if the redshifts have it added.
    let motion: Double?
    /// Otherwise it is a light curve, where there is no equivalent width.
    let isSpectrum: Bool

    public init(items: [Item], unit: String?, isVacuum: Bool, isSpectrum: Bool, motion: Double? = nil) {
        (self.items, self.unit, self.isVacuum, self.isSpectrum, self.motion) = (items, unit, isVacuum, isSpectrum, motion)
    }

    /// The mean redshift of the lines of a spectrum that move with the object, weighted by their errors. Nil for less than two of them.
    public func redshift(series: Int) -> (mean: LineFit.Value, count: Int)? {
        let known = items.filter { $0.series == series && $0.line?.isSky == false }.compactMap(\.redshift).filter { $0.error > 0 }
        return LineFit.Value.mean(known).map { ($0, known.count) }
    }

    private struct Column {
        let name, comment: String
        var unit: String?
        let value: (Item) -> Double
    }

    private var numbers: [Column] {
        let speed = SpectralLines.lightSpeed
        func pair(_ name: String, _ unit: String?, _ comment: String, _ value: @escaping (Item) -> LineFit.Value?) -> [Column] {
            [Column(name: name, comment: comment, unit: unit) { value($0)?.value ?? .nan }, Column(name: name + "_ERR", comment: "Error of " + name, unit: unit) { value($0)?.error ?? .nan }]
        }
        func scaled(_ value: LineFit.Value?, _ scale: Double) -> LineFit.Value? { value.map { LineFit.Value(value: $0.value * scale, error: $0.error * scale) } }
        var columns = pair("CENTER", unit, unit == nil ? "Of the line" : isVacuum ? "In vacuum" : "In air", \.fit.center)
        if let unit {
            let vacuum = isVacuum
            columns.insert(Column(name: "REST", comment: "Of the line at rest", unit: unit) { $0.line?.position(unit: unit, isVacuum: vacuum) ?? .nan }, at: 0)
            columns += pair("REDSHIFT", nil, "From the wavelengths in vacuum", \.redshift) + pair("VELOCITY", "km/s", "REDSHIFT times the speed of light") { scaled($0.redshift, speed) }
            if let motion {
                columns.append(Column(name: "BARYCORR", comment: "Motion of the Earth, added to VELOCITY and REDSHIFT", unit: "km/s") { $0.redshift == nil || $0.line?.isSky != false ? .nan : motion })
            }
        }
        columns += pair("FWHM", unit, "Full width at half maximum", \.fit.fwhm)
        if unit != nil { columns += pair("FWHM_VEL", "km/s", "FWHM as a difference of velocities") { scaled($0.fit.fwhm, speed / $0.fit.center.value) } }
        if isSpectrum { columns += pair("EQWIDTH", unit, "Positive in absorption", \.fit.equivalentWidth) }
        columns += pair(isSpectrum ? "FLUX" : "AREA", nil, "Without the continuum, negative in absorption", \.fit.flux) + pair("HEIGHT", nil, "Over the continuum, negative in absorption", \.fit.amplitude)
            + pair("CONTINUUM", nil, "In the middle of the line", \.fit.continuum)
        return columns + [Column(name: "RANGE_LOW", comment: "Start of the range fitted", unit: unit) { $0.fit.range.lowerBound }, Column(name: "RANGE_HIGH", comment: "End of the range fitted", unit: unit) { $0.fit.range.upperBound }]
    }

    /// To be copied: with tabs, and the names of the columns.
    public var text: String {
        let numbers = numbers
        let head = ["LINE"] + numbers.map { $0.name + ($0.unit.map { " (\($0))" } ?? "") } + ["PROFILE", "BLEND", "SPECTRUM"]
        return ([head] + items.map { item in
            [item.line?.label ?? ""] + numbers.map { let x = $0.value(item); return x.isFinite ? String(format: "%.10g", x) : "" } + [item.fit.shape.rawValue, "\(item.fit.together)", "\(item.series + 1)"]
        }).map { $0.joined(separator: "\t") }.joined(separator: "\n")
    }

    /// As a table, to be used as any other.
    public func table(name: String) throws -> FITSFile {
        func texts(_ name: String, _ comment: String, _ value: (Item) -> String) -> NewColumn {
            let column = NewColumn(name: name, comment: comment, kind: .text)
            for item in items { column.append(text: value(item).utf8) }
            return column
        }
        let spectrum = NewColumn(name: "SPECTRUM", comment: "Its number in the file", kind: .integer), blend = NewColumn(name: "BLEND", comment: "Lines fitted together with it, and itself", kind: .integer)
        for item in items {
            spectrum.append(Int64(item.series + 1))
            blend.append(Int64(item.fit.together))
        }
        let columns = [texts("LINE", "What it is") { $0.line?.label ?? "" }] + numbers.map { number in
            let column = NewColumn(name: number.name, unit: number.unit, comment: number.comment, kind: .real)
            for item in items { column.append(number.value(item)) }
            return column
        } + [texts("PROFILE", "What was fitted") { $0.fit.shape.rawValue }, blend, spectrum]
        return try FITSFile(tables: [NewTable(name: "LINES", columns: columns)], name: name)
    }
}

extension LineFit.Value {
    /// Weighted by the errors. If the values differ by more than these, the error of the mean is larger accordingly. Nil for less than two.
    static func mean(_ values: [LineFit.Value]) -> LineFit.Value? {
        guard values.count > 1 else { return nil }
        let weights = values.map { 1 / ($0.error * $0.error) }, total = weights.reduce(0, +)
        let mean = zip(values, weights).reduce(0) { $0 + $1.0.value * $1.1 } / total
        let scatter = zip(values, weights).reduce(0) { $0 + ($1.0.value - mean) * ($1.0.value - mean) * $1.1 } / Double(values.count - 1)
        return LineFit.Value(value: mean, error: (max(scatter, 1) / total).squareRoot())
    }
}
