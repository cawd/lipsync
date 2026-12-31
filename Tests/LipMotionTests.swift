import Testing
import simd
@testable import LipSyncCore

struct LipMotionTests {
    private func frame(_ time: Double, jaw: Float = 0, fit: Float = 0,
                       gap: Float? = nil, signals: [String: Float] = [:]) -> FaceFrame {
        var shapes = signals
        shapes["jawOpen"] = jaw
        shapes["fitGeneration"] = fit
        var vertices = [SIMD3<Float>]()
        if let gap {
            vertices = .init(repeating: .zero, count: TongueMesh.faceCount)
            vertices[24].y = gap
        }
        return FaceFrame(timestamp: time, isTracked: true, pose: matrix_identity_float4x4,
                         shapes: shapes, vertices: vertices, indices: [])
    }

    @Test func jitterAndBlinksStayQuiet() {
        var motion = LipMotion()
        for i in 0..<30 {
            let blink: Float = i.isMultiple(of: 2) ? 1 : 0
            let next = frame(Double(i) / 15, jaw: 0.15 + blink * 0.01,
                             gap: 0.003 + blink * 0.0005, signals: ["eyeBlink_L": blink])
            #expect(motion.update(next) == 0)
        }
    }

    @Test(arguments: [10, 15, 20])
    func quickAttackAndGentleRelease(fps: Int) {
        var motion = LipMotion()
        let dt = 1 / Double(fps)
        #expect(motion.update(frame(0)) == 0)
        let peak = motion.update(frame(dt, jaw: 0.35))
        #expect(peak > 0.7 && peak <= 1)
        let falling = motion.update(frame(2 * dt, jaw: 0.35))
        #expect(falling > 0.3 && falling < peak)
        for i in 3...fps { _ = motion.update(frame(Double(i) * dt, jaw: 0.35)) }
        #expect(motion.update(frame(1 + dt, jaw: 0.35)) == 0)
        #expect(motion.update(frame(1 + 2 * dt)) > 0.7)
    }

    @Test func subtleLipChangesCanMoveWithoutJawMotion() {
        var motion = LipMotion()
        _ = motion.update(frame(0, gap: 0.001))
        let gap = motion.update(frame(0.067, gap: 0.004))
        #expect(gap > 0.2 && gap < 0.5)
        let rounded = motion.update(frame(0.133, gap: 0.004, signals: ["mouthPucker": 0.2]))
        #expect(rounded > 0.7)
    }

    @Test func heldGapKeepsTheWaveOpenWhileRipplesSettle() {
        var motion = LipMotion()
        motion.update(frame(0, jaw: 0.5, gap: 0.001))
        #expect(motion.response.opening == 0)
        motion.update(frame(0.067, gap: 0.015))
        #expect(abs(motion.response.opening - 0.5) < 0.01)
        for i in 2...20 { motion.update(frame(Double(i) / 15, gap: 0.032)) }
        #expect(motion.response.activity == 0)
        #expect(motion.response.opening == 1)
        motion.update(frame(1.4, gap: 0.001))
        #expect(motion.response.opening == 0)
        motion.update(frame(1.47, jaw: 0.6, signals: ["mouthClose": 0.6]))
        #expect(motion.response.opening == 0)
    }

    @Test(arguments: ["cheekPuff", "cheekSquint_L", "cheekSquintRight", "tongueOut"])
    func smallGesturesAreExpressiveButJitterStaysQuiet(key: String) {
        var motion = LipMotion()
        motion.update(frame(0))
        #expect(motion.update(frame(0.067, signals: [key: 0.012])) == 0)
        #expect(motion.update(frame(0.134, signals: [key: 0.11])) > 0.65)
        for i in 3...20 { motion.update(frame(Double(i) / 15, signals: [key: 0.11])) }
        #expect(motion.response.activity == 0)
        #expect(motion.response.opening == 0)
    }

    @Test func visibleTongueTravelsWithoutJawMovement() {
        var motion = LipMotion()
        func sample(_ i: Int, x: Float, y: Float, age: Float = 0) -> FaceFrame {
            frame(Double(i) / 15, gap: 0.016, signals: [
                "internalTongueVisible": 1, "internalTongueAge": age,
                "internalTongueX": x, "internalTongueY": y
            ])
        }
        motion.update(sample(0, x: 0.6, y: 0.4))
        #expect(motion.response.lateral < 0)
        #expect(motion.update(sample(1, x: 0.61, y: 0.41)) == 0)
        #expect(motion.update(sample(2, x: 0.3, y: 0.41, age: 0.04)) == 0)
        #expect(motion.update(sample(3, x: 0.3, y: 0.41)) == 0)
        #expect(motion.response.lateral > 0)
        #expect(motion.update(sample(4, x: 0.3, y: 0.72)) > 0.7)
        motion.update(.absent(at: 0.35))
        #expect(motion.response == .init())
    }

    @Test func cheekMovementAddsToAnOngoingLipGesture() {
        var lips = LipMotion()
        lips.update(frame(0))
        var combined = lips
        let solo = lips.update(frame(0.067, jaw: 0.09))
        let together = combined.update(frame(0.067, jaw: 0.09, signals: ["cheekPuff": 0.06]))
        #expect(together > solo && together <= 1)
    }

    @Test func tongueDetectionBoundariesDoNotCausePulses() {
        var motion = LipMotion()
        let inside: [String: Float] = ["internalTongueVisible": 1, "internalTongueX": 0.3, "internalTongueY": 0.5]
        var tip: [String: Float] = ["opticalTongueVisible": 1, "tongueTipX": 0.68, "tongueTipY": 0.3]
        for (i, signals) in [inside, tip, [:], tip].enumerated() {
            #expect(motion.update(frame(Double(i) / 15, gap: 0.012, signals: signals)) == 0)
        }
        tip["tongueTipX"] = 0.6
        #expect(motion.update(frame(0.267, gap: 0.012, signals: tip)) > 0.7)
    }

    @Test func lateralMovementIsMirroredAndBounded() {
        var motion = LipMotion()
        motion.update(frame(0, signals: ["mouthLeft": 0.8, "jawLeft": 0.6]))
        #expect(motion.response.lateral == -1)
        #expect(motion.update(frame(0.067, signals: ["mouthRight": 0.6])) > 0.7)
        #expect(motion.response.lateral == 0.6)
    }

    @Test func trackingBoundariesClearThePreviousShapeAndEnvelope() {
        var motion = LipMotion()
        _ = motion.update(frame(1))
        #expect(motion.update(frame(1.067, jaw: 1)) > 0)
        #expect(motion.update(.absent(at: 1.1)) == 0)
        #expect(motion.update(frame(1.13, jaw: 0.4)) == 0)
        #expect(motion.update(frame(1.2)) > 0)
        #expect(motion.update(frame(1.27, jaw: 0.4, fit: 1)) == 0)
        #expect(motion.update(frame(1.6, fit: 1)) == 0)
        #expect(motion.update(frame(1.55, jaw: 0.8, fit: 1)) == 0)
    }
}
