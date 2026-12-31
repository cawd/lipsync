#if os(iOS) || SWIFT_PACKAGE
import AVFoundation
import simd

/// Both the YUV image and TrueDepth map have the YUV camera's perspective
/// and field of view. Work in native sensor orientation, before any display
/// crop, rotation or selfie mirroring.
struct SensorProjection: Equatable {
    private let size, focal, principal, distortionCenter: SIMD2<Float>
    private let table: [Float]
    private let radiusScale: Float
    var hasLens: Bool { !table.isEmpty }

    /// ARCamera.intrinsics places (0, 0) at the first pixel's center. AV's
    /// lensDistortionCenter is measured from the corner of the image. Use
    /// corner coordinates for resizing and radial distortion, then convert
    /// to zero-based sample indices only at the end.
    init?(intrinsics: simd_float3x3, resolution: CGSize, width: Int, height: Int,
          lensCenter: CGPoint = .zero, lensTable: [Float] = []) {
        let reference = SIMD2(Float(resolution.width), Float(resolution.height))
        size = SIMD2(Float(width), Float(height))
        let scale = size / reference
        guard width >= 3, height >= 3, scale.x.isFinite, scale.y.isFinite, scale.y > 0,
              abs(scale.x / scale.y - 1) < 0.01,
              intrinsics.columns.0.y == 0, intrinsics.columns.0.z == 0,
              intrinsics.columns.1.x == 0, intrinsics.columns.1.z == 0, intrinsics.columns.2.z == 1
        else { return nil }
        focal = SIMD2(intrinsics.columns.0.x, intrinsics.columns.1.y) * scale
        principal = (SIMD2(intrinsics.columns.2.x, intrinsics.columns.2.y) + 0.5) * scale
        guard all(focal .> 0), all(focal .< size * 8), all(principal .> 0), all(principal .< size) else { return nil }
        distortionCenter = SIMD2(Float(lensCenter.x), Float(lensCenter.y)) * scale
        table = lensTable
        if !lensTable.isEmpty {
            guard table.count >= 2, all(distortionCenter .> 0), all(distortionCenter .< size),
                  table.allSatisfy({ abs($0) < 1 }) else { return nil }
            // A ray is ambiguous if r * (1 + magnification(r)) folds back
            // on itself. The derivative is linear within each LUT segment.
            for i in 1..<table.count where table[i] < table[i - 1] {
                let slope = table[i] - table[i - 1]
                guard 1 + table[i] + Float(i) * slope > 0 else { return nil }
            }
            radiusScale = Float(table.count - 1) / length(max(distortionCenter, size - distortionCenter))
        } else {
            radiusScale = 0
        }
    }

    func resized(width: Int, height: Int) -> Self? {
        if Float(width) == size.x && Float(height) == size.y { return self }
        let k = simd_float3x3([focal.x, 0, 0], [0, focal.y, 0], [principal.x - 0.5, principal.y - 0.5, 1])
        return Self(intrinsics: k, resolution: CGSize(width: CGFloat(size.x), height: CGFloat(size.y)),
                    width: width, height: height,
                    lensCenter: CGPoint(x: CGFloat(distortionCenter.x), y: CGFloat(distortionCenter.y)),
                    lensTable: table)
    }

    /// Project a camera-space point into a bilinear-safe, center-indexed pixel.
    func project(_ p: SIMD4<Float>) -> SIMD2<Float>? {
        guard p.z < -0.09, all(abs(p) .< Float.infinity) else { return nil }
        var pixel = principal + focal * SIMD2(p.x, -p.y) / -p.z
        if hasLens {
            // AVCameraCalibrationData.h's reference implementation pulls a
            // rectified sample from the distorted image with the forward LUT.
            let v = pixel - distortionCenter
            let r = length(v) * radiusScale
            guard r.isFinite else { return nil }
            pixel += magnification(r) * v
        }
        pixel -= 0.5
        guard all(pixel .>= 0), all(pixel .< size - 1) else { return nil }
        return pixel
    }

    private func magnification(_ r: Float) -> Float {
        let i = Int(min(r, Float(table.count - 2)))
        return table[i] + min(1, r - Float(i)) * (table[i + 1] - table[i])
    }

    /// Camera ray per metre of axial depth. Invert the very same radial
    /// function used by project(), only for explicitly requested image points.
    func ray(at pixel: SIMD2<Float>) -> SIMD3<Float>? {
        guard all(pixel .>= 0), all(pixel .< size - 1) else { return nil }
        var corner = pixel + 0.5
        if hasLens {
            let v = corner - distortionCenter
            let observed = length(v) * radiusScale
            if observed > 0 {
                var lo: Float = 0, hi = Float(table.count - 1)
                guard observed <= hi * (1 + table[table.count - 1]) else { return nil }
                for _ in 0..<24 {
                    let r = (lo + hi) / 2
                    if r * (1 + magnification(r)) < observed { lo = r } else { hi = r }
                }
                corner = distortionCenter + v / (1 + magnification((lo + hi) / 2))
            }
        }
        let xy = (corner - principal) / focal
        let ray = SIMD3(xy.x, -xy.y, -1)
        guard let check = project(SIMD4(ray, 1)), distance(check, pixel) < 0.002 else { return nil }
        return ray
    }
}

/// AVDepthData is delivered less often than RGB. Keep only lens parameters
/// across those gaps, never a frame, depth map, or stale camera intrinsics.
struct SensorRegistration {
    private var lens: Lens?

    struct Lens {
        let reference: CGSize
        let center: CGPoint
        let table: [Float]

        init(reference: CGSize, center: CGPoint, data: Data?) {
            self.reference = reference
            self.center = center
            table = data?.withUnsafeBytes { bytes in
                guard bytes.count.isMultiple(of: MemoryLayout<Float>.stride) else { return [.nan] }
                return stride(from: 0, to: bytes.count, by: MemoryLayout<Float>.stride).map {
                    bytes.loadUnaligned(fromByteOffset: $0, as: Float.self)
                }
            } ?? []
        }
    }

    mutating func projection(intrinsics: simd_float3x3, resolution: CGSize,
                             calibration: AVCameraCalibrationData?) -> SensorProjection? {
        let update = calibration.map { Lens(reference: $0.intrinsicMatrixReferenceDimensions,
                                             center: $0.lensDistortionCenter, data: $0.lensDistortionLookupTable) }
        return projection(intrinsics: intrinsics, resolution: resolution, update: update)
    }

    mutating func projection(intrinsics: simd_float3x3, resolution: CGSize, update: Lens?) -> SensorProjection? {
        guard let width = Int(exactly: resolution.width), let height = Int(exactly: resolution.height) else { return nil }
        if let update { lens = update.table.isEmpty ? nil : update }
        var center = CGPoint.zero
        if let lens {
            let sx = resolution.width / lens.reference.width, sy = resolution.height / lens.reference.height
            guard sx.isFinite, sy.isFinite, sy > 0, abs(sx / sy - 1) < 0.01 else {
                self.lens = nil
                return nil
            }
            center = CGPoint(x: lens.center.x * sx, y: lens.center.y * sy)
        }
        let projection = SensorProjection(intrinsics: intrinsics, resolution: resolution, width: width, height: height,
                                          lensCenter: center, lensTable: lens?.table ?? [])
        if projection == nil { lens = nil }
        return projection
    }
}
#endif
