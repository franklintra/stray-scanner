import Foundation
import Metal
import simd

/// A mesh chunk in GPU buffers that nobody writes again.
struct CoverageChunk {
    let vertices: MTLBuffer
    let indices: MTLBuffer
    let indexCount: Int
    let transform: simd_float4x4
    let bounds: Box

    init?(device: MTLDevice, chunk: MeshChunk, states: [CoverageState]) {
        guard !chunk.faces.isEmpty, states.count == chunk.vertices.count else { return nil }
        let data = zip(chunk.vertices, states).map { SIMD4<Float>($0.x, $0.y, $0.z, Float($1.rawValue)) }
        guard let vertices = device.makeBuffer(bytes: data, length: data.count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let indices = device.makeBuffer(bytes: chunk.faces, length: chunk.faces.count * MemoryLayout<UInt32>.stride, options: .storageModeShared)
        else { return nil }
        self.vertices = vertices
        self.indices = indices
        self.indexCount = chunk.faces.count
        self.transform = chunk.transform
        self.bounds = chunk.bounds
    }

    func isVisible(in modelViewProjection: simd_float4x4) -> Bool {
        let corners = bounds.corners.map { modelViewProjection * SIMD4<Float>($0.x, $0.y, $0.z, 1) }
        let isOutside = corners.allSatisfy { $0.x < -$0.w } || corners.allSatisfy { $0.x > $0.w }
            || corners.allSatisfy { $0.y < -$0.w } || corners.allSatisfy { $0.y > $0.w }
            || corners.allSatisfy { $0.z < 0 }
        return !isOutside
    }
}

/// Draws the camera image with the coverage on top of it. The target can be a drawable or any other texture.
final class CoverageRenderer {
    /// Same layout as OverlayUniforms in Shaders.metal.
    private struct OverlayUniforms {
        var viewportSize: SIMD2<Float>
        var pixelsPerPoint: Float
    }

    static let depthFormat = MTLPixelFormat.depth32Float

    private let device: MTLDevice
    private let backgroundPipeline: MTLRenderPipelineState
    private let meshPipeline: MTLRenderPipelineState
    private let backgroundDepthState: MTLDepthStencilState
    private let meshDepthState: MTLDepthStencilState
    private let quad: MTLBuffer
    private var depthTexture: MTLTexture?

    init?(device: MTLDevice, library: MTLLibrary, colorFormat: MTLPixelFormat) {
        func pipeline(_ vertex: String, _ fragment: String) -> MTLRenderPipelineState? {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = fragment
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            descriptor.colorAttachments[0].pixelFormat = colorFormat
            descriptor.depthAttachmentPixelFormat = CoverageRenderer.depthFormat
            return try? device.makeRenderPipelineState(descriptor: descriptor)
        }
        func depthState(_ compare: MTLCompareFunction, writes: Bool) -> MTLDepthStencilState? {
            let descriptor = MTLDepthStencilDescriptor()
            descriptor.depthCompareFunction = compare
            descriptor.isDepthWriteEnabled = writes
            return device.makeDepthStencilState(descriptor: descriptor)
        }
        guard let backgroundPipeline = pipeline("drawRectangle", "coverageBackground"),
              let meshPipeline = pipeline("coverageMeshVertex", "coverageMesh"),
              let backgroundDepthState = depthState(.always, writes: false),
              let meshDepthState = depthState(.less, writes: true),
              let quad = device.makeBuffer(bytes: vertexData, length: vertexData.count * MemoryLayout<Float>.stride, options: .storageModeShared)
        else { return nil }
        self.device = device
        self.backgroundPipeline = backgroundPipeline
        self.meshPipeline = meshPipeline
        self.backgroundDepthState = backgroundDepthState
        self.meshDepthState = meshDepthState
        self.quad = quad
    }

    /// Encodes one render pass. The mesh fragments are opaque, because they read the camera image themselves:
    /// the order of the triangles has no effect, and only the nearest surface shows.
    @discardableResult
    func encode(into commandBuffer: MTLCommandBuffer, target: MTLTexture, textureY: MTLTexture, textureCbCr: MTLTexture,
                viewProjection: simd_float4x4, chunks: [CoverageChunk], pixelsPerPoint: Float) -> Bool {
        guard let depthTexture = depthTexture(width: target.width, height: target.height) else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = depthTexture
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.label = "Coverage"

        var uniforms = OverlayUniforms(viewportSize: SIMD2<Float>(Float(target.width), Float(target.height)), pixelsPerPoint: pixelsPerPoint)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<OverlayUniforms>.stride, index: 0)
        encoder.setFragmentTexture(textureY, index: Int(kTextureIndexY.rawValue))
        encoder.setFragmentTexture(textureCbCr, index: Int(kTextureIndexCbCr.rawValue))

        encoder.setRenderPipelineState(backgroundPipeline)
        encoder.setDepthStencilState(backgroundDepthState)
        encoder.setVertexBuffer(quad, offset: 0, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        encoder.setRenderPipelineState(meshPipeline)
        encoder.setDepthStencilState(meshDepthState)
        // No culling: a surface seen from behind still hides what is further away.
        encoder.setCullMode(.none)
        encoder.setFrontFacing(.counterClockwise)
        for chunk in chunks {
            var modelViewProjection = viewProjection * chunk.transform
            guard chunk.isVisible(in: modelViewProjection) else { continue }
            encoder.setVertexBuffer(chunk.vertices, offset: 0, index: 0)
            encoder.setVertexBuffer(chunk.indices, offset: 0, index: 1)
            encoder.setVertexBytes(&modelViewProjection, length: MemoryLayout<simd_float4x4>.stride, index: 2)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: chunk.indexCount)
        }
        encoder.endEncoding()
        return true
    }

    private func depthTexture(width: Int, height: Int) -> MTLTexture? {
        if let texture = depthTexture, texture.width == width, texture.height == height { return texture }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: CoverageRenderer.depthFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        #if targetEnvironment(simulator)
        descriptor.storageMode = .private
        #else
        descriptor.storageMode = .memoryless
        #endif
        depthTexture = device.makeTexture(descriptor: descriptor)
        return depthTexture
    }
}
