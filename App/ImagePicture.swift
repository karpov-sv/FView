import AppKit
import FITSKit
import ImageIO
import UniformTypeIdentifiers

/// Pictures of images, to be saved.
enum ImagePicture {
    /// The largest texture that all the GPUs have, and what still fits into the memory together with everything else.
    private static let mostSide = 16_384, mostPixels = 100_000_000
    /// Pixels of the image read at a time.
    private static let pixelsRead = 16_000_000

    /// How many pixels the picture of a whole image has, and how many of the image go into one of them.
    static func size(width: Int, height: Int) -> (width: Int, height: Int, binning: Int) {
        var binning = 1
        func reduced(_ length: Int) -> Int { (length + binning - 1) / binning }
        while max(reduced(width), reduced(height)) > mostSide || reduced(width) * reduced(height) > mostPixels { binning += 1 }
        return (reduced(width), reduced(height), binning)
    }

    /// The whole plane as it is shown now, without the marks. Undefined pixels are transparent.
    ///
    /// - Parameter images: The only one, or those for the primary colours, all with the same pixels.
    /// - Parameter joint: The stretch of those together, if any.
    @MainActor
    static func whole(_ images: [(channel: Int?, model: ImageModel)], joint: DisplayStretch? = nil) async throws -> CGImage {
        guard let renderer = ImageRenderer.shared, let model = images.first?.model else { throw CocoaError(.fileWriteUnknown) }
        let (width, height, binning) = size(width: model.width, height: model.height)
        let shown = images.map { (channel: $0.channel, model: $0.model, plane: $0.model.plane, correction: $0.model.correction, cuts: $0.model.cuts, display: $0.model.display) }
        let rows = min(height, 256, max(1, pixelsRead / (model.width * binning)))
        // Written as the parts come, from the bottom, which is the end of it
        let data = NSMutableData(length: width * height * 4)!
        // Pixels as they are in the file, whatever the view
        guard let mesh = renderer.mesh(.plain(nil, width: 1, height: 1), CGRect(x: 0, y: 0, width: 1, height: 1)) else { throw CocoaError(.fileWriteUnknown) }
        for first in stride(from: 0, to: height, by: rows) {
            let count = min(rows, height - first)
            var layers: [ImageRenderer.Layer] = []
            for image in shown {
                let pixels = try await image.model.reader.read { [hdu = image.model.hdu, plane = image.plane, correction = image.correction] in
                    try $0.readTile(hdu, plane: plane, x: 0, y: first * binning, width: width, height: count, binning: binning, pixelBudget: .max, corrected: correction)
                }
                guard let texture = renderer.texture(pixels, width: width, height: count) else { throw CocoaError(.fileWriteUnknown) }
                let quad = ImageRenderer.Quad(texture: texture, mesh: mesh, origin: [-1, -1], scale: [2, 2], span: [Float(width), Float(count)], footprint: 1)
                layers.append(.init(quads: [quad], cuts: image.cuts, display: image.display, channel: image.channel))
            }
            guard renderer.draw(layers, joint: joint, backdrop: .none, width: width, height: count,
                                into: data.mutableBytes + (height - first - count) * width * 4) else { throw CocoaError(.fileWriteUnknown) }
        }
        guard let image = image(data, width: width, height: height) else { throw CocoaError(.fileWriteUnknown) }
        return image
    }

    /// Of what the renderer has made.
    static func image(_ data: NSData, width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: data), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let format = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space, bitmapInfo: format,
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    static func write(_ image: CGImage, to url: URL) throws {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: url, options: .atomic)
    }
}
