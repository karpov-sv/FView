import Foundation
import SEP

/// How objects are to be found in an image, and measured.
public struct Detection: Equatable, Sendable {
    /// In the deviations of the background noise.
    public var threshold = 3.0
    /// Pixels over it, together, to be an object.
    public var area = 5
    /// Of the circles to sum the pixels in, in the widths of a typical object or in pixels.
    public var radius = 1.5
    public var isRadiusInWidths = true
    /// Electrons in a unit of the values, for the errors to have the noise of the objects too. 0 if it is not known, and nil to take it from the header.
    public var gain: Double?
    public init() {}

    /// As the header tells it, and 0 if it does not.
    public static func gain(_ header: FITSHeader, primary: FITSHeader?) -> Double {
        let unit = (header.string("BUNIT") ?? "").lowercased()
        // The number of them in a second would need the time as well
        if unit.contains("/") || unit.contains("s-1") { return 0 }
        if unit.hasPrefix("electron") || unit == "e-" || unit == "e" { return 1 }
        for header in [header, primary].compactMap({ $0 }) {
            if let gain = header.double("EGAIN"), gain > 0, gain.isFinite { return gain }
            // For some cameras it is a number of their setting, usually a large one
            if let gain = header.double("GAIN"), gain > 0, gain <= 20 { return gain }
        }
        return 0
    }
}

/// Pixels of a plane to find objects in.
public struct DetectionArea: Sendable {
    /// The first of them, from 0.
    let x, y: Int
    let width, height: Int
    let pixels: [Float]
    /// Side of the cells to find the background and its noise in.
    let cell: Int
    /// Of the whole image.
    let sky: SkyCoordinates?
    /// As the header tells it.
    let gain: Double
    /// The level that pixels are saturated at, if the header tells it.
    let saturation: Double?

    static func saturation(_ header: FITSHeader, primary: FITSHeader?) -> Double? {
        [header, primary].lazy.compactMap { $0 }.flatMap { header in ["SATURATE", "SATLEVEL"].lazy.compactMap { header.double($0) } }.first { $0 > 0 && $0.isFinite }
    }

    /// The settings of SEP are for all its calls, and it takes a lot of memory.
    private static let lock = NSLock()

    /// Takes a while: not for the main thread, nor for that of the reader.
    public func detect(_ detection: Detection) throws -> DetectedObjects {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let (pixels, noise) = try subtracted()
        let catalogue = try extract(detection, pixels, noise)
        defer { sep_catalog_free(catalogue) }
        let all: sep_catalog = catalogue.pointee
        if all.nobj <= 0 { return DetectedObjects(objects: [], width: .nan, radius: .nan) }
        let typical = Self.typicalWidth(all)
        var radius = detection.radius
        if detection.isRadiusInWidths { radius *= typical.isFinite ? typical : 3 }
        var objects = measure(all, pixels, noise, radius: radius, gain: detection.gain ?? gain)
        objects.sort { $0.circle.flux > $1.circle.flux }
        return DetectedObjects(objects: objects, width: typical, radius: radius)
    }

    /// What there is besides the light of the objects known.
    /// - Parameters:
    ///   - pixels: Without the background, but with that light.
    ///   - limits: The deviations to compare what is left with.
    func detect(_ detection: Detection, in rest: [Float], limits: [Float], pixels: [Float], noise: [Float], radius: Double) throws -> [DetectedObjects.Object] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let catalogue = try extract(detection, rest, limits)
        defer { sep_catalog_free(catalogue) }
        let all: sep_catalog = catalogue.pointee
        if all.nobj <= 0 { return [] }
        return measure(all, rest, noise, circles: pixels, radius: radius, gain: detection.gain ?? gain).sorted { $0.flux > $1.flux }
    }

    /// The pixels without the background, and the deviations of its noise.
    func withoutBackground() throws -> (pixels: [Float], noise: [Float]) {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return try subtracted()
    }

    private func subtracted() throws -> (pixels: [Float], noise: [Float]) {
        guard pixels.contains(where: \.isFinite) else { throw FITSError("There are no pixels to find objects in") }
        func check(_ status: Int32) throws { if status != 0 { throw FITSError("Cannot find objects: " + cString(61) { sep_get_errmsg(status, $0) }) } }

        var pixels = pixels, noise = [Float](repeating: 0, count: pixels.count)
        try pixels.withUnsafeMutableBytes { data in
            var image = sep_image()
            (image.data, image.dtype, image.w, image.h) = (UnsafeRawPointer(data.baseAddress), SEP_TFLOAT, Int64(width), Int64(height))
            // Twice, as a slope inside of a cell counts as noise until it is subtracted
            var level: Float = 0
            for isLast in [false, true] {
                var found: UnsafeMutablePointer<sep_bkg>?
                defer { if let found { sep_bkg_free(found) } }
                try check(sep_background(&image, Int64(cell), Int64(cell), 3, 3, 0, &found))
                guard let found else { throw FITSError("Cannot find the background") }
                try check(sep_bkg_subarray(found, data.baseAddress, SEP_TFLOAT))
                guard isLast else {
                    level = abs(found.pointee.global)
                    continue
                }
                try check(sep_bkg_rmsarray(found, &noise, SEP_TFLOAT))
                // Where there is none, as in the parts filled with zeros, it is as elsewhere. Rounding errors are none too
                let least = 1e-6 * level, usual = found.pointee.globalrms
                guard noise.contains(where: { $0 > least }) else { throw FITSError("The image has no noise to compare objects with") }
                for i in noise.indices where !(noise[i] > least) { noise[i] = usual }
            }
        }

        return (pixels, noise)
    }

    /// To be freed after.
    private func extract(_ detection: Detection, _ pixels: [Float], _ noise: [Float]) throws -> UnsafeMutablePointer<sep_catalog> {
        // Those it has by default are too little for large and crowded images
        sep_set_extract_pixstack(max(300_000, pixels.count / 5))
        sep_set_sub_object_limit(8192)
        // Of Source Extractor
        let filter: [Float] = [1, 2, 1, 2, 4, 2, 1, 2, 1]
        var catalogue: UnsafeMutablePointer<sep_catalog>?
        let status = pixels.withUnsafeBytes { data in
            noise.withUnsafeBytes { noise in
                var image = sep_image()
                (image.data, image.dtype, image.w, image.h) = (data.baseAddress, SEP_TFLOAT, Int64(width), Int64(height))
                (image.noise, image.ndtype, image.noise_type) = (noise.baseAddress, SEP_TFLOAT, Int16(SEP_NOISE_STDDEV))
                return sep_extract_with_pixels(&image, Float(detection.threshold), SEP_THRESH_REL, Int32(clamping: max(detection.area, 1)), filter, 3, 3, SEP_FILTER_CONV,
                                               32, 0.005, 0, SEP_DEBLEND_THRESH, 1, 1, 1, &catalogue)
            }
        }
        guard status == 0, let catalogue else {
            sep_catalog_free(catalogue)
            throw FITSError("Cannot find objects: " + cString(61) { sep_get_errmsg(status, $0) })
        }
        return catalogue
    }

    /// The median one of the good objects, if there are enough of them.
    private static func typicalWidth(_ all: sep_catalog) -> Double {
        var widths: [Float] = [], good: [Float] = []
        for i in 0..<Int(all.nobj) {
            let width: Float = all.fwhm[i]
            guard width.isFinite, width > 0 else { continue }
            widths.append(width)
            if all.flag[i] == 0, all.cpeak[i] > 3 * all.thresh[i] { good.append(width) }
        }
        if good.count >= 5 { widths = good }
        widths.sort()
        return widths.isEmpty ? .nan : Double(widths[widths.count / 2])
    }

    /// - Parameters:
    ///   - pixels: Without the background.
    ///   - circles: Those to measure the circles in, if they are other ones.
    private func measure(_ all: sep_catalog, _ pixels: [Float], _ noise: [Float], circles: [Float]? = nil, radius: Double, gain: Double) -> [DetectedObjects.Object] {
        // Which object each pixel is of, from 1
        var owners = [Int32](repeating: 0, count: pixels.count)
        for i in 0..<Int(all.nobj) { for k in 0..<Int(all.npix[i]) { if let pixel = all.pix[i]?[k] { owners[Int(pixel)] = Int32(i + 1) } } }
        let undefined = pixels.map { $0.isFinite ? UInt8(0) : 1 }
        return pixels.withUnsafeBytes { data in
            noise.withUnsafeBytes { noise in
                undefined.withUnsafeBytes { undefined in
                    owners.withUnsafeBytes { owners in
                        var image = sep_image()
                        (image.data, image.dtype, image.w, image.h, image.gain) = (data.baseAddress, SEP_TFLOAT, Int64(width), Int64(height), gain)
                        (image.noise, image.ndtype, image.noise_type) = (noise.baseAddress, SEP_TFLOAT, Int16(SEP_NOISE_STDDEV))
                        (image.mask, image.mdtype) = (undefined.baseAddress, SEP_TBYTE)
                        // Pixels of the others are left out of the ellipses, which are large, but not of the circles
                        var separated = image
                        (separated.segmap, separated.sdtype) = (owners.baseAddress, SEP_TINT)
                        return (circles ?? pixels).withUnsafeBytes { circles in
                            image.data = circles.baseAddress
                            return (0..<Int(all.nobj)).map { measure(all, $0, &image, &separated, radius: radius) }
                        }
                    }
                }
            }
        }
    }

    private func measure(_ all: sep_catalog, _ i: Int, _ image: inout sep_image, _ separated: inout sep_image, radius: Double) -> DetectedObjects.Object {
        let x = all.x[i], y = all.y[i], a = Double(all.a[i]), b = Double(all.b[i]), theta = Double(all.theta[i]), id = Int32(i + 1)
        var flags = Int(all.flag[i])
        func sum(_ body: (UnsafeMutablePointer<Double>, UnsafeMutablePointer<Double>, UnsafeMutablePointer<Double>, UnsafeMutablePointer<Int16>) -> Int32) -> DetectedObjects.Flux {
            var flux = 0.0, error = 0.0, area = 0.0, flag: Int16 = 0
            let status = body(&flux, &error, &area, &flag)
            flags |= Int(flag)
            // One that cannot be measured is no reason to lose the others
            return status == 0 && area > 0 ? DetectedObjects.Flux(flux: flux, error: error) : DetectedObjects.Flux(flux: .nan, error: .nan)
        }
        // Pixels left out are not made up for by the mean of the others, as they are mostly at the edge
        let how = Int16(SEP_MASK_IGNORE)
        let circle = sum { sep_sum_circle(&image, x, y, radius, 0, 0, how, $0, $1, $2, $3) }

        // As MAG_AUTO of Source Extractor, with its usual parameters
        var kron = 0.0, flag: Int16 = 0
        let status = sep_kron_radius(&separated, x, y, Double(all.cxx[i]), Double(all.cyy[i]), Double(all.cxy[i]), 6, id, &kron, &flag)
        if status != 0 || !kron.isFinite { kron = 0 }
        // Not too small, for objects of a few pixels to have their light in it too
        let whole = sum { sep_sum_ellipse(&separated, x, y, a, b, theta, max(2.5 * kron, 3.5), id, 0, how, $0, $1, $2, $3) }
        // FITS has the centre of the first pixel at 1
        let at = (x: x + Double(self.x) + 1, y: y + Double(self.y) + 1)
        return DetectedObjects.Object(x: at.x, y: at.y, sky: sky?.position(x: at.x, y: at.y), circle: circle, whole: whole, flux: Double(all.flux[i]), peak: Double(all.peak[i]),
                                      fwhm: Double(all.fwhm[i]), a: a, b: b, theta: theta * 180 / .pi, kron: kron, count: Int(all.npix[i]), flags: flags)
    }
}

public struct DetectedObjects: Sendable {
    struct Object {
        let x, y: Double
        let sky: (longitude: Double, latitude: Double)?
        /// In a circle, the same for all, and in an ellipse as large as to have almost all the light.
        let circle, whole: Flux
        /// Of the pixels over the threshold.
        let flux: Double
        let peak, fwhm, a, b, theta, kron: Double
        let count, flags: Int
        /// Once the PSF of the image is known.
        var psf: PSFLight?
        /// 1 for those found at first, and then of the search in what is left without the others.
        var pass = 1
    }
    struct Flux {
        let flux, error: Double
        var magnitude: Double { flux > 0 ? -2.5 * log10(flux) : .nan }
        var magnitudeError: Double { flux > 0 ? 2.5 / log(10) * error / flux : .nan }
    }
    /// The brightest ones first.
    var objects: [Object]
    /// Typical FWHM, and the radius of the circles, in pixels.
    public let width, radius: Double
    public var count: Int { objects.count }

    /// As a table, for them to be used as any other. A new one each time, a file being for one thread.
    /// - Parameter calibration: To have the magnitudes in the system of the catalogue too.
    public func table(name: String, calibration: Calibration? = nil) throws -> FITSFile {
        func column(_ name: String, _ unit: String? = nil, _ comment: String, isShort: Bool = true, _ value: (Object) -> Double) -> NewColumn {
            let column = NewColumn(name: name, unit: unit, comment: comment, kind: isShort ? .float : .real)
            for object in objects { column.append(value(object)) }
            return column
        }
        func column(_ name: String, _ comment: String, _ value: (Object) -> Int) -> NewColumn {
            let column = NewColumn(name: name, comment: comment, kind: .integer)
            for object in objects { column.append(Int64(value(object))) }
            return column
        }
        let circle = String(format: "%.3g", radius)
        var columns = [column("X", "pix", "Centre, the first pixel being 1", isShort: false, \.x), column("Y", "pix", "Centre, the first pixel being 1", isShort: false, \.y)]
        if objects.contains(where: { $0.sky != nil }) {
            columns.append(column("RA", "deg", "Of the system of the image", isShort: false) { $0.sky?.longitude ?? .nan })
            columns.append(column("DEC", "deg", "Of the system of the image", isShort: false) { $0.sky?.latitude ?? .nan })
        }
        columns += [
            column("FLUX_APER", nil, "In a circle with the radius of \(circle) pixels", \.circle.flux),
            column("FLUXERR_APER", nil, "Error of FLUX_APER", \.circle.error),
            column("MAG_APER", "mag", "-2.5 log10 of FLUX_APER", \.circle.magnitude),
            column("MAGERR_APER", "mag", "Error of MAG_APER", \.circle.magnitudeError),
        ]
        if hasPSF {
            columns += [
                column("X_PSF", "pix", "Centre by the PSF, the first pixel being 1", isShort: false) { $0.psf?.x ?? .nan },
                column("Y_PSF", "pix", "Centre by the PSF, the first pixel being 1", isShort: false) { $0.psf?.y ?? .nan },
            ]
            if objects.contains(where: { $0.psf?.sky != nil }) {
                columns.append(column("RA_PSF", "deg", "Of X_PSF and Y_PSF, of the system of the image", isShort: false) { $0.psf?.sky?.longitude ?? .nan })
                columns.append(column("DEC_PSF", "deg", "Of X_PSF and Y_PSF, of the system of the image", isShort: false) { $0.psf?.sky?.latitude ?? .nan })
            }
            columns += [
                column("XERR_PSF", "pix", "Error of X_PSF") { $0.psf?.xError ?? .nan },
                column("YERR_PSF", "pix", "Error of Y_PSF") { $0.psf?.yError ?? .nan },
                column("FLUX_PSF", nil, "By the PSF, together with the objects around") { $0.light(by: .psf).flux },
                column("FLUXERR_PSF", nil, "Error of FLUX_PSF") { $0.light(by: .psf).error },
                column("MAG_PSF", "mag", "-2.5 log10 of FLUX_PSF") { $0.light(by: .psf).magnitude },
                column("MAGERR_PSF", "mag", "Error of MAG_PSF") { $0.light(by: .psf).magnitudeError },
                column("CHI2_PSF", nil, "Of the fit by the PSF, for a degree of freedom") { $0.psf?.chi2 ?? .nan },
                column("FLAGS_PSF", "1: moved by more than a pixel, 16 and 32: pixels missing") { $0.psf?.flags ?? 0 },
            ]
        }
        if let calibration {
            let name = calibration.photometry == .psf ? "MAG_PSF" : "MAG_APER"
            func light(_ object: Object) -> Flux { object.light(by: calibration.photometry) }
            func zero(_ object: Object) -> (value: Double, error: Double) { calibration.zeroPoint(x: object.x, y: object.y, magnitude: light(object).magnitude) }
            columns.append(column("MAG_CAL", "mag", calibration.colourTerm == nil ? "\(name) with the zero point" : "\(name) with the zero point, and no colour term") { light($0).magnitude + zero($0).value })
            columns.append(column("MAGERR_CAL", "mag", "Error of MAG_CAL") { hypot(light($0).magnitudeError, zero($0).error) })
        }
        columns += [
            column("SNR", nil, "FLUX_APER over its error") { $0.circle.flux / $0.circle.error },
            column("FLUX_AUTO", nil, "In an ellipse of 2.5 Kron radii, or of 3.5 A and B at least", \.whole.flux),
            column("FLUXERR_AUTO", nil, "Error of FLUX_AUTO", \.whole.error),
            column("MAG_AUTO", "mag", "-2.5 log10 of FLUX_AUTO", \.whole.magnitude),
            column("MAGERR_AUTO", "mag", "Error of MAG_AUTO", \.whole.magnitudeError),
            column("FLUX_ISO", nil, "Sum of the pixels over the threshold", \.flux),
            column("PEAK", nil, "The brightest pixel, without the background", \.peak),
            column("FWHM", "pix", "Of a Gaussian core", \.fwhm),
            column("A", "pix", "Deviation along the major axis", \.a),
            column("B", "pix", "Deviation along the minor axis", \.b),
            column("THETA", "deg", "Of the major axis, from X to Y", \.theta),
            column("KRON_RADIUS", nil, "In the units of A and B", \.kron),
            column("NPIX", "Pixels over the threshold", \.count),
            column("FLAGS", "1: blend, 2: at the edge, 8: a line, 16 and 32: apertures not whole", \.flags),
        ]
        if addedCount > 0 { columns.append(column("PASS", "1: found at first, more: without the light of those found before", \.pass)) }
        return try FITSFile(tables: [NewTable(name: "OBJECTS", columns: columns)], name: name)
    }
}

extension FITSFile {
    static let mostPixels = 400_000_000

    func detectionRange(of hdu: FITSHDU, _ axes: [Int], corrected correction: ImageCorrection?) -> (x: Range<Int>, y: Range<Int>) {
        let x = correction?.x ?? 0..<axes[0], y = correction?.y ?? 0..<axes[1]
        guard let section = DataSection(hdu.header, axes: axes), section.x.overlaps(x), section.y.overlaps(y) else { return (x, y) }
        return (section.x.clamped(to: x), section.y.clamped(to: y))
    }

    /// Pixels after the corrections, but not smoothed: the noise of the neighbours is then the same, and would be taken for objects. Without the overscan.
    public func detectionArea(of hdu: FITSHDU, plane: Int, corrected correction: ImageCorrection?, cell: Int) throws -> DetectionArea {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { throw FITSError("Not an image") }
        let (x, y) = detectionRange(of: hdu, axes, corrected: correction)
        guard x.count * y.count <= Self.mostPixels else { throw FITSError("The image is too large to find objects in: crop it first") }
        let plain = correction?.plain
        try select(hdu)
        var pixels = [Float](repeating: .nan, count: x.count * y.count)
        try readRectangle(axes, plane: plane, x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count, into: &pixels, corrected: plain)
        // Those of catalogues are taken to be J2000
        let sky = SkyCoordinates(hdu.header).flatMap { $0.equatorial && !$0.isB1950 ? $0 : nil }
        return DetectionArea(x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count, pixels: pixels, cell: cell, sky: sky,
                             gain: Detection.gain(hdu.header, primary: hdus.first?.header), saturation: DetectionArea.saturation(hdu.header, primary: hdus.first?.header))
    }
}
