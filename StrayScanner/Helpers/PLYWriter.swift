import Foundation
import ARKit
import Metal
import simd

/// A copy of the buffers of one ARMeshAnchor, in the coordinates of the anchor.
/// It holds raw bytes, so that the copy on the main thread stays short.
struct MeshPart {
    var transform: simd_float4x4
    /// Three Float32 at the start of every `vertexStride` bytes.
    var vertexBytes: Data
    var vertexStride: Int
    var vertexCount: Int
    /// Three indices of `bytesPerIndex` bytes for each triangle.
    var indexBytes: Data
    var bytesPerIndex: Int
    var faceCount: Int
    /// One byte at the start of every `classStride` bytes, for each triangle.
    var classBytes: Data?
    var classStride: Int
}

extension MeshPart {
    init?(anchor: ARMeshAnchor) {
        let vertices = anchor.geometry.vertices
        let faces = anchor.geometry.faces
        guard vertices.format == .float3, faces.primitiveType == .triangle, faces.indexCountPerPrimitive == 3 else {
            return nil
        }
        transform = anchor.transform
        vertexBytes = MeshPart.copy(vertices.buffer, offset: vertices.offset, count: vertices.count * vertices.stride)
        vertexStride = vertices.stride
        vertexCount = vertices.count
        indexBytes = MeshPart.copy(faces.buffer, offset: 0, count: faces.count * 3 * faces.bytesPerIndex)
        bytesPerIndex = faces.bytesPerIndex
        faceCount = faces.count
        classBytes = nil
        classStride = 1
        if let classes = anchor.geometry.classification, classes.format == .uchar, classes.count == faces.count {
            classBytes = MeshPart.copy(classes.buffer, offset: classes.offset, count: classes.count * classes.stride)
            classStride = classes.stride
        }
    }

    private static func copy(_ buffer: MTLBuffer, offset: Int, count: Int) -> Data {
        let available = min(count, buffer.length - offset)
        guard available > 0 else { return Data() }
        return Data(bytes: buffer.contents() + offset, count: available)
    }
}

/// All the parts as one mesh in world coordinates, in metres.
struct WorldMesh {
    private(set) var vertices: [SIMD3<Float>] = []
    private(set) var faces: [SIMD3<Int32>] = []
    /// One ARMeshClassification value for each face, or nil when no part has a classification.
    private(set) var classes: [UInt8]?

    init(parts: [MeshPart]) {
        if parts.contains(where: { $0.classBytes != nil }) {
            classes = []
        }
        for part in parts {
            append(part)
        }
    }

    private mutating func append(_ part: MeshPart) {
        guard part.vertexStride >= 12, part.classStride >= 1, part.bytesPerIndex == 2 || part.bytesPerIndex == 4 else { return }
        let firstVertex = Int32(vertices.count)
        part.vertexBytes.withUnsafeBytes { bytes in
            for i in 0..<part.vertexCount {
                let start = i * part.vertexStride
                guard start + 12 <= bytes.count else { break }
                let local = simd_float4(
                    bytes.loadUnaligned(fromByteOffset: start, as: Float.self),
                    bytes.loadUnaligned(fromByteOffset: start + 4, as: Float.self),
                    bytes.loadUnaligned(fromByteOffset: start + 8, as: Float.self),
                    1
                )
                let world = part.transform * local
                vertices.append(SIMD3<Float>(world.x, world.y, world.z))
            }
        }
        let partVertexCount = Int32(vertices.count) - firstVertex
        part.indexBytes.withUnsafeBytes { bytes in
            for i in 0..<part.faceCount {
                let start = i * 3 * part.bytesPerIndex
                guard start + 3 * part.bytesPerIndex <= bytes.count else { break }
                var face = SIMD3<Int32>(repeating: 0)
                for corner in 0..<3 {
                    let offset = start + corner * part.bytesPerIndex
                    face[corner] = part.bytesPerIndex == 4
                        ? Int32(truncatingIfNeeded: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                        : Int32(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                }
                guard (0..<3).allSatisfy({ face[$0] >= 0 && face[$0] < partVertexCount }) else { continue }
                faces.append(face &+ SIMD3<Int32>(repeating: firstVertex))
                classes?.append(part.classValue(i))
            }
        }
    }
}

private extension MeshPart {
    func classValue(_ face: Int) -> UInt8 {
        guard let classBytes = classBytes, face * classStride < classBytes.count else { return 0 }
        return classBytes[classBytes.startIndex + face * classStride]
    }
}

/// Binary little-endian PLY files.
enum PLYWriter {
    static func write(points: [VoxelCloud.Point], to url: URL) throws {
        let header = [
            "element vertex \(points.count)",
            "property float x", "property float y", "property float z",
            "property uchar red", "property uchar green", "property uchar blue"
        ]
        try write(header: header, to: url) { file in
            for point in points {
                file.add(point.x)
                file.add(point.y)
                file.add(point.z)
                file.add(byte(point.red))
                file.add(byte(point.green))
                file.add(byte(point.blue))
                try file.flushIfLarge()
            }
        }
    }

    static func write(mesh: WorldMesh, to url: URL) throws {
        var header = [
            "element vertex \(mesh.vertices.count)",
            "property float x", "property float y", "property float z",
            "element face \(mesh.faces.count)",
            "property list uchar int vertex_indices"
        ]
        if mesh.classes != nil {
            header.append("property uchar classification")
        }
        try write(header: header, to: url) { file in
            for vertex in mesh.vertices {
                file.add(vertex.x)
                file.add(vertex.y)
                file.add(vertex.z)
                try file.flushIfLarge()
            }
            for (i, face) in mesh.faces.enumerated() {
                file.add(UInt8(3))
                file.add(face.x)
                file.add(face.y)
                file.add(face.z)
                if let classes = mesh.classes {
                    file.add(classes[i])
                }
                try file.flushIfLarge()
            }
        }
    }

    private static func byte(_ value: Float) -> UInt8 {
        return UInt8(min(max(value.rounded(), 0), 255))
    }

    /// Leaves no half-written file behind.
    private static func write(header: [String], to url: URL, body: (inout BufferedFile) throws -> Void) throws {
        do {
            try Data().write(to: url)
            var file = BufferedFile(handle: try FileHandle(forWritingTo: url))
            defer { try? file.handle.close() }
            file.add((["ply", "format binary_little_endian 1.0"] + header + ["end_header"]).joined(separator: "\n") + "\n")
            try body(&file)
            try file.flush()
        } catch let error {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}

private struct BufferedFile {
    let handle: FileHandle
    private var bytes: [UInt8] = []

    init(handle: FileHandle) {
        self.handle = handle
    }

    mutating func add(_ text: String) {
        bytes.append(contentsOf: text.utf8)
    }

    mutating func add(_ value: UInt8) {
        bytes.append(value)
    }

    mutating func add(_ value: Float) {
        withUnsafeBytes(of: value.bitPattern.littleEndian) { bytes.append(contentsOf: $0) }
    }

    mutating func add(_ value: Int32) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }

    mutating func flushIfLarge() throws {
        if bytes.count >= 1 << 20 {
            try flush()
        }
    }

    mutating func flush() throws {
        try handle.write(contentsOf: Data(bytes))
        bytes.removeAll(keepingCapacity: true)
    }
}
