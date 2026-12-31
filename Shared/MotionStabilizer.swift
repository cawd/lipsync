#if os(iOS) || SWIFT_PACKAGE
import simd

/// Filter in face space before applying head orientation. The new measurements
/// always start from ARKit's unfiltered mesh. No output feeds camera tracking.
struct MotionStabilizer {
    private var apertures = Apertures()
    private var lastTime = -Double.infinity
    private var last = [SIMD3<Float>]()
    private var lastRefined = [SIMD3<Float>]()
    private var meanSquare = SIMD2<Float>.zero

    /// RMS change per frame in meters, before and after filtering. This
    /// includes intentional movements and says nothing about absolute accuracy.
    var change: SIMD2<Float> {
        min(SIMD2(sqrt(meanSquare.x), sqrt(meanSquare.y)), SIMD2(repeating: 1))
    }

    private var position = [SIMD3<Float>]()
    private var velocity = [SIMD3<Float>]()
    private var target = [SIMD3<Float>]()
    private var rawRotation = simd_quatf(real: 1, imag: .zero)
    private var rotation = simd_quatf(real: 1, imag: .zero)
    private var angularVelocity = SIMD3<Float>.zero

    mutating func reset() { self = Self() }

    mutating func stabilize(_ vertices: [SIMD3<Float>], refined: [SIMD3<Float>],
                            pose: simd_float4x4, time: Double, visibility: [Float] = [],
                            indices: [UInt16] = []) -> (points: [SIMD3<Float>], pose: simd_float4x4) {
        let dt = Float(time - lastTime)
        let q = simd_normalize(simd_quatf(pose))
        guard vertices.count == refined.count, !vertices.isEmpty, time.isFinite else {
            reset()
            return (vertices, pose)
        }
        lastTime = time
        guard dt > 0, dt < 0.12, position.count == vertices.count,
              abs(simd_dot(rawRotation, q)) > 0.91 else {
            rawRotation = q
            rotation = q
            angularVelocity = .zero
            last = vertices
            lastRefined = refined
            meanSquare = .zero
            position = refined
            if visibility.count == vertices.count {
                for i in vertices.indices where visibility[i] <= 0 { position[i] = vertices[i] }
            }
            apertures = Apertures(vertices, indices: indices)
            apertures.constrain(&position, to: vertices, visibility: visibility)
            FaceIntegrity.limit(&position, reference: vertices, indices: indices, apertures: apertures)
            velocity = [SIMD3<Float>](repeating: .zero, count: vertices.count)
            target = position
            return (position, pose)
        }

        // Speed-adaptive low pass, following Casiez et al. (CHI 2012).
        // Average signed velocity before taking its magnitude. Alternating
        // jitter cancels while sustained motion raises the cutoff quickly.
        func alpha(_ hz: Float) -> Float { 1 - exp(-2 * .pi * hz * dt) }
        let updateSpeed = alpha(3.5)
        let step = q * rawRotation.inverse
        let omega = step.imag * ((step.real < 0 ? -2 : 2) / dt)
        angularVelocity += (omega - angularVelocity) * updateSpeed
        let headHz = 0.95 + min(22, 13 * max(0, length(angularVelocity) - 0.06))
        rotation = simd_normalize(simd_slerp(rotation, q, alpha(headHz)))
        rawRotation = q
        var view = simd_float4x4(rotation)
        view.columns.3 = pose.columns.3

        // Filter the combined position, never the sum of two independently
        // lagging trajectories. When ARKit catches up to a feature first seen
        // in the image, the target stays where the observation put it.
        var output = position
        for i in vertices.indices {
            velocity[i] += ((vertices[i] - last[i]) / dt - velocity[i]) * updateSpeed
            let boost = min(27, 480 * max(0, length(velocity[i]) - 0.006))
            if visibility.count == vertices.count && visibility[i] <= 0 {
                target[i] = vertices[i]
                output[i] = vertices[i]
                velocity[i] = .zero
                continue
            }
            target[i] += (refined[i] - target[i]) * alpha(6.5 + boost)
            output[i] += (target[i] - output[i]) * alpha(4.2 + boost)
        }
        apertures.constrain(&output, to: vertices, visibility: visibility)
        FaceIntegrity.limit(&output, reference: vertices, indices: indices, apertures: apertures)
        var squared = SIMD2<Float>.zero
        for i in vertices.indices {
            squared += SIMD2(distance_squared(lastRefined[i], refined[i]),
                             distance_squared(position[i], output[i]))
        }
        position = output
        meanSquare += (squared / Float(vertices.count) - meanSquare) * (1 - exp(-dt / 0.35))
        lastRefined = refined
        last = vertices
        return (output, view)
    }
}
#endif
