import Foundation
import SEP

/// What the light of a star is measured by. A zero point is for one of them only.
public enum Photometry: String, CaseIterable, Sendable {
    /// Circles of the same size.
    case aperture
    case psf
}

/// A star as fitted by the PSF, together with those that it overlaps.
struct PSFLight: Sendable {
    /// One that went further than this from where it was found, in pixels, has the flag.
    static let farthest = 1.0, moved = 1
    /// Of the objects, for being too close to others, and what to put the flags here above those by.
    static let blended = Int(SEP_OBJ_MERGED), shift = 1 << 16
    let light: DetectedObjects.Flux
    /// The first pixel being 1.
    let x, y, xError, yError: Double
    /// For a degree of freedom.
    let chi2: Double
    let flags: Int
}

extension PSF {
    /// - Parameter origin: Position of the first pixel of the array to be measured, from 0.
    func withSEP<Result>(origin: (x: Double, y: Double), _ body: (UnsafeMutablePointer<sep_psf>) throws -> Result) throws -> Result {
        var made: UnsafeMutablePointer<sep_psf>?
        let status = sep_psf_create(&made, planes.map(Float.init), Int32(nodes), Int32(nodes), Int32(Self.count(degree: degree)), Int32(degree),
                                    middle.x - 1 - origin.x, middle.y - 1 - origin.y, half.x, half.y, Float(sampling), shape(x: middle.x, y: middle.y).fwhm)
        guard status == 0, let made else { throw FITSError("Cannot use the PSF") }
        defer { sep_psf_free(made) }
        // The nodes have what whole pixels get there
        made.pointee.sampled = 1
        return try body(made)
    }
}

extension DetectionArea {
    /// The objects found here with their light by the PSF too, those that overlap being fitted together. Takes a while.
    public func measured(_ found: DetectedObjects, by psf: PSF, gain: Double? = nil) throws -> DetectedObjects {
        let (pixels, noise) = try withoutBackground(), undefined = pixels.map { $0.isFinite ? UInt8(0) : 1 }, count = found.objects.count
        try Task.checkCancellation()
        let x = found.objects.map { $0.x - 1 - Double(self.x) }, y = found.objects.map { $0.y - 1 - Double(self.y) }
        func values() -> [Double] { [Double](repeating: .nan, count: count) }
        var flux = values(), error = values(), xs = values(), ys = values(), xErrors = values(), yErrors = values(), chi2 = values()
        var steps = [Int32](repeating: 0, count: count), flags = [Int16](repeating: 0, count: count)
        let status = try psf.withSEP(origin: (Double(self.x), Double(self.y))) { psf in
            pixels.withUnsafeBytes { pixels in noise.withUnsafeBytes { noise in undefined.withUnsafeBytes { undefined in
                var image = sep_image()
                (image.data, image.dtype, image.w, image.h, image.gain) = (pixels.baseAddress, SEP_TFLOAT, Int64(width), Int64(height), gain ?? self.gain)
                (image.noise, image.ndtype, image.noise_type) = (noise.baseAddress, SEP_TFLOAT, Int16(SEP_NOISE_STDDEV))
                (image.mask, image.mdtype) = (undefined.baseAddress, SEP_TBYTE)
                return sep_psf_fit_multi(&image, psf, x, y, Int64(count), nil, 2, 0, 20, 1, &flux, &error, &xs, &ys, &xErrors, &yErrors, &steps, &chi2, &flags)
            } } }
        }
        guard status == 0 else { throw FITSError("Cannot fit the objects by the PSF: " + cString(61) { sep_get_errmsg(status, $0) }) }
        var result = found
        for i in 0..<count {
            let isKnown = flux[i].isFinite && error[i].isFinite && error[i] > 0
            result.objects[i].psf = PSFLight(light: .init(flux: isKnown ? flux[i] : .nan, error: isKnown ? error[i] : .nan), x: xs[i] + Double(self.x) + 1, y: ys[i] + Double(self.y) + 1,
                                             xError: xErrors[i], yError: yErrors[i], chi2: chi2[i],
                                             flags: Int(flags[i]) | (hypot(xs[i] - x[i], ys[i] - y[i]) > PSFLight.farthest ? PSFLight.moved : 0))
        }
        return result
    }
}

extension DetectedObjects {
    public var hasPSF: Bool { objects.contains { $0.psf != nil } }

    public var withoutPSF: DetectedObjects {
        var result = self
        for i in objects.indices { result.objects[i].psf = nil }
        return result
    }

    /// The light by the PSF of the object found at a point of the image, from 0 at its corner. Nil if there is none there.
    public func light(at point: CGPoint) -> (flux: Double, error: Double)? {
        let nearest = objects.lazy.compactMap(\.psf).filter { $0.light.flux.isFinite }.map { (hypot($0.x - 0.5 - point.x, $0.y - 0.5 - point.y), $0.light) }.min { $0.0 < $1.0 }
        return nearest.flatMap { $0.0 < width / 2 ? ($0.1.flux, $0.1.error) : nil }
    }
}

extension DetectedObjects.Object {
    func light(by photometry: Photometry) -> DetectedObjects.Flux { photometry == .aperture ? circle : psf?.light ?? .init(flux: .nan, error: .nan) }

    /// Those of the apertures say nothing of the fit by the PSF.
    func flags(by photometry: Photometry) -> Int { photometry == .aperture ? flags : flags & ~(Int(SEP_APER_TRUNC) | Int(SEP_APER_HASMASKED) | PSFLight.blended) | (psf?.flags ?? 0) * PSFLight.shift }
}

extension FITSFile {
    /// The light of a star that may be at a point of the image, by the PSF there, as if it was alone. Nil if pixels are missing.
    public func readLight(_ hdu: FITSHDU, plane: Int, at point: CGPoint, by psf: PSF, gain: Double?, corrected correction: ImageCorrection? = nil) throws -> (flux: Double, error: Double)? {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { throw FITSError("Not an image") }
        let shape = psf.shape(x: point.x + 0.5, y: point.y + 0.5), radius = max(1.5 * shape.fwhm, 2), half = max(AperturePhotometry.outer * radius, Double(psf.nodes) * psf.sampling / 2) + 2
        guard half.isFinite else { return nil }
        let x = Double(point.x), y = Double(point.y), left = max(0, Int(x - half)), right = min(axes[0], Int(x + half) + 1), bottom = max(0, Int(y - half)), top = min(axes[1], Int(y + half) + 1)
        guard left < right, bottom < top else { return nil }
        var plain = correction
        plain?.smoothing = .none
        var pixels = [Double](repeating: .nan, count: (right - left) * (top - bottom))
        try select(hdu)
        try readRectangle(axes, plane: plane, x: left, y: bottom, width: right - left, height: top - bottom, into: &pixels, corrected: plain)
        let box = PixelBox(x: left, y: bottom, width: right - left, height: top - bottom, values: pixels)
        guard let (level, scatter, _) = AperturePhotometry.ring(box, around: point, radius: radius) else { return nil }
        let light = psf.light(x: point.x + 0.5, y: point.y + 0.5)
        var product = 0.0, square = 0.0, isWhole = true
        box.forEach(within: 2 * shape.fwhm, of: point) { pixel, _, value in
            let part = light(Double(pixel.x) - x, Double(pixel.y) - y)
            if !value.isFinite { isWhole = false }
            product += part * (value - level)
            square += part * part
        }
        guard isWhole, square > 0 else { return nil }
        let flux = product / square, own = gain.map { $0 > 0 ? max(flux, 0) / $0 : 0 } ?? 0
        return (flux, (scatter * scatter / square + own).squareRoot())
    }
}
