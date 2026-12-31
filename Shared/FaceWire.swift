import Foundation
import simd

/// Little-endian on iPhone and Mac. LSF1 + UInt32 payload length precede every
/// frame. Zero vertices means no face. Zero indices reuses this connection's mesh.
enum FaceWire {
    static let port: UInt16 = 53741
    static let headerSize = 8
    private static let magic = Data("LSF1".utf8)
    private static let payloadRange = 10...(128 * 1024)
    // Leave room for simultaneous face, eye, oral, Vision and depth observations.
    // The existing frame byte limit still applies before any allocation.
    private static let maxVertices = 4096, maxIndices = 24576, maxShapes = 192
    private static let nameLengths = 1...64
    private enum WireError: Error { case badHeader, badFrame }

    static func payloadSize(_ header: Data) throws -> Int {
        guard header.count == headerSize, header.starts(with: magic) else { throw WireError.badHeader }
        let size = header.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
        guard payloadRange.contains(size) else { throw WireError.badHeader }
        return size
    }

    // SIMD3<Float> has a fourth padding lane. Transmit only the three coordinates.
    private typealias XYZ = (Float, Float, Float)

    static func encode(_ frame: FaceFrame, includeTopology: Bool) -> Data {
        let vertices = frame.vertices
        let indices = includeTopology ? frame.indices : []
        guard vertices.count <= maxVertices, indices.count <= maxIndices,
              frame.shapes.count <= maxShapes else { return Data() }

        var data = magic
        func append<T: BitwiseCopyable>(_ value: T) {
            withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
        }
        data.reserveCapacity(128 + frame.shapes.count * 24 + vertices.count * 12 + indices.count * 2)
        append(UInt32(0))
        append(frame.timestamp)
        append(UInt16(frame.isTracked ? vertices.count : 0))
        if frame.isTracked {
            append(UInt16(indices.count))
            append(UInt16(frame.shapes.count))
            append(frame.pose)
            for (name, value) in frame.shapes {
                guard nameLengths.contains(name.utf8.count) else { return Data() }
                data.append(UInt8(name.utf8.count))
                data.append(contentsOf: name.utf8)
                append(value)
            }
            let start = data.count
            data.count += vertices.count * 12
            data.withUnsafeMutableBytes { bytes in
                for (i, v) in vertices.enumerated() {
                    bytes.storeBytes(of: (v.x, v.y, v.z), toByteOffset: start + i * 12, as: XYZ.self)
                }
            }
            indices.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        let length = UInt32(data.count - headerSize)
        data.withUnsafeMutableBytes { $0.storeBytes(of: length, toByteOffset: 4, as: UInt32.self) }
        return data
    }

    static func decode(_ payload: Data, topology: inout [UInt16]) throws -> FaceFrame {
        guard payloadRange.contains(payload.count) else { throw WireError.badFrame }
        return try payload.withUnsafeBytes { bytes in
            var offset = 0
            func read<T: BitwiseCopyable>(_ type: T.Type) throws -> T {
                let end = offset + MemoryLayout<T>.size
                guard end <= bytes.count else { throw WireError.badFrame }
                defer { offset = end }
                return bytes.loadUnaligned(fromByteOffset: offset, as: type)
            }

            let time = try read(Double.self)
            let count = Int(try read(UInt16.self))
            guard time.isFinite, time >= 0, count <= maxVertices else { throw WireError.badFrame }
            if count == 0 {
                guard offset == bytes.count else { throw WireError.badFrame }
                return .absent(at: time)
            }
            let indexCount = Int(try read(UInt16.self))
            let shapeCount = Int(try read(UInt16.self))
            let totalIndices = indexCount == 0 ? topology.count : indexCount
            guard count >= 3, (3...maxIndices).contains(totalIndices), totalIndices.isMultiple(of: 3),
                  shapeCount <= maxShapes else { throw WireError.badFrame }
            let pose = try read(simd_float4x4.self)
            for column in 0..<4 {
                guard all(abs(pose[column]) .< 10) else { throw WireError.badFrame }
            }

            var shapes = [String: Float](minimumCapacity: shapeCount)
            for _ in 0..<shapeCount {
                let size = Int(try read(UInt8.self))
                guard nameLengths.contains(size), offset + size <= bytes.count,
                      let key = String(validating: bytes[offset..<(offset + size)], as: UTF8.self),
                      shapes[key] == nil else { throw WireError.badFrame }
                offset += size
                let value = try read(Float.self)
                guard (0...1).contains(value) else { throw WireError.badFrame }
                shapes[key] = value
            }

            guard offset + count * 12 + indexCount * 2 == bytes.count else { throw WireError.badFrame }
            var vertices = [SIMD3<Float>]()
            vertices.reserveCapacity(count)
            for _ in 0..<count {
                let (x, y, z) = try read(XYZ.self)
                let vertex = SIMD3(x, y, z)
                guard all(abs(vertex) .< 1) else { throw WireError.badFrame }
                vertices.append(vertex)
            }
            let indices = indexCount == 0 ? topology : try (0..<indexCount).map { _ in try read(UInt16.self) }
            guard indices.allSatisfy({ $0 < count }) else { throw WireError.badFrame }
            topology = indices
            return FaceFrame(timestamp: time, isTracked: true, pose: pose, shapes: shapes,
                             vertices: vertices, indices: indices)
        }
    }
}
