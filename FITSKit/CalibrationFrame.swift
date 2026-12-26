import Foundation

/// All the pixels of a dark, a bias or a flat, shared by the images they are for.
final class CalibrationFrame: Sendable {
    let width, height: Int
    let pixels: [Float]
    let exposure: Double?
    let filter: String?

    private init(width: Int, height: Int, pixels: [Float], exposure: Double?, filter: String?) {
        (self.width, self.height, self.pixels, self.exposure, self.filter) = (width, height, pixels, exposure, filter)
    }

    private struct Key: Hashable {
        let url: URL
        let hdu, plane: Int
        let date: Date?
    }
    private final class Kept { weak var frame: CalibrationFrame? }
    /// Those in use by some image.
    private nonisolated(unsafe) static var known: [Key: Kept] = [:]
    /// Also while reading, for images side by side not to read the same.
    private static let lock = NSLock()
    private static let mostPixels = 500_000_000

    /// Finds the HDU for an image: the one with the same number, or else the same name, or else any, of a size that fits.
    /// - Parameter sizes: Those that fit.
    static func read(_ url: URL, for hdu: FITSHDU, plane: Int, sizes: [(width: Int, height: Int)]) throws -> CalibrationFrame {
        lock.lock()
        defer { lock.unlock() }
        known = known.filter { $0.value.frame != nil }
        let file = try FITSFile(url: url)
        guard case .image(let axes, _) = hdu.content else { throw FITSError("Not an image") }
        let planes = axes.dropFirst(2).reduce(1, *)
        func axesOf(_ hdu: FITSHDU) -> [Int] {
            guard case .image(let axes, _) = hdu.content else { return [] }
            return axes
        }
        let images = file.hdus.filter { axesOf($0).count >= 2 && $0.hasData }
        func fits(_ other: FITSHDU) -> Bool {
            let its = axesOf(other), count = its.dropFirst(2).reduce(1, *)
            return (count == 1 || count == planes) && sizes.contains { $0.width == its[0] && $0.height == its[1] }
        }
        let fitting = images.filter(fits)
        guard let found = fitting.first(where: { $0.index == hdu.index }) ?? fitting.first(where: { $0.name != nil && $0.name == hdu.name }) ?? fitting.first else {
            guard let first = images.first else { throw FITSError("there is no image in it") }
            let size = axesOf(first).map { String($0) }.joined(separator: " × ")
            throw FITSError("it is \(size) pixels, and the image \(axes[0]) × \(axes[1])")
        }
        let its = axesOf(found), used = its.dropFirst(2).reduce(1, *) == 1 ? 0 : plane
        guard its[0] * its[1] <= mostPixels else { throw FITSError("it is too large") }
        let date = try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        let key = Key(url: url, hdu: found.index, plane: used, date: date)
        if let frame = known[key]?.frame { return frame }
        try file.select(found)
        var pixels = [Float](repeating: .nan, count: its[0] * its[1])
        try file.readRectangle(its, plane: used, x: 0, y: 0, width: its[0], height: its[1], into: &pixels)
        let frame = CalibrationFrame(width: its[0], height: its[1], pixels: pixels, exposure: file.exposure(of: found), filter: file.filter(of: found))
        let kept = Kept()
        kept.frame = frame
        known[key] = kept
        return frame
    }

    /// Of the pixels in a part of it, some of them if there are many.
    func median(x: Range<Int>, y: Range<Int>) -> Float? {
        let step = max(1, x.count * y.count / 2_000_000) | 1
        var values: [Float] = []
        for i in stride(from: 0, to: x.count * y.count, by: step) {
            let value = pixels[(y.lowerBound + i / x.count) * width + x.lowerBound + i % x.count]
            if value.isFinite { values.append(value) }
        }
        values.sort()
        return values.isEmpty ? nil : values[values.count / 2]
    }
}

extension FITSFile {
    private func text(_ keys: [String], of hdu: FITSHDU) -> String? {
        for header in [hdu.header, hdus.first?.header].compactMap({ $0 }) { for key in keys { if let value = header.string(key) { return value } } }
        return nil
    }

    func exposure(of hdu: FITSHDU) -> Double? { text(["EXPTIME", "EXPOSURE"], of: hdu).flatMap(Double.init) }
    func filter(of hdu: FITSHDU) -> String? { text(["FILTER", "FILTNAM", "FILTER1", "BAND"], of: hdu) }
}
