#if os(iOS) || SWIFT_PACKAGE
import AVFoundation
import simd

/// Synchronous, per-anchor fit. The raw surface, front image, display pose
/// and optional depth arrive from a single ARFrame. ML workers can each
/// borrow one read-only pixel buffer, never an ARFrame.
struct FaceFusion {
    private var registration = SensorRegistration()
    private var optical = OpticalFit()
    private let landmarks = FaceLandmarks()
    private var tip = TipFit()
    private var depth = DepthFit()
    private var surface = SurfaceFit()
    private var stabilizer = MotionStabilizer()
    private var anchor: UUID?
    private var topology = [UInt16]()
    private var lastTime = -Double.infinity
    private var generation: UInt16 = 0

    mutating func reset() {
        guard anchor != nil else { return }
        let next = generation &+ 1
        self = Self()
        generation = next
    }

    mutating func frame(anchorID: UUID, time: Double, vertices: [SIMD3<Float>], indices: [UInt16],
                        pose: simd_float4x4, transform: simd_float4x4, intrinsics: simd_float3x3,
                        resolution: CGSize, image: CVPixelBuffer, map: AVDepthData?, depthTime: Double,
                        coefficients: [String: Float]) -> FaceFrame {
        guard time.isFinite, !vertices.isEmpty else {
            reset()
            return .absent(at: time.isFinite ? time : 0)
        }
        if anchorID != anchor || time <= lastTime || time - lastTime > 0.12 || topology != indices {
            reset()
            anchor = anchorID
            topology = indices
        }
        lastTime = time
        var shapes = coefficients
        if vertices.count == TongueMesh.faceCount,
           !(0.003...0.050).contains(abs(vertices[24].y - vertices[25].y)) || (shapes["mouthClose"] ?? 0) >= 0.65 {
            shapes["mouthOccluded"] = 1
        }
        // A local counter lets the Mac discard a neutral pose even if its
        // newest-frame queue skipped the brief absence between two anchors.
        shapes["fitGeneration"] = Float(generation) / Float(UInt16.max)
        let visibility = FaceVisibility.weights(vertices, indices: indices, transform: transform)
        let projection = registration.projection(intrinsics: intrinsics, resolution: resolution,
                                                 calibration: map?.cameraCalibrationData)
        var fitted = vertices
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        if let projection = projection?.resized(width: width, height: height) {
            // First locate the skin feature. Sample depth on that same ray,
            // then remove the image shift explained by its depth change.
            let proposal = tip.propose(vertices, image: image, time: time, transform: transform,
                                       projection: projection, shapes: &shapes)
            let motion = optical.residuals(vertices, visibility: visibility, time: time, buffer: image,
                                           transform: transform, intrinsics: intrinsics, projection: projection,
                                           proposal: proposal, shapes: &shapes)
            let rgb = landmarks.refine(motion, vertices: vertices, indices: indices, visibility: visibility,
                                       time: time, image: image, transform: transform, projection: projection, shapes: &shapes)
            let z = depth.residuals(vertices, indices: indices, visibility: visibility, time: time,
                                    depth: map, depthTime: depthTime, transform: transform,
                                    optical: rgb.offsets, opticalSupport: rgb.weights,
                                    projection: projection, shapes: &shapes)
            if let map, map.isDepthDataFiltered { shapes["depthFiltered"] = 1 }
            if let map, map.depthDataQuality == .low { shapes["depthLowQuality"] = 1 }
            let eye = simd_inverse(transform).columns.3
            tip.refine(vertices, proposal: proposal, pixel: optical.tipPixel, lateral: optical.lateral,
                       transform: transform, projection: projection, time: time, depth: depth, map: map,
                       depthTime: depthTime, imageSize: [Float(width), Float(height)], shapes: &shapes)
            fitted = surface.refine(vertices, indices: indices, optical: rgb.offsets, opticalSupport: rgb.weights,
                                    depth: z.offsets, depthSupport: z.weights, visibility: visibility,
                                    eye: SIMD3(eye.x, eye.y, eye.z), opticalNormals: rgb.normals,
                                    opticalSeeded: rgb.seeded, depthFraction: depth.holdFraction)
        } else {
            optical.reset()
            landmarks.reset()
            tip = TipFit()
            depth.reset()
            surface.reset()
            stabilizer.reset()
        }
        let stable = stabilizer.stabilize(vertices, refined: fitted, pose: pose, time: time,
                                          visibility: visibility, indices: indices)
        shapes["motionBefore"] = stabilizer.change.x
        shapes["motionAfter"] = stabilizer.change.y
        return FaceFrame(timestamp: time, isTracked: true, pose: stable.pose, shapes: shapes,
                         vertices: stable.points, indices: indices)
    }
}
#endif
