import Foundation
import SEP

/// How objects are to be found in an image.
public struct Detection: Equatable, Sendable {
    /// In the deviations of the background noise.
    public var threshold = 3.0
    /// Pixels over it, together, to be an object.
    public var area = 5
    public init() {}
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

    /// The settings of SEP are for all its calls, and it takes a lot of memory.
    private static let lock = NSLock()

    /// Takes a while: not for the main thread, nor for that of the reader.
    public func detect(_ detection: Detection) throws -> DetectedObjects {
        guard pixels.contains(where: \.isFinite) else { throw FITSError("There are no pixels to find objects in") }
        Self.lock.lock()
        defer { Self.lock.unlock() }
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

        // Those it has by default are too little for large and crowded images
        sep_set_extract_pixstack(max(300_000, pixels.count / 5))
        sep_set_sub_object_limit(8192)
        // Of Source Extractor
        let filter: [Float] = [1, 2, 1, 2, 4, 2, 1, 2, 1]
        var found: UnsafeMutablePointer<sep_catalog>?
        defer { if let found { sep_catalog_free(found) } }
        let status = pixels.withUnsafeBytes { data in
            noise.withUnsafeBytes { noise in
                var image = sep_image()
                (image.data, image.dtype, image.w, image.h) = (data.baseAddress, SEP_TFLOAT, Int64(width), Int64(height))
                (image.noise, image.ndtype, image.noise_type) = (noise.baseAddress, SEP_TFLOAT, Int16(SEP_NOISE_STDDEV))
                return sep_extract_with_pixels(&image, Float(detection.threshold), SEP_THRESH_REL, Int32(clamping: max(detection.area, 1)), filter, 3, 3, SEP_FILTER_CONV,
                                               32, 0.005, 0, SEP_DEBLEND_THRESH, 1, 1, 0, &found)
            }
        }
        try check(status)
        guard let all = found?.pointee else { return DetectedObjects(objects: []) }
        let objects = (0..<Int(all.nobj)).map { i in
            // FITS has the centre of the first pixel at 1
            let at = (x: all.x[i] + Double(x) + 1, y: all.y[i] + Double(y) + 1), flux = Double(all.flux[i]), count = Int(all.npix[i])
            let peak = min(max(Int(all.ypeak[i]), 0), height - 1) * width + min(max(Int(all.xpeak[i]), 0), width - 1)
            return DetectedObjects.Object(x: at.x, y: at.y, sky: sky?.position(x: at.x, y: at.y), flux: flux, signal: flux / (Double(noise[peak]) * Double(count).squareRoot()),
                                          peak: Double(all.peak[i]), fwhm: Double(all.fwhm[i]), a: Double(all.a[i]), b: Double(all.b[i]), theta: Double(all.theta[i]) * 180 / .pi,
                                          count: count, flags: Int(all.flag[i]))
        }
        return DetectedObjects(objects: objects.sorted { $0.flux > $1.flux })
    }
}

public struct DetectedObjects: Sendable {
    struct Object {
        let x, y: Double
        let sky: (longitude: Double, latitude: Double)?
        let flux, signal, peak, fwhm, a, b, theta: Double
        let count, flags: Int
    }
    /// The brightest ones first.
    let objects: [Object]
    public var count: Int { objects.count }

    /// As a table, for them to be used as any other. A new one each time, a file being for one thread.
    public func table(name: String) throws -> FITSFile {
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
        var columns = [column("X", "pix", "Centre, the first pixel being 1", isShort: false, \.x), column("Y", "pix", "Centre, the first pixel being 1", isShort: false, \.y)]
        if objects.contains(where: { $0.sky != nil }) {
            columns.append(column("RA", "deg", "Of the system of the image", isShort: false) { $0.sky?.longitude ?? .nan })
            columns.append(column("DEC", "deg", "Of the system of the image", isShort: false) { $0.sky?.latitude ?? .nan })
        }
        columns += [
            column("FLUX", nil, "Sum of the pixels over the threshold, without the background", \.flux),
            column("MAG", "mag", "-2.5 log10 of FLUX") { $0.flux > 0 ? -2.5 * log10($0.flux) : .nan },
            column("SNR", nil, "FLUX over the noise of the background in as many pixels", \.signal),
            column("PEAK", nil, "The brightest pixel, without the background", \.peak),
            column("FWHM", "pix", "Of a Gaussian core", \.fwhm),
            column("A", "pix", "Deviation along the major axis", \.a),
            column("B", "pix", "Deviation along the minor axis", \.b),
            column("THETA", "deg", "Of the major axis, from X to Y", \.theta),
            column("NPIX", "Pixels over the threshold", \.count),
            column("FLAGS", "1: separated from another, 2: at the edge, 8: along a line", \.flags),
        ]
        return try FITSFile(tables: [NewTable(name: "OBJECTS", columns: columns)], name: name)
    }
}

extension FITSFile {
    private static let mostPixels = 400_000_000

    /// Pixels after the corrections, but not smoothed: the noise of the neighbours is then the same, and would be taken for objects. Without the overscan.
    public func detectionArea(of hdu: FITSHDU, plane: Int, corrected correction: ImageCorrection?, cell: Int) throws -> DetectionArea {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { throw FITSError("Not an image") }
        var x = correction?.x ?? 0..<axes[0], y = correction?.y ?? 0..<axes[1]
        if let section = DataSection(hdu.header, axes: axes), section.x.overlaps(x), section.y.overlaps(y) { (x, y) = (section.x.clamped(to: x), section.y.clamped(to: y)) }
        guard x.count * y.count <= Self.mostPixels else { throw FITSError("The image is too large to find objects in: crop it first") }
        var plain = correction
        plain?.smoothing = .none
        try select(hdu)
        var pixels = [Float](repeating: .nan, count: x.count * y.count)
        try readRectangle(axes, plane: plane, x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count, into: &pixels, corrected: plain)
        // Those of catalogues are taken to be J2000
        let sky = SkyCoordinates(hdu.header).flatMap { $0.equatorial && !$0.isB1950 ? $0 : nil }
        return DetectionArea(x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count, pixels: pixels, cell: cell, sky: sky)
    }
}
