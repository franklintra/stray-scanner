import CoreVideo
import Metal
import simd
import UIKit
import XCTest
@testable import StrayScanner

final class CoverageTests: XCTestCase {
    private let towardsCamera = SIMD3<Float>(0, 0, 1)

    // MARK: Depth

    func testUnprojectsAKnownPixel() {
        let intrinsics = makeIntrinsics(focal: 100, center: SIMD2<Float>(32, 24))
        let pixel = SIMD2<Float>(42, 14)

        // 10 pixels right of the centre and 10 above it, at 2 m.
        let point = DepthSamples.unproject(pixel: pixel, depth: 2, intrinsics: intrinsics, cameraTransform: matrix_identity_float4x4)
        assertEqual(point, SIMD3<Float>(0.2, 0.2, -2))

        // A quarter turn to the left: the camera now looks along -x.
        let turned = makeTransform(angle: .pi / 2, translation: SIMD3<Float>(1, 2, 3))
        let moved = DepthSamples.unproject(pixel: pixel, depth: 2, intrinsics: intrinsics, cameraTransform: turned)
        assertEqual(moved, SIMD3<Float>(-1, 2.2, 2.8))
    }

    func testSubsamplingKeepsThePlaceOfEachPixel() throws {
        let depthMap = try makePixelBuffer(width: 256, height: 192, format: kCVPixelFormatType_DepthFloat32) { base, x, y in
            base.storeBytes(of: 1 + Float(x) * 0.001 + Float(y) * 0.002, as: Float.self)
        }
        let confidenceMap = try makePixelBuffer(width: 256, height: 192, format: kCVPixelFormatType_OneComponent8) { base, _, _ in
            base.storeBytes(of: 2, as: UInt8.self)
        }
        let image = makeIntrinsics(focal: 1440, center: SIMD2<Float>(960, 720))
        let full = makeIntrinsics(focal: 192, center: SIMD2<Float>(128, 96))

        var offsets: Set<Int> = []
        for phase in 0..<16 {
            let samples = try XCTUnwrap(DepthSamples(depthMap: depthMap, confidenceMap: confidenceMap, intrinsics: image,
                                                     imageResolution: CGSize(width: 1920, height: 1440),
                                                     cameraTransform: matrix_identity_float4x4, time: 0, phase: phase))
            XCTAssertEqual(samples.width, 64)
            XCTAssertEqual(samples.height, 48)
            let cell = (phase * 5) % 16
            let x = 30 * 4 + cell % 4
            let y = 20 * 4 + cell / 4
            offsets.insert(cell)
            let depth = samples.depths[20 * 64 + 30]
            XCTAssertEqual(depth, 1 + Float(x) * 0.001 + Float(y) * 0.002, accuracy: 1e-5)
            assertEqual(
                DepthSamples.unproject(pixel: SIMD2<Float>(30, 20), depth: depth, intrinsics: samples.intrinsics, cameraTransform: matrix_identity_float4x4),
                DepthSamples.unproject(pixel: SIMD2<Float>(Float(x), Float(y)), depth: depth, intrinsics: full, cameraTransform: matrix_identity_float4x4))
        }
        XCTAssertEqual(offsets.count, 16, "The grid must visit every pixel of a cell")
    }

    // MARK: Coverage

    func testStateFollowsTheNumberOfObservations() {
        let map = CoverageMap()
        XCTAssertEqual(stateOfWall(map), .none)
        map.integrate(makeWall(time: 0))
        XCTAssertEqual(stateOfWall(map), .partial)
        map.integrate(makeWall(time: 0.3))
        XCTAssertEqual(stateOfWall(map), .partial)
        map.integrate(makeWall(time: 0.6))
        XCTAssertEqual(stateOfWall(map), .complete)
    }

    func testTheSameViewIsOneObservation() {
        let map = CoverageMap()
        for i in 0..<6 {
            map.integrate(makeWall(time: Double(i) * 0.04))
        }
        XCTAssertEqual(stateOfWall(map), .partial)
    }

    func testAMoveOrATurnIsANewObservation() {
        let moving = CoverageMap()
        for i in 0..<3 {
            moving.integrate(makeWall(time: Double(i) * 0.01, camera: makeTransform(translation: SIMD3<Float>(Float(i) * 0.06, 0, 0))))
        }
        XCTAssertEqual(stateOfWall(moving), .complete)

        for (degrees, expected) in [(Float(6), CoverageState.complete), (1, CoverageState.partial)] {
            let turning = CoverageMap()
            for i in 0..<3 {
                let angle = i == 1 ? degrees * .pi / 180 : 0
                turning.integrate(makeWall(depth: 1.02, time: Double(i) * 0.01, camera: makeTransform(angle: angle)))
            }
            XCTAssertEqual(turning.state(at: SIMD3<Float>(0, 0, -1.02), normal: towardsCamera), expected, "\(degrees) degrees")
        }
    }

    func testIgnoresLowConfidenceAndDistantPoints() {
        let ignored: [(depth: Float, confidence: UInt8)] = [(1, 1), (1, 0), (4.5, 2), (0.1, 2), (.nan, 2), (.infinity, 2)]
        for samples in ignored {
            let map = CoverageMap()
            for i in 0..<3 {
                map.integrate(makeWall(depth: samples.depth, confidence: samples.confidence, time: Double(i)))
            }
            let depth = samples.depth.isFinite ? samples.depth : 1
            XCTAssertEqual(map.state(at: SIMD3<Float>(0, 0, -depth), normal: towardsCamera), .none, "\(samples)")
        }
    }

    func testAVertexNearTheDepthCountsAndAFarOneDoesNot() {
        let map = makeCompleteWall()
        XCTAssertEqual(map.state(at: SIMD3<Float>(0, 0, -1.04), normal: towardsCamera), .complete)
        XCTAssertEqual(map.state(at: SIMD3<Float>(0, 0, -0.96), normal: towardsCamera), .complete)
        XCTAssertEqual(map.state(at: SIMD3<Float>(0, 0, -1.17), normal: towardsCamera), .none)
        XCTAssertEqual(map.state(at: SIMD3<Float>(0, 0, -0.83), normal: towardsCamera), .none)
    }

    func testTheOtherSideOfAThinWallIsNotScanned() {
        let map = makeCompleteWall()
        XCTAssertEqual(map.state(at: SIMD3<Float>(0, 0, -1.07), normal: -towardsCamera), .none)
    }

    // MARK: Mesh

    func testChunkDropsBadTrianglesAndTurnsThemToTheNormals() {
        let corners = [SIMD3<Float>(0, 0, 0), SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 1, 0)]
        let normals = [SIMD3<Float>](repeating: towardsCamera, count: 3)
        let chunk = MeshChunk(vertices: corners, normals: normals, faces: [0, 2, 1, 0, 1, 9], transform: matrix_identity_float4x4)
        XCTAssertEqual(chunk.faces, [0, 1, 2])
        XCTAssertEqual(chunk.vertexAreas.reduce(0, +), 0.5, accuracy: 1e-5)

        let withoutNormals = MeshChunk(vertices: corners, normals: [], faces: [0, 1, 2], transform: matrix_identity_float4x4)
        assertEqual(withoutNormals.normals[0], towardsCamera)
    }

    func testCoverageFollowsAnAnchorThatMoves() {
        let map = makeCompleteWall()
        let mesh = ScanMesh()
        let id = UUID()
        let wall = Surface.plane(from: SIMD3<Float>(-0.2, -0.2, 0), u: SIMD3<Float>(0.4, 0, 0), v: SIMD3<Float>(0, 0.4, 0), normal: towardsCamera)
        mesh.set(wall.chunk(transform: makeTransform(translation: SIMD3<Float>(0, 0, -1))), for: id, map: map)
        XCTAssertEqual(mesh.refresh(with: map), [id])
        XCTAssertEqual(mesh.totalArea, 0.16, accuracy: 1e-3)
        XCTAssertEqual(mesh.completeArea, 0.16, accuracy: 1e-3)
        XCTAssertEqual(mesh.refresh(with: map), [], "Nothing changed")

        mesh.set(wall.chunk(transform: makeTransform(translation: SIMD3<Float>(0.5, 0, -2))), for: id, map: map)
        XCTAssertEqual(mesh.refresh(with: map), [id])
        XCTAssertEqual(mesh.completeArea, 0.16, accuracy: 1e-3)

        mesh.remove(id)
        XCTAssertEqual(mesh.totalArea, 0)
    }

    func testProgressText() {
        XCTAssertEqual(CoverageTracker.Snapshot().progressText, "0 m² scanned")
        XCTAssertEqual(CoverageTracker.Snapshot(completeArea: 42.5, totalArea: 52).progressText, "42 m² scanned · 81 % complete")
        XCTAssertEqual(CoverageTracker.Snapshot(completeArea: 99.99, totalArea: 100).progressText, "99 m² scanned · 99 % complete")
    }

    // MARK: Drawing

    /// A room seen from inside. From left to right: complete, partly scanned, not scanned.
    /// The left part also has a hole without mesh, and an object that is not scanned in front of the wall.
    /// In the middle, a complete surface seen from behind.
    func testDrawsTheThreeStatesOfARoom() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let library = try XCTUnwrap(device.makeDefaultLibrary())
        let renderer = try XCTUnwrap(CoverageRenderer(device: device, library: library, colorFormat: .bgra8Unorm))
        let width = 768
        let height = 1024
        let viewProjection = makeProjection(aspect: Float(width) / Float(height))

        let chunks = try makeRoom(device: device)

        let picture = try draw(renderer, device: device, width: width, height: height, viewProjection: viewProjection, chunks: chunks)
        try saveScreenshot(XCTUnwrap(picture.image()), name: "coverage-room")

        func region(_ x: Float, _ y: Float, _ z: Float) -> Region {
            let clip = viewProjection * SIMD4<Float>(x, y, z, 1)
            return picture.region(x: Int((clip.x / clip.w + 1) / 2 * Float(width)), y: Int((1 - clip.y / clip.w) / 2 * Float(height)))
        }
        XCTAssertTrue(region(-0.8, 0.95, -3).isClear, "complete wall")
        XCTAssertTrue(region(-1.2, 0, -2.75).isClear, "complete wall on the side")
        XCTAssertTrue(region(0, -0.5, -3).isAmber, "partly scanned wall")
        XCTAssertTrue(region(0, -1.2, -2.5).isAmber, "partly scanned floor")
        XCTAssertTrue(region(0.8, 0, -3).isHatched, "wall that is not scanned")
        XCTAssertTrue(region(-0.8, 0.45, -3).isHatched, "hole without mesh")
        XCTAssertTrue(region(-0.7, -0.5, -2).isHatched, "object in front of a complete wall")
        XCTAssertTrue(region(0, 0.6, -2).isHatched, "surface seen from behind")
        XCTAssertFalse(region(0, -0.5, -3).isHatched)
        XCTAssertFalse(region(-0.8, 0.95, -3).isHatched)
    }

    /// The same room with a camera image of it: tiles of 40 cm, and a black picture on the wall at the back.
    /// The tiles must meet the corners of the mesh, and the black picture must be on the left.
    func testTheCameraImageMatchesTheMesh() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let library = try XCTUnwrap(device.makeDefaultLibrary())
        let renderer = try XCTUnwrap(CoverageRenderer(device: device, library: library, colorFormat: .bgra8Unorm))
        let width = 768
        let height = 1024
        let aspect = Float(width) / Float(height)
        let viewProjection = makeProjection(aspect: aspect)
        let scale = viewProjection.columns.1.y

        let picture = try draw(renderer, device: device, width: width, height: height, viewProjection: viewProjection,
                               chunks: makeRoom(device: device), cameraLuma: { screen in
            let x: Float = (screen.x * 2 - 1) * aspect / scale
            let y: Float = (1 - screen.y * 2) / scale
            let ray = SIMD3<Float>(x, y, -1)
            let toSide: Float = 1.2 / max(abs(x), 1e-6)
            let toFloorOrCeiling: Float = 1.2 / max(abs(y), 1e-6)
            let distance: Float = min(3, toSide, toFloorOrCeiling)
            let point = ray * distance
            if distance == 3, point.x > -1, point.x < -0.6, point.y > -0.2, point.y < 0.1 { return 20 }
            // Just inside the walls, so that the rounding does not choose the tile.
            let tile = (point * 0.999 / 0.4).rounded(.down)
            return Int(tile.x + tile.y + tile.z) % 2 == 0 ? 170 : 100
        })
        try saveScreenshot(XCTUnwrap(picture.image()), name: "coverage-room-camera")

        func brightness(_ x: Float, _ y: Float) -> Float {
            let clip = viewProjection * SIMD4<Float>(x, y, -3, 1)
            return picture.region(x: Int((clip.x / clip.w + 1) / 2 * Float(width)), y: Int((1 - clip.y / clip.w) / 2 * Float(height))).brightness
        }
        XCTAssertLessThan(brightness(-0.8, -0.05), 0.25, "black picture")
        XCTAssertGreaterThan(brightness(-0.6, 1), 0.55, "light tile")
        XCTAssertLessThan(brightness(-1, 1), 0.45, "dark tile")
    }

    @MainActor
    func testDrawsTheLegend() throws {
        let panel = CoveragePanel(frame: .zero)
        panel.progress = "42 m² scanned · 81 % complete"
        panel.frame.size = panel.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        panel.layoutIfNeeded()
        XCTAssertLessThan(panel.bounds.width, 375 - 24, "The panel must fit on a small phone")
        let image = UIGraphicsImageRenderer(bounds: panel.bounds).image { panel.layer.render(in: $0.cgContext) }
        try saveScreenshot(image, name: "coverage-legend")
    }

    /// The simulator has no camera, so this shows the layout of the xib and the panels without an image.
    @MainActor
    func testDrawsTheRecordingScreen() async throws {
        var scene: UIWindowScene?
        for _ in 0..<50 where scene == nil {
            scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            if scene == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        let controller = RecordSessionViewController(nibName: "RecordSessionView", bundle: nil)
        let window = UIWindow(windowScene: try XCTUnwrap(scene))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let hint = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? HintBanner }.first)
        let panel = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? CoveragePanel }.first)
        // viewDidAppear sets the hints, so the sample text comes after it.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertTrue(hint.isHidden)
        XCTAssertTrue(panel.isHidden, "No coverage before the recording")
        hint.text = "Position lost. Point at a place you already scanned.\nLow space: 1.2 GB left"
        panel.progress = "42 m² scanned · 81 % complete"
        panel.isHidden = false
        controller.view.subviews.compactMap { $0 as? UIButton }.forEach { $0.isHidden = false }
        try await Task.sleep(nanoseconds: 500_000_000)

        let bounds = controller.view.bounds
        XCTAssertFalse(hint.isHidden)
        XCTAssertGreaterThan(hint.frame.height, 40, "Two lines of text")
        XCTAssertTrue(bounds.contains(hint.frame))
        XCTAssertTrue(bounds.contains(panel.frame))
        let image = UIGraphicsImageRenderer(bounds: bounds).image { _ in
            _ = controller.view.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        try saveScreenshot(image, name: "recording-screen")
    }

    // MARK: Helpers

    private func makeRoom(device: MTLDevice) throws -> [CoverageChunk] {
        let byPosition: (SIMD3<Float>) -> CoverageState = { $0.x < -0.4 ? .complete : $0.x < 0.4 ? .partial : .none }
        let right = SIMD3<Float>(2.4, 0, 0)
        let up = SIMD3<Float>(0, 2.4, 0)
        let back = SIMD3<Float>(0, 0, -4)
        let surfaces: [(Surface, (SIMD3<Float>) -> CoverageState)] = [
            (.plane(from: SIMD3<Float>(-1.2, -1.2, -3), u: right, v: up, normal: SIMD3<Float>(0, 0, 1),
                    skip: { $0.x > -1.0 && $0.x < -0.6 && $0.y > 0.2 && $0.y < 0.7 }), byPosition),
            (.plane(from: SIMD3<Float>(-1.2, -1.2, 1), u: up, v: back, normal: SIMD3<Float>(1, 0, 0)), byPosition),
            (.plane(from: SIMD3<Float>(1.2, -1.2, 1), u: up, v: back, normal: SIMD3<Float>(-1, 0, 0)), byPosition),
            (.plane(from: SIMD3<Float>(-1.2, -1.2, 1), u: right, v: back, normal: SIMD3<Float>(0, 1, 0)), byPosition),
            (.plane(from: SIMD3<Float>(-1.2, 1.2, 1), u: right, v: back, normal: SIMD3<Float>(0, -1, 0)), byPosition),
            (.plane(from: SIMD3<Float>(-0.9, -0.7, -2), u: SIMD3<Float>(0.4, 0, 0), v: SIMD3<Float>(0, 0.4, 0), normal: SIMD3<Float>(0, 0, 1)), { _ in .none }),
            (.plane(from: SIMD3<Float>(-0.3, 0.4, -2), u: SIMD3<Float>(0.6, 0, 0), v: SIMD3<Float>(0, 0.4, 0), normal: SIMD3<Float>(0, 0, -1)), { _ in .complete })
        ]
        return try surfaces.map { surface, state -> CoverageChunk in
            let chunk = surface.chunk(transform: matrix_identity_float4x4)
            return try XCTUnwrap(CoverageChunk(device: device, chunk: chunk, states: chunk.vertices.map(state)))
        }
    }

    private func assertEqual(_ a: SIMD3<Float>, _ b: SIMD3<Float>, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(simd_distance(a, b), 1e-4, "\(a) is not \(b)", file: file, line: line)
    }

    private func makeIntrinsics(focal: Float, center: SIMD2<Float>) -> simd_float3x3 {
        return simd_float3x3(SIMD3<Float>(focal, 0, 0), SIMD3<Float>(0, focal, 0), SIMD3<Float>(center.x, center.y, 1))
    }

    /// The angle turns around the vertical axis.
    private func makeTransform(angle: Float = 0, translation: SIMD3<Float> = .zero) -> simd_float4x4 {
        return simd_float4x4(SIMD4<Float>(cos(angle), 0, -sin(angle), 0),
                             SIMD4<Float>(0, 1, 0, 0),
                             SIMD4<Float>(sin(angle), 0, cos(angle), 0),
                             SIMD4<Float>(translation.x, translation.y, translation.z, 1))
    }

    /// A flat wall that fills the image, square to the camera.
    private func makeWall(depth: Float = 1, confidence: UInt8 = 2, time: TimeInterval, camera: simd_float4x4 = matrix_identity_float4x4) -> DepthSamples {
        return DepthSamples(width: 64, height: 48, depths: [Float](repeating: depth, count: 64 * 48),
                            confidences: [UInt8](repeating: confidence, count: 64 * 48),
                            intrinsics: makeIntrinsics(focal: 50, center: SIMD2<Float>(32, 24)), cameraTransform: camera, time: time)
    }

    private func makeCompleteWall() -> CoverageMap {
        let map = CoverageMap()
        for i in 0..<3 {
            map.integrate(makeWall(time: Double(i)))
        }
        return map
    }

    private func stateOfWall(_ map: CoverageMap) -> CoverageState {
        return map.state(at: SIMD3<Float>(0, 0, -1), normal: towardsCamera)
    }

    private func makePixelBuffer(width: Int, height: Int, format: OSType, fill: (UnsafeMutableRawPointer, Int, Int) -> Void) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, format, nil, &created)
        let buffer = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        let pixelSize = format == kCVPixelFormatType_DepthFloat32 ? 4 : 1
        for y in 0..<height {
            for x in 0..<width {
                fill(base + y * CVPixelBufferGetBytesPerRow(buffer) + x * pixelSize, x, y)
            }
        }
        return buffer
    }

    /// A camera at the origin that looks along -z, with the depth range 0...1 of Metal.
    private func makeProjection(aspect: Float) -> simd_float4x4 {
        let near: Float = 0.05
        let far: Float = 100
        let scale = 1 / tan(Float(65) / 2 * .pi / 180)
        return simd_float4x4(SIMD4<Float>(scale / aspect, 0, 0, 0),
                             SIMD4<Float>(0, scale, 0, 0),
                             SIMD4<Float>(0, 0, far / (near - far), -1),
                             SIMD4<Float>(0, 0, near * far / (near - far), 0))
    }

    private func draw(_ renderer: CoverageRenderer, device: MTLDevice, width: Int, height: Int,
                      viewProjection: simd_float4x4, chunks: [CoverageChunk],
                      cameraLuma: ((SIMD2<Float>) -> UInt8)? = nil) throws -> Picture {
        func greyTexture(_ format: MTLPixelFormat, bytesPerPixel: Int) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 4, height: 4, mipmapped: false)
            let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            let grey = [UInt8](repeating: 128, count: 16 * bytesPerPixel)
            texture.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0, withBytes: grey, bytesPerRow: 4 * bytesPerPixel)
            return texture
        }
        /// The closure gets a place on the upright screen, from (0, 0) at the top left. The sensor image lies on its side:
        /// its rows go from the right of the screen to the left, and its columns from the top to the bottom.
        func cameraTexture(_ luma: (SIMD2<Float>) -> UInt8) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: height, height: width, mipmapped: false)
            let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            var pixels = [UInt8](repeating: 0, count: width * height)
            for row in 0..<width {
                for column in 0..<height {
                    let screen = SIMD2<Float>(1 - (Float(row) + 0.5) / Float(width), (Float(column) + 0.5) / Float(height))
                    pixels[row * height + column] = luma(screen)
                }
            }
            texture.replace(region: MTLRegionMake2D(0, 0, height, width), mipmapLevel: 0, withBytes: pixels, bytesPerRow: height)
            return texture
        }
        let textureY = try cameraLuma.map { try cameraTexture($0) } ?? greyTexture(.r8Unorm, bytesPerPixel: 1)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .private
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let length = width * height * 4
        let output = try XCTUnwrap(device.makeBuffer(length: length, options: .storageModeShared))
        let commandBuffer = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())

        XCTAssertTrue(renderer.encode(into: commandBuffer, target: target, textureY: textureY,
                                      textureCbCr: try greyTexture(.rg8Unorm, bytesPerPixel: 2),
                                      viewProjection: viewProjection, chunks: chunks, pixelsPerPoint: 2))
        let blit = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: output, destinationOffset: 0, destinationBytesPerRow: width * 4, destinationBytesPerImage: length)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertNil(commandBuffer.error)
        return Picture(width: width, height: height, bytes: [UInt8](Data(bytes: output.contents(), count: length)))
    }
}

/// A flat grid of triangles.
private struct Surface {
    var vertices: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var faces: [UInt32] = []

    func chunk(transform: simd_float4x4) -> MeshChunk {
        return MeshChunk(vertices: vertices, normals: normals, faces: faces, transform: transform)
    }

    /// Cells of 10 cm. `skip` gets the centre of a cell.
    static func plane(from origin: SIMD3<Float>, u: SIMD3<Float>, v: SIMD3<Float>, normal: SIMD3<Float>,
                      skip: (SIMD3<Float>) -> Bool = { _ in false }) -> Surface {
        var surface = Surface()
        let columns = Int((simd_length(u) / 0.1).rounded())
        let rows = Int((simd_length(v) / 0.1).rounded())
        func point(_ column: Float, _ row: Float) -> SIMD3<Float> {
            return origin + u * (column / Float(columns)) + v * (row / Float(rows))
        }
        for row in 0...rows {
            for column in 0...columns {
                surface.vertices.append(point(Float(column), Float(row)))
                surface.normals.append(normal)
            }
        }
        for row in 0..<rows {
            for column in 0..<columns where !skip(point(Float(column) + 0.5, Float(row) + 0.5)) {
                let a = UInt32(row * (columns + 1) + column)
                let b = a + 1
                let c = a + UInt32(columns + 1)
                surface.faces += [a, b, c, b, c + 1, c]
            }
        }
        return surface
    }
}

private struct Picture {
    let width: Int
    let height: Int
    /// BGRA.
    let bytes: [UInt8]

    func image() -> UIImage? {
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: image)
    }

    /// The 40 x 40 pixels around a point.
    func region(x: Int, y: Int) -> Region {
        var pixels: [SIMD3<Float>] = []
        for row in max(0, y - 20)..<min(height, y + 20) {
            for column in max(0, x - 20)..<min(width, x + 20) {
                let i = (row * width + column) * 4
                pixels.append(SIMD3<Float>(Float(bytes[i + 2]), Float(bytes[i + 1]), Float(bytes[i])) / 255)
            }
        }
        return Region(pixels: pixels)
    }
}

private struct Region {
    let pixels: [SIMD3<Float>]

    private func share(_ condition: (SIMD3<Float>) -> Bool) -> Float {
        return Float(pixels.filter(condition).count) / Float(max(pixels.count, 1))
    }

    /// Mostly the grey of the camera image, and nothing bright or dark.
    var isClear: Bool {
        return share { simd_distance($0, SIMD3<Float>(repeating: 0.5)) < 0.03 } > 0.5 && share { $0.y < 0.4 || $0.y > 0.6 } == 0
    }

    var brightness: Float {
        return pixels.reduce(0) { $0 + $1.y } / Float(max(pixels.count, 1))
    }

    var isAmber: Bool {
        return share { $0.x - $0.z > 0.2 } > 0.95
    }

    var isHatched: Bool {
        return share { $0.y < 0.35 } > 0.2 && share { $0.y > 0.7 } > 0.15
    }
}
