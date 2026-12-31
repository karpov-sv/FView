import Foundation

/// What an HDU is, in short: what is in it, how it was observed and where on the sky it is.
public enum Overview {
    public struct Row: Equatable, Sendable {
        public let title, value: String
        public let note: String

        public init(_ title: String, _ value: String, note: String = "") { (self.title, self.value, self.note) = (title, value, note) }
    }

    /// - Parameter primary: The first HDU of the file, which has what is common to all of them. Nil when headers are made up.
    public static func rows(of hdu: FITSHDU, primary: FITSHDU?) -> [Row] {
        guard let primary else { return contents(of: hdu, isConverted: true) }
        var rows: [Row] = []
        let headers = hdu.index == primary.index ? [hdu.header] : [hdu.header, primary.header]
        func text(_ keys: String...) -> String? {
            for header in headers {
                for key in keys { if let value = header.string(key), !["n/a", "none", "unknown", "null"].contains(value.lowercased()) { return value } }
            }
            return nil
        }
        if let object = text("OBJECT") { rows.append(Row("Object", object)) }
        rows += contents(of: hdu, isConverted: false)
        for (title, value) in [("Telescope", text("TELESCOP")), ("Instrument", text("INSTRUME", "DETNAM", "CAMERA")), ("Filter", text("FILTER", "FILTNAM", "FILTER1", "BAND"))] {
            if let value { rows.append(Row(title, value)) }
        }
        if var date = text("DATE-OBS", "DATE_OBS") {
            if !date.contains("T"), let time = text("TIME-OBS", "UTC-OBS", "UT"), time.contains(":") { date += " " + time }
            rows.append(Row("Observed", date.replacing("T", with: " ")))
        } else if let date = text("MJD-OBS") {
            rows.append(Row("Observed", "MJD " + date))
        }
        if let exposure = text("EXPTIME", "EXPOSURE").flatMap(Double.init) {
            // Those of TESS and Kepler are in days, and only the comment tells it
            let isInDays = headers.lazy.flatMap(\.cards).first { ["EXPTIME", "EXPOSURE"].contains($0.key) && $0.value.flatMap(Double.init) == exposure }?.comment.hasPrefix("[d]") == true
            rows.append(Row("Exposure", isInDays && exposure >= 1 ? String(format: "%.6g d", exposure) : String(format: "%.6g s", isInDays ? exposure * 86400 : exposure)))
        }
        if let airmass = text("AIRMASS").flatMap(Double.init), airmass >= 1 { rows.append(Row("Airmass", String(format: "%.3g", airmass))) }
        return rows + coordinates(of: hdu, primary: primary)
    }

    /// Of a spectrum or a light curve: where it goes from and to.
    public static func rows(of plot: Plot) -> [Row] {
        let parts = plot.xLabel.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        let values = plot.series.lazy.flatMap(\.x).filter(\.isFinite)
        var rows = [Row("Points", "\(plot.pointCount)", note: plot.series.count > 1 ? "in \(plot.series.count) series" : "")]
        if let title = parts.first, let low = values.min(), let high = values.max() {
            // The units of times may also tell what they are counted from, which is too long here
            let unit = plot.isLightCurve && parts.count > 1 ? plot.timeUnit ?? parts[1] : parts.dropFirst().first
            rows.append(Row(title, range(low, high) + (unit.map { " " + $0 } ?? ""), note: plot.isVacuum ? "in vacuum" : ""))
            if let dates = plot.dates { rows.append(Row("Dates", dates.text(low, high))) }
        }
        return rows
    }

    private static func contents(of hdu: FITSHDU, isConverted: Bool) -> [Row] {
        switch hdu.content {
        case .image(let axes, let bitpix):
            guard hdu.hasData else { return [Row("Type", "Header only")] }
            let isCompressed = hdu.header.string("ZIMAGE") == "T" || hdu.header.string("ZCMPTYPE") != nil
            var rows = [Row("Type", axes.count == 1 ? "One-dimensional image" : axes.dropFirst(2).contains { $0 > 1 } ? "Cube" : "Image",
                            note: isCompressed ? "compressed" + (hdu.header.string("ZCMPTYPE").map { ", \($0)" } ?? "") : ""),
                        Row("Size", axes.map(String.init).joined(separator: " × ")),
                        Row("Values", kind(bitpix, hdu.header), note: hdu.header.string("BUNIT").map { "in \($0)" } ?? "")]
            if DataSection(hdu.header, axes: axes) != nil, let section = hdu.header.string("DATASEC") { rows.append(Row("Data section", section)) }
            return rows
        case .table(let count, let columns):
            return [Row("Type", isConverted ? "Table" : hdu.header.string("XTENSION") == "TABLE" ? "Table of text" : "Binary table"),
                    Row("Size", "\(count) row\(count == 1 ? "" : "s") × \(columns.count) column\(columns.count == 1 ? "" : "s")")]
        }
    }

    private static func kind(_ bitpix: Int, _ header: FITSHeader) -> String {
        guard bitpix > 0 else { return "\(-bitpix)-bit floating point" }
        let zero = header.double("BZERO") ?? 0, scale = header.double("BSCALE") ?? 1
        let isUnsigned = scale == 1 && (bitpix == 8 ? zero == 0 : zero == pow(2, Double(bitpix - 1)))
        return "\(bitpix)-bit " + (isUnsigned ? "unsigned " : "") + "integer" + (isUnsigned || (scale, zero) == (1, 0) ? "" : ", scaled")
    }

    // MARK: Coordinates

    private static func coordinates(of hdu: FITSHDU, primary: FITSHDU) -> [Row] {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2, hdu.hasData else { return [] }
        var rows: [Row] = []
        if let sky = SkyCoordinates(hdu.header) {
            rows = sky.rows(hdu.header, width: axes[0], height: axes[1])
        } else if let type = (1...2).lazy.compactMap({ hdu.header.string("CTYPE\($0)")?.uppercased() }).first(where: { ["RA--", "GLON", "ELON"].contains(where: $0.hasPrefix) }) {
            rows = [Row("Projection", String(type.dropFirst(5).prefix(3)), note: "not supported")]
        } else if let (axis, isHorizontal, _) = SpectralAxis.ofImage(hdu, primary: primary) {
            rows = [row(axis, title: axis.quantity, count: axes[isHorizontal ? 0 : 1])]
        }
        for number in axes.indices.dropFirst(2) where axes[number] > 1 {
            if let axis = SpectralAxis(hdu.header, axis: number + 1) { rows.append(row(axis, title: axis.isExplicit ? axis.quantity : axis.name ?? "Axis \(number + 1)", count: axes[number])) }
        }
        return rows
    }

    private static func row(_ axis: SpectralAxis, title: String, count: Int) -> Row {
        let unit = axis.isExplicit ? axis.unitName : axis.unit
        return Row(title, range(axis.value(pixel: 1), axis.value(pixel: Double(count))) + (unit.map { " " + $0 } ?? ""), note: axis.isVacuum ? "in vacuum" : "")
    }

    private static func range(_ from: Double, _ to: Double) -> String { String(format: "%.8g – %.8g", from, to) }

    /// In degrees, minutes or seconds of arc.
    static func angle(_ degrees: Double) -> String {
        degrees >= 1 ? String(format: "%.4g°", degrees) : degrees * 60 >= 1 ? String(format: "%.4g′", degrees * 60) : String(format: "%.4g″", degrees * 3600)
    }
}

extension SkyCoordinates {
    fileprivate func rows(_ header: FITSHeader, width: Int, height: Int) -> [Overview.Row] {
        let middle = CGPoint(x: Double(width) / 2, y: Double(height) / 2)
        var rows: [Overview.Row] = []
        if let text = text(x: middle.x + 0.5, y: middle.y + 0.5), let at = position(x: middle.x + 0.5, y: middle.y + 0.5) {
            rows.append(.init("Centre", text))
            if equatorial { rows.append(.init("", String(format: "%.5f %+.5f", at.longitude, at.latitude), note: "deg")) }
        }
        if let across = length(from: CGPoint(x: 0, y: middle.y), to: CGPoint(x: Double(width), y: middle.y)),
           let along = length(from: CGPoint(x: middle.x, y: 0), to: CGPoint(x: middle.x, y: Double(height))) {
            rows.append(.init("Field of view", Overview.angle(across) + " × " + Overview.angle(along)))
        }
        if let across = separation(from: CGPoint(x: middle.x - 0.5, y: middle.y), to: CGPoint(x: middle.x + 0.5, y: middle.y)),
           let along = separation(from: CGPoint(x: middle.x, y: middle.y - 0.5), to: CGPoint(x: middle.x, y: middle.y + 0.5)) {
            // The same but for what the distortions do
            let isSquare = abs(across / along - 1) < 0.005
            rows.append(.init("Pixel scale", isSquare ? Overview.angle((across * along).squareRoot()) : Overview.angle(across) + " × " + Overview.angle(along), note: "in the centre"))
        }
        if let (north, east) = directions(at: middle) {
            let angle = atan2(-north.dx, north.dy) * 180 / .pi, isMirrored = north.dx * east.dy - north.dy * east.dx < 0
            rows.append(.init("North", abs(angle) < 0.05 ? "up" : abs(angle) > 179.95 ? "down" : String(format: "%.1f° to the %@ of up", abs(angle), angle > 0 ? "left" : "right"),
                              note: isMirrored ? "mirrored" : ""))
        }
        let code = String((header.string("CTYPE1") ?? "").uppercased().dropFirst(5).prefix(3))
        rows.append(.init("Projection", code + (a.isEmpty && b.isEmpty ? "" : " with SIP distortions")))
        let system = header.string("RADESYS") ?? header.string("RADECSYS")
        rows.append(.init("System", !equatorial ? (1...2).contains { header.string("CTYPE\($0)")?.uppercased().hasPrefix("GLON") == true } ? "Galactic" : "Ecliptic"
            : system ?? (isB1950 ? "B1950" : "J2000")))
        return rows
    }

    /// In degrees along a line, which may be more than half a circle.
    private func length(from: CGPoint, to: CGPoint) -> Double? {
        let count = 32
        var sum = 0.0
        func point(_ i: Int) -> CGPoint { CGPoint(x: from.x + (to.x - from.x) * Double(i) / Double(count), y: from.y + (to.y - from.y) * Double(i) / Double(count)) }
        for i in 0..<count {
            guard let part = separation(from: point(i), to: point(i + 1)) else { return nil }
            sum += part
        }
        return sum
    }
}
