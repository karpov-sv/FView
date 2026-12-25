import Foundation

/// World coordinates along one image axis, as its header gives them.
public struct SpectralAxis: Sendable {
    private enum Scale { case linear, log10, naturalLog }

    public let name: String?
    let unit: String?
    /// Whether the axis is one of wavelength, frequency, energy or velocity.
    let isSpectral: Bool
    let quantity: String
    /// Whether the header says so, and it is not only guessed from the numbers.
    let isExplicit: Bool
    /// Whether the header tells that the wavelengths are the vacuum ones, as SDSS does in its own ways.
    public let isVacuum: Bool
    private let reference, step, pixel: Double
    private let scale: Scale

    init?(_ header: FITSHeader, axis: Int) {
        // SDSS of old, and LAMOST after it
        if axis == 1, let c0 = header.double("COEFF0"), let c1 = header.double("COEFF1"), c1 != 0 {
            (reference, step, pixel, scale) = (c0, c1, 1, .log10)
            (name, unit, isSpectral, quantity, isExplicit, isVacuum) = (nil, "Å", true, "Wavelength", true, true)
            return
        }

        let cdelt = header.double("CDELT\(axis)"), cd = header.double("CD\(axis)_\(axis)")
        guard let crval = header.double("CRVAL\(axis)"),
              let delta = [cdelt, cd].compactMap({ $0 }).first(where: { $0 != 0 }) else { return nil }

        let type = (header.string("CTYPE\(axis)") ?? "").uppercased()
        let wat = header.irafAttributes(axis).lowercased()
        var unit = header.string("CUNIT\(axis)").map(Units.wavelength)
        if unit == nil, wat.contains("units=angstrom") { unit = "Å" }

        reference = crval
        step = delta
        pixel = header.double("CRPIX\(axis)") ?? 1
        name = header.string("CTYPE\(axis)")
        self.unit = unit

        let isLog10 = header.double("DC-FLAG") == 1 || type.contains("LOG-LINEAR") || type.contains("LOG10")
            // No flag, but a step and a start that only make sense as a logarithm of Angstroms
            || ((2.9...4.8).contains(crval) && abs(delta) < 1e-3 && (unit == nil || unit == "Å"))
        if isLog10 {
            scale = .log10
        } else if type.hasSuffix("-LOG"), crval != 0 {
            scale = .naturalLog
        } else {
            scale = .linear
        }

        switch type {
        case _ where type.hasPrefix("FREQ"): quantity = "Frequency"
        case _ where type.hasPrefix("ENER"): quantity = "Energy"
        case _ where type.hasPrefix("VELO") || type.hasPrefix("VRAD") || type.hasPrefix("VOPT"): quantity = "Velocity"
        default: quantity = "Wavelength"
        }
        isVacuum = type.contains("LOG-LINEAR") || FITSFile.isVacuum(header)
        isExplicit = quantity != "Wavelength"
            || type.contains("LOG-LINEAR")
            || ["WAV", "LAMBDA", "ANGSTROM"].contains(where: type.contains)
            || unit.map(Units.isSpectral) == true
            || header.string("DC-FLAG") != nil
            || wat.contains("wavelength")
        isSpectral = isExplicit || isLog10
            // A bare linear axis starting where optical spectra do
            || ((type.isEmpty || type == "LINEAR") && crval > 900 && crval < 60_000 && abs(delta) < 100)
    }

    /// Of a two-dimensional spectrum, which is shown as an image, and whether it goes along its rows. Nil for other images.
    /// The other axis is that along the slit, if the header has more for it than numbers of pixels.
    /// - Parameter primary: The first HDU of the file, whose axis is also that of the errors or the mask next to it.
    public static func ofImage(_ hdu: FITSHDU, primary: FITSHDU?) -> (axis: SpectralAxis, isHorizontal: Bool, slit: SpectralAxis?)? {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { return nil }
        var header = hdu.header
        if (1...2).allSatisfy({ header.string("CTYPE\($0)") == nil && header.string("CRVAL\($0)") == nil }), let primary, case .image(let others, _) = primary.content,
           !primary.hasData || others.prefix(2) == axes.prefix(2) { header = primary.header }
        // Only as the header says, for a bare number not to make a spectrum of any image
        for number in 1...2 where axes[number - 1] >= 100 {
            guard let axis = SpectralAxis(header, axis: number), axis.isExplicit else { continue }
            let other = SpectralAxis(header, axis: 3 - number)
            return (axis, number == 1, ["", "LINEAR", "PIXEL"].contains(other?.name?.uppercased() ?? "") ? nil : other)
        }
        return nil
    }

    /// The unit of the values, or the likely one.
    public var unitName: String? { unit.map(Units.pretty) ?? (quantity == "Wavelength" ? Units.guess([value(pixel: 1)]) : nil) }

    /// Nil for frequencies and alike.
    public var wavelengthUnit: String? { quantity == "Wavelength" ? unitName : nil }

    public var title: String { quantity + (unitName.map { ", " + $0 } ?? "") }

    public func pixel(value: Double) -> Double {
        switch scale {
        case .linear: return pixel + (value - reference) / step
        case .log10: return pixel + (Foundation.log10(value) - reference) / step
        case .naturalLog: return pixel + log(value / reference) * reference / step
        }
    }

    /// At a position where the centre of the first pixel is 1.
    public func value(pixel position: Double) -> Double {
        let offset = (position - pixel) * step
        switch scale {
        case .linear: return reference + offset
        case .log10: return pow(10, reference + offset)
        case .naturalLog: return reference * exp(offset / reference)
        }
    }
}

/// The dispersion solutions IRAF keeps in WAT2 for spectra in the "multispec" format.
struct IRAFMultispec {
    private struct Function {
        enum Basis { case chebyshev, legendre }
        let weight, shift: Double
        let basis: Basis
        let low, high: Double
        let coefficients: [Double]

        func value(_ pixel: Double) -> Double {
            let n = (pixel - (high + low) / 2) / ((high - low) / 2)
            var previous = 1.0, current = n, sum = 0.0
            for (i, c) in coefficients.enumerated() {
                if i == 0 { sum += c; continue }
                if i == 1 { sum += c * n; continue }
                let next: Double
                switch basis {
                case .chebyshev: next = 2 * n * current - previous
                case .legendre: next = (Double(2 * i - 1) * n * current - Double(i - 1) * previous) / Double(i)
                }
                (previous, current) = (current, next)
                sum += c * next
            }
            return sum
        }
    }

    private let type: Int
    private let start, step, redshift: Double
    private let functions: [Function]
    /// False when the function is of a kind not implemented here, and a straight line replaces it.
    let isExact: Bool

    func wavelength(pixel: Double) -> Double {
        let value: Double
        if type == 2, isExact {
            value = functions.reduce(0) { $0 + $1.weight * ($1.shift + $1.value(pixel)) }
        } else {
            value = start + (pixel - 1) * step
        }
        return (type == 1 ? pow(10, value) : value) / (1 + redshift)
    }

    /// Solutions by the number of the image line, counted from 1.
    static func parse(_ text: String) -> [Int: IRAFMultispec] {
        let pattern = try! NSRegularExpression(pattern: #"spec(\d+)\s*=\s*"([^"]*)"#)
        var result: [Int: IRAFMultispec] = [:]
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let line = Int(text[Range(match.range(at: 1), in: text)!]) else { continue }
            let numbers = text[Range(match.range(at: 2), in: text)!]
                .split(separator: " ").map { Double($0.replacingOccurrences(of: "D", with: "E")) ?? .nan }
            result[line] = IRAFMultispec(numbers)
        }
        return result
    }

    // ap beam dtype w1 dw nw z aplow aphigh [functions]
    private init?(_ v: [Double]) {
        guard v.count >= 7, v[2].isFinite else { return nil }
        type = Int(v[2])
        (start, step, redshift) = (v[3], v[4], v[6].isFinite ? v[6] : 0)

        var functions: [Function] = []
        var supported = true
        var i = 9
        while type == 2, i + 6 <= v.count {
            // weight, zero point, type, order, pmin, pmax, coefficients
            guard v[i + 2] == 1 || v[i + 2] == 2, v[i + 3] >= 1, i + 6 + Int(v[i + 3]) <= v.count else {
                supported = false
                break
            }
            let order = Int(v[i + 3])
            functions.append(Function(weight: v[i], shift: v[i + 1], basis: v[i + 2] == 1 ? .chebyshev : .legendre,
                                      low: v[i + 4], high: v[i + 5],
                                      coefficients: Array(v[(i + 6)..<(i + 6 + order)])))
            i += 6 + order
        }
        self.functions = functions
        isExact = type != 2 || (supported && !functions.isEmpty)
    }
}
