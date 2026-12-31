#if os(iOS) || SWIFT_PACKAGE
import simd

/// Which parts of the fitted surface are visible to the sensor? Work in native
/// camera space so mirroring and screen rotation cannot change visibility.
enum FaceVisibility {
    static func weights(_ vertices: [SIMD3<Float>], indices: [UInt16],
                        transform: simd_float4x4) -> [Float] {
        var result = [Float](repeating: 0, count: vertices.count)
        guard !vertices.isEmpty, indices.count.isMultiple(of: 3),
              let largest = indices.max(), Int(largest) < vertices.count else { return result }

        // Bin the projected vertices, then test only rays intersecting each
        // triangle's bounds. This rejects e.g. the far cheek behind the nose.
        let bins = 32
        var first = [Int](repeating: -1, count: bins * bins)
        var next = [Int](repeating: -1, count: vertices.count)
        var pixels = [SIMD2<Float>]()
        var inverseDepth = [Float]()
        var normals = [SIMD3<Float>](repeating: .zero, count: vertices.count)
        pixels.reserveCapacity(vertices.count)
        inverseDepth.reserveCapacity(vertices.count)
        let t = transform.columns.3
        guard (-0.90 ... -0.18).contains(t.z) else { return result }
        let scale = -t.z * Float(bins) / 0.34
        let center = SIMD2(t.x, t.y) / -t.z
        func bin(_ v: Float) -> Int { Int(min(Float(bins - 1), max(0, v))) }
        for (i, point) in vertices.enumerated() {
            let p = transform * SIMD4(point, 1)
            guard p.z < -0.08, all(abs(p) .< 5) else { return result }
            let uv = (SIMD2(p.x, p.y) / -p.z - center) * scale + Float(bins / 2)
            pixels.append(uv)
            inverseDepth.append(-1 / p.z)
            let index = bin(uv.y) * bins + bin(uv.x)
            next[i] = first[index]
            first[index] = i
        }
        var winding: Float = 0
        for i in stride(from: 0, to: indices.count, by: 3) {
            let a = Int(indices[i]), b = Int(indices[i+1]), c = Int(indices[i+2])
            let normal = cross(vertices[b] - vertices[a], vertices[c] - vertices[a])
            winding += normal.z
            normals[a] += normal
            normals[b] += normal
            normals[c] += normal
            let origin = pixels[a], u = pixels[b] - origin, v = pixels[c] - origin
            let area = u.x * v.y - u.y * v.x
            guard abs(area) > 1e-6 else { continue }
            let lo = min(origin, min(pixels[b], pixels[c]))
            let hi = max(origin, max(pixels[b], pixels[c]))
            for y in bin(lo.y)...bin(hi.y) {
                for x in bin(lo.x)...bin(hi.x) {
                    var j = first[y * bins + x]
                    while j >= 0 {
                        let k = j
                        j = next[k]
                        guard k != a, k != b, k != c, result[k] == 0 else { continue }
                        let d = pixels[k] - origin
                        let s = (d.x * v.y - d.y * v.x) / area
                        let r = (u.x * d.y - u.y * d.x) / area
                        guard s >= 0, r >= 0, s + r <= 1 else { continue }
                        let front = (1 - s - r) * inverseDepth[a] + s * inverseDepth[b] + r * inverseDepth[c]
                        if 1 / front + 0.001 < 1 / inverseDepth[k] { result[k] = -1 }
                    }
                }
            }
        }

        let eye = simd_inverse(transform).columns.3
        let camera = SIMD3(eye.x, eye.y, eye.z)
        let sign: Float = winding < 0 ? -1 : 1
        for i in vertices.indices {
            guard result[i] >= 0, length_squared(normals[i]) > 1e-18 else { result[i] = 0; continue }
            let cosine = sign * dot(normalize(normals[i]), normalize(camera - vertices[i]))
            result[i] = min(1, max(0, (cosine - 0.24) / 0.46))
        }
        return result
    }
}
#endif
