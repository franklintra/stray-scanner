import Foundation
import CoreVideo
import simd

/// Coloured points, at most one in each cube of 1 cm. A point is the average of what fell in its cube.
struct VoxelCloud {
    // Packed floats: 28 bytes, where two SIMD3<Float> and a count take 48.
    struct Point {
        var x: Float
        var y: Float
        var z: Float
        var red: Float
        var green: Float
        var blue: Float
        var count: UInt32
    }

    static let voxelSize: Float = 0.01

    let maximumPoints: Int
    private(set) var points: [Point] = []
    /// True as soon as one point had no place.
    private(set) var isFull = false
    private var indexOfVoxel: [Int64: Int32] = [:]

    /// 3 million points take about 200 MB of memory.
    init(maximumPoints: Int = 3_000_000) {
        self.maximumPoints = maximumPoints
    }

    /// The colour goes from 0 to 255.
    mutating func add(position: SIMD3<Float>, color: SIMD3<Float>) {
        guard let voxel = VoxelCloud.voxel(position) else { return }
        if let index = indexOfVoxel[voxel] {
            points[Int(index)].average(position, color)
        } else if points.count < maximumPoints {
            indexOfVoxel[voxel] = Int32(points.count)
            points.append(Point(x: position.x, y: position.y, z: position.z, red: color.x, green: color.y, blue: color.z, count: 1))
        } else {
            isFull = true
        }
    }

    /// Packs the three voxel coordinates in 21 bits each, enough for 10 km on each side of the origin.
    private static func voxel(_ position: SIMD3<Float>) -> Int64? {
        let limit: Float = 1_000_000
        var key: Int64 = 0
        for axis in 0..<3 {
            let cell = (position[axis] / voxelSize).rounded(.down)
            guard abs(cell) < limit else { return nil } // Also refuses NaN.
            key = key << 21 | (Int64(cell) + Int64(limit))
        }
        return key
    }
}

private extension VoxelCloud.Point {
    mutating func average(_ position: SIMD3<Float>, _ color: SIMD3<Float>) {
        count += 1
        let weight = 1 / Float(count)
        x += (position.x - x) * weight
        y += (position.y - y) * weight
        z += (position.z - z) * weight
        red += (color.x - red) * weight
        green += (color.y - green) * weight
        blue += (color.z - blue) * weight
    }
}

/// Builds the point cloud during the recording, on its own queue of low priority.
final class PointCloudBuilder {
    struct Summary {
        let pointCount: Int
        let isFull: Bool
    }

    // Just under 1/5 s, so that the jitter of the camera clock does not skip one frame more.
    private static let interval: TimeInterval = 0.19
    private static let depthRange: ClosedRange<Float> = 0.2...5.0
    private static let highConfidence: UInt8 = 2

    private let queue = DispatchQueue(label: "pointCloudQueue", qos: .utility, autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private var isBusy = false
    private var lastTimestamp: TimeInterval?
    private var cloud = VoxelCloud()

    /// Returns at once. Skips the frame when the previous one is still in work, so that no more than
    /// one camera buffer is kept. Call it from one queue.
    func add(_ sample: FrameSample) {
        // The pose of a frame with limited tracking can be wrong, and a wrong pose smears the cloud.
        guard !sample.tracking.isLimited else { return }
        if let last = lastTimestamp, sample.timestamp - last < PointCloudBuilder.interval { return }
        lock.lock()
        let wasBusy = isBusy
        isBusy = true
        lock.unlock()
        guard !wasBusy else { return }

        lastTimestamp = sample.timestamp
        queue.async {
            PointCloudBuilder.add(sample, to: &self.cloud)
            self.lock.lock()
            self.isBusy = false
            self.lock.unlock()
        }
    }

    /// Waits for the frame in work, then writes the file. Without any point, it writes none.
    func finish(to url: URL) throws -> Summary {
        return try queue.sync {
            if !cloud.points.isEmpty {
                try PLYWriter.write(points: cloud.points, to: url)
            }
            return Summary(pointCount: cloud.points.count, isFull: cloud.isFull)
        }
    }

    /// The intrinsics of the camera image, scaled to an image of another size.
    static func scale(_ intrinsics: simd_float3x3, x: Float, y: Float) -> simd_float3x3 {
        return simd_float3x3(diagonal: SIMD3<Float>(x, y, 1)) * intrinsics
    }

    /// The world position of the centre of a depth pixel. The principal point counts from the top left
    /// corner of the image, so the centre of pixel (0, 0) is (0.5, 0.5). In the camera space of ARKit,
    /// y goes up and the camera looks along -z.
    static func unproject(column: Int, row: Int, depth: Float, intrinsics: simd_float3x3, cameraTransform: simd_float4x4) -> SIMD3<Float> {
        let x = (Float(column) + 0.5 - intrinsics.columns.2.x) / intrinsics.columns.0.x * depth
        let y = (Float(row) + 0.5 - intrinsics.columns.2.y) / intrinsics.columns.1.y * depth
        let world = cameraTransform * simd_float4(x, -y, -depth, 1)
        return SIMD3<Float>(world.x, world.y, world.z)
    }

    /// Full range BT.601, the format of the ARKit camera image.
    static func rgb(luma: UInt8, cb: UInt8, cr: UInt8) -> SIMD3<Float> {
        let y = Float(luma)
        let b = Float(cb) - 128
        let r = Float(cr) - 128
        let color = SIMD3<Float>(y + 1.402 * r, y - 0.344136 * b - 0.714136 * r, y + 1.772 * b)
        return color.clamped(lowerBound: SIMD3<Float>(repeating: 0), upperBound: SIMD3<Float>(repeating: 255))
    }

    static func add(_ sample: FrameSample, to cloud: inout VoxelCloud) {
        let depth = sample.depth
        let confidence = sample.confidence
        let image = sample.image
        let width = CVPixelBufferGetWidth(depth)
        let height = CVPixelBufferGetHeight(depth)
        guard CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32,
              CVPixelBufferGetPixelFormatType(confidence) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetWidth(confidence) == width, CVPixelBufferGetHeight(confidence) == height else {
            print("The point cloud cannot read this frame.")
            return
        }
        let buffers = [depth, confidence, image]
        buffers.forEach { CVPixelBufferLockBaseAddress($0, .readOnly) }
        defer { buffers.forEach { CVPixelBufferUnlockBaseAddress($0, .readOnly) } }
        guard let depthBase = CVPixelBufferGetBaseAddress(depth),
              let confidenceBase = CVPixelBufferGetBaseAddress(confidence),
              let lumaBase = CVPixelBufferGetBaseAddressOfPlane(image, 0),
              let chromaBase = CVPixelBufferGetBaseAddressOfPlane(image, 1) else { return }
        let depthStride = CVPixelBufferGetBytesPerRow(depth)
        let confidenceStride = CVPixelBufferGetBytesPerRow(confidence)
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(image, 1)
        let imageWidth = CVPixelBufferGetWidth(image)
        let imageHeight = CVPixelBufferGetHeight(image)
        let intrinsics = scale(sample.intrinsics, x: Float(width) / Float(imageWidth), y: Float(height) / Float(imageHeight))

        for row in 0..<height {
            let depthRow = (depthBase + row * depthStride).assumingMemoryBound(to: Float32.self)
            let confidenceRow = (confidenceBase + row * confidenceStride).assumingMemoryBound(to: UInt8.self)
            let imageRow = (2 * row + 1) * imageHeight / (2 * height)
            let lumaRow = (lumaBase + imageRow * lumaStride).assumingMemoryBound(to: UInt8.self)
            let chromaRow = (chromaBase + imageRow / 2 * chromaStride).assumingMemoryBound(to: UInt8.self)
            for column in 0..<width where confidenceRow[column] == highConfidence && depthRange.contains(depthRow[column]) {
                let imageColumn = (2 * column + 1) * imageWidth / (2 * width)
                let chroma = imageColumn / 2 * 2
                cloud.add(
                    position: unproject(column: column, row: row, depth: depthRow[column], intrinsics: intrinsics, cameraTransform: sample.cameraTransform),
                    color: rgb(luma: lumaRow[imageColumn], cb: chromaRow[chroma], cr: chromaRow[chroma + 1])
                )
            }
        }
    }
}
