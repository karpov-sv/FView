/// Colours for values from 0 to 1, given by a few stops to interpolate between.
enum Colormap: String, CaseIterable {
    case grey, heat, viridis, inferno

    private var stops: [UInt32] {
        switch self {
        case .grey: return [0x000000, 0xffffff]
        case .heat: return [0x000000, 0xff0000, 0xffff00, 0xffffff]
        case .viridis: return [0x440154, 0x472d7b, 0x3b528b, 0x2c728e, 0x21918c, 0x28ae80, 0x5ec962, 0xaddc30, 0xfde725]
        case .inferno: return [0x000004, 0x210c4a, 0x57106e, 0x8a226a, 0xbc3754, 0xe45a31, 0xf98e09, 0xf9cb35, 0xfcffa4]
        }
    }

    /// RGBA bytes of 256 colours.
    var table: [UInt8] {
        let stops = stops
        return (0..<256).flatMap { i -> [UInt8] in
            let position = Double(i) / 255 * Double(stops.count - 1)
            let k = min(Int(position), stops.count - 2), t = position - Double(k)
            let channels = [16, 8, 0].map { shift -> UInt8 in
                let a = Double(stops[k] >> UInt32(shift) & 255), b = Double(stops[k + 1] >> UInt32(shift) & 255)
                return UInt8((a + (b - a) * t).rounded())
            }
            return channels + [255]
        }
    }
}
