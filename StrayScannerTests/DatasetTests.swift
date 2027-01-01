import AVFoundation
import CoreVideo
import UIKit
import VideoToolbox
import XCTest
import simd
@testable import StrayScanner

/// A camera frame whose image, depth and time all depend on `moment`, so that each file tells which moment it holds.
private enum Synthetic {
    static let imageWidth = 640
    static let imageHeight = 480
    static let depthWidth = 64
    static let depthHeight = 48

    static let intrinsics = simd_float3x3(columns: (
        SIMD3<Float>(500, 0, 0),
        SIMD3<Float>(0, 500, 0),
        SIMD3<Float>(320, 240, 1)
    ))

    static func luma(_ moment: Int) -> UInt8 { UInt8(20 + moment % 24 * 9) }
    static func millimetres(_ moment: Int) -> Int { 1000 + moment * 10 }
    /// Uneven steps, like a camera that skips frames.
    static func time(_ moment: Int) -> TimeInterval { 5000 + Double(moment) / 60 + Double(moment % 3) * 0.002 }

    static func sample(_ moment: Int, state: String = "normal") throws -> FrameSample {
        return FrameSample(
            image: try image(luma: luma(moment), cb: 128, cr: 128),
            depth: try plane(kCVPixelFormatType_DepthFloat32, value: Float32(millimetres(moment)) / 1000),
            confidence: try plane(kCVPixelFormatType_OneComponent8, value: UInt8(2)),
            timestamp: time(moment),
            cameraTransform: matrix_identity_float4x4,
            intrinsics: intrinsics,
            tracking: FrameSample.Tracking(state: state, reason: state == "normal" ? "" : "excessiveMotion"),
            distortionCenter: nil,
            distortionTable: nil
        )
    }

    static func plane<Value>(_ format: OSType, value: Value) throws -> CVPixelBuffer {
        let buffer = try make(format, depthWidth, depthHeight)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        for row in 0..<depthHeight {
            let values = (base + row * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: Value.self)
            for column in 0..<depthWidth { values[column] = value }
        }
        return buffer
    }

    static func image(luma: UInt8, cb: UInt8, cr: UInt8) throws -> CVPixelBuffer {
        let buffer = try make(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, imageWidth, imageHeight)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let lumaBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
        memset(lumaBase, Int32(luma), CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * imageHeight)
        let chromaBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for row in 0..<imageHeight / 2 {
            let values = (chromaBase + row * chromaStride).assumingMemoryBound(to: UInt8.self)
            for column in 0..<imageWidth / 2 {
                values[2 * column] = cb
                values[2 * column + 1] = cr
            }
        }
        return buffer
    }

    private static func make(_ format: OSType, _ width: Int, _ height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, format, attributes, &buffer), kCVReturnSuccess)
        return try XCTUnwrap(buffer)
    }
}

final class DatasetTests: XCTestCase {
    /// HEVC like the app, or H.264 on a Mac whose simulator cannot encode HEVC.
    private static let codec: AVVideoCodecType = {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 640, height: 480, codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session
        )
        guard status == noErr, let session = session else { return .h264 }
        defer { VTCompressionSessionInvalidate(session) }
        return VTCompressionSessionPrepareToEncodeFrames(session) == noErr ? .hevc : .h264
    }()

    private var folder = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: Recording

    @MainActor
    func testEveryFileHoldsTheSameMomentsWhenFramesAreDropped() async throws {
        let encoder = makeEncoder(fpsDivider: 2)
        let recording = encoder.rgbFilePath.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: recording) }

        var saved: [Int] = []
        for moment in 0..<400 where saved.count < 10 {
            // Every fifth moment has no depth, as on the first frames of a session.
            let sample: FrameSample? = try moment % 5 == 2 ? nil : Synthetic.sample(moment, state: moment < 4 ? "limited" : "normal")
            if encoder.add({ sample }) {
                saved.append(moment)
            } else {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        XCTAssertEqual(saved.count, 10)
        XCTAssertTrue(saved.allSatisfy { $0 % 2 == 0 && $0 % 5 != 2 })

        let status = await finish(encoder)
        XCTAssertEqual(status, .allGood)

        // The file must be readable at the moment of the call back, so this comes first.
        let video = try await readVideo(encoder.rgbFilePath)
        XCTAssertEqual(video.count, saved.count)
        XCTAssertEqual(video.first?.time, 0)
        for (k, moment) in saved.enumerated() where k < video.count {
            XCTAssertEqual(video[k].time, Synthetic.time(moment) - Synthetic.time(saved[0]), accuracy: 0.0001)
            XCTAssertEqual(video[k].luma, Double(Synthetic.luma(moment)), accuracy: 4, "video sample \(k)")
            if k > 0 { XCTAssertGreaterThan(video[k].time, video[k - 1].time) }
        }

        let names = saved.indices.map { String(format: "%06d.png", $0) }
        XCTAssertEqual(try fileNames(recording.appendingPathComponent("depth")), names)
        XCTAssertEqual(try fileNames(recording.appendingPathComponent("confidence")), names)
        for (k, moment) in saved.enumerated() {
            let depth = try firstPixel(recording.appendingPathComponent("depth/\(names[k])"))
            XCTAssertEqual(depth, Synthetic.millimetres(moment), "depth \(k)")
            XCTAssertEqual(try firstPixel(recording.appendingPathComponent("confidence/\(names[k])")), 2)
        }

        let odometry = try rows(recording.appendingPathComponent("odometry.csv"))
        XCTAssertEqual(odometry.map { $0[1] }, saved.indices.map { String(format: "%06d", $0) })
        XCTAssertEqual(odometry.compactMap { Double($0[0]) }, saved.map { Synthetic.time($0) })
        // The identity pose of ARKit is a half turn around x in the OpenCV convention.
        XCTAssertEqual(odometry[0][5...8].compactMap { Float($0) }.map { abs($0) }, [1, 0, 0, 0])

        let tracking = try rows(recording.appendingPathComponent("tracking.csv"))
        XCTAssertEqual(tracking.map { $0[1] }, saved.map { $0 < 4 ? "limited" : "normal" })
        XCTAssertEqual(tracking[0][2], "excessiveMotion")

        let readme = try String(contentsOf: recording.appendingPathComponent("README.md"), encoding: .utf8)
        XCTAssertTrue(readme.contains("Saved frames: 10,"))
        XCTAssertTrue(readme.contains("Frames with limited tracking: \(saved.filter { $0 < 4 }.count) "))
        XCTAssertTrue(readme.contains("Frame rate setting: 30 fps"))
        XCTAssertFalse(readme.contains("mesh.ply` |"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recording.appendingPathComponent("pointcloud.ply").path))
    }

    @MainActor
    func testAnErrorIsNotMasked() async throws {
        let encoder = makeEncoder()
        let recording = encoder.rgbFilePath.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: recording) }
        // No frame, so the video fails, while the depth and the confidence have no error.
        let status = await finish(encoder)
        XCTAssertEqual(status, .videoEncodingError)
        XCTAssertEqual(encoder.status, .videoEncodingError)
        XCTAssertFalse(encoder.add { XCTFail("A finished recording takes no frame."); return nil })
    }

    @MainActor
    func testImagesThatCannotBeWrittenStopTheRecording() async throws {
        let encoder = makeEncoder()
        let recording = encoder.rgbFilePath.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: recording) }
        let odometry = recording.appendingPathComponent("odometry.csv")

        // A few bad frames are left out, and the next good one takes their number.
        let first = try Synthetic.sample(0)
        let second = try Synthetic.sample(9)
        var broken = try Synthetic.sample(5)
        broken.depth = broken.confidence
        for sample in [first, broken, broken, broken, broken, second] {
            let isAdded = try await addWhenReady(sample, to: encoder)
            XCTAssertTrue(isAdded)
        }
        var savedRows = 0
        for _ in 0..<500 where savedRows < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
            savedRows = try rows(odometry).count
        }
        XCTAssertEqual(savedRows, 2)
        XCTAssertEqual(encoder.status, .allGood)

        // Every write fails from here, as on a full disk.
        try FileManager.default.removeItem(at: recording.appendingPathComponent("depth"))
        var taken = 0
        while taken < 50 {
            let sample = try Synthetic.sample(10 + taken)
            guard try await addWhenReady(sample, to: encoder) else { break }
            taken += 1
        }
        XCTAssertLessThan(taken, 50, "The recording must not go on without its files.")
        XCTAssertEqual(encoder.status, .videoEncodingError)

        let status = await finish(encoder)
        XCTAssertEqual(status, .videoEncodingError)
        XCTAssertEqual(try rows(odometry).map { $0[1] }, ["000000", "000001"])
        XCTAssertEqual(try fileNames(recording.appendingPathComponent("confidence")), ["000000.png", "000001.png"])
        let video = try await readVideo(encoder.rgbFilePath)
        XCTAssertEqual(video.count, 2)
        XCTAssertEqual(try XCTUnwrap(video.last).luma, Double(Synthetic.luma(9)), accuracy: 4)
    }

    func testAVideoThatWasNotFinishedCanBeRead() async throws {
        let video = folder.appendingPathComponent("rgb.mp4")
        let encoder = VideoEncoder(file: video, width: 640, height: 480, framesPerSecond: 10, codec: Self.codec)
        let count = 200
        for moment in 0..<count {
            let buffer = try Synthetic.image(luma: Synthetic.luma(moment), cb: 128, cr: 128)
            let frame = VideoEncoderInput(buffer: buffer, time: Double(moment) / 10)
            // An encoder that starts cold can refuse a frame, and then the frame is not in the video.
            var isAdded = false
            for _ in 0..<20 where !isAdded && encoder.status == .allGood {
                isAdded = encoder.add(frame: frame)
            }
            XCTAssertTrue(isAdded, "frame \(moment)")
        }

        // The state of the disk if the app died now. The writer needs a moment to write what it has.
        let crashed = folder.appendingPathComponent("crashed", isDirectory: true)
        let partial = crashed.appendingPathComponent("rgb.mp4")
        try FileManager.default.createDirectory(at: crashed, withIntermediateDirectories: true)
        var duration = 0.0
        for _ in 0..<50 where duration < 10 {
            try await Task.sleep(nanoseconds: 200_000_000)
            try? FileManager.default.removeItem(at: partial)
            try FileManager.default.copyItem(at: video, to: partial)
            duration = await RecordingFiles.duration(of: crashed)
        }
        try saveVideo(partial, name: "video-not-finished")
        XCTAssertGreaterThanOrEqual(duration, 10)
        let saved = try await readVideo(partial)
        XCTAssertGreaterThanOrEqual(saved.count, 100)
        assertTenFramesPerSecond(saved)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            encoder.finish { continuation.resume() }
        }
        XCTAssertEqual(encoder.status, .allGood)
        try saveVideo(video, name: "video-finished")
        let complete = try await readVideo(video)
        XCTAssertEqual(complete.count, count)
        assertTenFramesPerSecond(complete)
    }

    @MainActor
    func testCancelDeletesTheFolder() async throws {
        let encoder = makeEncoder()
        let recording = encoder.rgbFilePath.deletingLastPathComponent()
        let sample = try Synthetic.sample(0)
        XCTAssertTrue(encoder.add { sample })
        encoder.cancel()
        for _ in 0..<200 where FileManager.default.fileExists(atPath: recording.path) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.path))
    }

    func testVideoEncoderFailsWithoutACrash() throws {
        let encoder = VideoEncoder(file: folder.appendingPathComponent("missing/rgb.mp4"), width: 640, height: 480, framesPerSecond: 60, codec: Self.codec)
        let buffer = try Synthetic.image(luma: 100, cb: 128, cr: 128)
        _ = encoder.add(frame: VideoEncoderInput(buffer: buffer, time: 1))
        let finished = expectation(description: "finish calls back")
        encoder.finish { finished.fulfill() }
        wait(for: [finished], timeout: 10)
        XCTAssertEqual(encoder.status, .error)
    }

    func testBitrate() {
        XCTAssertEqual(Double(VideoEncoder.bitrate(width: 1920, height: 1440, framesPerSecond: 60)), 19.9e6, accuracy: 0.1e6)
        XCTAssertEqual(Double(VideoEncoder.bitrate(width: 1920, height: 1440, framesPerSecond: 1)), 2.6e6, accuracy: 0.1e6)
    }

    // MARK: Point cloud

    func testUnprojectionOfAKnownPixel() {
        // Depth map of 64 x 48 for an image of 640 x 480: f = 50, centre = (32, 24).
        let intrinsics = PointCloudBuilder.scale(Synthetic.intrinsics, x: 0.1, y: 0.1)
        let local = PointCloudBuilder.unproject(column: 41, row: 13, depth: 2, intrinsics: intrinsics, cameraTransform: matrix_identity_float4x4)
        // Right of the centre is +x, above the centre is +y, and the camera looks along -z.
        assertEqual(local, SIMD3<Float>(0.38, 0.42, -2))

        // A quarter turn around y: the camera looks along -x and its right side is -z.
        var transform = simd_float4x4(simd_quatf(angle: .pi / 2, axis: SIMD3<Float>(0, 1, 0)))
        transform.columns.3 = simd_float4(1, 2, 3, 1)
        let world = PointCloudBuilder.unproject(column: 41, row: 13, depth: 2, intrinsics: intrinsics, cameraTransform: transform)
        assertEqual(world, SIMD3<Float>(1 - 2, 2 + 0.42, 3 - 0.38))
    }

    func testCloudTakesOnlyGoodDepthAndConvertsTheColour() throws {
        var sample = try Synthetic.sample(0)
        sample.image = try Synthetic.image(luma: 76, cb: 85, cr: 255) // Pure red.
        var cloud = VoxelCloud()
        PointCloudBuilder.add(sample, to: &cloud)
        // At 1 m, pixels are 2 cm apart, so each one has its own voxel.
        XCTAssertEqual(cloud.points.count, Synthetic.depthWidth * Synthetic.depthHeight)
        let point = try XCTUnwrap(cloud.points.first)
        XCTAssertEqual(point.red, 254, accuracy: 2)
        XCTAssertEqual(point.green, 0, accuracy: 2)
        XCTAssertEqual(point.blue, 0, accuracy: 2)
        XCTAssertEqual(point.z, -1, accuracy: 1e-5)

        for depth: Float32 in [0.19, 5.01, .nan] {
            var empty = VoxelCloud()
            sample.depth = try Synthetic.plane(kCVPixelFormatType_DepthFloat32, value: depth)
            PointCloudBuilder.add(sample, to: &empty)
            XCTAssertTrue(empty.points.isEmpty, "\(depth) m")
        }
        var unsure = VoxelCloud()
        sample = try Synthetic.sample(0)
        sample.confidence = try Synthetic.plane(kCVPixelFormatType_OneComponent8, value: UInt8(1))
        PointCloudBuilder.add(sample, to: &unsure)
        XCTAssertTrue(unsure.points.isEmpty)
    }

    func testVoxelAverageAndCap() {
        var cloud = VoxelCloud(maximumPoints: 2)
        cloud.add(position: SIMD3<Float>(0.001, 0.002, -0.003), color: SIMD3<Float>(0, 100, 255))
        cloud.add(position: SIMD3<Float>(0.003, 0.004, -0.005), color: SIMD3<Float>(100, 200, 255))
        XCTAssertEqual(cloud.points.count, 1)
        XCTAssertEqual(cloud.points[0].x, 0.002, accuracy: 1e-6)
        XCTAssertEqual(cloud.points[0].z, -0.004, accuracy: 1e-6)
        XCTAssertEqual(cloud.points[0].red, 50, accuracy: 1e-3)
        XCTAssertEqual(cloud.points[0].count, 2)

        // The other side of 0 is another voxel.
        cloud.add(position: SIMD3<Float>(-0.001, 0.002, -0.003), color: SIMD3<Float>(0, 0, 0))
        XCTAssertEqual(cloud.points.count, 2)
        XCTAssertFalse(cloud.isFull)

        cloud.add(position: SIMD3<Float>(1, 1, 1), color: SIMD3<Float>(0, 0, 0))
        XCTAssertEqual(cloud.points.count, 2)
        XCTAssertTrue(cloud.isFull)

        cloud.add(position: SIMD3<Float>(.nan, 0, 0), color: SIMD3<Float>(0, 0, 0))
        cloud.add(position: SIMD3<Float>(.infinity, 0, 0), color: SIMD3<Float>(0, 0, 0))
        XCTAssertEqual(cloud.points.count, 2)
    }

    // MARK: PLY

    func testPointCloudFile() throws {
        var cloud = VoxelCloud()
        cloud.add(position: SIMD3<Float>(1.5, -2, 3), color: SIMD3<Float>(1, 2, 255))
        cloud.add(position: SIMD3<Float>(4, 5, 6), color: SIMD3<Float>(7, 8, 9))
        let url = folder.appendingPathComponent("pointcloud.ply")
        try PLYWriter.write(points: cloud.points, to: url)
        let (header, body) = try readPLY(url)
        XCTAssertEqual(header, [
            "ply", "format binary_little_endian 1.0", "element vertex 2",
            "property float x", "property float y", "property float z",
            "property uchar red", "property uchar green", "property uchar blue"
        ])
        XCTAssertEqual(body.count, 2 * 15)
        XCTAssertEqual(floats(body, at: 0), SIMD3<Float>(1.5, -2, 3))
        XCTAssertEqual(Array(body[12..<15]), [1, 2, 255])
        XCTAssertEqual(floats(body, at: 15), SIMD3<Float>(4, 5, 6))
        XCTAssertEqual(Array(body[27..<30]), [7, 8, 9])
    }

    func testMeshFileJoinsThePartsInTheWorld() throws {
        var moved = matrix_identity_float4x4
        moved.columns.3 = simd_float4(10, 0, 0, 1)
        let corners: [Float] = [0, 0, 0, 1, 0, 0, 0, 1, 0]
        // Vertices every 16 bytes and 16-bit indices, then packed vertices and 32-bit indices.
        let wide: [Float] = [0, 0, 0, 99, 1, 0, 0, 99, 0, 1, 0, 99]
        let parts = [
            MeshPart(transform: matrix_identity_float4x4, vertexBytes: bytes(wide), vertexStride: 16, vertexCount: 3,
                     indexBytes: bytes([0, 1, 2] as [UInt16]), bytesPerIndex: 2, faceCount: 1, classBytes: nil, classStride: 1),
            // The second face points to a vertex that does not exist.
            MeshPart(transform: moved, vertexBytes: bytes(corners), vertexStride: 12, vertexCount: 3,
                     indexBytes: bytes([2, 1, 0, 0, 1, 7] as [UInt32]), bytesPerIndex: 4, faceCount: 2,
                     classBytes: Data([2, 0, 1, 0]), classStride: 2)
        ]
        let mesh = WorldMesh(parts: parts)
        let url = folder.appendingPathComponent("mesh.ply")
        try PLYWriter.write(mesh: mesh, to: url)
        let (header, body) = try readPLY(url)
        XCTAssertEqual(header, [
            "ply", "format binary_little_endian 1.0", "element vertex 6",
            "property float x", "property float y", "property float z",
            "element face 2", "property list uchar int vertex_indices", "property uchar classification"
        ])
        XCTAssertEqual(body.count, 6 * 12 + 2 * 14)
        XCTAssertEqual(floats(body, at: 12), SIMD3<Float>(1, 0, 0))
        XCTAssertEqual(floats(body, at: 48), SIMD3<Float>(11, 0, 0))
        XCTAssertEqual(Array(body[72..<86]), [3, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 0])
        XCTAssertEqual(Array(body[86..<100]), [3, 5, 0, 0, 0, 4, 0, 0, 0, 3, 0, 0, 0, 2])
    }

    func testAFailedFileLeavesNothingBehind() {
        let url = folder.appendingPathComponent("missing/pointcloud.ply")
        XCTAssertThrowsError(try PLYWriter.write(points: [], to: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: Storage

    func testStorage() throws {
        XCTAssertGreaterThan(try XCTUnwrap(StorageMonitor.freeBytes()), 0)
        let inside = folder.appendingPathComponent("depth", isDirectory: true)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        XCTAssertEqual(StorageMonitor.directorySize(folder), 0)
        try Data(count: 100_000).write(to: inside.appendingPathComponent("000000.png"))
        XCTAssertGreaterThanOrEqual(StorageMonitor.directorySize(folder), 100_000)
        XCTAssertLessThan(StorageMonitor.directorySize(folder), 300_000)
        XCTAssertEqual(StorageMonitor.directorySize(folder.appendingPathComponent("missing")), 0)
    }

    // MARK: Helpers

    @MainActor
    private func makeEncoder(fpsDivider: Int = 1) -> DatasetEncoder {
        return DatasetEncoder(width: CGFloat(Synthetic.imageWidth), height: CGFloat(Synthetic.imageHeight), fpsDivider: fpsDivider, codec: Self.codec)
    }

    /// Waits while the encoder is busy. Returns false when it takes no more frames.
    @MainActor
    private func addWhenReady(_ sample: FrameSample, to encoder: DatasetEncoder) async throws -> Bool {
        for _ in 0..<500 where encoder.status == .allGood {
            if encoder.add({ sample }) { return true }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    private func assertTenFramesPerSecond(_ samples: [(time: Double, luma: Double)]) {
        for (k, sample) in samples.enumerated() {
            XCTAssertEqual(sample.time, Double(k) / 10, accuracy: 0.0001)
            XCTAssertEqual(sample.luma, Double(Synthetic.luma(k)), accuracy: 4, "video sample \(k)")
        }
    }

    @MainActor
    private func finish(_ encoder: DatasetEncoder) async -> DatasetEncoder.Status {
        return await withCheckedContinuation { continuation in
            encoder.finish { status in
                XCTAssertTrue(Thread.isMainThread)
                continuation.resume(returning: status)
            }
        }
    }

    private func readVideo(_ url: URL) async throws -> [(time: Double, luma: Double)] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        return try decode(asset, XCTUnwrap(tracks.first))
    }

    private func decode(_ asset: AVURLAsset, _ track: AVAssetTrack) throws -> [(time: Double, luma: Double)] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var samples: [(time: Double, luma: Double)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
            let center = base + 240 * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + 320
            samples.append((CMSampleBufferGetPresentationTimeStamp(sample).seconds, Double(center.load(as: UInt8.self))))
        }
        XCTAssertEqual(reader.status, .completed)
        return samples
    }

    /// The raw value of the first pixel of a grey PNG of 8 or 16 bits.
    private func firstPixel(_ url: URL) throws -> Int {
        let image = try XCTUnwrap(UIImage(contentsOfFile: url.path)?.cgImage)
        let data = try XCTUnwrap(image.dataProvider?.data) as Data
        guard image.bitsPerComponent == 16 else { return Int(data[0]) }
        let isLittle = image.bitmapInfo.contains(.byteOrder16Little)
        return isLittle ? Int(data[1]) << 8 | Int(data[0]) : Int(data[0]) << 8 | Int(data[1])
    }

    private func fileNames(_ url: URL) throws -> [String] {
        return try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    /// The fields of a CSV without its header.
    private func rows(_ url: URL) throws -> [[String]] {
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").dropFirst()
        return lines.map { line in
            line.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        }
    }

    private func readPLY(_ url: URL) throws -> (header: [String], body: [UInt8]) {
        let data = try Data(contentsOf: url)
        let end = try XCTUnwrap(data.range(of: Data("end_header\n".utf8)))
        let header = String(decoding: data[..<end.lowerBound], as: UTF8.self)
        return (header.split(separator: "\n").map { String($0) }, [UInt8](data[end.upperBound...]))
    }

    private func floats(_ body: [UInt8], at offset: Int) -> SIMD3<Float> {
        var result = SIMD3<Float>(repeating: 0)
        for axis in 0..<3 {
            let start = offset + axis * 4
            let bits = (0..<4).reduce(UInt32(0)) { $0 | UInt32(body[start + $1]) << UInt32(8 * $1) }
            result[axis] = Float(bitPattern: bits)
        }
        return result
    }

    private func bytes<Value>(_ values: [Value]) -> Data {
        return values.withUnsafeBytes { Data($0) }
    }

    private func assertEqual(_ a: SIMD3<Float>, _ b: SIMD3<Float>, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(simd_distance(a, b), 1e-4, "\(a) is not \(b)", file: file, line: line)
    }
}
