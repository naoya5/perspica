import AppKit
import Metal
import QuartzCore

/// Draws a `StageCanvas` and a `StageLight` with Metal. One renderer serves
/// every window of the onboarding, so the puppet looks the same in all of them.
@MainActor
final class StageRenderer {
    let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let sprites: any MTLRenderPipelineState
    private let lights: any MTLRenderPipelineState
    private var textures: [StageTexture: any MTLTexture] = [:]
    private var buffers: [(any MTLBuffer)?] = [nil, nil, nil, nil]
    private var frame = 0

    /// One layer to fill, the part of the stage it shows, and which draws of
    /// the canvas it gets.
    struct Target {
        var layer: CAMetalLayer
        var origin: SIMD2<Float>
        var size: SIMD2<Float>
        var draws: Range<Int>
    }

    /// Matches `View` in the shader.
    private struct View {
        var origin: SIMD2<Float>
        var size: SIMD2<Float>
        var pixel: Float
        var time: Float
    }

    static let format = MTLPixelFormat.bgra8Unorm

    /// Returns nil when the Mac has no Metal device or a picture is missing;
    /// the onboarding then shows the card without the puppet.
    init?(picture: (PollyPart) -> CGImage?) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        do {
            let library = try device.makeLibrary(source: StageShader.source, options: nil)
            let sprite = MTLRenderPipelineDescriptor()
            sprite.vertexFunction = library.makeFunction(name: "stage_vertex")
            sprite.fragmentFunction = library.makeFunction(name: "stage_fragment")
            sprite.colorAttachments[0].pixelFormat = Self.format
            sprite.colorAttachments[0].isBlendingEnabled = true
            sprite.colorAttachments[0].sourceRGBBlendFactor = .one
            sprite.colorAttachments[0].sourceAlphaBlendFactor = .one
            sprite.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            sprite.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            sprites = try device.makeRenderPipelineState(descriptor: sprite)
            let light = MTLRenderPipelineDescriptor()
            light.vertexFunction = library.makeFunction(name: "light_vertex")
            light.fragmentFunction = library.makeFunction(name: "light_fragment")
            light.colorAttachments[0].pixelFormat = Self.format
            lights = try device.makeRenderPipelineState(descriptor: light)
        } catch {
            return nil
        }
        for part in PollyPart.allCases {
            guard let image = picture(part), let texture = makeTexture(image) else { return nil }
            textures[.part(part)] = texture
        }
        guard finishTextures() else { return nil }
    }

    /// Letters are white on black: only the red channel is read.
    func setLetters(_ image: CGImage, for texture: StageTexture) {
        textures[texture] = makeTexture(image)
        _ = finishTextures()
    }

    func size(of texture: StageTexture) -> SIMD2<Float> {
        guard let texture = textures[texture] else { return .one }
        return SIMD2(Float(texture.width), Float(texture.height))
    }

    // MARK: textures

    private var unfinished: [any MTLTexture] = []

    /// Draws the picture into premultiplied RGBA, whatever the asset catalog
    /// decoded it to, so the edges blend the same everywhere.
    private func makeTexture(_ image: CGImage) -> (any MTLTexture)? {
        let (width, height) = (image.width, image.height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: true)
        descriptor.usage = .shaderRead
        guard let data = context.data, let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        // Lossy compression leaves colour where a picture is clear. More colour
        // than alpha is light here, and she would have a bright fringe.
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        for pixel in stride(from: 0, to: width * height * 4, by: 4) {
            let alpha = bytes[pixel + 3]
            for channel in pixel..<pixel + 3 where bytes[channel] > alpha { bytes[channel] = alpha }
        }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
            withBytes: data, bytesPerRow: width * 4)
        unfinished.append(texture)
        return texture
    }

    private func finishTextures() -> Bool {
        guard !unfinished.isEmpty else { return true }
        guard let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else { return false }
        for texture in unfinished where texture.mipmapLevelCount > 1 { blit.generateMipmaps(for: texture) }
        blit.endEncoding()
        commands.commit()
        unfinished.removeAll()
        return true
    }

    // MARK: drawing

    func makeLayer(scale: CGFloat) -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = Self.format
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.isOpaque = false
        layer.framebufferOnly = true
        layer.contentsScale = scale
        layer.maximumDrawableCount = 3
        layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull()]
        return layer
    }

    /// Fills the sprite targets with the canvas and the light target with the light.
    func draw(canvas: StageCanvas, on targets: [Target], light: StageLight?, lightLayer: CAMetalLayer?) {
        guard let commands = queue.makeCommandBuffer() else { return }
        if let light, let lightLayer, let drawable = lightLayer.nextDrawable() {
            encode(light, into: drawable.texture, commands: commands)
            commands.present(drawable)
        }
        let buffer = upload(canvas.vertices)
        for target in targets {
            guard let drawable = target.layer.nextDrawable() else { continue }
            let view = View(
                origin: target.origin, size: target.size,
                pixel: target.size.x / max(Float(drawable.texture.width), 1), time: light?.time ?? 0)
            encode(canvas.draws[target.draws], view: view, buffer: buffer, into: drawable.texture, commands: commands)
            commands.present(drawable)
        }
        commands.commit()
    }

    /// Four buffers in turn: the GPU never reads one that is being written,
    /// because a layer hands out at most three frames.
    private func upload(_ vertices: [StageVertex]) -> (any MTLBuffer)? {
        guard !vertices.isEmpty else { return nil }
        frame = (frame + 1) % buffers.count
        let length = vertices.count * MemoryLayout<StageVertex>.stride
        if (buffers[frame]?.length ?? 0) < length {
            buffers[frame] = device.makeBuffer(length: length * 2, options: .storageModeShared)
        }
        guard let buffer = buffers[frame] else { return nil }
        vertices.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: length) }
        return buffer
    }

    private func pass(_ texture: any MTLTexture) -> MTLRenderPassDescriptor {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        return pass
    }

    private func encode(_ light: StageLight, into texture: any MTLTexture, commands: any MTLCommandBuffer) {
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass(texture)) else { return }
        if !light.isDark {
            var light = light
            encoder.setRenderPipelineState(lights)
            encoder.setFragmentBytes(&light, length: MemoryLayout<StageLight>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        encoder.endEncoding()
    }

    private func encode(
        _ draws: ArraySlice<StageDraw>, view: View, buffer: (any MTLBuffer)?,
        into texture: any MTLTexture, commands: any MTLCommandBuffer
    ) {
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass(texture)) else { return }
        defer { encoder.endEncoding() }
        guard let buffer else { return }
        var view = view
        encoder.setRenderPipelineState(sprites)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&view, length: MemoryLayout<View>.stride, index: 1)
        encoder.setFragmentBytes(&view, length: MemoryLayout<View>.stride, index: 1)
        let blank = textures[.part(.pupil)]
        for draw in draws {
            var uniforms = draw.uniforms
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<StageUniforms>.stride, index: 0)
            encoder.setFragmentTexture(draw.texture.flatMap { textures[$0] } ?? blank, index: 0)
            encoder.setFragmentTexture(draw.second.flatMap { textures[$0] } ?? blank, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: draw.start, vertexCount: draw.count)
        }
    }
}
