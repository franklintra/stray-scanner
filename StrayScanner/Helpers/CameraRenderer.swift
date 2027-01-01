//
//  CameraRenderer.swift
//  StrayScanner
//
//  Created by Kenneth Blomqvist on 12/20/20.
//  Copyright © 2020 Stray Robots. All rights reserved.
//

import Foundation
import Metal
import ARKit

/// A quad that turns the landscape camera image to portrait: x, y, u, v for each corner.
let vertexData: [Float] = [
    -1.0, -1.0, 1.0, 1.0,
     1.0, -1.0, 1.0, 0.0,
    -1.0,  1.0, 0.0, 1.0,
     1.0,  1.0, 0.0, 0.0
]

enum RenderMode {
    case depth
    case rgb
}

final class CameraRenderer {
    private static let colorFormat = MTLPixelFormat.bgra8Unorm
    private static let nearPlane: CGFloat = 0.05
    private static let farPlane: CGFloat = 100

    let device: MTLDevice
    private let rgbLayer: CAMetalLayer
    private let depthLayer: CAMetalLayer
    private let vertexBuffer: MTLBuffer
    private let rgbPipelineState: MTLRenderPipelineState
    private let depthPipelineState: MTLRenderPipelineState
    private let commandQueue: MTLCommandQueue
    private let textureCache: CVMetalTextureCache
    private let coverageRenderer: CoverageRenderer

    var renderMode = RenderMode.rgb

    /// Nil when Metal is not available.
    init?(rgbLayer: CAMetalLayer, depthLayer: CAMetalLayer) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let library = device.makeDefaultLibrary(),
              let commandQueue = device.makeCommandQueue(),
              let vertexBuffer = device.makeBuffer(bytes: vertexData, length: vertexData.count * MemoryLayout<Float>.stride, options: []),
              let rgbPipelineState = CameraRenderer.makePipeline(device: device, library: library, fragment: "displayTexture"),
              let depthPipelineState = CameraRenderer.makePipeline(device: device, library: library, fragment: "depthFragment"),
              let coverageRenderer = CoverageRenderer(device: device, library: library, colorFormat: CameraRenderer.colorFormat)
        else { return nil }
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let textureCache = cache else { return nil }

        for layer in [rgbLayer, depthLayer] {
            layer.device = device
            layer.pixelFormat = CameraRenderer.colorFormat
            layer.framebufferOnly = true
        }
        self.device = device
        self.rgbLayer = rgbLayer
        self.depthLayer = depthLayer
        self.vertexBuffer = vertexBuffer
        self.rgbPipelineState = rgbPipelineState
        self.depthPipelineState = depthPipelineState
        self.commandQueue = commandQueue
        self.textureCache = textureCache
        self.coverageRenderer = coverageRenderer
    }

    /// Without coverage, the camera image shows as it is.
    func render(frame: ARFrame, coverage: [CoverageChunk]?) {
        switch renderMode {
            case .depth:
                renderDepth(frame: frame)
            case .rgb:
                renderRGB(frame: frame, coverage: coverage)
        }
    }

    private func renderRGB(frame: ARFrame, coverage: [CoverageChunk]?) {
        let image = frame.capturedImage
        guard let textureY = makeTexture(from: image, pixelFormat: .r8Unorm, planeIndex: 0),
              let textureCbCr = makeTexture(from: image, pixelFormat: .rg8Unorm, planeIndex: 1),
              let y = CVMetalTextureGetTexture(textureY),
              let cbcr = CVMetalTextureGetTexture(textureCbCr),
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let drawable = rgbLayer.nextDrawable() else { return }

        var isDrawn = false
        if let chunks = coverage {
            let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
            let projection = frame.camera.projectionMatrix(for: .portrait, viewportSize: size,
                                                           zNear: CameraRenderer.nearPlane, zFar: CameraRenderer.farPlane)
            isDrawn = coverageRenderer.encode(into: commandBuffer, target: drawable.texture, textureY: y, textureCbCr: cbcr,
                                              viewProjection: projection * frame.camera.viewMatrix(for: .portrait),
                                              chunks: chunks, pixelsPerPoint: Float(rgbLayer.contentsScale))
        }
        if !isDrawn {
            encodeQuad(into: commandBuffer, target: drawable.texture, pipeline: rgbPipelineState, textures: [y, cbcr])
        }
        finish(commandBuffer, drawable: drawable, textures: [textureY, textureCbCr])
    }

    private func renderDepth(frame: ARFrame) {
        guard let depthMap = frame.sceneDepth?.depthMap,
              let depthTexture = makeTexture(from: depthMap, pixelFormat: .r32Float, planeIndex: 0),
              let texture = CVMetalTextureGetTexture(depthTexture),
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let drawable = depthLayer.nextDrawable() else { return }
        encodeQuad(into: commandBuffer, target: drawable.texture, pipeline: depthPipelineState, textures: [texture])
        finish(commandBuffer, drawable: drawable, textures: [depthTexture])
    }

    private func encodeQuad(into commandBuffer: MTLCommandBuffer, target: MTLTexture, pipeline: MTLRenderPipelineState, textures: [MTLTexture]) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1.0)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        for (index, texture) in textures.enumerated() {
            encoder.setFragmentTexture(texture, index: index)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }

    private func finish(_ commandBuffer: MTLCommandBuffer, drawable: CAMetalDrawable, textures: [CVMetalTexture]) {
        // The texture cache can reuse the memory of a texture as soon as nobody holds it.
        commandBuffer.addCompletedHandler { _ in
            withExtendedLifetime(textures) {}
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private static func makePipeline(device: MTLDevice, library: MTLLibrary, fragment: String) -> MTLRenderPipelineState? {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = fragment
        descriptor.vertexFunction = library.makeFunction(name: "drawRectangle")
        descriptor.fragmentFunction = library.makeFunction(name: fragment)
        descriptor.colorAttachments[0].pixelFormat = colorFormat
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    private func makeTexture(from pixelBuffer: CVPixelBuffer, pixelFormat: MTLPixelFormat, planeIndex: Int) -> CVMetalTexture? {
        let isPlanar = CVPixelBufferIsPlanar(pixelBuffer)
        guard isPlanar ? planeIndex < CVPixelBufferGetPlaneCount(pixelBuffer) : planeIndex == 0 else { return nil }
        let width = isPlanar ? CVPixelBufferGetWidthOfPlane(pixelBuffer, planeIndex) : CVPixelBufferGetWidth(pixelBuffer)
        let height = isPlanar ? CVPixelBufferGetHeightOfPlane(pixelBuffer, planeIndex) : CVPixelBufferGetHeight(pixelBuffer)
        var texture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pixelBuffer, nil, pixelFormat, width, height, planeIndex, &texture)
        return status == kCVReturnSuccess ? texture : nil
    }
}
