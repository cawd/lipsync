import Foundation
import simd

/// Motion only. Times are seconds on the phone's monotonic clock.
/// Pose is face-local to the current interface orientation, before mirroring. Vertices are in meters.
struct FaceFrame: Sendable {
    let timestamp: Double
    let isTracked: Bool
    let pose: simd_float4x4
    let shapes: [String: Float]
    let vertices: [SIMD3<Float>]
    let indices: [UInt16]

    /// ARKit can spell bilateral keys "eyeBlink_L", while the Swift
    /// property is named "eyeBlinkLeft". Directional keys like jawLeft are literal.
    func signal(_ key: String) -> Float? {
        if let value = shapes[key] { return value }
        if key.hasSuffix("Left") { return shapes[key.dropLast(4) + "_L"] }
        if key.hasSuffix("Right") { return shapes[key.dropLast(5) + "_R"] }
        return nil
    }

    /// Use signal(_:) for measurements. Only display code may treat missing as zero.
    subscript(_ key: String) -> Float { signal(key) ?? 0 }

    static func absent(at time: Double) -> Self {
        FaceFrame(timestamp: time, isTracked: false, pose: matrix_identity_float4x4,
                  shapes: [:], vertices: [], indices: [])
    }
}
