import ARKit
import Foundation
import Metal
import simd

/// One block of the ARKit mesh, in plain arrays. The vertices are local to the transform.
struct MeshChunk {
    let vertices: [SIMD3<Float>]
    let normals: [SIMD3<Float>]
    /// Three indices for each triangle, counterclockwise when seen from the side of the normals.
    let faces: [UInt32]
    let transform: simd_float4x4
    /// One third of the area of the triangles around each vertex, in square metres.
    let vertexAreas: [Float]
    let bounds: Box

    /// Drops the triangles with an index out of range. Without a normal for each vertex,
    /// the normals come from the order of the vertices in the triangles.
    init(vertices: [SIMD3<Float>], normals: [SIMD3<Float>], faces: [UInt32], transform: simd_float4x4) {
        let hasNormals = normals.count == vertices.count
        var orientedFaces: [UInt32] = []
        orientedFaces.reserveCapacity(faces.count)
        var areas = [Float](repeating: 0, count: vertices.count)
        var computedNormals = [SIMD3<Float>](repeating: .zero, count: hasNormals ? 0 : vertices.count)

        for face in 0..<(faces.count / 3) {
            let a = faces[face * 3]
            var b = faces[face * 3 + 1]
            var c = faces[face * 3 + 2]
            guard Int(a) < vertices.count, Int(b) < vertices.count, Int(c) < vertices.count else { continue }
            let origin = vertices[Int(a)]
            let cross = simd_cross(vertices[Int(b)] - origin, vertices[Int(c)] - origin)
            let share = simd_length(cross) / 6
            areas[Int(a)] += share
            areas[Int(b)] += share
            areas[Int(c)] += share
            if hasNormals {
                let outside = normals[Int(a)] + normals[Int(b)] + normals[Int(c)]
                if simd_dot(cross, outside) < 0 { swap(&b, &c) }
            } else {
                computedNormals[Int(a)] += cross
                computedNormals[Int(b)] += cross
                computedNormals[Int(c)] += cross
            }
            orientedFaces.append(a)
            orientedFaces.append(b)
            orientedFaces.append(c)
        }

        var bounds = Box()
        for vertex in vertices { bounds.extend(vertex) }

        self.vertices = vertices
        self.normals = hasNormals ? normals : computedNormals.map { normal in
            let length = simd_length(normal)
            return length > 0 ? normal / length : normal
        }
        self.faces = orientedFaces
        self.transform = transform
        self.vertexAreas = areas
        self.bounds = bounds
    }

    func worldPoint(_ index: Int, transform: simd_float4x4) -> SIMD3<Float> {
        return MeshChunk.transform(vertices[index], by: transform)
    }

    func worldNormal(_ index: Int, transform: simd_float4x4) -> SIMD3<Float> {
        let normal = normals[index]
        let world = transform * SIMD4<Float>(normal.x, normal.y, normal.z, 0)
        return SIMD3<Float>(world.x, world.y, world.z)
    }

    static func transform(_ point: SIMD3<Float>, by transform: simd_float4x4) -> SIMD3<Float> {
        let world = transform * SIMD4<Float>(point.x, point.y, point.z, 1)
        return SIMD3<Float>(world.x, world.y, world.z)
    }
}

extension MeshChunk {
    init(anchor: ARMeshAnchor) {
        let geometry = anchor.geometry
        self.init(vertices: geometry.vertices.coverageVectors(),
                  normals: geometry.normals.coverageVectors(),
                  faces: geometry.faces.coverageIndices(),
                  transform: anchor.transform)
    }
}

private extension ARGeometrySource {
    func coverageVectors() -> [SIMD3<Float>] {
        guard format == .float3, count > 0 else { return [] }
        let base = buffer.contents() + offset
        return (0..<count).map { i in
            let element = base + i * stride
            return SIMD3<Float>(element.load(as: Float.self),
                                element.load(fromByteOffset: 4, as: Float.self),
                                element.load(fromByteOffset: 8, as: Float.self))
        }
    }
}

private extension ARGeometryElement {
    func coverageIndices() -> [UInt32] {
        guard primitiveType == .triangle, count > 0 else { return [] }
        let total = count * indexCountPerPrimitive
        let base = buffer.contents()
        switch bytesPerIndex {
            case 4: return (0..<total).map { base.load(fromByteOffset: $0 * 4, as: UInt32.self) }
            case 2: return (0..<total).map { UInt32(base.load(fromByteOffset: $0 * 2, as: UInt16.self)) }
            default: return []
        }
    }
}

/// The mesh with a coverage state for each vertex. Not thread safe: use it from one queue.
final class ScanMesh {
    final class Entry {
        fileprivate(set) var chunk: MeshChunk
        fileprivate(set) var states: [CoverageState] = []
        fileprivate var completeArea: Float = 0
        fileprivate var totalArea: Float = 0
        /// Where the chunk was when the coverage map last matched it.
        fileprivate var alignedTransform: simd_float4x4
        fileprivate var worldBounds = Box()
        fileprivate var isNew = true

        fileprivate init(chunk: MeshChunk) {
            self.chunk = chunk
            self.alignedTransform = chunk.transform
        }
    }

    private(set) var entries: [UUID: Entry] = [:]

    var completeArea: Float {
        return entries.values.reduce(0) { $0 + $1.completeArea }
    }

    var totalArea: Float {
        return entries.values.reduce(0) { $0 + $1.totalArea }
    }

    /// ARKit moves the anchors when it corrects the drift. The coverage follows them: what was scanned stays scanned.
    func set(_ chunk: MeshChunk, for id: UUID, map: CoverageMap) {
        let entry: Entry
        if let existing = entries[id] {
            entry = existing
            let moved = entry.chunk.bounds.isEmpty ? 0 : entry.chunk.bounds.corners.map { corner in
                simd_distance(MeshChunk.transform(corner, by: entry.alignedTransform), MeshChunk.transform(corner, by: chunk.transform))
            }.max() ?? 0
            if moved > CoverageMap.voxelSize / 2 {
                for i in entry.states.indices {
                    map.restore(entry.states[i],
                                at: entry.chunk.worldPoint(i, transform: chunk.transform),
                                normal: entry.chunk.worldNormal(i, transform: chunk.transform))
                }
                entry.alignedTransform = chunk.transform
            }
            entry.chunk = chunk
            entry.states = []
            entry.isNew = true
        } else {
            entry = Entry(chunk: chunk)
            entries[id] = entry
        }
        entry.totalArea = chunk.vertexAreas.reduce(0, +)
        entry.worldBounds = Box()
        for corner in chunk.bounds.corners where !chunk.bounds.isEmpty {
            entry.worldBounds.extend(MeshChunk.transform(corner, by: chunk.transform))
        }
    }

    func remove(_ id: UUID) {
        entries[id] = nil
    }

    /// Updates the states and returns the chunks to draw again.
    func refresh(with map: CoverageMap) -> [UUID] {
        // The region holds points, and a point changes the state up to two voxels away.
        let region = map.takeChangedRegion().expanded(by: CoverageMap.voxelSize * 2)
        var changed: [UUID] = []
        for (id, entry) in entries where entry.isNew || entry.worldBounds.intersects(region) {
            if updateStates(of: entry, map: map) || entry.isNew {
                changed.append(id)
            }
            entry.isNew = false
        }
        return changed
    }

    private func updateStates(of entry: Entry, map: CoverageMap) -> Bool {
        let chunk = entry.chunk
        var states = entry.states.count == chunk.vertices.count ? entry.states : [CoverageState](repeating: .none, count: chunk.vertices.count)
        var didChange = false
        var completeArea: Float = 0
        for i in states.indices {
            // The coverage never goes down, so a complete vertex needs no new search.
            if states[i] != .complete {
                let state = map.state(at: chunk.worldPoint(i, transform: chunk.transform), normal: chunk.worldNormal(i, transform: chunk.transform))
                if state != states[i] {
                    states[i] = state
                    didChange = true
                }
            }
            if states[i] == .complete { completeArea += chunk.vertexAreas[i] }
        }
        entry.states = states
        entry.completeArea = completeArea
        return didChange
    }
}

/// Connects the recording, the coverage and the drawing. Call it from the main thread:
/// the heavy work runs on its own queue, and the result comes back as a new snapshot.
final class CoverageTracker {
    struct Snapshot {
        var chunks: [CoverageChunk] = []
        var completeArea: Float = 0
        var totalArea: Float = 0

        var progressText: String {
            guard totalArea > 0 else { return "0 m² scanned" }
            // Rounded down, so that 100 % means complete.
            let percentage = Int(min(1, completeArea / totalArea) * 100)
            return "\(Int(completeArea.rounded(.down))) m² scanned · \(percentage) % complete"
        }
    }

    private static let integrationInterval: TimeInterval = 0.1
    private static let refreshInterval: TimeInterval = 0.2
    /// The timestamps of the frames are not exact multiples of the intervals.
    private static let timeMargin: TimeInterval = 0.005

    private(set) var snapshot = Snapshot()
    var onUpdate: ((Snapshot) -> Void)?

    private let device: MTLDevice
    private let queue = DispatchQueue(label: "coverageQueue", qos: .userInitiated)
    private var pendingAnchors: [UUID: ARMeshAnchor] = [:]
    private var removedAnchors: Set<UUID> = []
    private var lastIntegration: TimeInterval = -.infinity
    private var lastRefresh: TimeInterval = -.infinity
    private var phase = 0
    private var isRefreshing = false

    // Only used on the queue.
    private let map = CoverageMap()
    private let mesh = ScanMesh()
    private var chunks: [UUID: CoverageChunk] = [:]

    init(device: MTLDevice, anchors: [ARMeshAnchor]) {
        self.device = device
        meshChanged(anchors)
    }

    func meshChanged(_ anchors: [ARAnchor]) {
        for case let anchor as ARMeshAnchor in anchors {
            pendingAnchors[anchor.identifier] = anchor
            removedAnchors.remove(anchor.identifier)
        }
    }

    func meshRemoved(_ anchors: [ARAnchor]) {
        for case let anchor as ARMeshAnchor in anchors {
            pendingAnchors[anchor.identifier] = nil
            removedAnchors.insert(anchor.identifier)
        }
    }

    /// Call it only for a frame that goes into the recording.
    func add(frame: ARFrame) {
        // While the tracking is limited, the pose is not good enough to call a place scanned.
        guard case .normal = frame.camera.trackingState,
              frame.timestamp - lastIntegration >= CoverageTracker.integrationInterval - CoverageTracker.timeMargin,
              let samples = DepthSamples(frame: frame, phase: phase) else { return }
        lastIntegration = frame.timestamp
        phase += 1
        queue.async { self.map.integrate(samples) }
    }

    func refresh(at time: TimeInterval) {
        guard !isRefreshing, time - lastRefresh >= CoverageTracker.refreshInterval - CoverageTracker.timeMargin else { return }
        isRefreshing = true
        lastRefresh = time
        let updated = pendingAnchors
        let removed = removedAnchors
        pendingAnchors = [:]
        removedAnchors = []
        queue.async {
            let snapshot = self.makeSnapshot(updated: updated, removed: removed)
            DispatchQueue.main.async {
                self.snapshot = snapshot
                self.isRefreshing = false
                self.onUpdate?(snapshot)
            }
        }
    }

    private func makeSnapshot(updated: [UUID: ARMeshAnchor], removed: Set<UUID>) -> Snapshot {
        for id in removed {
            mesh.remove(id)
            chunks[id] = nil
        }
        for (id, anchor) in updated {
            mesh.set(MeshChunk(anchor: anchor), for: id, map: map)
        }
        for id in mesh.refresh(with: map) {
            guard let entry = mesh.entries[id] else { continue }
            // New buffers each time: the GPU can still read the old ones.
            chunks[id] = CoverageChunk(device: device, chunk: entry.chunk, states: entry.states)
        }
        return Snapshot(chunks: Array(chunks.values), completeArea: mesh.completeArea, totalArea: mesh.totalArea)
    }
}
