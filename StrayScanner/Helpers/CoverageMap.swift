import ARKit
import Foundation
import simd

enum CoverageState: UInt8 {
    case none = 0
    case partial = 1
    case complete = 2
}

struct Box {
    var low = SIMD3<Float>(repeating: .infinity)
    var high = SIMD3<Float>(repeating: -.infinity)

    var isEmpty: Bool {
        return !(low.x <= high.x)
    }

    var corners: [SIMD3<Float>] {
        return (0..<8).map { i in
            SIMD3<Float>(i & 1 == 0 ? low.x : high.x,
                         i & 2 == 0 ? low.y : high.y,
                         i & 4 == 0 ? low.z : high.z)
        }
    }

    mutating func extend(_ point: SIMD3<Float>) {
        low = simd_min(low, point)
        high = simd_max(high, point)
    }

    func expanded(by margin: Float) -> Box {
        return Box(low: low - SIMD3<Float>(repeating: margin), high: high + SIMD3<Float>(repeating: margin))
    }

    func intersects(_ other: Box) -> Bool {
        return low.x <= other.high.x && other.low.x <= high.x
            && low.y <= other.high.y && other.low.y <= high.y
            && low.z <= other.high.z && other.low.z <= high.z
    }
}

/// A subsampled depth image with its camera. It holds copies, so the ARFrame can go.
struct DepthSamples {
    let width: Int
    let height: Int
    /// Metres along the camera axis, row by row.
    let depths: [Float]
    /// ARConfidenceLevel, 0 to 2.
    let confidences: [UInt8]
    /// Scaled to the grid of samples.
    let intrinsics: simd_float3x3
    let cameraTransform: simd_float4x4
    let time: TimeInterval

    /// The point of the world that a pixel shows. ARKit's camera looks along -z with y up,
    /// while the rows of the image go down.
    static func unproject(pixel: SIMD2<Float>, depth: Float, intrinsics: simd_float3x3, cameraTransform: simd_float4x4) -> SIMD3<Float> {
        let x = (pixel.x - intrinsics.columns.2.x) / intrinsics.columns.0.x * depth
        let y = (pixel.y - intrinsics.columns.2.y) / intrinsics.columns.1.y * depth
        let world = cameraTransform * SIMD4<Float>(x, -y, -depth, 1)
        return SIMD3<Float>(world.x, world.y, world.z)
    }
}

extension DepthSamples {
    static let gridWidth = 64

    /// The phase moves the grid inside its cells, so that successive frames fill the gaps between distant samples.
    init?(depthMap: CVPixelBuffer, confidenceMap: CVPixelBuffer, intrinsics: simd_float3x3, imageResolution: CGSize,
          cameraTransform: simd_float4x4, time: TimeInterval, phase: Int) {
        guard CVPixelBufferGetPixelFormatType(depthMap) == kCVPixelFormatType_DepthFloat32,
              CVPixelBufferGetPixelFormatType(confidenceMap) == kCVPixelFormatType_OneComponent8,
              imageResolution.width > 0, imageResolution.height > 0 else { return nil }
        let mapWidth = CVPixelBufferGetWidth(depthMap)
        let mapHeight = CVPixelBufferGetHeight(depthMap)
        guard CVPixelBufferGetWidth(confidenceMap) == mapWidth, CVPixelBufferGetHeight(confidenceMap) == mapHeight else { return nil }

        let step = max(1, mapWidth / DepthSamples.gridWidth)
        let width = mapWidth / step
        let height = mapHeight / step
        let cell = (phase * 5) % (step * step)
        let offsetX = cell % step
        let offsetY = cell / step

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        CVPixelBufferLockBaseAddress(confidenceMap, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(confidenceMap, .readOnly)
            CVPixelBufferUnlockBaseAddress(depthMap, .readOnly)
        }
        guard let depthBase = CVPixelBufferGetBaseAddress(depthMap),
              let confidenceBase = CVPixelBufferGetBaseAddress(confidenceMap) else { return nil }
        let depthRowBytes = CVPixelBufferGetBytesPerRow(depthMap)
        let confidenceRowBytes = CVPixelBufferGetBytesPerRow(confidenceMap)

        var depths: [Float] = []
        var confidences: [UInt8] = []
        depths.reserveCapacity(width * height)
        confidences.reserveCapacity(width * height)
        for row in 0..<height {
            let y = row * step + offsetY
            let depthRow = depthBase + y * depthRowBytes
            let confidenceRow = confidenceBase + y * confidenceRowBytes
            for column in 0..<width {
                let x = column * step + offsetX
                depths.append(depthRow.load(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self))
                confidences.append(confidenceRow.load(fromByteOffset: x, as: UInt8.self))
            }
        }

        let scaleX = Float(mapWidth) / Float(imageResolution.width) / Float(step)
        let scaleY = Float(mapHeight) / Float(imageResolution.height) / Float(step)
        var scaled = intrinsics
        scaled.columns.0.x *= scaleX
        scaled.columns.1.y *= scaleY
        scaled.columns.2.x = intrinsics.columns.2.x * scaleX - Float(offsetX) / Float(step)
        scaled.columns.2.y = intrinsics.columns.2.y * scaleY - Float(offsetY) / Float(step)

        self.init(width: width, height: height, depths: depths, confidences: confidences,
                  intrinsics: scaled, cameraTransform: cameraTransform, time: time)
    }

    init?(frame: ARFrame, phase: Int) {
        guard let sceneDepth = frame.sceneDepth, let confidenceMap = sceneDepth.confidenceMap else { return nil }
        self.init(depthMap: sceneDepth.depthMap, confidenceMap: confidenceMap,
                  intrinsics: frame.camera.intrinsics, imageResolution: frame.camera.imageResolution,
                  cameraTransform: frame.camera.transform, time: frame.timestamp, phase: phase)
    }
}

/// Counts how many times the recording saw each place. Not thread safe: use it from one queue.
///
/// A voxel has two sides, because the two faces of a thin wall are closer to each other than the tolerance.
/// Without the sides, one room would make the other side of its walls look scanned.
final class CoverageMap {
    static let voxelSize: Float = 0.05
    static let completeCount: UInt8 = 3
    static let depthRange: ClosedRange<Float> = 0.2...4.0
    static let highConfidence: UInt8 = 2

    private static let newObservationDistance: Float = 0.05
    private static let newObservationAngle: Float = 5 * .pi / 180
    private static let newObservationDelay: TimeInterval = 0.3
    /// Under this cosine, a normal does not tell one side of the voxel from the other.
    private static let sideMargin: Float = 0.3

    private struct Voxel {
        var normal: SIMD3<Float>
        var front: UInt8 = 0
        var back: UInt8 = 0
        var frontObservation: UInt32 = 0
        var backObservation: UInt32 = 0
    }

    /// The centre comes first: it is the most likely to end the search.
    private static let neighbourhood: [SIMD3<Int32>] = {
        var offsets: [SIMD3<Int32>] = [SIMD3<Int32>(0, 0, 0)]
        for x: Int32 in -1...1 {
            for y: Int32 in -1...1 {
                for z: Int32 in -1...1 where x != 0 || y != 0 || z != 0 {
                    offsets.append(SIMD3<Int32>(x, y, z))
                }
            }
        }
        return offsets
    }()

    private var voxels: [Int64: Voxel] = [:]
    private var observation: UInt32 = 0
    private var observationCamera = matrix_identity_float4x4
    private var observationTime: TimeInterval = 0
    private var changed = Box()

    func integrate(_ samples: DepthSamples) {
        guard samples.depths.count == samples.width * samples.height,
              samples.confidences.count == samples.depths.count else { return }
        startObservationIfNeeded(camera: samples.cameraTransform, time: samples.time)

        let points: [SIMD3<Float>?] = samples.depths.indices.map { i in
            let depth = samples.depths[i]
            guard samples.confidences[i] >= CoverageMap.highConfidence, CoverageMap.depthRange.contains(depth) else { return nil }
            let pixel = SIMD2<Float>(Float(i % samples.width), Float(i / samples.width))
            return DepthSamples.unproject(pixel: pixel, depth: depth, intrinsics: samples.intrinsics, cameraTransform: samples.cameraTransform)
        }
        let translation = samples.cameraTransform.columns.3
        let camera = SIMD3<Float>(translation.x, translation.y, translation.z)
        for i in points.indices {
            guard let point = points[i], let cell = CoverageMap.cell(of: point) else { continue }
            let toCamera = simd_normalize(camera - point)
            let normal = CoverageMap.surfaceNormal(at: i, width: samples.width, points: points, depth: samples.depths[i], toCamera: toCamera) ?? toCamera
            observe(CoverageMap.key(cell), normal: normal)
            changed.extend(point)
        }
    }

    /// The mesh and the depth differ by a few centimetres, so the direct neighbours count too.
    func state(at point: SIMD3<Float>, normal: SIMD3<Float>) -> CoverageState {
        guard let cell = CoverageMap.cell(of: point) else { return .none }
        var best: UInt8 = 0
        for offset in CoverageMap.neighbourhood {
            guard let voxel = voxels[CoverageMap.key(cell &+ offset)] else { continue }
            let side = simd_dot(normal, voxel.normal)
            let count: UInt8
            if side > CoverageMap.sideMargin {
                count = voxel.front
            } else if side < -CoverageMap.sideMargin {
                count = voxel.back
            } else {
                count = max(voxel.front, voxel.back)
            }
            best = max(best, count)
            if best >= CoverageMap.completeCount { return .complete }
        }
        return best == 0 ? .none : .partial
    }

    /// Writes back a known state at another place. See ScanMesh.set.
    func restore(_ state: CoverageState, at point: SIMD3<Float>, normal: SIMD3<Float>) {
        guard state != .none, let cell = CoverageMap.cell(of: point) else { return }
        let count = state == .complete ? CoverageMap.completeCount : 1
        let key = CoverageMap.key(cell)
        var voxel = voxels[key] ?? Voxel(normal: normal)
        if simd_dot(normal, voxel.normal) >= 0 {
            voxel.front = max(voxel.front, count)
        } else {
            voxel.back = max(voxel.back, count)
        }
        voxels[key] = voxel
        changed.extend(point)
    }

    /// The region that changed since the last call.
    func takeChangedRegion() -> Box {
        defer { changed = Box() }
        return changed
    }

    private func startObservationIfNeeded(camera: simd_float4x4, time: TimeInterval) {
        if observation > 0 {
            let moved = simd_distance(camera.columns.3, observationCamera.columns.3)
            // The trace of the rotation part is 1 + 2 cos(angle).
            let trace = simd_dot(observationCamera.columns.0, camera.columns.0)
                + simd_dot(observationCamera.columns.1, camera.columns.1)
                + simd_dot(observationCamera.columns.2, camera.columns.2)
            let angle = acos(min(1, max(-1, (trace - 1) / 2)))
            // The margin absorbs the rounding of the timestamps.
            let waited = time - observationTime >= CoverageMap.newObservationDelay - 0.001
            guard moved >= CoverageMap.newObservationDistance || angle >= CoverageMap.newObservationAngle || waited else { return }
        }
        observation += 1
        observationCamera = camera
        observationTime = time
    }

    private func observe(_ key: Int64, normal: SIMD3<Float>) {
        var voxel = voxels[key] ?? Voxel(normal: normal)
        if simd_dot(normal, voxel.normal) >= 0 {
            guard voxel.frontObservation != observation else { return }
            voxel.frontObservation = observation
            voxel.front = min(voxel.front + 1, CoverageMap.completeCount)
        } else {
            guard voxel.backObservation != observation else { return }
            voxel.backObservation = observation
            voxel.back = min(voxel.back + 1, CoverageMap.completeCount)
        }
        voxels[key] = voxel
    }

    /// Nil at the edge of an object, where the neighbours of a sample are on another surface.
    private static func surfaceNormal(at index: Int, width: Int, points: [SIMD3<Float>?], depth: Float, toCamera: SIMD3<Float>) -> SIMD3<Float>? {
        guard let point = points[index] else { return nil }
        let limit = depth * 0.1
        func step(_ offset: Int, _ hasNext: Bool, _ hasPrevious: Bool) -> SIMD3<Float>? {
            if hasNext, let next = points[index + offset], simd_distance(next, point) < limit { return next - point }
            if hasPrevious, let previous = points[index - offset], simd_distance(previous, point) < limit { return point - previous }
            return nil
        }
        let column = index % width
        guard let right = step(1, column + 1 < width, column > 0),
              let down = step(width, index + width < points.count, index >= width) else { return nil }
        let cross = simd_cross(right, down)
        let length = simd_length(cross)
        guard length > 1e-9 else { return nil }
        let normal = cross / length
        return simd_dot(normal, toCamera) < 0 ? -normal : normal
    }

    private static func cell(of point: SIMD3<Float>) -> SIMD3<Int32>? {
        // Also false for NaN, which would crash the conversion to Int32.
        guard abs(point.x) < 10_000, abs(point.y) < 10_000, abs(point.z) < 10_000 else { return nil }
        let scaled = point / voxelSize
        return SIMD3<Int32>(Int32(scaled.x.rounded(.down)), Int32(scaled.y.rounded(.down)), Int32(scaled.z.rounded(.down)))
    }

    private static func key(_ cell: SIMD3<Int32>) -> Int64 {
        let mask: Int64 = 0x1F_FFFF
        return (Int64(cell.x) & mask) << 42 | (Int64(cell.y) & mask) << 21 | (Int64(cell.z) & mask)
    }
}
