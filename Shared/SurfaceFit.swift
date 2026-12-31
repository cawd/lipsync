#if os(iOS) || SWIFT_PACKAGE
import simd

/// A screened graph Laplacian over *residuals* in face-local meters. Never
/// smooth ARKit's positions or integrate a previous frame's deformation.
struct SurfaceFit {
    private var topology = [UInt16]()
    private var rows = [Int]()
    private var neighbors = [Int]()
    private var weights = [Float]()
    private var source = [SIMD3<Float>]()
    private var inverse = [SIMD3<Float>]()
    private var referenceParallax = [SIMD2<Float>]()
    private var gradient = [SIMD2<Float>]()
    private var field = [SIMD3<Float>]()
    private var scratch = [SIMD3<Float>]()

    mutating func reset() { self = Self() }

    /// Zero support permits weak interpolation from adjacent observations.
    /// Zero visibility blocks measurements and propagation in both directions.
    mutating func refine(_ vertices: [SIMD3<Float>], indices: [UInt16],
                         optical: [SIMD2<Float>] = [], opticalSupport: [Float] = [],
                         depth: [Float] = [], depthSupport: [Float] = [],
                         visibility: [Float] = [], eye: SIMD3<Float>? = nil,
                         opticalNormals: [SIMD2<Float>] = [], opticalSeeded: [Bool] = [],
                         depthFraction: Float = 1) -> [SIMD3<Float>] {
        let count = vertices.count
        let hasSeeds = opticalSeeded.count == count
        let hasXY = optical.count == count && opticalSupport.count == count
        let hasZ = depth.count == count && depthSupport.count == count
        guard count > 0, hasXY || hasZ || hasSeeds, visibility.isEmpty || visibility.count == count else { return vertices }
        if topology != indices || field.count != count {
            guard build(indices, count: count) else { return vertices }
        }

        // Keep the confidence in the observation exactly once. A coherent
        // patch with 50% confidence approaches half its measured displacement,
        // irrespective of tessellation density. Missing data has a soft anchor.
        var measuredZ = false, measuredXY = false
        for i in vertices.indices {
            guard visibility.isEmpty || visibility[i] > 0 else {
                field[i] = .zero
                source[i] = .zero
                inverse[i] = .zero
                gradient[i] = .zero
                continue
            }
            var c: Float = 0, d: Float = 0
            if hasXY, opticalSupport[i].isFinite, all(abs(optical[i]) .< 1) {
                c = min(1, max(0, opticalSupport[i]))
            }
            if hasZ, depthSupport[i].isFinite, depth[i].isFinite {
                d = min(1, max(0, depthSupport[i]))
            }
            let z = d > 0 ? d * min(0.005, max(-0.005, depth[i])) : 0
            field[i] = SIMD3(0, 0, z)
            measuredZ = measuredZ || z != 0
            measuredXY = measuredXY || c > 0
            let n = opticalNormals.count == count ? opticalNormals[i] : .zero
            gradient[i] = all(abs(n) .<= 1.01) && length_squared(n) > 0.25 ? normalize(n) : .zero
            var sum: Float = 0
            for k in rows[i]..<rows[i+1] {
                let j = neighbors[k]
                let visible = visibility.isEmpty || visibility[j] > 0
                let squared = distance_squared(vertices[i], vertices[j])
                let w: Float = visible && squared.isFinite ? 4e-6 / max(1e-6, squared) : 0
                weights[k] = w
                sum += w
            }
            // Unknown motion along a single edge can only be supplied by
            // connected neighbors. The normal and tangent solve independently.
            let diagonal = SIMD3(0.30 + 0.70 * c, 0.30, 0.30 + 0.70 * d)
            inverse[i] = 1 / (diagonal + sum)
            source[i] = SIMD3(c, diagonal.x, diagonal.z * z)
        }

        if hasSeeds {
            for i in vertices.indices where opticalSeeded[i] { referenceParallax[i] = .zero }
        }
        guard measuredZ || measuredXY else { return vertices }
        // Solve local depth first. Only its solved, bounded value may explain
        // any apparent image motion, even if the point is off axis.
        if measuredZ {
            for _ in 0..<4 {
                for i in vertices.indices {
                    var rhs = source[i].z
                    for k in rows[i]..<rows[i+1] { rhs += weights[k] * field[neighbors[k]].z }
                    scratch[i] = SIMD3(0, 0, field[i].z + 0.75 * (rhs * inverse[i].z - field[i].z))
                }
                swap(&field, &scratch)
            }
        }
        if measuredXY || hasSeeds {
            let fraction = min(1, max(0, depthFraction))
            for i in vertices.indices {
                let c = source[i].x, stiffness = source[i].y
                var xy = c > 0 ? optical[i] : .zero
                // When a patch is reacquired during a held expression, the
                // new template already contains its existing parallax.
                if hasZ, depthSupport[i] > 0, let eye {
                    let r = vertices[i] - eye
                    if r.z < -0.08, all(abs(r) .< 5) {
                        let slope = SIMD2(r.x, r.y) / r.z
                        let displacement = slope * (field[i].z / max(1, length(slope) / 0.75))
                        if hasSeeds, opticalSeeded[i] {
                            referenceParallax[i] = fraction > 1e-4 ? displacement / fraction : .zero
                        }
                        xy += displacement - referenceParallax[i] * fraction
                    }
                }
                let n = gradient[i]
                if n != .zero { xy = n * dot(n, xy) }
                xy *= c / max(1, length(xy) / 0.003)
                field[i] = SIMD3(xy.x, xy.y, field[i].z)
                source[i] = SIMD3(xy.x * stiffness, xy.y * stiffness, 0)
            }
        }
        if measuredXY {
            // Damped Jacobi avoids scan-order bias. No links cross a hole.
            for _ in 0..<4 {
                for i in vertices.indices {
                    var rhs = source[i]
                    for k in rows[i]..<rows[i+1] { rhs += weights[k] * field[neighbors[k]] }
                    let n = gradient[i], v = SIMD2(rhs.x, rhs.y)
                    var xy = v * inverse[i].x
                    if n != .zero {
                        xy += (v - n * dot(n, v)) * (inverse[i].y - inverse[i].x)
                    }
                    let current = field[i]
                    let next = SIMD3(xy.x, xy.y, current.z)
                    scratch[i] = current + 0.75 * (next - current)
                }
                swap(&field, &scratch)
            }
        }
        var result = vertices
        for i in result.indices {
            let v = field[i], limit = max(1, length(SIMD2(v.x, v.y)) / 0.003)
            result[i] += SIMD3(v.x / limit, v.y / limit, min(0.005, max(-0.005, v.z)))
        }
        return result
    }

    /// Cache unique one-ring neighbors. No nearest-point edges across the
    /// mouth or eyelid openings, even when opposite rims touch.
    private mutating func build(_ indices: [UInt16], count: Int) -> Bool {
        guard !indices.isEmpty, indices.count.isMultiple(of: 3),
              indices.allSatisfy({ $0 < count }) else { return false }
        var adjacent = [Set<Int>](repeating: [], count: count)
        for k in stride(from: 0, to: indices.count, by: 3) {
            let a = Int(indices[k]), b = Int(indices[k+1]), c = Int(indices[k+2])
            adjacent[a].formUnion([b, c])
            adjacent[b].formUnion([a, c])
            adjacent[c].formUnion([a, b])
        }
        topology = indices
        neighbors.removeAll(keepingCapacity: true)
        rows = [0]
        for ring in adjacent {
            neighbors.append(contentsOf: ring.sorted())
            rows.append(neighbors.count)
        }
        weights = .init(repeating: 0, count: neighbors.count)
        source = .init(repeating: .zero, count: count)
        field = source
        inverse = source
        gradient = .init(repeating: .zero, count: count)
        referenceParallax = gradient
        scratch = source
        return true
    }
}
#endif
