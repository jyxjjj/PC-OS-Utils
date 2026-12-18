import AppKit
import MachO
import MetalKit

func embeddedLibrary(device: MTLDevice, section: String) throws -> MTLLibrary {
    let header = UnsafeRawPointer(_dyld_get_image_header(0)!).assumingMemoryBound(to: mach_header_64.self)
    var size: UInt = 0
    let bytes = requireResource(getsectiondata(header, "__TEXT", section, &size), section)
    let source = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(size)), as: UTF8.self)
    return try device.makeLibrary(source: source, options: nil)
}

struct Shape {
    var centerAxis: SIMD4<Float>
    var normalStyle: SIMD4<Float>
    var tint: SIMD4<Float>
    var flight: SIMD4<Float>
}

struct Uniforms {
    var clip: SIMD2<Float>
    var density: Float
    var time: Float
    var look: SIMD2<Float>
    var count: UInt32
    var padding: Float = 0
}

struct Glyph {
    let cell: Float
    let advance: Double
}

final class Renderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let simulate: MTLComputePipelineState
    let hud: MTLRenderPipelineState
    let nodes: MTLRenderPipelineState
    let links: MTLRenderPipelineState
    let positions: MTLBuffer
    let atlas: MTLTexture
    var glyphs = [[Character: Glyph](), [Character: Glyph]()]
    let count = 8192 + 3072 + 1024
    static let frameCount = 3
    private var shapeBuffers: [MTLBuffer]
    private let available = (0 ..< frameCount).map { _ in DispatchSemaphore(value: 1) }
    private var nextSlot = 0
    var items = [Shape]()
    var coreIndex = 0

    init(device: MTLDevice, format: MTLPixelFormat) throws {
        self.device = device
        queue = requireResource(device.makeCommandQueue(), "Metal command queue")
        let library = try embeddedLibrary(device: device, section: "__renderer")
        let simulation = requireResource(library.makeFunction(name: "simulate"), "simulate")
        simulate = try device.makeComputePipelineState(function: simulation)
        func pipeline(_ name: String) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = requireResource(library.makeFunction(name: name + "Vertex"), name + "Vertex")
            descriptor.fragmentFunction = requireResource(library.makeFunction(name: name + "Fragment"), name + "Fragment")
            let attachment = descriptor.colorAttachments[0]!
            attachment.pixelFormat = format
            attachment.isBlendingEnabled = true
            attachment.sourceRGBBlendFactor = .one
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationRGBBlendFactor = name == "shape" ? .oneMinusSourceAlpha : .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        hud = try pipeline("shape")
        nodes = try pipeline("node")
        links = try pipeline("link")
        positions = requireResource(
            device.makeBuffer(length: count * 6 * MemoryLayout<Float>.stride, options: .storageModePrivate), "position buffer")
        let capacity = 12000
        shapeBuffers = (0 ..< Self.frameCount).map { _ in
            requireResource(device.makeBuffer(length: capacity * MemoryLayout<Shape>.stride, options: .storageModeShared), "shape buffer")
        }
        items.reserveCapacity(capacity)

        // Rasterize each font once. Live text reuses the same texture and metrics
        let side = 2048
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: side, height: side, mipmapped: true)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        atlas = requireResource(device.makeTexture(descriptor: descriptor), "glyph texture")
        let context = requireResource(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), "glyph context")
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let characters = (32 ... 126).map { Character(UnicodeScalar($0)!) } + ["·", "—"]
        let fonts: [NSFont] = [
            .monospacedSystemFont(ofSize: 80, weight: .medium),
            .systemFont(ofSize: 80, weight: .light),
        ]
        for (style, font) in fonts.enumerated() {
            for (index, character) in characters.enumerated() {
                let cell = style * 128 + index
                let s = NSAttributedString(string: String(character), attributes: [.font: font, .foregroundColor: NSColor.white])
                let size = s.size()
                let x = Double(cell % 16 * 128 + 64)
                let y = Double(side - cell / 16 * 128 - 64)
                s.draw(at: CGPoint(x: x - size.width / 2, y: y - size.height / 2))
                glyphs[style][character] = Glyph(cell: Float(cell), advance: size.width / 80)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        atlas.replace(
            region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0,
            withBytes: context.data!, bytesPerRow: side * 4)
        let upload = requireResource(queue.makeCommandBuffer(), "glyph command buffer")
        let blit = requireResource(upload.makeBlitCommandEncoder(), "glyph blit encoder")
        blit.generateMipmaps(for: atlas)
        blit.endEncoding()
        upload.commit()
    }

    func encode(_ pass: MTLRenderPassDescriptor, _ frame: Uniforms) -> MTLCommandBuffer {
        var uniforms = frame
        let command = requireResource(queue.makeCommandBuffer(), "frame command buffer")
        let compute = requireResource(command.makeComputeCommandEncoder(), "simulation encoder")
        compute.setComputePipelineState(simulate)
        compute.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        compute.setBuffer(positions, offset: 0, index: 1)
        compute.dispatchThreads(
            MTLSize(width: count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        compute.endEncoding()

        let stride = MemoryLayout<Shape>.stride
        let slot = nextSlot
        nextSlot = (slot + 1) % Self.frameCount
        let ready = available[slot]
        ready.wait()
        command.addCompletedHandler { _ in ready.signal() }
        if items.count * stride > shapeBuffers[slot].length {
            shapeBuffers[slot] = requireResource(
                device.makeBuffer(length: items.capacity * stride, options: .storageModeShared), "shape buffer")
        }
        let buffer = shapeBuffers[slot]
        items.withUnsafeBytes { bytes in
            buffer.contents().copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        }
        let encoder = requireResource(command.makeRenderCommandEncoder(descriptor: pass), "render encoder")
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(atlas, index: 0)
        func drawShapes(_ range: Range<Int>) {
            encoder.setRenderPipelineState(hud)
            encoder.setVertexBuffer(buffer, offset: range.lowerBound * stride, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: range.count)
        }
        drawShapes(0 ..< coreIndex)
        encoder.setVertexBuffer(positions, offset: 0, index: 1)
        encoder.setRenderPipelineState(links)
        encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: (2 * count + count / 16) * 2)
        encoder.setRenderPipelineState(nodes)
        encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: count + count / 16)
        drawShapes(coreIndex ..< items.count)
        encoder.endEncoding()
        return command
    }
}

struct Plot {
    struct State {
        var transform = CGAffineTransform.identity
        var opacity = 1.0
        var launch = -1.0
        var lane = 0
        var dashed = false
        var orbit = false
    }
    var state = State()
    var stack = [State]()

    mutating func push() { stack.append(state) }
    mutating func pop() { state = stack.removeLast() }
    mutating func translate(_ x: Double, _ y: Double) { state.transform = state.transform.translatedBy(x: x, y: y) }
    mutating func rotate(_ a: Double) { state.transform = state.transform.rotated(by: a) }
    mutating func scale(_ x: Double, _ y: Double) { state.transform = state.transform.scaledBy(x: x, y: y) }
}
