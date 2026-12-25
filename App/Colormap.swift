/// Colours for values from 0 to 1, given by a few stops to interpolate between. Most are those of matplotlib.
enum Colormap: String, CaseIterable {
    case grey, heat, viridis, inferno, magma, plasma, cividis, cool, blues, coolwarm

    private var stops: [UInt32] {
        switch self {
        case .grey: return [0x000000, 0xffffff]
        case .heat: return [0x000000, 0xff0000, 0xffff00, 0xffffff]
        case .viridis: return [0x440154, 0x472d7b, 0x3b528b, 0x2c728e, 0x21918c, 0x28ae80, 0x5ec962, 0xaddc30, 0xfde725]
        case .inferno: return [0x000004, 0x210c4a, 0x57106e, 0x8a226a, 0xbc3754, 0xe45a31, 0xf98e09, 0xf9cb35, 0xfcffa4]
        case .magma: return [0x000004, 0x100b2d, 0x2c115f, 0x51127c, 0x721f81, 0x932b80, 0xb73779, 0xd8456c, 0xf1605d, 0xfc8961, 0xfeb078, 0xfed799, 0xfcfdbf]
        case .plasma: return [0x0d0887, 0x4c02a1, 0x7e03a8, 0xaa2395, 0xcc4778, 0xe66c5c, 0xf89540, 0xfdc527, 0xf0f921]
        case .cividis: return [0x00224e, 0x002e6a, 0x1a386f, 0x32436d, 0x434e6c, 0x535a6d, 0x61656f, 0x6f7073, 0x7d7c78, 0x8c8878, 0x9b9476, 0xaba072, 0xbcae6c, 0xcdbb63, 0xdec958, 0xf0d846, 0xfee838]
        case .cool: return [0x00ffff, 0xff00ff]
        case .blues: return [0xf7fbff, 0xdeebf7, 0xc6dbef, 0x9dcae1, 0x6aaed6, 0x4191c6, 0x2070b4, 0x08509b, 0x08306b]
        case .coolwarm: return [0x3b4cc0, 0x4e68d8, 0x6282ea, 0x779af7, 0x8db0fe, 0xa3c2fe, 0xb9d0f9, 0xccd9ed, 0xdddcdc, 0xecd3c5, 0xf5c4ac, 0xf7b093, 0xf4987a, 0xeb7d62, 0xdd5f4b, 0xca3b37, 0xb40426]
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
