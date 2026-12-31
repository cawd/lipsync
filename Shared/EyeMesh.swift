import simd

/// ARKit gives the center of each eye and a unit Z axis pointing toward
/// the pupil. Serialize just those six numbers per eye in the motion packet.
struct EyePose {
    let center, direction: SIMD3<Float>

    private static let leftKeys = ["eyeLX", "eyeLY", "eyeLZ", "gazeLX", "gazeLY", "gazeLZ"]
    private static let rightKeys = ["eyeRX", "eyeRY", "eyeRZ", "gazeRX", "gazeRY", "gazeRZ"]

    static func encode(left: simd_float4x4, right: simd_float4x4, into values: inout [String: Float]) {
        for (m, keys) in [(left, leftKeys), (right, rightKeys)] {
            let c = m.columns.3, d = m.columns.2
            guard abs(c.x) > 0.008, abs(c.x) < 0.08, abs(c.y) < 0.15, abs(c.z) < 0.15,
                  d.z > 0, abs(length(d) - 1) < 0.01 else { continue }
            for i in 0..<3 {
                values[keys[i]] = 0.5 + c[i] * 2
                values[keys[i+3]] = min(1, max(0, 0.5 + d[i] * 0.5))
            }
        }
    }

    init?(_ frame: FaceFrame, left: Bool) {
        let keys = left ? Self.leftKeys : Self.rightKeys
        var p = SIMD3<Float>.zero, v = p
        for i in 0..<3 {
            guard let c = frame.shapes[keys[i]], let d = frame.shapes[keys[i+3]] else { return nil }
            p[i] = (c - 0.5) * 0.5
            v[i] = (d - 0.5) * 2
        }
        guard abs(length(v) - 1) < 0.01, v.z > 0, all(abs(p) .< 0.15) else { return nil }
        center = p
        direction = normalize(v)
    }
}

/// Boundary edges are incident to exactly one triangle. Find the actual
/// openings once from topology instead of guessing indices from a face size.
struct FaceRims {
    let loops: [[Int]]

    init(indices: [UInt16]) {
        var exposed = Set<UInt32>()
        func edge(_ a: UInt16, _ b: UInt16) {
            let key = UInt32(min(a,b)) << 16 | UInt32(max(a,b))
            if !exposed.insert(key).inserted { exposed.remove(key) }
        }
        for k in stride(from: 0, to: indices.count - 2, by: 3) {
            let a = indices[k], b = indices[k+1], c = indices[k+2]
            edge(a,b)
            edge(b,c)
            edge(c,a)
        }
        var adj = [Int: [Int]]()
        for key in exposed.sorted() {
            let a = Int(key >> 16), b = Int(key & 65535)
            adj[a, default: []].append(b)
            adj[b, default: []].append(a)
        }
        var paths = [[Int]](), seen = Set<Int>()
        for root in adj.keys.sorted() where !seen.contains(root) {
            var ring = [Int](), prev = -1, i = root
            while let neighbors = adj[i], neighbors.count == 2, seen.insert(i).inserted {
                ring.append(i)
                (prev, i) = (i, neighbors[0] == prev ? neighbors[1] : neighbors[0])
            }
            if i == root, ring.count >= 6 { paths.append(ring) }
        }
        loops = paths
    }
}

/// An inset triangular surface follows the tracked eyelid rim. Pupil location
/// follows the eye transform. Iris diameter and surface curvature are modeled.
struct EyeMesh {
    struct Vertex {
        var point: SIMD3<Float>
        var uv: SIMD2<Float>
    }
    private var lids = [(left: Bool, rim: [Int])]()
    private(set) var triangles = [UInt16]()

    init() {}
    init(frame: FaceFrame) {
        let rims = FaceRims(indices: frame.indices)
        var offset = 0
        var assigned = Set<Int>()
        for left in [true, false] {
            guard let pose = EyePose(frame, left: left) else { continue }
            var choice = [Int](), best: Float = 0.018
            for rim in rims.loops where rim.count < 100 && !assigned.contains(rim[0]) && rim.allSatisfy({ $0 < frame.vertices.count }) {
                let center = rim.reduce(SIMD3<Float>.zero) { $0 + frame.vertices[$1] } / Float(rim.count)
                let d = length(SIMD2(center.x - pose.center.x, center.y - pose.center.y))
                if d < best { best = d; choice = rim }
            }
            guard !choice.isEmpty else { continue }
            assigned.insert(choice[0])
            lids.append((left, choice))
            let n = choice.count
            for k in 0..<n {
                let a = offset + 1 + k, b = offset + 1 + (k+1) % n
                triangles += [offset, a, b, a, a+n, b+n, a, b+n, b].map(UInt16.init)
            }
            offset += 1 + 2*n
        }
    }

    func vertices(for frame: FaceFrame) -> [Vertex] {
        var points = [Vertex]()
        for (left, rim) in lids {
            guard let pose = EyePose(frame, left: left), rim.allSatisfy(frame.vertices.indices.contains) else { return [] }
            let mid = rim.reduce(SIMD3<Float>.zero) { $0 + frame.vertices[$1] } / Float(rim.count)
            // Estimate the opening from projected area. The corners of a
            // slanted, closed lid can still span several millimeters in Y.
            var area: Float = 0, width: Float = 0
            var last = frame.vertices[rim[0]] - mid
            for i in rim.indices {
                let p = frame.vertices[rim[(i + 1) % rim.count]] - mid
                area += last.x * p.y - last.y * p.x
                width = max(width, abs(p.x))
                last = p
            }
            let gap = abs(area) / max(0.001, 4 * width)
            let rise = 0.0012 * simd_smoothstep(0.0003, 0.005, gap)
            let radius = min(0.014, max(0.010, mid.z - pose.center.z))
            let pupil = pose.center + pose.direction * radius
            let direction = SIMD2(pose.direction.x, pose.direction.y)
            let projected = length_squared(direction) > 1e-6 ? normalize(direction) : .zero
            func vertex(_ p: SIMD3<Float>) -> Vertex {
                var uv = SIMD2(p.x - pupil.x, p.y - pupil.y)
                uv += projected * dot(uv, projected) * (1 / max(0.65, pose.direction.z) - 1)
                return Vertex(point: p, uv: uv)
            }
            points.append(vertex(mid + SIMD3(0,0,rise)))
            for t: Float in [0.55, 1] {
                for i in rim {
                    let p = t == 1 ? frame.vertices[i] : mid + t * (frame.vertices[i] - mid)
                    points.append(vertex(p + SIMD3(0, 0, rise * (1 - t * t))))
                }
            }
        }
        return points
    }
}

/// A recessed backing behind the actual lip boundary. This surface closes
/// the view into the background. No tooth or hidden anatomy is inferred.
struct MouthCavity {
    private(set) var rim = [Int]()
    private(set) var triangles = [UInt16]()

    init() {}

    init(frame: FaceFrame) {
        guard frame.vertices.count == TongueMesh.faceCount else { return }
        let lips = (frame.vertices[24] + frame.vertices[25]) * 0.5
        var best: Float = 0.016
        for loop in FaceRims(indices: frame.indices).loops where loop.count < 100
            && loop.allSatisfy(frame.vertices.indices.contains) {
            guard loop.allSatisfy({ abs(frame.vertices[$0].x - lips.x) < 0.050
                && abs(frame.vertices[$0].y - lips.y) < 0.037 }) else { continue }
            if loop.contains(24) && loop.contains(25) {
                rim = loop
                break
            }
            let center = loop.reduce(SIMD3<Float>.zero) { $0 + frame.vertices[$1] } / Float(loop.count)
            let error = distance(center, lips)
            guard error < best else { continue }
            rim = loop
            best = error
        }
        let n = rim.count
        for i in 0..<n {
            let a = 1 + i, b = 1 + (i + 1) % n
            triangles += [0, a, b, a, a+n, b+n, a, b+n, b].map(UInt16.init)
        }
    }

    func vertices(for frame: FaceFrame) -> [SIMD3<Float>] {
        guard !rim.isEmpty, frame.vertices.count == TongueMesh.faceCount else { return [] }
        let center = (frame.vertices[24] + frame.vertices[25]) * 0.5
        var points = [center - SIMD3(0,0,0.012)]
        for i in rim {
            // A narrow dark falloff follows the inner edges of both lips.
            points.append(center + (frame.vertices[i] - center) * 0.76 - SIMD3(0,0,0.003))
        }
        points += rim.map { frame.vertices[$0] }
        return points
    }

    func radius(at index: Int) -> Float {
        index == 0 ? 0 : (index <= rim.count ? 0.76 : 1)
    }
}
