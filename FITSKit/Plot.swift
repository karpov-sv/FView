import Foundation

/// Which points of a light curve are left out by their quality flags.
public enum FlagLevel: String, Sendable, CaseIterable {
    case all, severe, none
}

/// Those with flags and times of their own.
enum Mission {
    case tess, kepler

    init?(_ telescope: String) {
        switch telescope.trimmingCharacters(in: .whitespaces).lowercased() {
        case "tess": self = .tess
        case "kepler", "k2": self = .kepler
        default: return nil
        }
    }

    /// The Julian date that the times are counted from.
    var zero: Double { self == .tess ? 2_457_000 : 2_454_833 }

    /// Those that make a point useless, the same as lightkurve leaves out by default. The others are of stray light, cosmic rays, or what is of no matter for some of the fluxes.
    var severeFlags: Int64 {
        switch self {
        // Attitude tweak, safe mode, coarse point, Earth point, Argabrightening, desaturation, manual exclude, impulsive outlier, bad calibration
        case .tess: return 1 + 2 + 4 + 8 + 16 + 32 + 128 + 512 + 16384
        // The first four, desaturation, manual exclude, detector anomaly, no data, thrusters firing
        case .kepler: return 1 + 2 + 4 + 8 + 32 + 256 + 16384 + 65536 + 1_048_576
        }
    }
}

/// Data to be drawn as a graph.
public struct Plot: Sendable {
    public enum Style: Sendable { case line, steps, points }

    public struct Series: Sendable {
        public var x: [Double]
        /// Not a number where undefined.
        public var y: [Double]
        public var error: [Double]?
        /// Points the file marks as bad: shown dimmed, and not taken into account for the range.
        public var isFlagged = false
        /// Of a light curve in several of them.
        public var band: String?

        init(x: [Double], y: [Double], error: [Double]? = nil) {
            self.x = x
            self.y = y
            self.error = error?.count == y.count ? error : nil
        }
    }

    public var kind: String
    public var series: [Series]
    public var style: Style = .line
    public var xLabel: String
    public var yLabel: String
    public var invertedY = false
    /// Set when the horizontal axis is one of wavelengths.
    public var wavelengthUnit: String?
    /// Whether the wavelengths are known to be the vacuum ones, and not those in the air.
    public var isVacuum = false
    /// That it was observed with, by the header.
    public var telescope: String?
    /// The column of a light curve, by the `key` of `brightnessColumns`.
    public var brightness: String?
    /// Whether the horizontal axis is one of time, and the unit of it if known: d, h, min or s.
    public var isLightCurve = false
    public var timeUnit: String?
    /// The Julian date when the times are 0, if known, and whether they are those at the barycentre, which are not to be mixed with others.
    var timeZero: Double?
    var isBarycentric = false
    /// Which of the points with quality flags are left out. Nil if there are no flags.
    public var flagLevel: FlagLevel?
    /// The times as dates, if it is known what they are counted from.
    public var dates: DateAxis?
    /// That which the pipeline has found in it.
    public var transit: Transit?
    /// Remarks on how the data were understood, shown under the graph.
    public var notes: [String] = []

    public var pointCount: Int { series.reduce(0) { $0 + $1.x.count } }

    /// Of points, whatever they are.
    public static func points(x: [Double], y: [Double], xLabel: String, yLabel: String) -> Plot {
        Plot(kind: "Points", series: [Series(x: x, y: y)], style: .points, xLabel: xLabel, yLabel: yLabel)
    }

    // MARK: Comparison

    /// The same with the horizontal axis of another one, for both to be plotted together. Nil if they have nothing in common.
    ///
    /// Wavelengths not known to be the vacuum ones are taken as those in the air, as for the lines marked.
    public func converted(to other: Plot) -> Plot? {
        guard (style == .points) == (other.style == .points), invertedY == other.invertedY else { return nil }
        if let shift = timeShift(to: other) {
            var result = self
            for i in series.indices where shift != 0 { result.series[i].x = series[i].x.map { $0 + shift } }
            (result.timeZero, result.dates, result.xLabel) = (other.timeZero, other.dates, other.xLabel)
            return result
        }
        guard let unit = wavelengthUnit, let wanted = other.wavelengthUnit else { return xLabel == other.xLabel ? self : nil }
        guard unit != wanted || isVacuum != other.isVacuum else { return self }
        guard let change = wavelengths(for: other) else { return unit == wanted ? self : nil }
        var result = self
        for i in series.indices { result.series[i].x = series[i].x.map(change) }
        (result.wavelengthUnit, result.isVacuum, result.xLabel) = (wanted, other.isVacuum, other.xLabel)
        return result
    }

    /// What to add to the times, for Julian dates and modified ones to be together. Nil if it is not known.
    private func timeShift(to other: Plot) -> Double? { isBarycentric != other.isBarycentric ? nil : timeZero.flatMap { own in other.timeZero.map { own - $0 } } }

    /// A range of the horizontal axis on that of another one. Nil if they have nothing in common.
    public func converted(_ range: ClosedRange<Double>, to other: Plot) -> ClosedRange<Double>? {
        if let shift = timeShift(to: other) { return (range.lowerBound + shift)...(range.upperBound + shift) }
        guard let change = wavelengths(for: other) else { return xLabel == other.xLabel ? range : nil }
        return change(range.lowerBound)...change(range.upperBound)
    }

    /// What gives the wavelengths in the units of another one.
    private func wavelengths(for other: Plot) -> ((Double) -> Double)? {
        guard let from = wavelengthUnit.flatMap({ SpectralLines.units[$0] }), let to = other.wavelengthUnit.flatMap({ SpectralLines.units[$0] }) else { return nil }
        let (isVacuum, isOtherVacuum) = (isVacuum, other.isVacuum)
        return { x in
            let angstroms = x / from
            return (isVacuum == isOtherVacuum ? angstroms : isVacuum ? SpectralLines.air(angstroms) : SpectralLines.vacuum(angstroms)) * to
        }
    }

    /// Where all of them have data. Nil if there is no such place.
    public static func commonRange(_ plots: [Plot]) -> ClosedRange<Double>? {
        var low = -Double.infinity, high = Double.infinity
        for plot in plots {
            let xs = plot.series.lazy.filter { !$0.isFlagged }.flatMap(\.x)
            guard let first = xs.min(), let last = xs.max() else { return nil }
            (low, high) = (max(low, first), min(high, last))
        }
        return low < high && low.isFinite && high.isFinite ? low...high : nil
    }

    /// What to multiply the values by, and to add then, for the typical one to be 1; or 0 for magnitudes. By those in a range, if there are enough.
    public func normalization(over range: ClosedRange<Double>?) -> (scale: Double, shift: Double) {
        // Along a spectrum by its length, as the points may be denser at one end of it
        func values(_ isIn: (Double) -> Bool) -> [(y: Double, weight: Double)] {
            series.filter { !$0.isFlagged }.flatMap { series -> [(y: Double, weight: Double)] in
                let x = series.x, last = x.count - 1
                return x.indices.filter { isIn(x[$0]) && series.y[$0].isFinite }.map { (series.y[$0], style == .points ? 1 : abs(x[min($0 + 1, last)] - x[max($0 - 1, 0)])) }
            }
        }
        var ys = range.map { values($0.contains) } ?? []
        if ys.count < 10 { ys = values { _ in true } }
        guard !ys.isEmpty else { return (1, 0) }
        ys.sort { $0.y < $1.y }
        let half = ys.reduce(0) { $0 + $1.weight } / 2
        var sum = 0.0, median = ys[ys.count / 2].y
        for (y, weight) in ys {
            sum += weight
            if sum >= half {
                median = y
                break
            }
        }
        if invertedY { return (1, -median) }
        return median == 0 ? (1, 0) : (1 / abs(median), 0)
    }

    // MARK: Range

    /// The values to show at first, if some are so far from the others that these would be lost next to them.
    public var typicalRange: ClosedRange<Double>? {
        let trusted = series.filter { !$0.isFlagged }.map { $0.y.filter(\.isFinite) }
        guard let low = trusted.compactMap({ $0.min() }).min(), let high = trusted.compactMap({ $0.max() }).max(), low < high else { return nil }
        var typical: (low: Double, high: Double)?
        for y in trusted {
            guard let range = style == .line ? Self.spectrumRange(y) : Self.pointRange(y) else { continue }
            typical = (min(range.low, typical?.low ?? .infinity), max(range.high, typical?.high ?? -.infinity))
        }
        // Cut only what takes a good part of the graph from everything else
        guard let range = typical, range.high > range.low, range.high - range.low < 0.6 * (high - low) else { return nil }
        let bottom = max(low, range.low), top = min(high, range.high), margin = (top - bottom) * 0.05
        return (bottom - margin)...(top + margin)
    }

    private static func pointRange(_ y: [Double]) -> (low: Double, high: Double)? {
        guard y.count > 50 else { return nil }
        let sorted = y.sorted()
        let p1 = sorted[y.count / 100], p99 = sorted[y.count - 1 - y.count / 100]
        let reach = (p99 - p1) * 5
        return (max(sorted[0], p1 - reach), min(sorted[y.count - 1], p99 + reach))
    }

    /// The range of a spectrum without its spikes, and without the parts that are much noisier than
    /// the rest, as are the ends of the sensitivity curve. Emission lines are neither, and stay whole.
    private static func spectrumRange(_ y: [Double]) -> (low: Double, high: Double)? {
        guard y.count >= 200 else { return nil }

        // Differences of the neighbours show the noise alone, and their median ignores the lines
        let length = max(20, y.count / 100)
        let blocks = stride(from: 0, to: y.count - length / 2, by: length).map { $0..<min($0 + length, y.count) }
        let noise = blocks.map { block -> Double in
            let steps = block.dropFirst().map { abs(y[$0] - y[$0 - 1]) }.sorted()
            return steps[steps.count / 2]
        }
        let typicalNoise = noise.sorted()[noise.count / 2]

        let half = max(1, y.count / 16_000)
        var low = Double.infinity, high = -Double.infinity
        var window: [Double] = []
        let isNoisy = noise.map { typicalNoise > 0 && $0 >= 8 * typicalNoise }
        for (number, block) in blocks.enumerated() where !isNoisy[number] {
            // A noisy part may end inside this block, but before the middle, or the median would have shown it
            let start = number > 0 && isNoisy[number - 1] ? block.lowerBound + block.count / 2 + 1 : block.lowerBound
            let end = number + 1 < blocks.count && isNoisy[number + 1] ? block.lowerBound + block.count / 2 - 1 : block.upperBound
            let first = max(start, half), last = min(end, y.count - half)
            guard first < last else { continue }
            for i in first..<last {
                window.replaceSubrange(0..., with: y[(i - half)...(i + half)])
                window.sort()
                low = min(low, window[half])
                high = max(high, window[half])
            }
        }
        guard high > low else { return nil }
        let margin = (high - low) * 0.1
        return (low - margin, high + margin)
    }
}

// MARK: - Units

enum Units {
    private static let names: [String: String] = [
        "angstrom": "Å", "angstroms": "Å", "a": "Å", "aa": "Å", "ang": "Å", "0.1nm": "Å", "0.1 nm": "Å",
        "nm": "nm", "nanometer": "nm", "nanometers": "nm",
        "um": "µm", "micron": "µm", "microns": "µm", "micrometer": "µm", "mum": "µm",
        "m": "m", "cm": "cm", "mm": "mm", "kev": "keV", "ev": "eV", "hz": "Hz", "ghz": "GHz", "mhz": "MHz",
    ]

    static func wavelength(_ unit: String) -> String {
        names[unit.trimmingCharacters(in: .whitespaces).lowercased()] ?? unit
    }

    static func isSpectral(_ unit: String) -> Bool {
        names[unit.trimmingCharacters(in: .whitespaces).lowercased()] != nil
    }

    /// The unit a column says it is in by the end of its name: wave_nm, lambda(um)
    static func fromName(_ name: String) -> String? {
        guard let suffix = normalizeName(name).split(separator: "_").dropFirst().last else { return nil }
        return names[String(suffix)]
    }

    /// The likely unit of wavelengths with none declared.
    static func guess(_ values: [Double]) -> String? {
        let finite = values.filter { $0.isFinite && $0 > 0 }
        guard !finite.isEmpty else { return nil }
        let middle = finite.sorted()[finite.count / 2]
        if middle < 1e-3 { return "m" }
        if middle < 50 { return "µm" }
        return "Å"
    }

    static func pretty(_ unit: String) -> String {
        unit.replacingOccurrences(of: "Angstrom", with: "Å", options: .caseInsensitive)
            .replacingOccurrences(of: "**", with: "^")
    }
}

// MARK: - Extraction

extension FITSFile {
    private static let waveNames = [
        "wavelength", "wave", "lambda", "lam", "wl", "wavelength_air", "wavelength_vac", "wave_air", "wave_vac",
        "awav", "angstrom", "ang",
    ]
    private static let logWaveNames = ["loglam", "log_lambda", "log_wave"]
    private static let fluxNames = [
        "flux", "flx", "f_lambda", "flambda", "flux_density", "fluxcal", "flux_cal", "flux_reduced", "flux_norm",
        "norm_flux", "normalized_flux", "normalised_flux", "norm", "normalized", "normalised", "spec", "spectrum",
        "intensity", "net", "counts", "f",
    ]
    private static let errorNames = [
        "flux_error", "flux_err", "fluxerror", "fluxerr", "err_flux", "eflux", "e_flux", "err_reduced", "error",
        "err", "stat_err", "sigma", "uncertainty", "noise", "err_norm",
    ]
    private static let timeNames = ["time", "bjd", "hjd", "jd", "mjd", "btjd", "barytime", "tmid", "tmid_bjd"]
    private static let brightnessNames = [
        // Magnitudes go first where there are both, for different files to be compared
        "pdcsap_flux", "kspsap_flux", "det_flux", "sap_flux",
        // TGLC, eleanor, PATHOS, TASOC, and the searches for transits by SPOC
        "cal_psf_flux", "cal_aper_flux", "corr_flux", "psf_flux_cor", "flux_corr", "lc_init",
        "mag", "magnitude", "flux", "rate", "counts",
        // As measured, before it was converted to other bands: APPLAUSE and DASCH
        "natmag", "magcal_magdep",
    ]

    /// In some band, if there is nothing else.
    private static func isBandMagnitude(_ column: FITSColumn) -> Bool {
        let name = column.normalizedName
        return name.hasPrefix("mag_") && column.isReal && !["err", "lim", "sig", "unc", "rms", "corr", "zp", "flag"].contains(where: name.contains)
    }

    /// A column that a light curve may be of. The key is the same for the same quantity in different files.
    public struct BrightnessColumn: Sendable, Equatable {
        public let key, name: String
    }

    /// QLP calls its detrended flux by another name in the later sectors of TESS.
    private static func brightnessKey(_ column: FITSColumn) -> String {
        let name = column.normalizedName, before = "kspsap_flux"
        return name.hasPrefix(before) ? "det_flux" + name.dropFirst(before.count) : name
    }

    /// CDIPS has fluxes and magnitudes of three circles, the latter as measured and with two ways of taking the trends off.
    private static func isCDIPS(_ column: FITSColumn, magnitudesOnly: Bool = false) -> Bool {
        let name = column.normalizedName
        return name.count == 4 && ["1", "2", "3"].contains(name.suffix(1)) && ((magnitudesOnly ? [] : ["ifl"]) + ["irm", "pca", "tfa"]).contains(name.prefix(3))
    }

    private static func isBrightness(_ column: FITSColumn, time: FITSColumn) -> Bool {
        let name = column.normalizedName
        if time.normalizedName == "tmid_bjd", isCDIPS(column) || name.hasPrefix("ife") { return isCDIPS(column) }
        if ["lc_white", "lc_detrend"].contains(name) { return true }
        if brightnessNames.contains(name) || isBandMagnitude(column) { return true }
        return column.isReal && name.contains("flux") && !["err", "lim", "sig", "unc", "rms", "zp", "flag", "bkg", "background", "ivar", "var", "mask", "qual"].contains(where: name.contains)
    }

    /// Those that the light curve of an HDU may be of, in their order there. Empty if it is not a light curve.
    public static func brightnessColumns(of hdu: FITSHDU) -> [BrightnessColumn] {
        guard case .table(_, let columns) = hdu.content, case .lightCurve(let time, _)? = graphColumns(hdu, columns) else { return [] }
        return columns.filter { isNumeric($0) && $0.repeatCount == 1 && $0.index != time.index && isBrightness($0, time: time) }.map { BrightnessColumn(key: brightnessKey($0), name: $0.name) }
    }

    /// The numbers of the flags of a light curve, or its letters, and those of the pipeline besides those of the mission.
    private static func flagColumns(_ columns: [FITSColumn], of brightness: FITSColumn) -> (flags: FITSColumn, others: FITSColumn?)? {
        // In CDIPS each circle has its own, as text
        if columns.contains(where: { $0.normalizedName == "tmid_bjd" }), let circle = brightness.normalizedName.last, let letters = find(["irq\(circle)"], in: columns) { return (letters, nil) }
        let scalars = columns.filter { isNumeric($0) && $0.repeatCount == 1 }
        return find(["pixel_quality", "quality", "sap_quality", "dquality", "tess_flags"], in: scalars).map { ($0, find(["tglc_flags"], in: scalars)) }
    }

    private static func mission(_ hdu: FITSHDU, primary: FITSHDU?) -> Mission? { (hdu.header.string("TELESCOP") ?? primary?.header.string("TELESCOP")).flatMap(Mission.init) }

    /// What may be left out of a light curve by its flags. Empty if there are none.
    public static func flagLevels(of hdu: FITSHDU, primary: FITSHDU?) -> [FlagLevel] {
        guard case .table(_, let columns) = hdu.content, case .lightCurve(_, let brightness)? = graphColumns(hdu, columns), let (flags, _) = flagColumns(columns, of: brightness) else { return [] }
        return flags.isText || mission(hdu, primary: primary) == nil ? [.all, .none] : FlagLevel.allCases
    }

    /// Enough for any real spectrum or light curve, and fast enough to read.
    private static let maxPoints = 2_000_000
    private static let maxSeries = 200

    /// What is along the horizontal axis of a graph.
    public enum GraphKind: Sendable { case wavelength, energy, channel, time }

    /// The graph that an HDU is likely to have, by its header only: a few that cannot be plotted may pass.
    public func graphKind(of hdu: FITSHDU) -> GraphKind? {
        guard hdu.hasData else { return nil }
        switch hdu.content {
        case .table(_, let columns):
            switch Self.graphColumns(hdu, columns) {
            case nil: return nil
            case .channels: return .channel
            case .area: return .energy
            case .spectrum: return .wavelength
            case .lightCurve: return .time
            }
        case .image(let axes, _):
            let long = axes.indices.filter { axes[$0] > 1 }
            guard long.count > 1 else { return long.isEmpty ? nil : .wavelength }
            guard long[0] == 0 else { return nil }
            let nx = axes[0], ny = axes[long[1]]
            if Self.isMultispec(hdu.header) || Self.mayBeRows(nx, ny, isAlone: long.count == 2) && hasSpectralAxis(hdu) { return .wavelength }
            // Rows or columns of wavelengths and fluxes
            return long.count == 2 && hdu.header.string("CRVAL1") == nil && min(nx, ny) <= 3 && max(nx, ny) >= 20 ? .wavelength : nil
        }
    }

    /// The graph to show for an HDU, or nil when it is not a spectrum or a light curve.
    /// - Parameter brightness: The key of the column for a light curve. The usual one if it is nil, or if there is no such.
    /// - Parameter flags: Which points of a light curve are left out by their quality flags. With those of no known mission it is any of them, unless none.
    public func plot(for hdu: FITSHDU, brightness: String? = nil, flags: FlagLevel = .severe) -> Plot? {
        guard hdu.hasData else { return nil }
        let plot: Plot?
        switch hdu.content {
        case .image(let axes, _): plot = try? imagePlot(hdu, axes: axes)
        case .table(let rows, let columns): plot = try? tablePlot(hdu, rows: rows, columns: columns, brightness: brightness, flags: flags)
        }
        guard var plot = plot else { return nil }
        plot.telescope = hdu.header.string("TELESCOP") ?? hdus.first?.header.string("TELESCOP")

        plot.series = plot.series.map(Self.cleaned).filter { series in
            let count = series.y.lazy.filter(\.isFinite).prefix(2).count
            return count > 1 || series.isFlagged && count > 0
        }
        return plot.series.isEmpty ? nil : plot
    }

    /// Drops points with no place on the axis, and the zeros padding the ends of a spectrum.
    private static func cleaned(_ series: Plot.Series) -> Plot.Series {
        var range = series.y.startIndex..<min(series.x.count, series.y.count)
        if let first = series.y.firstIndex(where: { $0 != 0 && $0.isFinite }),
           let last = series.y.lastIndex(where: { $0 != 0 && $0.isFinite }), first < last {
            range = first..<min(last + 1, range.upperBound)
        }
        let good = range.filter { series.x[$0].isFinite }
        var result = Plot.Series(x: good.map { series.x[$0] }, y: good.map { series.y[$0] },
                                 error: series.error.map { error in good.map { error[$0] } })
        result.isFlagged = series.isFlagged
        result.band = series.band
        return result
    }

    // MARK: Images

    private func imagePlot(_ hdu: FITSHDU, axes: [Int]) throws -> Plot? {
        // Axes of one pixel carry no data
        let long = axes.indices.filter { axes[$0] > 1 }
        guard let main = long.first else { return nil }
        let start = [Int](repeating: 1, count: axes.count)

        func row(_ index: Int) throws -> [Double] {
            var start = start
            if long.count > 1 { start[long[1]] = index + 1 }
            return try readPixels(hdu, start: start, count: min(axes[main], Self.maxPoints))
        }

        let fluxLabel = Self.label("Flux", unit: hdu.header.string("BUNIT"))

        if long.count == 1 {
            let flux = try row(0)
            return axisPlot(hdu, axis: main + 1, rows: [flux], label: fluxLabel)
        }

        guard main == 0 else { return nil }
        let nx = axes[0], ny = axes[long[1]]
        let header = hdu.header
        if Self.isMultispec(header) {
            let rows = try (0..<min(ny, Self.maxSeries)).map(row)
            let solutions = IRAFMultispec.parse(header.irafAttributes(2))
            guard !solutions.isEmpty else {
                return axisPlot(hdu, axis: 1, rows: rows, label: fluxLabel)
            }
            var approximate = false
            let series = rows.enumerated().map { i, flux -> Plot.Series in
                guard let solution = solutions[i + 1] else { return Plot.Series(x: [], y: []) }
                approximate = approximate || !solution.isExact
                return Plot.Series(x: (0..<flux.count).map { solution.wavelength(pixel: Double($0 + 1)) }, y: flux)
            }
            let attributes = header.irafAttributes(1).lowercased()
            let unit = header.string("CUNIT1").map(Units.wavelength)
                ?? (attributes.contains("angstrom") ? "Å" : nil)
            var plot = wavelengthPlot(series, unit: unit, label: fluxLabel)
            if ny > 1 { plot.notes.insert("\(ny) spectra", at: 0) }
            if approximate { plot.notes.append("wavelength function not supported, linear approximation used") }
            return plot
        }

        // A few versions of one spectrum above another: the spectrum proper comes first,
        // followed by its error, continuum, mask... in an order that depends on the survey
        if Self.mayBeRows(nx, ny, isAlone: long.count == 2), hasSpectralAxis(hdu) {
            var plot = axisPlot(hdu, axis: 1, rows: [try row(0)], label: fluxLabel)
            plot?.notes.insert("row 1 of \(ny)", at: 0)
            return plot
        }

        // No axis in the header, but rows (or columns) of wavelength, flux and its error
        guard long.count == 2, header.string("CRVAL1") == nil else { return nil }
        var vectors: [[Double]] = []
        if (2...3).contains(ny), nx >= 20 {
            vectors = try (0..<ny).map(row)
        } else if (2...3).contains(nx), ny >= 20, ny * nx <= Self.maxPoints {
            let all = try readPixels(hdu, start: start, count: nx * ny)
            vectors = (0..<nx).map { column in (0..<ny).map { all[$0 * nx + column] } }
        }
        guard vectors.count >= 2, Self.isIncreasing(vectors[0]) else { return nil }
        return wavelengthPlot([Plot.Series(x: vectors[0], y: vectors[1], error: vectors.count > 2 ? vectors[2] : nil)],
                              unit: nil, label: fluxLabel)
    }

    private static func isMultispec(_ header: FITSHeader) -> Bool {
        let attributes = header.irafAttributes(0).lowercased()
        return (header.string("CTYPE1") ?? "").uppercased().hasPrefix("MULTISPE")
            || attributes.contains("multispec") || attributes.contains("equispec") || header.string("APNUM2") != nil
    }

    private static func mayBeRows(_ nx: Int, _ ny: Int, isAlone: Bool) -> Bool { (ny <= 12 || (isAlone && nx >= 100 * ny && ny <= 50)) && nx >= 20 * ny }

    private static func isIncreasing(_ values: [Double]) -> Bool {
        values.allSatisfy { $0.isFinite && $0 > 0 } && zip(values, values.dropFirst()).allSatisfy { $0 < $1 }
    }

    private func hasSpectralAxis(_ hdu: FITSHDU) -> Bool {
        if companionWavelengths(hdu) != nil { return true }
        return SpectralAxis(hdu.header, axis: 1)?.isSpectral == true
            || inheritedAxis(hdu)?.isSpectral == true
    }

    /// The axis given in a primary header with no data of its own, for extensions that lack one.
    private func inheritedAxis(_ hdu: FITSHDU) -> SpectralAxis? {
        guard hdu.index > 0, let primary = hdus.first, !primary.hasData, hdu.header.string("CRVAL1") == nil else { return nil }
        return SpectralAxis(primary.header, axis: 1)
    }

    /// Wavelengths kept in an extension next to the flux: FLUX and WAVELENGTH, B_FLUX and B_WAVELENGTH...
    private func companionWavelengths(_ hdu: FITSHDU) -> FITSHDU? {
        guard let name = hdu.header.string("EXTNAME")?.uppercased(), name.contains("FLUX"),
              case .image(let axes, _) = hdu.content else { return nil }
        let wanted = ["WAVELENGTH", "WAVE", "LAMBDA"].map { name.replacingOccurrences(of: "FLUX", with: $0) }
        return hdus.first {
            guard let other = $0.header.string("EXTNAME")?.uppercased(), wanted.contains(other),
                  case .image(let otherAxes, _) = $0.content else { return false }
            return otherAxes == [axes[0]]
        }
    }

    private func axisPlot(_ hdu: FITSHDU, axis: Int, rows: [[Double]], label: String) -> Plot? {
        if let companion = companionWavelengths(hdu),
           let wave = try? readPixels(companion, start: [1], count: rows[0].count) {
            return wavelengthPlot(rows.map { Plot.Series(x: wave, y: $0) },
                                  unit: companion.header.string("BUNIT").map(Units.wavelength), label: label,
                                  isVacuum: isVacuum(hdu))
        }
        guard let solution = SpectralAxis(hdu.header, axis: axis) ?? inheritedAxis(hdu) else {
            return Plot(kind: "1D data", series: rows.map { Plot.Series(x: (0..<$0.count).map { Double($0 + 1) }, y: $0) },
                        xLabel: "Pixel", yLabel: label)
        }
        let series = rows.map { Plot.Series(x: (0..<$0.count).map { solution.value(pixel: Double($0 + 1)) }, y: $0) }
        guard solution.isSpectral else {
            return Plot(kind: "1D data", series: series,
                        xLabel: Self.label(solution.name ?? "Axis \(axis)", unit: solution.unit), yLabel: label)
        }
        return wavelengthPlot(series, unit: solution.unit, label: label, name: solution.quantity,
                              isVacuum: solution.isVacuum || isVacuum(hdu))
    }

    private func wavelengthPlot(_ series: [Plot.Series], unit: String?, label: String,
                                name: String = "Wavelength", isVacuum: Bool = false) -> Plot {
        var plot = Plot(kind: "Spectrum", series: series, xLabel: name, yLabel: label)
        plot.isVacuum = isVacuum
        if name == "Wavelength" { plot.wavelengthUnit = unit ?? Units.guess(series.first?.x ?? []) }
        if let unit = unit {
            plot.xLabel = Self.label(name, unit: unit)
        } else if name == "Wavelength", let guess = Units.guess(series.first?.x ?? []) {
            plot.xLabel = Self.label(name, unit: guess)
            plot.notes.append("no wavelength unit given, assumed \(guess)")
        }
        return plot
    }

    private func isVacuum(_ hdu: FITSHDU) -> Bool { Self.isVacuum(hdu.header) || hdu.index > 0 && hdus.first.map { Self.isVacuum($0.header) } ?? false }

    static func isVacuum(_ header: FITSHeader) -> Bool {
        header.double("VACUUM") == 1 || header.string("VACUUM") == "T"
            || (header.string("AIRORVAC") ?? "").lowercased().hasPrefix("vac")
            // As in CALSPEC: "All wavelengths are in vacuum"
            || header.cards.contains { $0.value == nil && $0.comment.range(of: "wavelengths? (is |are )?(in )?vacuum", options: [.regularExpression, .caseInsensitive]) != nil }
    }

    private static func label(_ name: String, unit: String?) -> String {
        guard let unit = unit, !unit.isEmpty else { return name }
        return "\(name), \(Units.pretty(unit))"
    }

    // MARK: Tables

    /// Which columns make a graph of a table, by their names.
    private enum GraphColumns {
        case channels(FITSColumn, counts: FITSColumn)
        case area(energy: FITSColumn, FITSColumn)
        case spectrum(wave: FITSColumn, isLogarithm: Bool, flux: FITSColumn)
        case lightCurve(time: FITSColumn, FITSColumn)
    }

    private static func isNumeric(_ column: FITSColumn) -> Bool { column.isNumeric && (column.repeatCount > 0 || column.isVariableLength) }

    private static func find(_ names: [String], in columns: [FITSColumn]) -> FITSColumn? {
        for name in names {
            if let column = columns.first(where: { $0.normalizedName == name }) { return column }
        }
        return nil
    }

    private static func graphColumns(_ hdu: FITSHDU, _ columns: [FITSColumn]) -> GraphColumns? {
        let numeric = columns.filter(isNumeric)
        let isPHA = (hdu.header.string("HDUCLAS1") ?? hdu.name ?? "").uppercased().hasPrefix("SPECTRUM")
        if isPHA, let channel = find(["channel", "pi", "pha"], in: numeric), let counts = find(["rate", "counts", "flux"], in: numeric) {
            return .channels(channel, counts: counts)
        }
        if let low = find(["energ_lo"], in: numeric), let area = find(["specresp"], in: numeric) { return .area(energy: low, area) }

        let logWave = find(logWaveNames, in: numeric)
        let wave = find(waveNames, in: numeric) ?? (logWave != nil ? nil : numeric.first {
            $0.normalizedName.hasPrefix("wave") || $0.normalizedName.hasPrefix("lambda")
        })
        if let x = wave ?? logWave {
            let flux = find(fluxNames, in: numeric) ?? numeric.first {
                let name = $0.normalizedName
                return name.contains("flux") && !["err", "ivar", "var", "mask", "qual", "sig"].contains(where: name.contains)
            }
            guard let flux = flux, flux.index != x.index else { return nil }
            return .spectrum(wave: x, isLogarithm: wave == nil, flux: flux)
        }
        let scalars = numeric.filter { $0.repeatCount == 1 }
        if let time = find(timeNames, in: scalars), let flux = (time.normalizedName == "tmid_bjd" ? find(["tfa1", "pca1", "irm1"], in: scalars) : nil) ?? find(brightnessNames, in: scalars) ?? scalars.first(where: isBandMagnitude) { return .lightCurve(time: time, flux) }
        return nil
    }

    private func tablePlot(_ hdu: FITSHDU, rows: Int, columns: [FITSColumn], brightness: String?, flags level: FlagLevel) throws -> Plot? {
        let numeric = columns.filter(Self.isNumeric)
        switch Self.graphColumns(hdu, columns) {
        case nil: return nil
        case .channels(let channel, let counts):
            let errors = Self.find(["stat_err", "error"], in: numeric)
            let series = try tableSeries(hdu, rows: rows, x: channel, y: counts, error: errors)
            return Plot(kind: "X-ray spectrum", series: series, style: .steps, xLabel: "Channel",
                        yLabel: Self.label(counts.name, unit: counts.unit))
        case .area(let low, let area):
            let series = try tableSeries(hdu, rows: rows, x: low, y: area, error: nil)
            return Plot(kind: "Effective area", series: series, style: .steps,
                        xLabel: Self.label("Energy", unit: low.unit), yLabel: Self.label(area.name, unit: area.unit))
        case .spectrum(let x, let isLogarithm, let flux):
            let error = Self.find(Self.errorNames, in: numeric)
            let ivar = error == nil ? Self.find(["ivar", "inverse_variance"], in: numeric) : nil

            var series = try tableSeries(hdu, rows: rows, x: x, y: flux, error: error ?? ivar)
            var unit = x.unit.map(Units.wavelength) ?? Units.fromName(x.name)
            if isLogarithm {
                series = series.map { Plot.Series(x: $0.x.map { pow(10, $0) }, y: $0.y, error: $0.error) }
                // The unit, if any, is that of a logarithm: "log10(Angstrom)"
                unit = "Å"
            }
            if ivar != nil {
                series = series.map {
                    Plot.Series(x: $0.x, y: $0.y, error: $0.error?.map { $0 > 0 ? 1 / $0.squareRoot() : .nan })
                }
            }
            var plot = wavelengthPlot(series, unit: unit, label: Self.label(flux.name, unit: flux.unit),
                                      // Logarithms are the SDSS way, and its wavelengths are vacuum ones
                                      isVacuum: isLogarithm || x.normalizedName.contains("vac") || isVacuum(hdu))
            if series.count > 1 { plot.notes.insert("\(rows) spectra", at: 0) }
            return plot
        case .lightCurve(let time, let usual):
            let scalars = numeric.filter { $0.repeatCount == 1 }
            let flux = brightness.flatMap { key in scalars.first { $0.index != time.index && Self.isBrightness($0, time: time) && Self.brightnessKey($0) == key } } ?? usual
            let isCDIPS = time.normalizedName == "tmid_bjd" && Self.isCDIPS(flux), isMagnitude = flux.isMagnitude || isCDIPS && Self.isCDIPS(flux, magnitudesOnly: true)
            // Of eleanor: the error is that of the flux as measured
            let raw = ["raw_flux", "corr_flux", "pca_flux"].contains(flux.normalizedName) ? Self.find(["raw_flux"], in: scalars) : nil
            let error = isCDIPS ? Self.find([(isMagnitude ? "ire" : "ife") + flux.normalizedName.suffix(1)], in: scalars) : Self.find(["\(flux.normalizedName)_err", "\(flux.normalizedName)err", "error", "err", "\(flux.normalizedName)_error"]
                                  + (isMagnitude ? ["magerr", "mag_err"] : []) + (raw == nil ? [] : ["flux_err"]), in: scalars)
            var series = try tableSeries(hdu, rows: rows, x: time, y: flux, error: error)
            if let raw, raw.index != flux.index, error?.normalizedName == "flux_err", let errors = series.first?.error {
                let measured = try readColumn(raw, of: hdu, count: errors.count)
                series[0].error = errors.indices.map { errors[$0] * abs(series[0].y[$0] / measured[$0]) }
            }
            let mission = Self.mission(hdu, primary: hdus.first)
            var plot = Plot(kind: "Light curve", series: series, style: .points,
                            xLabel: Self.label(time.name, unit: time.unit), yLabel: Self.label(flux.name, unit: flux.unit),
                            invertedY: isMagnitude)
            plot.isLightCurve = true
            plot.brightness = Self.brightnessKey(flux)
            let times = series.flatMap(\.x)
            // The files of some pipelines do not tell the unit
            plot.timeUnit = Self.timeUnit(time, hdu.header) ?? (mission != nil && (time.unit ?? "").isEmpty ? "d" : nil)
            plot.dates = DateAxis(time, hdu.header, times: times, mission: mission)
            if plot.timeUnit == "d" {
                plot.timeZero = Self.timeZero(time.normalizedName, times)
                if plot.timeZero == nil, let zero = DateAxis.barycentricZero(time, hdu.header, times: times, mission: mission) { (plot.timeZero, plot.isBarycentric) = (zero, true) }
            }
            if let all = series.first {
                var isBad: [Bool]?
                if let (flags, others) = Self.flagColumns(columns, of: flux) {
                    plot.flagLevel = level == .severe && (mission == nil || flags.isText) ? .all : level
                    isBad = try badPoints(hdu, count: all.y.count, flags: flags, others: others, level: level, mission: mission)
                }
                let name = flux.normalizedName
                if ["lc_init", "lc_detrend", "lc_white"].contains(name), var transit = Transit(hdu.header) {
                    let isWhite = name == "lc_white"
                    if let model = Self.find([isWhite ? "model_white" : "model_init"], in: scalars) {
                        let count = min(rows, Self.maxPoints)
                        // Only where there are points: the file has it between the sectors too
                        let values = zip(try readColumn(model, of: hdu, count: count), all.y).map { $1.isFinite ? $0 : .nan }
                        transit.setModel(times: all.x, values: values, repeats: !isWhite)
                    }
                    plot.transit = transit
                }
                separate(&plot, all, isBad: isBad, bands: try FITSColumn.bandColumn(in: columns).flatMap { try readRowBands($0, of: hdu) })
            }
            return plot
        }
    }

    /// By the column, or its name, or the header. Kepler has the date that days are counted from in place of the unit.
    public static func timeUnit(_ column: FITSColumn, _ header: FITSHeader) -> String? {
        func known(_ text: String) -> String? {
            let text = text.trimmingCharacters(in: .whitespaces).lowercased()
            switch text {
            case "d", "day", "days": return "d"
            case "h", "hr", "hour", "hours": return "h"
            case "min", "minute", "minutes": return "min"
            case "s", "sec", "secs", "second", "seconds": return "s"
            default: return text.contains("jd") || text.contains("day") ? "d" : nil
            }
        }
        if let unit = column.unit, !unit.isEmpty { return known(unit) }
        return column.normalizedName.contains("jd") || column.normalizedName == "barytime" ? "d" : header.string("TIMEUNIT").flatMap(known)
    }

    /// The Julian date of the zero of an axis, unless the values are not such, as when something was subtracted from them.
    private static func timeZero(_ name: String, _ times: [Double]) -> Double? {
        guard let first = times.first(where: \.isFinite) else { return nil }
        switch name {
        case "jd": return first > 1_000_000 ? 0 : nil
        case "mjd": return first < 1_000_000 ? 2_400_000.5 : nil
        default: return nil
        }
    }

    /// QLP marks the times when many stars have a low precision, by one bit up to the sector 55 and by another later, when the first one is of stray light, as in the files of SPOC. In its detrended fluxes such points are often far off.
    private static func ownSevereFlags(_ hdu: FITSHDU, primary: FITSHDU?) -> Int64 {
        guard let origin = hdu.header.string("ORIGIN") ?? primary?.header.string("ORIGIN"), origin.uppercased().contains("QLP") else { return 0 }
        let sector = hdu.header.double("SECTOR") ?? primary?.header.double("SECTOR") ?? 0
        return sector < 56 ? 1 << 12 : 1 << 30
    }

    private func badPoints(_ hdu: FITSHDU, count: Int, flags: FITSColumn, others: FITSColumn?, level: FlagLevel, mission: Mission?) throws -> [Bool]? {
        guard level != .none else { return nil }
        if flags.isText {
            try select(hdu)
            return (0..<count).map { !["G", "0"].contains(cellText(flags, of: hdu, row: $0).trimmingCharacters(in: .whitespaces)) }
        }
        let values = try readColumn(flags, of: hdu, count: count)
        if level == .severe, let mission {
            let severe = mission.severeFlags | Self.ownSevereFlags(hdu, primary: hdus.first)
            return values.map { Int64(exactly: $0).map { $0 & severe != 0 } ?? true }
        }
        let more = try others.map { try readColumn($0, of: hdu, count: count) }
        return values.indices.map { values[$0] != 0 || (more?[$0] ?? 0) != 0 }
    }

    /// Splits a light curve into good and bad points, by the flags; and the good ones by their bands.
    private func separate(_ plot: inout Plot, _ series: Plot.Series, isBad: [Bool]?, bands: RowBands?) {
        let measured = series.y.indices.filter { series.x[$0].isFinite && series.y[$0].isFinite }
        var bad = isBad.map { isBad in measured.filter { isBad[$0] } } ?? []
        // With most of the points flagged the column must mean something else
        if bad.count * 2 >= measured.count { bad = [] }
        let good = isBad.map { isBad in bad.isEmpty ? measured : measured.filter { !isBad[$0] } } ?? measured
        let split = bands?.split(good) ?? []
        guard !bad.isEmpty || split.count > 1 else { return }

        func part(_ indices: [Int]) -> Plot.Series {
            Plot.Series(x: indices.map { series.x[$0] }, y: indices.map { series.y[$0] },
                        error: series.error.map { error in indices.map { error[$0] } })
        }
        plot.series = split.count > 1 ? split.map { name, places in
            var series = part(places.map { good[$0] })
            series.band = name
            return series
        } : [part(good)]
        guard !bad.isEmpty else { return }
        var flagged = part(bad)
        flagged.isFlagged = true
        plot.series.insert(flagged, at: 0)
        plot.notes.append("\(bad.count) points with \(plot.flagLevel == .severe ? "severe " : "")quality flags are dimmed")
    }

    /// Either one series from scalar cells, or one per row from cells holding whole arrays.
    private func tableSeries(_ hdu: FITSHDU, rows: Int, x: FITSColumn, y: FITSColumn,
                             error: FITSColumn?) throws -> [Plot.Series] {
        if y.repeatCount == 1 {
            guard x.repeatCount == 1 else { return [] }
            let count = min(rows, Self.maxPoints)
            return [Plot.Series(x: try readColumn(x, of: hdu, count: count),
                                y: try readColumn(y, of: hdu, count: count),
                                error: try error.flatMap { $0.repeatCount == 1 ? try readColumn($0, of: hdu, count: count) : nil })]
        }

        // IUE and alike: the first wavelength and its step instead of an array
        let step = x.repeatCount != 1 ? nil : tableColumn(hdu, ["deltaw", "delta_w", "step"])
        var points = 0
        var result: [Plot.Series] = []
        for row in 0..<min(rows, Self.maxSeries) {
            let count = try cellLength(y, of: hdu, row: row)
            points += count
            guard points <= Self.maxPoints else { break }
            let wave: [Double]
            if x.repeatCount == 1 {
                guard let step = step else { return [] }
                let first = try readColumn(x, of: hdu, row: row, count: 1)[0]
                let delta = try readColumn(step, of: hdu, row: row, count: 1)[0]
                wave = (0..<count).map { first + Double($0) * delta }
            } else {
                guard try cellLength(x, of: hdu, row: row) == count else { continue }
                wave = try readColumn(x, of: hdu, row: row, count: count)
            }
            var errors: [Double]?
            if let error = error, try cellLength(error, of: hdu, row: row) == count {
                errors = try readColumn(error, of: hdu, row: row, count: count)
            }
            result.append(Plot.Series(x: wave, y: try readColumn(y, of: hdu, row: row, count: count), error: errors))
        }
        return result
    }

    private func tableColumn(_ hdu: FITSHDU, _ names: [String]) -> FITSColumn? {
        guard case .table(_, let columns) = hdu.content else { return nil }
        return columns.first { names.contains($0.normalizedName) && $0.isNumeric && $0.repeatCount == 1 }
    }
}
