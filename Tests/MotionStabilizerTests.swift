import Testing
import simd
@testable import LipSyncCore

struct MotionStabilizerTests {
    private let rest: [SIMD3<Float>] = [[0, 0.002, 0.055], [0, -0.002, 0.055],
                                        [0.052, 0.015, 0.04], [-0.052, 0.015, 0.04]]

    private func pose(_ degrees: Float) -> simd_float4x4 {
        var m = simd_float4x4(simd_quatf(angle: degrees * .pi / 180, axis: [0,1,0]))
        m.columns.3 = [0.01, -0.03, -0.38, 1]
        return m
    }

    @Test(arguments: [30, 60])
    func relaxedMouthStaysOpenWithoutPulsing(fps: Int) {
        var filter = MotionStabilizer()
        var last: SIMD3<Float>?
        var maxJump: Float = 0, maxRotation: Float = 0, meanGap: Float = 0
        for tick in 0..<(fps * 3) {
            let sign: Float = tick.isMultiple(of: 2) ? 1 : -1
            var raw = rest
            raw[0].y += sign * 0.0003
            raw[1].y -= sign * 0.0003
            raw[2].x += sign * 0.0003
            var noisy = raw
            noisy[2].z += sign > 0 ? 0.0015 : 0
            let m = pose(sign * 0.3)
            let next = filter.stabilize(raw, refined: noisy, pose: m, time: Double(tick) / Double(fps))
            if tick >= fps {
                let oscillation = abs(next.pose.columns.0.z) * 180 / .pi
                maxRotation = max(maxRotation, oscillation)
                if let last { maxJump = max(maxJump, distance(next.points[2], last)) }
                meanGap += next.points[0].y - next.points[1].y
                #expect(next.pose.columns.3 == m.columns.3)
                #expect(next.points[3] == rest[3])
            }
            last = next.points[2]
        }
        meanGap /= Float(2 * fps)
        #expect(abs(meanGap - 0.004) < 0.00001)
        #expect(maxRotation < 0.09)
        #expect(maxJump < 0.00045)
        #expect(filter.change.x > 0)
        #expect(filter.change.y < 0.3 * filter.change.x)
    }

    @Test(arguments: [30, 60])
    func fastExpressionsAndTinyHeldAsymmetrySurvive(fps: Int) {
        var filter = MotionStabilizer()
        var raised = rest
        raised[0].y += 0.005
        raised[2].y += 0.0005
        _ = filter.stabilize(rest, refined: rest, pose: pose(0), time: 0)
        for i in 1...fps {
            let next = filter.stabilize(raised, refined: raised, pose: pose(9), time: Double(i) / Double(fps))
            if i == fps / 12 {
                #expect(next.points[0].y - rest[0].y > 0.0045)
                #expect(abs(next.pose.columns.0.z) > 0.14)
            }
            if i == fps {
                #expect(abs(next.points[2].y - raised[2].y) < 0.00001)
                #expect(next.points[3] == rest[3])
            }
        }
        var released = raised
        for i in 1...(fps / 12) {
            released = filter.stabilize(rest, refined: rest, pose: pose(0), time: 1 + Double(i) / Double(fps)).points
        }
        #expect(abs(released[0].y - rest[0].y) < 0.0005)
    }

    @Test func newAnchorGapAndScreenRotationBypassSmoothing() {
        var filter = MotionStabilizer()
        var shifted = rest
        shifted[0].y += 0.001
        _ = filter.stabilize(rest, refined: rest, pose: pose(0), time: 1)
        let rotated = filter.stabilize(shifted, refined: shifted, pose: pose(90), time: 1.016)
        #expect(rotated.pose == pose(90))
        #expect(rotated.points == shifted)
        #expect(filter.stabilize(rest, refined: rest, pose: pose(90), time: 1.5).points == rest)
        filter.reset()
        #expect(filter.stabilize(shifted, refined: shifted, pose: pose(90), time: 1.516).points == shifted)
    }
}
