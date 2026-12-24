import FITSKit
import Metal
import simd

/// What the shader gets for each texture. The layout has to match `Uniforms` in the source below.
private struct Uniforms {
    /// Corners on the screen, in the units of Metal.
    var from, to: SIMD2<Float>
    /// Extent of the texture used, in its pixels; may end inside of one.
    var span: SIMD2<Float>
    var cuts: SIMD2<Float>
    /// Pixels of the texture for one of the screen.
    var footprint: Float
    var stretch: Int32
    var isInverted: Int32
    var padding: Int32 = 0
}

/// Draws textures of pixel values, applying the cuts, stretch and colours on the GPU.
final class ImageRenderer {
    static let background = MTLClearColor(red: 0.16, green: 0.16, blue: 0.17, alpha: 1)
    static let shared = ImageRenderer()

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let colormaps: [Colormap: MTLTexture]

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        let descriptor = MTLRenderPipelineDescriptor()
        do {
            // Compiled here, as for doing it at the build time Xcode needs a separately downloaded toolchain
            let library = try device.makeLibrary(source: Self.source, options: nil)
            descriptor.vertexFunction = library.makeFunction(name: "corner")
            descriptor.fragmentFunction = library.makeFunction(name: "colour")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            assertionFailure("\(error)")
            return nil
        }
        var textures: [Colormap: MTLTexture] = [:]
        for map in Colormap.allCases {
            let format = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 256, height: 1, mipmapped: false)
            guard let texture = device.makeTexture(descriptor: format) else { return nil }
            texture.replace(region: MTLRegionMake2D(0, 0, 256, 1), mipmapLevel: 0, withBytes: map.table, bytesPerRow: 1024)
            textures[map] = texture
        }
        colormaps = textures
    }

    func texture(_ pixels: [Float], width: Int, height: Int) -> MTLTexture? {
        let format = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: width, height: height, mipmapped: false)
        let texture = device.makeTexture(descriptor: format)
        texture?.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: width * 4)
        return texture
    }

    struct Quad {
        let texture: MTLTexture
        /// In the coordinates of Metal: from -1 to 1, upwards.
        let from, to: SIMD2<Float>
        let span: SIMD2<Float>
        let footprint: Float
    }

    func draw(_ quads: [Quad], cuts: (low: Double, high: Double), display: DisplaySettings,
              pass: MTLRenderPassDescriptor, drawable: MTLDrawable) {
        guard let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(colormaps[display.colormap], index: 1)
        for quad in quads {
            var uniforms = Uniforms(from: quad.from, to: quad.to, span: quad.span,
                                    cuts: [Float(cuts.low), Float(cuts.high)], footprint: quad.footprint,
                                    stretch: Int32(DisplayStretch.allCases.firstIndex(of: display.stretch)!),
                                    isInverted: display.isInverted ? 1 : 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setFragmentTexture(quad.texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float2 from, to, span, cuts;
        float footprint;
        int stretch, isInverted, padding;
    };
    struct Point { float4 position [[position]]; float2 texel; };

    vertex Point corner(uint i [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
        float2 c = float2(i & 1, i >> 1);
        return { float4(mix(u.from, u.to, c), 0, 1), c * u.span };
    }

    // By the bits, as isfinite() is optimised away by the fast mathematics
    bool isDefined(float v) { return (as_type<uint>(v) & 0x7f800000) != 0x7f800000; }

    fragment float4 colour(Point in [[stage_in]], constant Uniforms &u [[buffer(0)]],
                           texture2d<float> image [[texture(0)]], texture2d<float> colours [[texture(1)]]) {
        // The mean of the pixels under this one of the screen, or a single one when magnified
        int n = clamp(int(ceil(u.footprint)), 1, 8);
        float2 last = float2(image.get_width(), image.get_height()) - 1;
        float sum = 0, count = 0;
        for (int j = 0; j < n; j++) for (int i = 0; i < n; i++) {
            float2 offset = n == 1 ? float2(0) : ((float2(i, j) + 0.5) / n - 0.5) * u.footprint;
            float v = image.read(uint2(clamp(in.texel + offset, float2(0), last))).r;
            if (isDefined(v)) { sum += v; count += 1; }
        }
        if (count == 0) return float4(0.16, 0.16, 0.17, 1);

        float t = saturate((sum / count - u.cuts.x) / (u.cuts.y - u.cuts.x));
        switch (u.stretch) {
            case 1: t = sqrt(t); break;
            case 2: t = asinh(t * 10) / asinh(10.0); break;
            case 3: t = log(1 + 1000 * t) / log(1001.0); break;
        }
        if (u.isInverted) t = 1 - t;
        return colours.read(uint2(uint(round(t * 255)), 0));
    }
    """
}
