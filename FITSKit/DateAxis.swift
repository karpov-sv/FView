import Foundation

/// What the times of a light curve are as dates of the calendar. They are as in the file, not converted to UTC: other time scales differ by about a minute, and barycentric times by up to 8 more.
public struct DateAxis: Sendable, Equatable {
    /// Seconds of the Unix time when the times are 0, and in a unit of them.
    private let zero, unit: Double
    /// The name of the axis, with what makes these times differ from those of a clock.
    public private(set) var title = "Date"

    private static let days: [String: Double] = ["d": 1, "h": 1 / 24, "min": 1 / 1440, "s": 1 / 86400]

    init(julianZero: Double, daysInUnit: Double) { (zero, unit) = ((julianZero - 2_440_587.5) * 86400, daysInUnit * 86400) }

    /// By the name of the column, or by the header. Nil if the zero is not known, or that makes no sense.
    public init?(_ column: FITSColumn, _ header: FITSHeader, times: [Double]) { self.init(column, header, times: times, mission: nil) }

    init?(_ column: FITSColumn, _ header: FITSHeader, times: [Double], mission: Mission?) {
        let name = column.name.lowercased(), timeUnit = FITSFile.timeUnit(column, header) ?? "d"
        guard let first = times.first(where: \.isFinite), let days = Self.days[timeUnit] else { return nil }
        func reference(_ key: String) -> Double? { Self.reference(key, header) }
        let isSmall = abs(first * days) < 1_000_000, julian: Double?
        if !isSmall {
            julian = timeUnit == "d" ? 0 : nil
        } else if name.contains("mjd") {
            julian = 2_400_000.5
        } else if let known = reference("BJDREF") ?? reference("JDREF") {
            julian = known
        } else if let known = reference("MJDREF") {
            julian = known + 2_400_000.5
        } else {
            julian = name.contains("btjd") ? 2_457_000 : name.contains("bkjd") ? 2_454_833 : mission?.zero
        }
        // From 1585 to 2406
        guard let julian, (2_300_000...2_600_000).contains(julian + first * days) else { return nil }
        self.init(julianZero: julian, daysInUnit: days)
        let names = name + " " + (column.unit ?? "").lowercased()
        let place = header.string("TIMEREF")?.uppercased() == "SOLARSYSTEM" || Self.barycentricZero(column, header, times: times, mission: mission) != nil || ["bjd", "btjd", "bkjd", "barytime"].contains(where: names.contains) ? "barycentric" : names.contains("hjd") ? "heliocentric" : nil
        let notes = [place, header.string("TIMESYS")?.uppercased()].compactMap { $0 }.filter { !$0.isEmpty && $0 != "UTC" }
        if !notes.isEmpty { title += " (" + notes.joined(separator: ", ") + ")" }
    }

    /// Either a single number, or its whole and fractional parts.
    private static func reference(_ key: String, _ header: FITSHeader) -> Double? {
        header.double(key + "I").map { $0 + (header.double(key + "F") ?? 0) } ?? header.double(key)
    }

    /// The Julian date that the times are counted from, if they are days at the barycentre. Nil if they are not known to be such.
    static func barycentricZero(_ column: FITSColumn, _ header: FITSHeader, times: [Double], mission: Mission?) -> Double? {
        guard let first = times.first(where: \.isFinite) else { return nil }
        let name = column.normalizedName
        if abs(first) > 1_000_000 { return ["bjd", "tmid_bjd"].contains(name) ? 0 : nil }
        guard !name.contains("mjd") else { return nil }
        return reference("BJDREF", header) ?? (name == "btjd" ? 2_457_000 : name == "bkjd" ? 2_454_833 : mission?.zero)
    }

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private struct Moment {
        let year, month, day, hour, minute: Int, second: Double

        /// - Parameter step: Of the seconds to round to.
        init(_ seconds: Double, step: Double) {
            let rounded = (seconds / step).rounded() * step, whole = rounded.rounded(.down)
            let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: whole))
            (year, month, day, hour, minute) = (parts.year!, parts.month!, parts.day!, parts.hour!, parts.minute!)
            second = Double(parts.second!) + rounded - whole
        }

        var date: String { String(format: "%04d-%02d-%02d", year, month, day) }
    }

    /// To a second.
    public func text(_ time: Double) -> String {
        guard time.isFinite, abs(zero + time * unit) < 1e11 else { return "" }
        let moment = Moment(zero + time * unit, step: 1)
        return moment.date + String(format: " %02d:%02d:%02.0f", moment.hour, moment.minute, moment.second)
    }

    /// The days that a range is of, or its times if it is within one.
    func text(_ low: Double, _ high: Double) -> String {
        let first = text(low), last = text(high)
        if first.prefix(10) != last.prefix(10) { return first.prefix(10) + " – " + last.prefix(10) }
        return first == last ? first : first + " – " + last.dropFirst(11)
    }

    // MARK: Ticks

    /// Ticks at round dates or times of the day, with the day that these are of. Nil if the range is too long or too narrow for them.
    public func ticks(_ range: ClosedRange<Double>, count: Int) -> (ticks: [PlotAxis.Tick], day: String?)? {
        let low = zero + range.lowerBound * unit, high = zero + range.upperBound * unit, wanted = (high - low) / Double(max(count, 1)) * 0.999, day = 86400.0
        guard abs(low) < 1e11, abs(high) < 1e11, wanted > 0 else { return nil }
        func tick(_ seconds: Double, _ label: String) -> PlotAxis.Tick? { seconds >= low && seconds <= high ? .init(value: (seconds - zero) / unit, label: label) : nil }
        func start(_ year: Int, _ month: Int, _ day: Int = 1) -> Double { Self.calendar.date(from: DateComponents(year: year, month: month, day: day))!.timeIntervalSince1970 }
        let first = Moment(low, step: 1), last = Moment(high, step: 1)

        if wanted > 15 * day {
            if let step = [1, 2, 3, 6].first(where: { Double($0) * 30.5 * day >= wanted }) {
                return ((first.year...last.year).flatMap { year in
                    stride(from: 1, through: 12, by: step).compactMap { tick(start(year, $0), String(format: "%04d-%02d", year, $0)) }
                }, nil)
            }
            guard let step = [1, 2, 5, 10, 20, 50, 100, 200, 500].first(where: { Double($0) * 365.25 * day >= wanted }) else { return nil }
            return ((first.year...last.year).filter { $0 % step == 0 }.compactMap { tick(start($0, 1), String(format: "%04d", $0)) }, nil)
        }
        if wanted > day / 2 {
            // From the first of each month, but not too close to that of the next one
            let step = [1, 2, 5, 10, 15].first { Double($0) * day >= wanted } ?? 15
            var ticks: [PlotAxis.Tick] = []
            for month in (first.year * 12 + first.month - 1)...(last.year * 12 + last.month - 1) {
                let (year, number) = (month / 12, month % 12 + 1), length = Self.calendar.range(of: .day, in: .month, for: Date(timeIntervalSince1970: start(year, number)))!.count
                for i in stride(from: 1, through: length, by: step) where i == 1 || length + 1 - i >= (step + 1) / 2 {
                    if let new = tick(start(year, number, i), String(format: "%04d-%02d-%02d", year, number, i)) { ticks.append(new) }
                }
            }
            return (ticks, nil)
        }
        let known = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200].first { $0 >= wanted }
        var step = known ?? 43200, digits = 0
        if wanted < 0.5 {
            let power = pow(10, floor(log10(wanted)))
            step = [1, 2, 5, 10].first { $0 * power >= wanted }! * power
            digits = -Int(floor(log10(step) + 1e-9))
        }
        // Julian dates are not more precise than that
        guard digits <= 3 else { return nil }
        let from = (low / step).rounded(.up), to = (high / step).rounded(.down)
        let ticks = from <= to ? (Int(from)...Int(to)).compactMap { i -> PlotAxis.Tick? in
            let seconds = Double(i) * step, moment = Moment(seconds, step: step)
            var label = String(format: "%02d:%02d", moment.hour, moment.minute)
            if step < 60 { label += String(format: ":%0*.*f", digits > 0 ? digits + 3 : 2, digits, moment.second) }
            return tick(seconds, seconds.truncatingRemainder(dividingBy: day) == 0 ? moment.date : label)
        } : []
        return (ticks, first.date == last.date ? first.date : first.date + " – " + last.date)
    }
}
