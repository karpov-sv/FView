import Foundation

extension PeriodChange {
    /// How late a minimum or a stretch is by the fit alone, in units of time.
    public func residual(of shift: Shift) -> LineFit.Value { LineFit.Value(value: shift.shift / coefficients[0], error: shift.error / coefficients[0]) }

    /// The number of cycles from the epoch, with a half for the secondary minima.
    func cycle(of shift: Shift, epoch: Double) -> Double {
        let cycles = phase(shift.time) - phase(epoch) - shift.shift
        guard shift.isSecondary else { return cycles.rounded() }
        return (cycles - (minima?.secondaryPhase?.value ?? 0.5)).rounded() + 0.5
    }

    /// O-C as a table, to be used as any other: of the minima, or of the stretches with the periods found in them.
    public func table(name: String, epoch: Double, unit: String?) throws -> FITSFile {
        let isOfMinima = minima != nil
        func numbers(_ name: String, _ unit: String?, _ comment: String, _ value: (Shift) -> Double) -> NewColumn {
            let column = NewColumn(name: name, unit: unit, comment: comment, kind: .real)
            for shift in shifts { column.append(value(shift)) }
            return column
        }
        let count = NewColumn(name: "NPOINTS", comment: "Points that it was measured from", kind: .integer)
        for shift in shifts { count.append(Int64(shift.count)) }
        var columns = [numbers("CYCLE", nil, isOfMinima ? "From the epoch, with a half for secondary minima" : "From the epoch, by the mean time of the points") { cycle(of: $0, epoch: epoch) },
                       numbers("TIME", unit, isOfMinima ? "Of the minimum" : "Mean of the points", \.time)]
        if isOfMinima { columns.append(numbers("TIME_ERR", unit, "Error of TIME") { residual(of: $0).error }) }
        columns += [numbers("OC", unit, "Observed minus calculated, with a constant period, that in the middle") { delay(of: $0, epoch: epoch).value }, numbers("OC_ERR", unit, "Error of OC and RESIDUAL") { residual(of: $0).error },
                    numbers("RESIDUAL", unit, "Observed minus the fit with the period change") { residual(of: $0).value }]
        if isOfMinima {
            let kind = NewColumn(name: "KIND", comment: "Which of the eclipses", kind: .text), used = NewColumn(name: "USED", comment: "0 if it is clipped by the fit, as far from the others", kind: .integer)
            for shift in shifts {
                kind.append(text: (shift.isSecondary ? "secondary" : "primary").utf8)
                used.append(Int64(shift.isUsed ? 1 : 0))
            }
            columns.insert(kind, at: 1)
            columns.append(used)
        } else {
            let periods = Dictionary(locals.map { ($0.first, $0.period) }, uniquingKeysWith: { first, _ in first })
            columns += [numbers("PERIOD", unit, "Of these points by themselves, if they tell it") { periods[$0.first]?.value ?? .nan }, numbers("PERIOD_ERR", unit, "Error of PERIOD") { periods[$0.first]?.error ?? .nan }]
        }
        columns += [count, numbers("START", unit, "Of the points", \.first), numbers("STOP", unit, "Of the points", \.last)]
        return try FITSFile(tables: [NewTable(name: isOfMinima ? "MINIMA" : "O-C", columns: columns)], name: name)
    }
}
