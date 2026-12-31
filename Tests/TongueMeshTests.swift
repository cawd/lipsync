import Testing
import simd
@testable import LipSyncCore

struct TongueMeshTests {
    private let patch: [String: Float] = [
        "internalTongueVisible": 1, "internalTongueX": 0.6, "internalTongueY": 0.4,
        "internalTongueWidth": 0.4, "internalTongueHeight": 0.7
    ]

    private func face(_ amount: Float, shift: Float = 0, count: Int = 1220, gap: Float = 0.013,
                      shapes: [String: Float] = [:]) -> FaceFrame {
        var vertices = [SIMD3<Float>](repeating: .zero, count: count)
        vertices[24] = [shift, -0.034 + gap, 0.059]
        vertices[25] = [shift, -0.034, 0.057]
        var values = shapes
        values["tongueOut"] = amount
        return FaceFrame(timestamp: 1, isTracked: true, pose: matrix_identity_float4x4,
                         shapes: values, vertices: vertices, indices: [0, 1, 2])
    }

    @Test func hiddenAtRestWithClosedLipsOrUnsupportedTopology() {
        var closed = patch
        closed["mouthClose"] = 0.8
        closed["opticalTongueVisible"] = 1
        var incomplete = patch
        incomplete["internalTongueY"] = nil
        var occluded = patch
        occluded["mouthOccluded"] = 1
        for frame in [FaceFrame.absent(at: 0), face(0), face(0.10), face(1, count: 100),
                      face(0, shapes: incomplete), face(1, gap: 0.001, shapes: patch),
                      face(1, shapes: closed), face(1, shapes: occluded), face(1, gap: 0)] {
            #expect(TongueMesh.mode(for: frame) == .hidden)
            #expect(TongueMesh.points(for: frame).isEmpty)
        }
    }

    @Test func movesWithLipsAndExtendsFromBehindThem() throws {
        let start = TongueMesh.points(for: face(0.25))
        let end = TongueMesh.points(for: face(1, shift: 0.003))
        #expect(end.allSatisfy { all(abs($0) .< 0.12) })
        let initialTip = try #require(start.last)
        let tip = try #require(end.last)
        #expect(try #require(end.first).z < 0.057)
        #expect(tip.z > initialTip.z)
        #expect(tip.y < initialTip.y)
        #expect(abs(tip.x - 0.003) < 0.0001)
    }

    @Test func supportedInteriorSurvivesContradictoryCoefficientOverWire() throws {
        let baseline = TongueMesh.points(for: face(0, shift: 0.004, shapes: patch))
        let tip = try #require(baseline.last)
        #expect(abs(tip.x - 0.008) < 0.0001)
        #expect(abs(tip.y - (-0.034 + 0.013 * 0.4)) < 0.0001)
        var topology = [UInt16]()
        for amount: Float in [0, 0.03, 0.12, 0.25, 0.9] {
            let bytes = FaceWire.encode(face(amount, shift: 0.004, shapes: patch), includeTopology: topology.isEmpty)
            let frame = try FaceWire.decode(bytes.dropFirst(FaceWire.headerSize), topology: &topology)
            #expect(TongueMesh.mode(for: frame) == .interior)
            let points = TongueMesh.points(for: frame)
            #expect(points == baseline)
            #expect(points.allSatisfy { $0.z < 0.057 && $0.y < -0.021 && $0.y > -0.034 })
        }
    }

    @Test func observedEdgesMoveIndependentlyInsideSmallGap() throws {
        var shapes = patch
        for i in 0..<TongueMesh.profileCount {
            shapes[TongueMesh.bottomKey(i)] = 0.15
            shapes[TongueMesh.topKey(i)] = 0.5
        }
        let before = TongueMesh.points(for: face(0, gap: 0.004, shapes: shapes))
        shapes[TongueMesh.topKey(5)] = 0.8
        let after = TongueMesh.points(for: face(0, gap: 0.004, shapes: shapes))
        try #require(after.count == before.count && !after.isEmpty)
        #expect(after.allSatisfy { $0.z < 0.057 && $0.y > -0.034 && $0.y < -0.030 })
        let changes = zip(before, after).map { $1 - $0 }
        #expect(changes.contains { $0.y > 0.0011 })
        // The left side and the lower edge of the opening have not moved.
        #expect(zip(before, after).allSatisfy { $0.x > 0.004 || distance($0, $1) < 1e-6 })
        #expect(abs(before.map(\.y).min()! - after.map(\.y).min()!) < 1e-6)
    }

    @Test func measuredReachChangesOnlyExteriorDepth() throws {
        var shapes = patch
        shapes["opticalTongueVisible"] = 1
        shapes["opticalTongueX"] = 0.6
        shapes["opticalTongueWidth"] = 0.45
        shapes["opticalTongueDrop"] = 0.75
        let fallback = TongueMesh.points(for: face(0.7, shapes: shapes))
        for value: Float in [0.06, 0.4, 0.9] {
            shapes["tongueReach"] = value
            let measured = TongueMesh.points(for: face(0.7, shapes: shapes))
            let tip = try #require(measured.last)
            #expect(abs(tip.z - (0.059 + 0.003 + value * 0.050)) < 1e-6)
            #expect(zip(fallback, measured).allSatisfy { $0.x == $1.x && $0.y == $1.y })
            #expect(measured.allSatisfy { $0.y > -0.034 || $0.z > 0.059 })
        }
        for invalid: Float in [0, 0.05, 0.92, 1] {
            shapes["tongueReach"] = invalid
            #expect(TongueMesh.points(for: face(0.7, shapes: shapes)) == fallback)
        }
        for observations in [patch, [:]] {
            var stale = observations
            stale["tongueReach"] = 0.6
            #expect(TongueMesh.points(for: face(0.7, shapes: stale)) ==
                    TongueMesh.points(for: face(0.7, shapes: observations)))
        }
    }

    @Test func sharedTopologyAndOpticalTipThroughTransition() throws {
        var shapes = patch
        shapes["opticalTongueVisible"] = 1
        shapes["opticalTongueX"] = 0.25
        shapes["opticalTongueWidth"] = 0.4
        shapes["opticalTongueDrop"] = 0.6
        let indices = TongueMesh.triangles.map(Int.init)
        #expect(indices.count.isMultiple(of: 3))
        let interior = TongueMesh.points(for: face(0, shapes: patch))
        var previous = TongueMesh.points(for: face(0.08, shapes: shapes))
        #expect(interior.prefix(TongueMesh.sides) == previous.prefix(TongueMesh.sides))
        for step in 9...40 {
            let frame = face(Float(step) / 100, shapes: shapes)
            #expect(TongueMesh.mode(for: frame) == .extended)
            let points = TongueMesh.points(for: frame)
            try #require(previous.count == points.count && indices.allSatisfy { $0 < points.count })
            #expect(zip(previous, points).allSatisfy { distance($0, $1) < 0.007 })
            #expect(points.allSatisfy { $0.y > -0.034 || $0.z > 0.059 })
            let tip = try #require(points.last)
            #expect(abs(tip.x + 0.009) < 1e-5)
            #expect(abs(tip.y - (-0.034 - 0.024)) < 1e-5)
            #expect(stride(from: 0, to: indices.count, by: 3).allSatisfy { i in
                let a = points[indices[i]], b = points[indices[i+1]], c = points[indices[i+2]]
                return length(cross(b - a, c - a)) > 1e-12
            })
            previous = points
        }
        let retracted = TongueMesh.points(for: face(0.09, shapes: patch))
        #expect(retracted == interior)
    }

    @Test func sidewaysSweepRotatesBladeAndPreservesTip() throws {
        for sign: Float in [-1, 1] {
            let shapes: [String: Float] = [
                "opticalTongueVisible": 1, "opticalTongueX": 0.5,
                "opticalTongueWidth": 0.25, "opticalTongueDrop": 0.001,
                "tongueTipX": 0.5 + sign * 0.30, "tongueTipY": 0.565
            ]
            let points = TongueMesh.points(for: face(0.7, shapes: shapes))
            let tip = try #require(points.last)
            #expect(abs(tip.x - sign * 0.030) < 0.00001)
            #expect(abs(tip.y + 0.0275) < 0.00001)
            let k = TongueMesh.middleRow * TongueMesh.sides
            let crossSection = points[k] - points[k + TongueMesh.columns - 1]
            #expect(crossSection.y * sign > 0.012)
            #expect(abs(crossSection.x) < 0.003)
            #expect(points.allSatisfy { all(abs($0) .< 0.2) })
        }
    }

    @Test func measuredMidpointChangesBendWithoutMovingEndpoints() throws {
        var s: [String: Float] = [
            "opticalTongueVisible": 1, "opticalTongueX": 0.5,
            "opticalTongueWidth": 0.4, "opticalTongueDrop": 0.65,
            "tongueTipX": 0.57, "tongueTipY": 0.22
        ]
        let gap: Float = 0.019
        let baseline = TongueMesh.points(for: face(0.6, gap: gap, shapes: s))
        s["tongueMidX"] = 0.438
        #expect(TongueMesh.points(for: face(0.6, gap: gap, shapes: s)) == baseline)
        s["tongueMidWidth"] = 0.3
        let bytes = FaceWire.encode(face(0.6, gap: gap, shapes: s), includeTopology: true)
        var topology = [UInt16]()
        let received = try FaceWire.decode(bytes.dropFirst(FaceWire.headerSize), topology: &topology)
        let points = TongueMesh.points(for: received)
        try #require(points.count == baseline.count)
        #expect(points.prefix(TongueMesh.sides) == baseline.prefix(TongueMesh.sides))
        #expect(points.last == baseline.last)
        let index = TongueMesh.middleRow * TongueMesh.sides
        let right = (points[index] + points[index + TongueMesh.sides - 1]) * 0.5
        let left = (points[index + TongueMesh.columns - 1] + points[index + TongueMesh.columns]) * 0.5
        let middle = (left + right) * 0.5
        #expect(abs(middle.x + 0.0062) < 0.00001)
        #expect(abs(middle.y - (-0.034 - 0.014)) < 0.00001)
        #expect(abs(right.x - left.x - 0.018) < 0.00001)
    }

    @Test func noisyCrownIsConditionedOnlyForDisplay() throws {
        let gap: Float = 0.034
        var shapes = patch
        shapes["internalTongueWidth"] = 0.68
        shapes["opticalTongueVisible"] = 1
        shapes["opticalTongueX"] = 0.5
        shapes["opticalTongueWidth"] = 0.4
        shapes["opticalTongueDrop"] = 0.70
        shapes["tongueMidX"] = 0.45
        shapes["tongueMidWidth"] = 0.4
        shapes["tongueTipX"] = 0.60
        let noisy: [Float] = [0.80,0.30,0.45,0.95,0.41,0.35,0.80]
        for i in noisy.indices {
            shapes[TongueMesh.topKey(i)] = noisy[i]
            shapes[TongueMesh.bottomKey(i)] = 0.20
        }
        let packet = FaceWire.encode(face(0.8, gap: gap, shapes: shapes), includeTopology: true)
        var topology = [UInt16]()
        let frame = try FaceWire.decode(packet.dropFirst(FaceWire.headerSize), topology: &topology)
        let points = TongueMesh.points(for: frame)
        let tip = try #require(points.last)
        #expect(abs(tip.x - 0.010) < 0.00001)
        #expect(abs(tip.y + 0.062) < 0.00001)
        let mid = TongueMesh.middleRow * TongueMesh.sides
        #expect(abs((points[mid].x + points[mid + TongueMesh.columns - 1].x) * 0.5 + 0.005) < 0.00001)
        let crown = points.prefix(TongueMesh.columns).map(\.y)
        let center = crown.count / 2
        #expect(crown[center] - max(crown[0], crown[crown.count - 1]) > 0.003)
        for i in 1..<crown.count {
            // One rounded arch, no secondary peak or trough, slope < 45°.
            let rise = crown[i] - crown[i - 1]
            #expect(i <= center ? rise > 0 : rise < 0)
            #expect(abs(rise) < abs(points[i].x - points[i - 1].x))
        }
        for i in 1..<(crown.count - 1) {
            #expect(abs(2 * crown[i] - crown[i-1] - crown[i+1]) < 0.001)
        }
        for i in noisy.indices {
            #expect(frame[TongueMesh.topKey(i)] == noisy[i])
            #expect(abs(points[TongueMesh.columns + 2*i].y - (-0.034 + gap * 0.20)) < 1e-6)
        }
    }

    @Test func toothEdgesLimitOnlyExpansionIntoOccluders() throws {
        var s = patch
        s["internalTongueWidth"] = 0.6
        for i in 0..<TongueMesh.profileCount {
            s[TongueMesh.topKey(i)] = i == 3 ? 0.30 : 0.75
            s[TongueMesh.bottomKey(i)] = i == 1 ? 0.65 : 0.10
        }
        let gap: Float = 0.018
        s["internalTongueToothEdge"] = 1
        s["internalTongueUpperTeeth"] = Float(1 << 3) / 127
        s["internalTongueLowerTeeth"] = Float(1 << 1) / 127
        let masked = s
        s["internalTongueUpperTeeth"] = nil
        s["internalTongueLowerTeeth"] = nil
        let legacy = s
        s["internalTongueToothEdge"] = nil
        s["internalTongueAge"] = 0.03
        for shapes in [masked, legacy, s] {
            let points = TongueMesh.points(for: face(0, gap: gap, shapes: shapes))
            try #require(!points.isEmpty)
            #expect(points[TongueMesh.columns - 1 - 6].y <= -0.034 + 0.30 * gap + 1e-6)
            #expect(points[TongueMesh.columns + 2].y >= -0.034 + 0.65 * gap - 1e-6)
        }
    }

    @Test func coherentAsymmetricSlopeSurvivesWideOpening() {
        var s = patch
        s["internalTongueWidth"] = 0.68
        for i in 0..<TongueMesh.profileCount {
            s[TongueMesh.topKey(i)] = 0.35 + 0.075 * Float(i)
            s[TongueMesh.bottomKey(i)] = 0.18 + 0.02 * Float(i)
        }
        let points = TongueMesh.points(for: face(0, gap: 0.034, shapes: s))
        for i in 0..<TongueMesh.profileCount {
            let top = points[TongueMesh.columns - 1 - 2*i].y
            let bottom = points[TongueMesh.columns + 2*i].y
            #expect(abs(top - (-0.034 + 0.034 * (0.35 + 0.075 * Float(i)))) < 1e-6)
            #expect(abs(bottom - (-0.034 + 0.034 * (0.18 + 0.02 * Float(i)))) < 1e-6)
        }
    }
}
