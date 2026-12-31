#if os(iOS) || SWIFT_PACKAGE
import AVFoundation
import simd

/// Only current, directly observed pixels qualify for 3D. The asynchronous
/// model supplies a search location, never a depth ray or a visibility flag.
struct TipFit {
    private let model = TipModel.Stream()
    private var lastLoss = -Double.infinity
    private var lastTime = -Double.infinity
    private var reachCorrection: Float = 0
    private var lastMeasurement = -Double.infinity
    private var priorOffset: SIMD2<Float>?

    mutating func propose(_ vertices: [SIMD3<Float>], image: CVPixelBuffer, time: Double,
                          transform: simd_float4x4, projection: SensorProjection,
                          shapes: inout [String: Float]) -> TipModel.Detection? {
        shapes["tipInference"] = nil
        shapes["tipInferenceAge"] = nil
        shapes["tipModelScore"] = nil
        let n = transform.columns.2, p = transform.columns.3
        let facing = dot(SIMD3(n.x,n.y,n.z), normalize(SIMD3(-p.x,-p.y,-p.z)))
        guard vertices.count == TongueMesh.faceCount, shapes["mouthOccluded"] == nil,
              (shapes["tongueOut"] ?? 0) > 0.08, facing > 0.93 else {
            lastLoss = time
            return nil
        }
        let a = vertices[24], b = vertices[25], mid = (a + b) * 0.5
        guard let origin = projection.project(transform * SIMD4(mid,1)),
              let side = projection.project(transform * SIMD4(mid + SIMD3(0.01,0,0),1)),
              let crop = TipModel.Crop(center: origin, right: (side - origin) * 100) else {
            lastLoss = time
            return nil
        }
        let z = max(a.z,b.z) + 0.012 * (shapes["tongueOut"] ?? 0)
        let plane = TipModel.Plane(projection: projection, transform: transform, origin: [mid.x,mid.y,z])
        return model.sample(image: image, time: time, crop: crop, plane: plane, gap: abs(a.y - b.y),
                            since: lastLoss, shapes: &shapes)
    }

    mutating func refine(_ vertices: [SIMD3<Float>], proposal: TipModel.Detection?, pixel: SIMD2<Float>?,
                         lateral: SIMD2<Float>?,
                         transform: simd_float4x4, projection: SensorProjection, time: Double,
                         depth: DepthFit, map: AVDepthData?, depthTime: Double,
                         imageSize: SIMD2<Float>, shapes: inout [String: Float]) {
        for key in ["tipU","tipV","tipCameraX","tipCameraY","tipCameraZ","tipModelMatch",
                    "tongueTipX","tongueTipY","tongueReach"] { shapes[key] = nil }
        guard time.isFinite, time > lastTime, vertices.count == TongueMesh.faceCount,
              shapes["opticalTongueVisible"] == 1, shapes["mouthOccluded"] == nil else {
            reachCorrection = 0
            lastMeasurement = -.infinity
            lastTime = -.infinity
            priorOffset = nil
            return
        }
        let a = vertices[24], b = vertices[25]
        let mid = (a + b) * 0.5
        let lip = SIMD3(mid.x, min(a.y,b.y), max(a.z,b.z))
        let gap = abs(a.y - b.y)
        let amount = shapes["tongueOut"] ?? 0
        let elapsed = time - lastTime
        let dt = Float(min(0.05, elapsed))
        lastTime = time

        var offset = SIMD2(((shapes["opticalTongueX"] ?? 0.5) - 0.5) * 0.036,
                           -(shapes["opticalTongueDrop"] ?? 0) * 0.04)
        if let lateral {
            offset = lateral
            shapes["tipModelMatch"] = 1
        } else if let pixel {
            // The legacy optical fields compress X to ±18 mm and are
            // smoothed. A resolved tip has a more precise current image ray.
            let plane = TipModel.Plane(projection: projection, transform: transform,
                                       origin: lip + SIMD3(0,0,0.012 * amount))
            if let point = plane.offset(at: pixel), abs(point.x) <= 0.030,
               (-0.041 ... -0.004).contains(point.y) { offset = point }
        }
        let current = offset
        if lateral == nil, let proposal {
            let observed = proposal.offset + SIMD2(0, gap * 0.5)
            let error = observed - offset
            if length(error) < 0.009 {
                offset += error * (proposal.confidence * (pixel == nil ? 0.45 : 0.22))
                shapes["tipModelMatch"] = 1
            }
        }
        let neutralReach = 0.008 + 0.014 * amount
        if elapsed > 0.06 || priorOffset.map({ distance($0, current) >= 0.012 }) == true {
            reachCorrection = 0
            lastMeasurement = -.infinity
            priorOffset = nil
        }
        if let pixel, all(pixel .>= 0), all(pixel .< imageSize) {
            let unit = (pixel + 0.5) / imageSize
            shapes["tipU"] = unit.x
            shapes["tipV"] = unit.y
            let front = transform * SIMD4(lip, 1)
            if let point = depth.measuredPoint(at: pixel, near: SIMD3(front.x,front.y,front.z),
                                               time: time, depth: map, depthTime: depthTime, projection: projection),
               let bias = depth.acceptedBias {
                let aligned = simd_inverse(transform) * SIMD4(point * (1 + bias / -point.z), 1)
                let reach = aligned.z - lip.z - 0.003
                let xy = SIMD2(aligned.x - lip.x, aligned.y - lip.y)
                if (0.003...0.045).contains(reach), distance(current, xy) <= 0.013 {
                    // Camera axes, uncorrected, in meters. Preserve the raw
                    // measurement separately from the modeled visual surface.
                    shapes["tipCameraX"] = 0.5 + point.x * 0.5
                    shapes["tipCameraY"] = 0.5 + point.y * 0.5
                    shapes["tipCameraZ"] = -point.z
                    lastMeasurement = time
                    reachCorrection += 0.45 * (reach - neutralReach - reachCorrection)
                    offset += (xy - offset) * 0.25
                }
            }
        }
        // Only the *visualization* decays to the prior between depth maps.
        // The three measurement keys above are absent on all other frames.
        if time - lastMeasurement > 0.065 { reachCorrection *= exp(-dt / 0.035) }
        if time - lastMeasurement > 0.18 { reachCorrection = 0 }
        if abs(reachCorrection) > 0.00005 {
            shapes["tongueReach"] = simd_clamp(neutralReach + reachCorrection, 0.003, 0.045) / 0.05
        }
        if let old = priorOffset {
            // Damp submillimeter jitter without lagging a rapid change of side.
            let response = simd_smoothstep(0.001, 0.008, distance(old, offset))
            let tau = simd_mix(0.023, 0.006, response)
            offset = old + (offset - old) * (1 - exp(-dt / tau))
        }
        priorOffset = offset
        let encoded = clamp(0.5 + offset / 0.10, min: .zero, max: SIMD2(repeating: 1))
        shapes["tongueTipX"] = encoded.x
        shapes["tongueTipY"] = encoded.y
    }
}
#endif
