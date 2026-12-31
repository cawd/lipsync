import Foundation
import simd
import Testing
@testable import LipSyncCore

struct FaceWireTests {
    private func face(indices: [UInt16] = [0, 1, 2], jaw: Float = 0.375,
                      depth: Float = 0.05, distance: Float = -0.3) -> FaceFrame {
        var pose = matrix_identity_float4x4
        pose.columns.3.z = distance
        return FaceFrame(timestamp: 42.125, isTracked: true, pose: pose,
                         shapes: ["jawOpen": jaw, "mouthFunnel": 1, "eyeBlink_L": 0.6],
                         vertices: [[0, 0, depth], [0.01, 0, 0], [0, -0.05, 0]], indices: indices)
    }

    private func payload(_ frame: FaceFrame, topology: Bool = true) -> Data {
        FaceWire.encode(frame, includeTopology: topology).dropFirst(FaceWire.headerSize)
    }

    @Test func firstFrameAndCachedTopology() throws {
        var cache = [UInt16]()
        let source = face()
        let packet = FaceWire.encode(source, includeTopology: true)
        let length = try FaceWire.payloadSize(packet.prefix(FaceWire.headerSize))
        #expect(length == packet.count - FaceWire.headerSize)
        let frame = try FaceWire.decode(packet.suffix(length), topology: &cache)
        #expect(frame.timestamp == source.timestamp)
        #expect(frame.isTracked)
        #expect(frame.pose == source.pose)
        #expect(frame.vertices == source.vertices)
        #expect(frame.shapes == source.shapes)
        #expect(frame.indices == source.indices)

        let absent = try FaceWire.decode(payload(.absent(at: 43)), topology: &cache)
        #expect(!absent.isTracked && absent.timestamp == 43)
        #expect(absent.vertices.isEmpty && absent.shapes.isEmpty && absent.indices.isEmpty)
        let next = payload(face(jaw: 0.85), topology: false)
        #expect(next.count == length - source.indices.count * 2)
        let resumed = try FaceWire.decode(next, topology: &cache)
        #expect(resumed["jawOpen"] == 0.85)
        #expect(resumed.indices == source.indices)
        _ = try FaceWire.decode(payload(face(indices: [2, 1, 0])), topology: &cache)
        #expect(cache == [2, 1, 0])
    }

    @Test func rejectsBadHeadersBeforeAllocating() {
        let prefix = Data("LSF1".utf8)
        for header in [Data(), prefix, prefix + Data(repeating: 0, count: 4),
                       prefix + Data(repeating: 255, count: 4), Data("LSF2".utf8) + [10, 0, 0, 0]] {
            #expect(throws: (any Error).self) { try FaceWire.payloadSize(header) }
        }
    }

    @Test func preservesARKitNamesAndFaceSizedBuffers() throws {
        let points = (0..<1220).map { i in
            SIMD3<Float>(Float(i) * 0.0001, 0.02, -0.03)
        }
        let indices = (0..<6912).map { UInt16($0 % points.count) }
        let source = FaceFrame(timestamp: 1, isTracked: true, pose: matrix_identity_float4x4,
                               shapes: ["mouthSmile_L": 0.8, "mouthSmile_R": 0.2, "jawLeft": 0.6],
                               vertices: points, indices: indices)
        var cache = [UInt16]()
        let first = try FaceWire.decode(payload(source), topology: &cache)
        #expect(first.vertices == points)
        #expect(first.indices == indices)
        #expect(first.shapes == source.shapes)
        #expect(first["mouthSmileLeft"] == 0.8)
        #expect(first["mouthSmileRight"] == 0.2)
        #expect(first["jawLeft"] == 0.6)
        #expect(first["mouthPucker"] == 0)
        let next = try FaceWire.decode(payload(source, topology: false), topology: &cache)
        #expect(next.indices == indices)
        #expect(next.vertices == points)
    }

    @Test func rejectsInvalidFramesWithoutChangingCache() {
        let update = payload(face(), topology: false)
        for var invalid in [[UInt16](), [1, 2], [1, 2, 3]] {
            #expect(throws: (any Error).self) { try FaceWire.decode(update, topology: &invalid) }
        }
        var cache: [UInt16] = [2, 0, 1]
        let full = payload(face())
        let malformed = [
            payload(face(indices: [0, 1, 3])), payload(face(indices: [0, 1])),
            payload(face(jaw: .nan)), payload(face(depth: .infinity)),
            payload(face(distance: .nan)), payload(.absent(at: .nan)),
            full + [0], full.dropLast(), full.prefix(10)
        ]
        for bad in malformed {
            #expect(throws: (any Error).self) { try FaceWire.decode(bad, topology: &cache) }
            #expect(cache == [2, 0, 1])
        }
    }
}
