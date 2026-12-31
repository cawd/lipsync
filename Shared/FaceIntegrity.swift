#if os(iOS) || SWIFT_PACKAGE
import simd

/// Keep the orientation of the expression ARKit supplied. An image edge
/// cannot pull a vertex through the opposite side of a small triangle.
enum FaceIntegrity {
    static func limit(_ points: inout [SIMD3<Float>], reference: [SIMD3<Float>], indices: [UInt16],
                      apertures: Apertures = Apertures()) {
        guard !indices.isEmpty, indices.count.isMultiple(of: 3), points.count == reference.count else { return }
        // Only revisit after a correction. In the normal case this is one pass.
        for pass in 0...points.count {
            var changed = false
            for i in stride(from: 0, to: indices.count, by: 3) {
                let a = Int(indices[i]), b = Int(indices[i+1]), c = Int(indices[i+2])
                guard max(a,b,c) < points.count else { points = reference; return }
                let normal = cross(reference[b] - reference[a], reference[c] - reference[a])
                let area = length_squared(normal)
                guard area > 1e-16 else { continue }
                let current = cross(points[b] - points[a], points[c] - points[a])
                if dot(normal, current) < 0.10 * area {
                    let gain: Float = pass == 0 ? 0.35 : 0
                    for k in [a,b,c] { points[k] = reference[k] + gain * (points[k] - reference[k]) }
                    changed = true
                }
            }
            // Correcting a lip triangle can move just one side of its rim.
            // Revalidate both constraints together until they agree.
            if apertures.restoreCrossings(&points, to: reference) { changed = true }
            if !changed { return }
        }
        points = reference
    }
}

/// Pair opposite rim vertices by their position along the opening. Closing
/// a lid or lip requires limiting the gap even though the triangles on
/// opposite sides of the opening have no common edge.
struct Apertures {
    private var pairs = [SIMD2<Int>]()

    init() {}

    func restoreCrossings(_ output: inout [SIMD3<Float>], to raw: [SIMD3<Float>]) -> Bool {
        var changed = false
        for pair in pairs {
            let a = pair.x, b = pair.y
            let gap = raw[a].y - raw[b].y
            let moved = output[a].y - output[b].y
            guard gap != moved else { continue }
            if gap * moved <= 0 || (abs(gap) < 0.002 && abs(moved - gap) > 0.5 * abs(gap) + 1e-7) {
                output[a] = raw[a]
                output[b] = raw[b]
                changed = true
            }
        }
        return changed
    }

    init(_ points: [SIMD3<Float>], indices: [UInt16]) {
        for ring in FaceRims(indices: indices).loops where ring.count < 100 {
            guard ring.allSatisfy({ $0 < points.count }),
                  let low = ring.indices.min(by: { points[ring[$0]].x < points[ring[$1]].x }),
                  let high = ring.indices.max(by: { points[ring[$0]].x < points[ring[$1]].x }),
                  (0.01...0.095).contains(points[ring[high]].x - points[ring[low]].x) else { continue }
            let a = min(low, high), b = max(low, high)
            let arc = ring[(a+1)..<b]
            let opposite = ring[..<a] + ring[(b+1)...]
            for i in arc {
                guard let j = opposite.min(by: { abs(points[i].x - points[$0].x) < abs(points[i].x - points[$1].x) }),
                      abs(points[i].x - points[j].x) < 0.005 else { continue }
                pairs.append(SIMD2(i,j))
            }
        }
    }

    func constrain(_ output: inout [SIMD3<Float>], to raw: [SIMD3<Float>], visibility: [Float] = []) {
        for pair in pairs {
            let a = pair.x, b = pair.y
            let gap = raw[a].y - raw[b].y
            let moved = output[a].y - output[b].y
            let hidden = visibility.count == raw.count && (visibility[a] <= 0 || visibility[b] <= 0)
            if hidden || abs(gap) < 0.0006 || gap * moved <= 0 {
                output[a].y = raw[a].y
                output[b].y = raw[b].y
            } else if abs(gap) < 0.002 {
                let error = moved - gap
                let adjust = 0.5 * (error - max(-0.5 * abs(gap), min(0.5 * abs(gap), error)))
                output[a].y -= adjust
                output[b].y += adjust
            }
        }
    }
}
#endif
