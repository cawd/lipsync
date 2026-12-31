#if os(iOS) || SWIFT_PACKAGE
import CoreVideo
import simd

/// Borrowed only while the ARFrame's full-range YCbCr buffer is locked.
/// Coordinates refer to the native sensor, independent of the preview rotation.
struct FaceCamera {
    let transform: simd_float4x4
    let projection: SensorProjection?
    let width, height, strideY, strideUV: Int
    let y, uv: UnsafePointer<UInt8>

    init(transform: simd_float4x4, intrinsics: simd_float3x3, projection: SensorProjection? = nil,
         width: Int, height: Int, strideY: Int, strideUV: Int,
         y: UnsafePointer<UInt8>, uv: UnsafePointer<UInt8>) {
        self.transform = transform
        self.width = width
        self.height = height
        self.strideY = strideY
        self.strideUV = strideUV
        self.y = y
        self.uv = uv
        if let projection {
            self.projection = projection.resized(width: width, height: height)
        } else {
            self.projection = SensorProjection(intrinsics: intrinsics, resolution: CGSize(width: width, height: height),
                                               width: width, height: height)
        }
    }

    var frontal: Bool {
        let t = transform.columns.3
        let n = transform.columns.2
        let toCamera = SIMD3(-t.x, -t.y, -t.z)
        return (0.18...0.90).contains(toCamera.z)
            && dot(normalize(toCamera), SIMD3(n.x, n.y, n.z)) > 0.82
    }

    func project(_ point: SIMD3<Float>) -> SIMD2<Float>? {
        projection?.project(transform * SIMD4(point, 1))
    }

    func luma(_ pixel: SIMD2<Float>) -> Float {
        let x = Int(pixel.x), row = Int(pixel.y)
        let p = y + (row * strideY + x)
        let u = pixel.x - Float(x), v = pixel.y - Float(row)
        let top = Float(p[0]) * (1 - u) + Float(p[1]) * u
        let bottom = Float(p[strideY]) * (1 - u) + Float(p[strideY + 1]) * u
        return top + (bottom - top) * v
    }

    func chroma(_ pixel: SIMD2<Float>) -> SIMD2<Float> {
        let i = Int(pixel.y) / 2 * strideUV + Int(pixel.x) / 2 * 2
        return SIMD2(Float(uv[i]), Float(uv[i + 1]))
    }
}

/// Register a small reference patch to the current ARKit prediction at each
/// visible vertex. The last location only seeds the search. All distances are
/// measured from the same reference so repeated movements cannot accumulate.
struct OpticalFit {
    private struct Patch {
        let direction: SIMD3<Float>
        let inverse: simd_float2x2
        let normal: SIMD2<Float>
        let variance, texture: Float
        var shift = SIMD2<Float>.zero
    }

    private var patches = [Patch?]()
    private var reference = [SIMD3<Float>]()
    private var scratch = [Float](repeating: 0, count: 49)
    private var lastTime = -Double.infinity
    private var lastDirection: SIMD3<Float>?
    private var usedLens = false
    private var oral = OralFit()
    private(set) var lateral: SIMD2<Float>?
    private var lateralPixel: SIMD2<Float>?
    var tipPixel: SIMD2<Float>? { oral.tipPixel ?? lateralPixel }
    private static let step: Float = 0.001

    mutating func reset() { self = Self() }

    /// A unit normal marks an edge that only constrains one axis. A zero
    /// normal means both axes are observable. Seeded vertices have a new
    /// optical reference, so the solver must also refresh their depth origin.
    typealias Motion = (offsets: [SIMD2<Float>], weights: [Float], normals: [SIMD2<Float>], seeded: [Bool])

    mutating func residuals(_ vertices: [SIMD3<Float>], visibility: [Float], time: Double,
                            buffer: CVPixelBuffer, transform: simd_float4x4, intrinsics: simd_float3x3,
                            projection: SensorProjection? = nil, proposal: TipModel.Detection? = nil,
                            shapes: inout [String: Float]) -> Motion {
        shapes["opticalSupport"] = nil
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            reset()
            return ([], [], [], [])
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1),
              CVPixelBufferGetWidthOfPlane(buffer, 1) * 2 >= width,
              CVPixelBufferGetHeightOfPlane(buffer, 1) * 2 >= height else {
            reset()
            return ([], [], [], [])
        }
        let camera = FaceCamera(transform: transform, intrinsics: intrinsics, projection: projection,
                                width: width, height: height,
                                strideY: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
                                strideUV: CVPixelBufferGetBytesPerRowOfPlane(buffer, 1),
                                y: y.assumingMemoryBound(to: UInt8.self), uv: uv.assumingMemoryBound(to: UInt8.self))
        return fit(vertices, visibility: visibility, time: time, camera: camera, proposal: proposal, shapes: &shapes)
    }

    mutating func fit(_ vertices: [SIMD3<Float>], visibility: [Float], time: Double,
                      camera: FaceCamera, proposal: TipModel.Detection? = nil, shapes: inout [String: Float]) -> Motion {
        shapes["opticalSupport"] = nil
        guard time.isFinite, visibility.count == vertices.count, !vertices.isEmpty,
              let projection = camera.projection else {
            reset()
            return ([], [], [], [])
        }
        let dt = time - lastTime
        let eye = simd_inverse(camera.transform).columns.3
        let direction = normalize(SIMD3(eye.x, eye.y, eye.z))
        guard all(abs(direction) .< 2), direction.z > 0.5 else {
            reset()
            return ([], [], [], [])
        }
        let turn = distance(direction, lastDirection ?? direction)
        if dt <= 0 || dt > 0.09 || turn > 0.14 || usedLens != projection.hasLens || patches.count != vertices.count {
            patches = .init(repeating: nil, count: vertices.count)
            reference = .init(repeating: .zero, count: vertices.count * 25)
            oral = OralFit()
        }
        lastTime = time
        lastDirection = direction
        usedLens = projection.hasLens
        var weights = [Float](repeating: 0, count: vertices.count)
        var offsets = [SIMD2<Float>](repeating: .zero, count: vertices.count)
        var normals = offsets
        var seeded = [Bool](repeating: false, count: vertices.count)
        var supported = 0
        for (i, point) in vertices.enumerated() {
            guard visibility[i].isFinite, visibility[i] > 0, let grid = Grid(camera, point: point) else {
                patches[i] = nil
                continue
            }
            let start = i * 25
            guard var patch = patches[i] else {
                patches[i] = acquire(camera, grid: grid, start: start, direction: direction)
                seeded[i] = patches[i] != nil
                continue
            }
            // Gradual changes of viewpoint alter the appearance of the skin.
            // Device roll leaves this face-local direction unchanged.
            let angle = distance(direction, patch.direction)
            guard angle < 0.22, let match = align(camera, grid: grid, start: start, patch: patch) else {
                patches[i] = nil
                continue
            }
            patch.shift = match.shift
            patches[i] = patch
            offsets[i] = patch.shift * Self.step
            normals[i] = patch.normal
            weights[i] = min(1, visibility[i]) * match.confidence * min(1, (0.22 - angle) / 0.10)
            supported += 1
        }
        oral.refine(vertices, time: time, camera: camera, shapes: &shapes)
        lateral = nil
        lateralPixel = nil
        if let proposal, proposal.confidence > 0.55, abs(proposal.offset.x) > 0.016,
           shapes["opticalTongueVisible"] == nil, (shapes["tongueOut"] ?? 0) > 0.20,
           shapes["mouthOccluded"] == nil, vertices.count == TongueMesh.faceCount, camera.frontal {
            let a = vertices[24], b = vertices[25]
            var center = (a + b) * 0.5
            center.z = max(a.z,b.z) + 0.012 * (shapes["tongueOut"] ?? 0)
            if let tip = OralFit.lateralTip(near: proposal.offset, center: center, camera: camera),
               let pixel = camera.project(center + SIMD3(tip,0)) {
                let offset = tip + SIMD2(0, abs(a.y - b.y) * 0.5)
                lateral = offset
                lateralPixel = pixel
                shapes["opticalTongueVisible"] = 1
                shapes["opticalTongueX"] = simd_clamp(0.5 + tip.x / 0.036, 0, 1)
                shapes["opticalTongueDrop"] = simd_clamp(-offset.y / 0.040, 0.001, 1)
                shapes["opticalTongueWidth"] = 0.25
            }
        }
        guard supported > 0 else { return ([], [], [], seeded) }
        shapes["opticalSupport"] = Float(supported) / Float(vertices.count)
        return (offsets, weights, normals, seeded)
    }

    /// A local linearization of the calibrated image projection, in pixels/mm.
    private struct Grid {
        let center, dx, dy: SIMD2<Float>

        init?(_ camera: FaceCamera, point p: SIMD3<Float>) {
            guard let center = camera.project(p),
                  let right = camera.project(p + SIMD3(step, 0, 0)),
                  let up = camera.project(p + SIMD3(0, step, 0)) else { return nil }
            self.center = center
            dx = right - center
            dy = up - center
            let sx = length(dx), sy = length(dy)
            // The search can move 3 mm in addition to the 2 mm patch radius.
            let margin = 5 * (abs(dx) + abs(dy)) + 1
            guard min(sx, sy) >= 0.9, abs(dx.x * dy.y - dx.y * dy.x) >= 0.5 * sx * sy,
                  all(center .>= margin),
                  all(center + margin .< SIMD2(Float(camera.width), Float(camera.height))) else { return nil }
        }
    }

    /// Inverse compositional Lucas–Kanade. Cache the reference and the
    /// inverse structure tensor. Project both the constant and the contrast
    /// of the template out of its gradients to reject exposure changes.
    private mutating func acquire(_ camera: FaceCamera, grid: Grid, start: Int,
                                  direction: SIMD3<Float>) -> Patch? {
        var k = 0
        for row in -3...3 {
            let origin = grid.center + Float(row) * grid.dy
            for col in -3...3 {
                scratch[k] = camera.luma(origin + Float(col) * grid.dx)
                k += 1
            }
        }
        var sum = SIMD3<Float>.zero, energy = SIMD3<Float>.zero
        k = start
        for row in 1...5 {
            for col in 1...5 {
                let j = 7 * row + col
                let sample = SIMD3((scratch[j+1] - scratch[j-1]) * 0.5,
                                   (scratch[j+7] - scratch[j-7]) * 0.5, scratch[j])
                sum += sample
                energy += sample * sample.z
                reference[k] = sample
                k += 1
            }
        }
        let mean = sum / 25
        energy -= sum * mean.z
        guard mean.z > 18, mean.z < 241, energy.z > 400 else { return nil }
        let gain = SIMD3(energy.x, energy.y, 0) / energy.z
        var xx: Float = 0, yy: Float = 0, xy: Float = 0
        for i in start..<start+25 {
            var sample = reference[i] - mean
            sample -= gain * sample.z
            reference[i] = sample
            xx += sample.x * sample.x
            yy += sample.y * sample.y
            xy += sample.x * sample.y
        }
        let major = (xx + yy + length(SIMD2(xx - yy, 2 * xy))) * 0.5
        let minor = xx + yy - major
        guard major > 250 else { return nil }
        let damping = 90 + 0.03 * major
        let normal: SIMD2<Float>, inverse: simd_float2x2
        if minor < max(250, 0.10 * major) {
            // An eyelid or a nostril edge gives no information along its tangent.
            normal = normalize(xx >= yy ? SIMD2(xx - minor, xy) : SIMD2(xy, yy - minor))
            let v = normal / (major + damping)
            inverse = simd_float2x2(v * normal.x, v * normal.y)
        } else {
            normal = .zero
            inverse = simd_inverse(simd_float2x2([xx + damping, xy], [xy, yy + damping]))
        }
        return Patch(direction: direction, inverse: inverse, normal: normal, variance: energy.z,
                     texture: min(1, (major - 250) / 950))
    }

    private func align(_ camera: FaceCamera, grid: Grid, start: Int, patch: Patch)
        -> (shift: SIMD2<Float>, confidence: Float)? {
        var shift = patch.shift
        for pass in 0...2 {
            let center = grid.center + shift.x * grid.dx + shift.y * grid.dy
            var cross = SIMD3<Float>.zero, sum: Float = 0, square: Float = 0
            var k = start
            for row in -2...2 {
                let origin = center + Float(row) * grid.dy
                for col in -2...2 {
                    let value = camera.luma(origin + Float(col) * grid.dx) - 128
                    cross += value * reference[k]
                    sum += value
                    square += value * value
                    k += 1
                }
            }
            let variance = square - sum * sum / 25
            let gain = sqrt(variance / patch.variance)
            guard variance > 300, abs(sum / 25) < 110, (0.35...2.8).contains(gain),
                  cross.z > 0.55 * gain * patch.variance else { return nil }
            let rhs = -SIMD2(cross.x, cross.y)
            let delta = patch.inverse * rhs / gain
            guard length(delta) < 2.1 else { return nil }
            shift += 0.8 * delta
            shift /= max(1, length(shift) / 3)
            // Re-sample the actual image after a larger step. Near a stationary
            // solution one iteration is enough and avoids most extra reads.
            if pass < 2, length(delta) > 0.06 { continue }
            // Score the last sampled location, not an extrapolation. A step
            // pointing past the 3 mm cap cannot explain the remaining error.
            let error = variance - cross.z * cross.z / patch.variance
            let limit = min(0.30 * variance, 650 + 0.025 * variance)
            guard error < limit else { return nil }
            if length(shift) < 0.0001 { shift = .zero }
            let texture = min(patch.texture, (variance - 300) / 900)
            return (shift, texture * min(1, 1.5 * (1 - error / limit)))
        }
        return nil
    }
}
#endif
