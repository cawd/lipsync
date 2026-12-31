import simd

/// Face-local display signals. A held pose keeps its shape while ripples decay.
struct LipMotion {
    struct Response: Equatable {
        var activity = 0.0
        var opening: Float = 0
        var lateral: Float = 0
    }

    private(set) var response = Response()
    private var previous = SIMD8<Float>.zero
    private var previousGesture = SIMD8<Float>.zero
    private var previousTongue: Tongue?
    private var lastTime = -Double.infinity
    private var generation: Float?

    // Never compare two different landmarks or a stale, occluded contour.
    private struct Tongue {
        let tip: Bool
        let position: SIMD2<Float> // in units of 40 mm, relative to the lips

        init?(_ frame: FaceFrame, gap: Float) {
            guard frame["mouthOccluded"] == 0, frame["mouthClose"] < 0.65 else { return nil }
            if frame["opticalTongueVisible"] == 1,
               let x = frame.signal("tongueTipX"), let y = frame.signal("tongueTipY") {
                tip = true
                position = SIMD2(x - 0.5, y - 0.5) * 2.5
            } else if frame["internalTongueVisible"] == 1, frame["internalTongueAge"] == 0,
                      let x = frame.signal("internalTongueX"), let y = frame.signal("internalTongueY") {
                tip = false
                position = SIMD2(x - 0.5, (y - 0.5) * gap)
            } else {
                return nil
            }
        }
    }

    @discardableResult
    mutating func update(_ frame: FaceFrame) -> Double {
        guard frame.isTracked, frame.timestamp.isFinite else {
            self = Self()
            return 0
        }

        // Express the inner lip gap on roughly the same scale as the blend shapes.
        let hasMesh = frame.vertices.count == TongueMesh.faceCount
        let gap = hasMesh ? abs(frame.vertices[24].y - frame.vertices[25].y) / 0.04 : 0
        let tongue = Tongue(frame, gap: gap)
        let mouth = frame["mouthRight"] - frame["mouthLeft"]
        let jaw = frame["jawRight"] - frame["jawLeft"]
        // Leave 2 mm of slack at rest. Use the actual lip gap even when the
        // jaw is lowered behind closed lips. Mirror the user's left and right.
        let opening = hasMesh ? (gap - 0.05) / 0.65 : frame["jawOpen"] - frame["mouthClose"]
        response.opening = simd_clamp(opening, 0, 1)
        response.lateral = simd_clamp(mouth + 0.55 * jaw - (tongue?.position.x ?? 0), -1, 1)
        let shape = SIMD8<Float>(
            gap, frame["jawOpen"], frame["mouthClose"], frame["mouthPucker"], frame["mouthFunnel"],
            (frame["mouthSmileLeft"] + frame["mouthSmileRight"]) * 0.5,
            (frame["mouthLowerDownLeft"] + frame["mouthLowerDownRight"]) * 0.5,
            (frame["mouthUpperUpLeft"] + frame["mouthUpperUpRight"]) * 0.5
        )
        let gesture = SIMD8<Float>(
            frame["tongueOut"], frame["cheekPuff"], frame["cheekSquintLeft"], frame["cheekSquintRight"],
            mouth, jaw, frame["mouthDimpleLeft"], frame["mouthDimpleRight"]
        )
        let dt = frame.timestamp - lastTime
        let fit = frame.signal("fitGeneration")
        defer {
            previous = shape
            previousGesture = gesture
            previousTongue = tongue
            lastTime = frame.timestamp
            generation = fit
        }
        guard fit == generation, dt > 0, dt < 0.25 else {
            response.activity = 0
            return 0
        }

        // Take the strongest change within each group of correlated signals.
        let delta = shape - previous
        let interval = Float(max(dt, 0.05))
        let speed = max(delta.max(), -delta.min()) / interval
        // Give small tongue and cheek movements more gain, with a separate
        // noise floor for the less stable image-based tongue measurements.
        let change = gesture - previousGesture
        var accent = (max(change.max(), -change.min()) / interval - 0.32) / 1.35
        if let tongue, let previousTongue, tongue.tip == previousTongue.tip {
            let travel = distance(tongue.position, previousTongue.position)
            accent = max(accent, (travel - 0.025) / interval / 1.3)
        }
        // Let simultaneous gestures fill the remaining headroom. A held
        // expression contributes no energy after the initial movement.
        let lip = simd_clamp((speed - 0.25) / 2, 0, 1)
        let target = Double(lip + (1 - lip) * simd_clamp(accent, 0, 1))
        var level = response.activity
        let tau = target > level ? 0.035 : 0.12
        level += (target - level) * (1 - exp(-dt / tau))
        if level < 0.005 { level = 0 }
        response.activity = level
        return level
    }
}
