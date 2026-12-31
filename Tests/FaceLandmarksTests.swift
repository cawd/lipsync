import Foundation
import Testing
import simd
@testable import LipSyncCore

struct FaceLandmarksTests {
    private let direction = SIMD3<Float>(0, 0, 1)
    private let visible = [Float](repeating: 1, count: 26)
    private let empty: OpticalFit.Motion = ([], [], [], [])

    @Test func confidenceUsesLandmarksAndFaceWithoutPerPointPrecisionThreshold() {
        #expect(FaceLandmarks.confidence(face: 1, landmarks: 0.9295) == 0.9295)
        #expect(FaceLandmarks.confidence(face: 0.9, landmarks: 0.1) == 0)
        #expect(FaceLandmarks.confidence(face: 0.1, landmarks: 1) == 0)
        #expect(FaceLandmarks.confidence(face: 1, landmarks: .nan) == 0)
    }

    // Rectangle of known dimensions and six lip vertices. One outer point
    // is intentionally closer to the rim than the nearest other outer point.
    private var points: [SIMD3<Float>] {
        var mesh = [SIMD3<Float>](repeating: [0.060, 0.050, 0], count: 26)
        mesh[0] = [-0.020, 0, 0]
        mesh[1] = [0.020, 0, 0]
        mesh[2] = [0, 0.010, 0]
        mesh[3] = [0, -0.010, 0]
        mesh[4] = [-0.060, -0.050, 0]
        mesh[24] = [0, 0.004, 0]
        mesh[25] = [0, -0.004, 0]
        return mesh
    }

    // Synthesize face-relative Vision coordinates independently of the
    // projection implementation. The image is 2 pixels/mm in any orientation.
    private func detection(_ time: Double, angle: Float = 0, mesh: [SIMD3<Float>]? = nil,
                           deltas: [Int: SIMD2<Float>] = [:], confidence: Float = 1) throws -> FaceLandmarks.Detection {
        let vertices = mesh ?? points
        var pose = simd_float4x4(simd_quatf(angle: angle, axis: [0, 0, 1]))
        pose.columns.3.z = -0.4
        let k = simd_float3x3([800,0,0], [0,800,0], [239.5,159.5,1])
        let sensor = try #require(SensorProjection(intrinsics: k, resolution: CGSize(width: 480, height: 320),
                                                  width: 480, height: 320))
        let frame = try #require(FaceLandmarks.Frame(vertices, rim: [24,25], visibility: visible,
                                                    time: time, direction: direction, transform: pose,
                                                    projection: sensor, size: [480,320]))
        var landmarks = [FaceLandmarks.Landmark]()
        for i in [0,1,2,3,24,25] {
            let p = vertices[i]
            let xy = SIMD2(p.x, p.y) + (deltas[i] ?? .zero)
            let normalized = CGPoint(x: CGFloat(xy.x / 0.120 + 0.5), y: CGFloat(xy.y / 0.100 + 0.5))
            let native = frame.view.native(normalized, in: frame.box)
            let expected = try #require(sensor.project(pose * SIMD4(xy.x, xy.y, 0, 1)))
            #expect(distance(native, expected) < 0.0002)
            landmarks.append(.init(ordinal: i >= 24 ? i - 24 : i, region: i >= 24 ? .innerLips : .outerLips,
                                   pixel: native, confidence: confidence))
        }
        return .init(frame: frame, landmarks: landmarks)
    }

    @Test func bothContoursRemainIndependentInEverySensorOrientation() throws {
        for angle: Float in [0, .pi / 2, -.pi / 2, .pi] {
            var tracker = FaceLandmarks.Tracker(), shapes = [String: Float]()
            let bias = SIMD2<Float>(0.0005, -0.0003)
            tracker.observe(try detection(0, angle: angle, deltas: [0: bias]))
            let first = tracker.fuse(empty, vertices: points, visibility: visible,
                                     direction: direction, time: 0.01, shapes: &shapes)
            #expect(first.weights.isEmpty)
            tracker.observe(try detection(0.07, angle: angle,
                                          deltas: [0: bias + SIMD2(0, 0.001), 24: [0, 0.0006], 25: [0, -0.0004]]))
            let fit = tracker.fuse(empty, vertices: points, visibility: visible,
                                   direction: direction, time: 0.085, shapes: &shapes)
            try #require(fit.offsets.count == points.count)
            #expect(abs(fit.offsets[0].y - 0.001) < 1e-6)
            #expect(length(fit.offsets[1]) < 1e-6)
            #expect(abs(fit.offsets[24].y - 0.0006) < 1e-6)
            #expect(abs(fit.offsets[25].y + 0.0004) < 1e-6)
            #expect(fit.weights[4] == 0)
            #expect(shapes["visionLipSupport"] == 1)
        }
    }

    @Test func staleTurnedHiddenAndReopenedLipsCannotReplayAResult() throws {
        var tracker = FaceLandmarks.Tracker(), shapes = [String: Float]()
        tracker.observe(try detection(0))
        tracker.observe(try detection(0.07, deltas: [0: [0.001, 0], 24: [0, 0.001]]))
        var hidden = visible
        hidden[0] = 0
        var closed = points
        closed[24].y = 0
        closed[25].y = 0
        _ = tracker.fuse(empty, vertices: closed, visibility: hidden, direction: direction,
                         time: 0.08, shapes: &shapes)
        let reopened = tracker.fuse(empty, vertices: points, visibility: visible,
                                    direction: direction, time: 0.10, shapes: &shapes)
        try #require(reopened.weights.count == points.count)
        #expect(reopened.weights[0] == 0)
        #expect(reopened.weights[24] == 0)
        let turned = tracker.fuse(empty, vertices: points, visibility: visible,
                                  direction: [0.2, 0, 0.98], time: 0.12, shapes: &shapes)
        #expect(turned.weights.isEmpty)
        let stale = tracker.fuse(empty, vertices: points, visibility: visible,
                                 direction: direction, time: 0.20, shapes: &shapes)
        #expect(stale.weights.isEmpty)
        tracker.observe(try detection(0.40, deltas: [0: [0.001,0]]))
        let new = tracker.fuse(empty, vertices: points, visibility: visible,
                               direction: direction, time: 0.41, shapes: &shapes)
        #expect(new.weights.isEmpty)
    }

    @Test func opticalAndVisionAgreeWithoutAddingAndRejectConflicts() throws {
        var tracker = FaceLandmarks.Tracker(), shapes = [String: Float]()
        tracker.observe(try detection(0))
        tracker.observe(try detection(0.07, deltas: [0: [0,0.001], 1: [0,0.00141], 2: [0,-0.002]]))
        let zero = [SIMD2<Float>](repeating: .zero, count: points.count)
        var rgb: OpticalFit.Motion = (zero, visible, zero, [])
        rgb.offsets[0].y = 0.001
        rgb.normals[0].y = 1
        rgb.offsets[1].y = 0.0029
        rgb.weights[1] = 0.02
        rgb.offsets[2].y = 0.001
        let fused = tracker.fuse(rgb, vertices: points, visibility: visible,
                                 direction: direction, time: 0.08, shapes: &shapes)
        #expect(abs(fused.offsets[0].y - 0.001) < 1e-6)
        #expect(fused.weights[1] == rgb.weights[1])
        #expect(fused.offsets[2] == rgb.offsets[2])
        var moved = points
        moved[0].y += 0.0011
        let caughtUp = tracker.fuse(rgb, vertices: moved, visibility: visible,
                                   direction: direction, time: 0.09, shapes: &shapes)
        #expect(caughtUp.offsets[0] == rgb.offsets[0])
    }

    @Test func rejectsWeakConfidenceAndOnlyMeasuresResidualAfterARKit() throws {
        var tracker = FaceLandmarks.Tracker(), shapes = [String: Float]()
        var moved = points
        moved[0].y += 0.002
        tracker.observe(try detection(0))
        tracker.observe(try detection(0.07, mesh: moved, deltas: [1: [0,0.006]]))
        let tracked = tracker.fuse(empty, vertices: moved, visibility: visible,
                                   direction: direction, time: 0.08, shapes: &shapes)
        try #require(tracked.offsets.count == points.count)
        #expect(length(tracked.offsets[0]) < 1e-6)
        #expect(tracked.weights[1] == 0)
        tracker.observe(try detection(0.14, confidence: 0.1))
        let weak = tracker.fuse(empty, vertices: points, visibility: visible,
                                direction: direction, time: 0.15, shapes: &shapes)
        #expect(weak.offsets.isEmpty)
    }

    private var face: [SIMD3<Float>] {
        var mesh = points
        mesh[5] = [-0.014,0.024,0.007]
        mesh[6] = [ 0.014,0.024,0.007]
        mesh[7] = [-0.006,0.019,0.008]
        mesh[8] = [ 0.006,0.019,0.008]
        mesh[9] = [-0.031,0.038,0]
        mesh[10] = [0.031,0.038,0]
        mesh[11] = [-0.031,0.049,0]
        mesh[12] = [0.031,0.049,0]
        return mesh
    }

    private func outline(_ time: Double, roll: Float = 0, yaw: Float = 0, tx: Float = 0,
                         changes: [Int: SIMD2<Float>] = [:]) throws -> FaceLandmarks.Detection {
        let turn = simd_quatf(angle: yaw, axis: [0,1,0])
        var pose = simd_float4x4(simd_quatf(angle: roll, axis: [0,0,1]) * turn)
        pose.columns.3 = [tx,0,-0.4,1]
        let k = simd_float3x3([800,0,0], [0,800,0], [239.5,159.5,1])
        let sensor = try #require(SensorProjection(intrinsics: k, resolution: CGSize(width:480,height:320),
                                                  width: 480, height: 320))
        let eye = simd_inverse(pose).columns.3
        let frame = try #require(FaceLandmarks.Frame(face, rim: [24,25], lids: [9,10], visibility: visible, time: time,
                                                     direction: normalize(SIMD3(eye.x,eye.y,eye.z)), transform: pose,
                                                     projection: sensor, size: [480,320]))
        let groups: [(FaceLandmarks.Region, [Int])] = [
            (.outerLips, [0,1,2,3]), (.nose, [5,6,7,8]), (.leftEye, [9]), (.rightEye, [10]),
            (.leftBrow, [11]), (.rightBrow, [12])
        ]
        var landmarks = [FaceLandmarks.Landmark]()
        for (region, indices) in groups {
            for (ordinal, i) in indices.enumerated() {
                let p = face[i] + SIMD3(changes[i] ?? .zero, 0)
                let pixel = try #require(sensor.project(pose * SIMD4(p,1)))
                landmarks.append(.init(ordinal: ordinal, region: region, pixel: pixel, confidence: 1))
            }
        }
        return .init(frame: frame, landmarks: landmarks)
    }

    @Test func independentEyeBrowNoseAndLipMotionWithMeasuredSpans() throws {
        for roll: Float in [0, .pi/2, -.pi/2, .pi] {
            var tracker = FaceLandmarks.Tracker(), shapes = [String: Float]()
            let changes: [Int: SIMD2<Float>] = [0:[-0.001,0.0004], 6:[0.0007,0], 9:[0,-0.0008], 12:[0,0.0006]]
            tracker.observe(try outline(0, roll: roll))
            tracker.observe(try outline(0.07, roll: roll, changes: changes))
            let m = tracker.fuse(empty, vertices: face, visibility: visible, direction: direction,
                                 time: 0.09, shapes: &shapes)
            try #require(m.offsets.count == face.count)
            for i in face.indices {
                #expect(distance(m.offsets[i], changes[i] ?? .zero) < 0.000001)
            }
            for name in ["visionEyeSupport", "visionLipSupport", "visionBrowSupport", "visionNoseSupport"] {
                #expect(shapes[name] == 1)
            }
            let observedNose = try #require(shapes["visionNoseSpan"])
            let observedMouth = try #require(shapes["visionLipSpan"])
            #expect(abs(observedNose * 480 - 0.0287 * 800 / 0.393) < 0.0002)
            #expect(abs(observedMouth * 480 - 82) < 0.0002)
            #expect(shapes["visionAge"] == 0.02)
            _ = tracker.fuse(empty, vertices: face, visibility: visible, direction: direction,
                             time: 0.11, shapes: &shapes)
            #expect(shapes["visionAge"] == 0.04)
            #expect(shapes["visionNoseSpan"] == nil)
            #expect(shapes["visionLipSpan"] == nil)
        }
    }

    @Test func rigidMotionCannotWidenTheNoseOrReplayALostContour() throws {
        var tracker = FaceLandmarks.Tracker(), shapes = [String: Float]()
        tracker.observe(try outline(0))
        let next = try outline(0.07, roll: 0.12, yaw: 0.09, tx: 0.009)
        tracker.observe(next)
        let poseOnly = tracker.fuse(empty, vertices: face, visibility: visible,
                                    direction: next.frame.direction, time: 0.08, shapes: &shapes)
        try #require(poseOnly.weights.count == face.count)
        #expect(poseOnly.offsets.allSatisfy { length($0) < 1e-6 })
        tracker.observe(try outline(0.14, changes: [6:[0.001,0]]))
        let turned = tracker.fuse(empty, vertices: face, visibility: visible,
                                  direction: [0.14,0,0.99], time: 0.15, shapes: &shapes)
        #expect(turned.weights.isEmpty)
        let returned = tracker.fuse(empty, vertices: face, visibility: visible, direction: direction,
                                    time: 0.16, shapes: &shapes)
        #expect(returned.weights.isEmpty)
        #expect(shapes["visionAge"] == nil)
    }

    @Test func hiddenOutlineExtremumRemovesWidthWithoutDisablingVisibleSide() throws {
        var tracker = FaceLandmarks.Tracker(), shapes = [String: Float]()
        tracker.observe(try outline(0))
        tracker.observe(try outline(0.07, changes: [6:[0.0009,0],9:[0,-0.0006],10:[0,0.0004]]))
        var hidden = visible
        for i in [0,5,9,11] { hidden[i] = 0 }
        let m = tracker.fuse(empty, vertices: face, visibility: hidden, direction: direction,
                             time: 0.08, shapes: &shapes)
        try #require(m.weights.count == face.count)
        for i in [0,5,9,11] { #expect(m.weights[i] == 0) }
        #expect(m.offsets[6].x > 0.00089)
        #expect(m.offsets[10].y > 0.00039)
        #expect(shapes["visionNoseSpan"] == nil)
        #expect(shapes["visionLipSpan"] == nil)
        #expect(shapes["visionNoseSupport"] == 0.75)
        #expect(shapes["visionEyeSupport"] == 0.5)
        #expect(shapes["visionBrowSupport"] == 0.5)
    }

    @Test func lipCornerCanMoveAlongAnOpticalEdgeWithoutBorrowingItsConfidence() throws {
        var tracker = FaceLandmarks.Tracker(), shapes = [String: Float]()
        tracker.observe(try detection(0))
        tracker.observe(try detection(0.07, deltas: [0:[0,0.001]]))
        let zero = [SIMD2<Float>](repeating: .zero, count: points.count)
        var rgb: OpticalFit.Motion = (zero, visible, zero, [])
        rgb.normals[0] = [1,0]
        for weight: Float in [0.02,0.55,1] {
            rgb.weights[0] = weight
            let m = tracker.fuse(rgb, vertices: points, visibility: visible, direction: direction,
                                 time: 0.08, shapes: &shapes)
            #expect(m.normals[0] == .zero)
            #expect(abs(m.weights[0] * m.offsets[0].y - 0.00055) < 1e-6)
            #expect(abs(m.offsets[0].x) < 1e-6)
        }
    }

    @Test func returningOrdinalCannotStealAnExistingAnchor() throws {
        var tracker = FaceLandmarks.Tracker(), shapes = [String: Float]()
        let first = try outline(0)
        let second = try outline(0.07, changes: [9: [0,-0.0007]])
        let original = try #require(first.landmarks.first { $0.region == .leftEye })
        let moved = try #require(second.landmarks.first { $0.region == .leftEye })
        let returning = FaceLandmarks.Landmark(ordinal: 1, region: .leftEye,
                                               pixel: original.pixel, confidence: 1)
        tracker.observe(.init(frame: first.frame, landmarks: [original]))
        tracker.observe(.init(frame: second.frame, landmarks: [returning, moved]))
        let output = tracker.fuse(empty, vertices: face, visibility: visible, direction: direction,
                                  time: 0.08, shapes: &shapes)
        try #require(output.weights.count == face.count)
        #expect(output.offsets[9].y < -0.00069)
        #expect(shapes["visionEyeSupport"] == 0.5)
    }

    @Test func blinkMasksOnlyTheClosedEyeUsingItsTransform() {
        for left: Float in [0.44,0.56] {
            let leftIndex = left < 0.5 ? 9 : 10
            let rightIndex = leftIndex == 9 ? 10 : 9
            var shapes = ["eyeLX":left, "eyeRX":1-left, "eyeBlink_L":0.8, "eyeBlinkRight":0.2]
            let lids: Set<Int> = [9,10]
            let a = FaceLandmarks.openEyes(visible, vertices: face, lids: lids, shapes: shapes)
            #expect(a[leftIndex] == 0)
            #expect(a[rightIndex] == 1)
            #expect(a[11] == 1 && a[12] == 1)
            shapes["eyeBlink_L"] = 0
            shapes["eyeBlinkRight"] = 1
            let b = FaceLandmarks.openEyes(visible, vertices: face, lids: lids, shapes: shapes)
            #expect(b[leftIndex] == 1)
            #expect(b[rightIndex] == 0)
        }
    }
}
