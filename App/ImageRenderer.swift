import AppKit
import FITSKit
import Metal
import simd

/// What the shader gets for each texture. The layout has to match `Uniforms` in the source below.
private struct Uniforms {
    /// The first node of the mesh in the units of Metal, and from the units of the mesh to those.
    var origin, scale: SIMD2<Float>
    /// Extent of the texture used, in its pixels; may end inside of one.
    var span: SIMD2<Float>
    var cuts: SIMD2<Float>
    /// Pixels of the texture for one of the screen.
    var footprint: Float
    var stretch: Int32
    var isInverted: Int32
    /// Along each side of the mesh.
    var cells: Int32
    /// What to draw, by `Mode`.
    var mode: Int32
    /// Of the hatching over undefined pixels.
    var period: Float
    var background, hatching: SIMD4<Float>
}

/// The numbers that the shader knows them by.
private enum Mode: Int32 {
    case image
    /// The hatching, wherever the image is.
    case hatching
    /// Black where the image has something, and nothing elsewhere.
    case black
    /// The brightness, for one of the primary colours.
    case channel
    /// How far it is between the cuts, or past them, for the colours to be made of all three together.
    case value
}

/// Colours of what is not the image, following the appearance of the system.
@MainActor
struct Backdrop {
    /// Around the image, and between the lines of the hatching.
    let background: SIMD4<Float>
    let hatching: SIMD4<Float>
    /// Between the lines, in pixels of the screen.
    let period: Float

    /// Nothing at all, where that is transparent.
    static let none = Backdrop(background: .zero, hatching: .zero, period: 16)

    private init(background: SIMD4<Float>, hatching: SIMD4<Float>, period: Float) {
        (self.background, self.hatching, self.period) = (background, hatching, period)
    }

    init(for view: NSView) {
        var colours: [SIMD4<Float>] = []
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            let background = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? .gray
            let text = NSColor.textColor.usingColorSpace(.sRGB) ?? .gray
            colours = [background, background.blended(withFraction: 0.1, of: text) ?? text].map {
                [Float($0.redComponent), Float($0.greenComponent), Float($0.blueComponent), 1]
            }
        }
        (background, hatching) = (colours[0], colours[1])
        period = Float(8 * (view.window?.backingScaleFactor ?? 2))
    }
}

/// Draws textures of pixel values, applying the cuts, stretch and colours on the GPU.
final class ImageRenderer {
    static let shared = ImageRenderer()

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline, markPipeline: MTLRenderPipelineState
    /// Those that write only the red, the green, and the blue.
    private let channelPipelines: [MTLRenderPipelineState]
    /// The same into a texture of values, where the first one writes all of them, and what makes colours of that.
    private let valuePipelines: [MTLRenderPipelineState], jointPipeline: MTLRenderPipelineState
    /// Those textures, as large as what is drawn: the image and its panner. Kept only while they are of use.
    private var valueTextures: [MTLTexture] = []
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
            channelPipelines = try [MTLColorWriteMask.red, .green, .blue].map {
                descriptor.colorAttachments[0].writeMask = $0
                return try device.makeRenderPipelineState(descriptor: descriptor)
            }
            descriptor.colorAttachments[0].pixelFormat = .rgba16Float
            valuePipelines = try [MTLColorWriteMask.all, .red, .green, .blue].map {
                descriptor.colorAttachments[0].writeMask = $0
                return try device.makeRenderPipelineState(descriptor: descriptor)
            }
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            descriptor.colorAttachments[0].writeMask = .all
            descriptor.vertexFunction = library.makeFunction(name: "everywhere")
            descriptor.fragmentFunction = library.makeFunction(name: "joined")
            jointPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            descriptor.vertexFunction = library.makeFunction(name: "markCorner")
            descriptor.fragmentFunction = library.makeFunction(name: "ring")
            let target = descriptor.colorAttachments[0]!
            target.isBlendingEnabled = true
            target.sourceRGBBlendFactor = .one
            target.sourceAlphaBlendFactor = .one
            target.destinationRGBBlendFactor = .oneMinusSourceAlpha
            target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            markPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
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

    /// Nil for no points.
    func buffer(_ points: [SIMD2<Float>]) -> MTLBuffer? {
        points.isEmpty ? nil : device.makeBuffer(bytes: points, length: points.count * MemoryLayout<SIMD2<Float>>.stride)
    }

    /// Rings around the positions of a catalogue.
    struct Marks {
        /// Of the points, in the units of the layout.
        let buffer: MTLBuffer
        let count: Int
        /// The point in the middle of the view, and from the units of the layout to those of Metal.
        let center, scale: SIMD2<Float>
        /// Size of a pixel of the screen in the units of Metal.
        let pixel: SIMD2<Float>
        /// In pixels of the screen.
        let radius, width: Float
        let colour: SIMD4<Float>
    }

    /// The layout has to match the one in the source below.
    private struct MarkUniforms {
        var center, scale, pixel: SIMD2<Float>
        var radius, width: Float
        var colour: SIMD4<Float>
    }

    /// What a part of an image is drawn by: nodes over it, by the rows.
    struct Mesh {
        /// Of the nodes, counted from the first one.
        let buffer: MTLBuffer
        let cells: Int
        /// The first node, and what all of them take, in the layout.
        let origin: CGPoint
        let extent: CGRect
    }

    func mesh(_ layout: ImageLayout, _ part: CGRect) -> Mesh? {
        let (origin, cells, nodes) = layout.mesh(part)
        let low = nodes.reduce(nodes[0], simd_min), high = nodes.reduce(nodes[0], simd_max)
        return buffer(nodes).map {
            Mesh(buffer: $0, cells: cells, origin: origin, extent: CGRect(x: origin.x + Double(low.x), y: origin.y + Double(low.y),
                                                                          width: Double(high.x - low.x), height: Double(high.y - low.y)))
        }
    }

    struct Quad {
        let texture: MTLTexture
        let mesh: Mesh
        /// The first node in the coordinates of Metal, from -1 to 1 and upwards, and from the units of the mesh to those.
        let origin, scale: SIMD2<Float>
        let span: SIMD2<Float>
        let footprint: Float
    }

    /// An image as it is to be shown.
    struct Layer {
        let quads: [Quad]
        let cuts: (low: Double, high: Double)
        let display: DisplaySettings
        /// The red, the green or the blue, for an image that is one of them. Its own colours are not used then.
        var channel: Int?
    }

    /// - Parameter joint: The stretch of the three colours together, which keeps the ratios between them. Nil for each to have its own.
    @MainActor
    func draw(_ layers: [Layer], marks: [Marks] = [], joint: DisplayStretch? = nil, backdrop: Backdrop,
              pass: MTLRenderPassDescriptor, drawable: MTLDrawable) {
        guard let buffer = queue.makeCommandBuffer() else { return }
        let clear = SIMD4<Double>(backdrop.background)
        pass.colorAttachments[0].clearColor = MTLClearColor(red: clear.x, green: clear.y, blue: clear.z, alpha: clear.w)
        encode(layers, marks, joint, backdrop, pass, buffer)
        buffer.present(drawable)
        buffer.commit()
    }

    /// Draws into the memory: rows from the top, four bytes for a pixel, blue first. What is around the image is transparent.
    @MainActor
    func draw(_ layers: [Layer], marks: [Marks] = [], joint: DisplayStretch? = nil, backdrop: Backdrop,
              width: Int, height: Int, into bytes: UnsafeMutableRawPointer) -> Bool {
        let format = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        format.usage = .renderTarget
        format.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let target = device.makeTexture(descriptor: format), let buffer = queue.makeCommandBuffer() else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        encode(layers, marks, joint, backdrop, pass, buffer)
        if format.storageMode == .managed, let encoder = buffer.makeBlitCommandEncoder() {
            encoder.synchronize(resource: target)
            encoder.endEncoding()
        }
        buffer.commit()
        buffer.waitUntilCompleted()
        guard buffer.status == .completed else { return false }
        target.getBytes(bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return true
    }

    @MainActor
    private func encode(_ layers: [Layer], _ marks: [Marks], _ joint: DisplayStretch?, _ backdrop: Backdrop,
                        _ pass: MTLRenderPassDescriptor, _ buffer: MTLCommandBuffer) {
        // The hatching is left only where none of the three has anything
        let channels = layers.filter { $0.channel != nil }, hatched = channels.map { ($0, Mode.hatching) }, black = channels.map { ($0, Mode.black) }
        var values: MTLTexture?
        if joint != nil, !channels.isEmpty, let target = pass.colorAttachments[0].texture, let texture = valueTexture(target.width, target.height) {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            pass.colorAttachments[0].storeAction = .store
            if let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) {
                encode(black + channels.map { ($0, .value) }, backdrop, encoder) { layer, mode in valuePipelines[mode == .value ? layer.channel! + 1 : 0] }
                encoder.endEncoding()
                values = texture
            }
        } else {
            valueTextures = []
        }
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        let passes = values != nil ? hatched : hatched + black + layers.map { ($0, $0.channel == nil ? .image : .channel) }
        encode(passes, backdrop, encoder) { layer, mode in mode == .channel ? channelPipelines[layer.channel!] : pipeline }
        if let values, let joint {
            var uniforms = SIMD2(Int32(DisplayStretch.allCases.firstIndex(of: joint)!), Int32(Set(channels.map(\.channel)).count))
            encoder.setRenderPipelineState(jointPipeline)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SIMD2<Int32>>.stride, index: 0)
            encoder.setFragmentTexture(values, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        for marks in marks {
            var uniforms = MarkUniforms(center: marks.center, scale: marks.scale, pixel: marks.pixel, radius: marks.radius, width: marks.width, colour: marks.colour)
            encoder.setRenderPipelineState(markPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<MarkUniforms>.stride, index: 0)
            encoder.setVertexBuffer(marks.buffer, offset: 0, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<MarkUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: marks.count)
        }
        encoder.endEncoding()
    }

    private func valueTexture(_ width: Int, _ height: Int) -> MTLTexture? {
        if let known = valueTextures.first(where: { $0.width == width && $0.height == height }) { return known }
        let format = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        format.usage = [.renderTarget, .shaderRead]
        format.storageMode = .private
        guard let new = device.makeTexture(descriptor: format) else { return nil }
        valueTextures = valueTextures.suffix(1) + [new]
        return new
    }

    private func encode(_ passes: [(Layer, Mode)], _ backdrop: Backdrop, _ encoder: MTLRenderCommandEncoder, pipeline: (Layer, Mode) -> MTLRenderPipelineState) {
        for (layer, mode) in passes { for quad in layer.quads {
            encoder.setRenderPipelineState(pipeline(layer, mode))
            encoder.setFragmentTexture(colormaps[layer.display.colormap], index: 1)
            var uniforms = Uniforms(origin: quad.origin, scale: quad.scale, span: quad.span,
                                    cuts: [Float(layer.cuts.low), Float(layer.cuts.high)], footprint: quad.footprint,
                                    stretch: Int32(DisplayStretch.allCases.firstIndex(of: layer.display.stretch)!),
                                    isInverted: layer.display.isInverted ? 1 : 0, cells: Int32(quad.mesh.cells), mode: mode.rawValue,
                                    period: backdrop.period, background: backdrop.background, hatching: backdrop.hatching)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setVertexBuffer(quad.mesh.buffer, offset: 0, index: 1)
            encoder.setFragmentTexture(quad.texture, index: 0)
            // A strip for each row of cells
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 2 * (quad.mesh.cells + 1), instanceCount: quad.mesh.cells)
        } }
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float2 origin, scale, span, cuts;
        float footprint;
        int stretch, isInverted, cells, mode;
        float period;
        float4 background, hatching;
    };
    struct Point { float4 position [[position]]; float2 texel; };

    vertex Point corner(uint i [[vertex_id]], uint row [[instance_id]], constant Uniforms &u [[buffer(0)]], constant float2 *nodes [[buffer(1)]]) {
        uint x = i >> 1, y = row + (i & 1);
        return { float4(u.origin + nodes[y * (u.cells + 1) + x] * u.scale, 0, 1), float2(x, y) / u.cells * u.span };
    }

    // By the bits, as isfinite() is optimised away by the fast mathematics
    bool isDefined(float v) { return (as_type<uint>(v) & 0x7f800000) != 0x7f800000; }

    float stretched(float t, int stretch) {
        switch (stretch) {
            case 1: return sqrt(t);
            case 2: return asinh(t * 10) / asinh(10.0);
            case 3: return log(1 + 1000 * t) / log(1001.0);
        }
        return t;
    }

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
        // It is black there already, or hatched if the others have nothing too
        if (u.mode >= 2 && count == 0) discard_fragment();
        if (u.mode == 2) return float4(0, 0, 0, 1);
        if (u.mode == 1 || count == 0) {
            // Crossed diagonal lines, fixed on the screen, for undefined pixels not to look like a value
            float2 across = float2(in.position.x + in.position.y, in.position.x - in.position.y) / sqrt(2.0);
            float2 distance = abs(fract(across / u.period) - 0.5) * u.period;
            return mix(u.hatching, u.background, saturate(min(distance.x, distance.y) - u.period / 16 + 0.5));
        }

        float t = (sum / count - u.cuts.x) / (u.cuts.y - u.cuts.x);
        // Within what the texture can have
        if (u.mode == 4) return float4(clamp(t, -60000.0, 60000.0));
        t = stretched(saturate(t), u.stretch);
        if (u.mode == 3) return float4(t);
        if (u.isInverted) t = 1 - t;
        return colours.read(uint2(uint(round(t * 255)), 0));
    }

    vertex float4 everywhere(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }

    // The mean of the colours is stretched, and all of them are changed as much as it is (Lupton et al. 2004).
    // What would be too bright becomes less so, instead of white
    fragment float4 joined(float4 position [[position]], constant int2 &u [[buffer(0)]], texture2d<float> values [[texture(0)]]) {
        float4 v = values.read(uint2(position.xy));
        if (v.a == 0) discard_fragment();
        float3 c = max(v.rgb, 0);
        float mean = (c.r + c.g + c.b) / u.y;
        if (mean <= 0) return float4(0, 0, 0, 1);
        c *= stretched(mean, u.x) / mean;
        return float4(c / max(1.0, max3(c.r, c.g, c.b)), 1);
    }

    struct MarkUniforms { float2 center, scale, pixel; float radius, width; float4 colour; };
    struct MarkPoint { float4 position [[position]]; float2 offset; };

    vertex MarkPoint markCorner(uint i [[vertex_id]], uint n [[instance_id]], constant MarkUniforms &u [[buffer(0)]],
                                constant float2 *points [[buffer(1)]]) {
        float2 offset = (float2(i & 1, i >> 1) * 2 - 1) * (u.radius + u.width + 2);
        return { float4((points[n] - u.center) * u.scale + offset * u.pixel, 0, 1), offset };
    }

    // With a dark edge, to be seen over anything
    fragment float4 ring(MarkPoint in [[stage_in]], constant MarkUniforms &u [[buffer(0)]]) {
        float distance = abs(length(in.offset) - u.radius) - u.width / 2;
        float line = saturate(0.5 - distance), edge = saturate(1.5 - distance) * 0.5;
        return float4(u.colour.rgb * line, max(line, edge));
    }
    """
}
