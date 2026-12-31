import Testing
import simd
@testable import LipSyncCore

struct SurfaceFitTests {
    private let points: [SIMD3<Float>] = [[0, 0, 0], [0.002, 0, 0], [0, 0.002, 0]]
    private let triangle: [UInt16] = [0, 1, 2]

    @Test func preservesBaseAndHasNoTemporalFeedback() {
        var fit = SurfaceFit()
        let xy = [SIMD2<Float>](repeating: [0.0003, -0.0004], count: 3)
        let weights: [Float] = [1, 1, 1]
        let a = fit.refine(points, indices: triangle, optical: xy, opticalSupport: weights)
        let b = fit.refine(points, indices: triangle, optical: xy, opticalSupport: weights)
        #expect(a == b)
        #expect(a[0].x > 0.00025)
        #expect(a[0].z == 0)
        // Pure pose change and ARKit's own vertex motion are already present.
        let rotation = simd_quatf(angle: 0.56, axis: [0, 1, 0])
        let moved = points.map { rotation.act($0) + SIMD3(0.02, 0.01, -0.33) }
        let unchanged = fit.refine(moved, indices: triangle, optical: [.zero, .zero, .zero],
                                   opticalSupport: weights, depth: [0, 0, 0], depthSupport: weights)
        #expect(unchanged == moved)
        #expect(fit.refine(points, indices: triangle) == points)
    }

    @Test func adjacentRimsStaySeparateEvenWhenTouching() {
        var fit = SurfaceFit()
        let rims = points + points
        let indices: [UInt16] = [0, 1, 2, 3, 4, 5]
        let xy: [SIMD2<Float>] = [[0, 0.0012], .zero, .zero, .zero, .zero, .zero]
        let weights: [Float] = [1, 0, 0, 0, 0, 0]
        let out = fit.refine(rims, indices: indices, optical: xy, opticalSupport: weights)
        #expect(out[1].y > 0 && out[1].y < out[0].y)
        #expect(out[3...] == rims[3...])
        let changed = fit.refine(rims, indices: [0, 4, 5, 3, 1, 2], optical: xy, opticalSupport: weights)
        #expect(changed[1] == rims[1])
        #expect(changed[4].y > 0)
    }

    @Test func cheekDepthDoesNotDoubleAsOpticalExpansion() {
        var fit = SurfaceFit()
        let cheek = points.map { $0 + SIMD3(0.05, 0.012, 0) }
        let depth: [Float] = [0.004, 0.004, 0.004]
        let weights: [Float] = [1, 1, 1]
        for eye: SIMD3<Float> in [[0, 0, 0.35], [-0.12, 0.046, 0.31]] {
            let apparent = cheek.map { point in
                let ray = point - eye
                return SIMD2(ray.x, ray.y) * (-depth[0] / ray.z)
            }
            let result = fit.refine(cheek, indices: triangle, optical: apparent, opticalSupport: weights,
                                    depth: depth, depthSupport: weights, eye: eye)
            let depthOnly = fit.refine(cheek, indices: triangle, depth: depth, depthSupport: weights, eye: eye)
            for i in cheek.indices {
                #expect(abs(result[i].x - cheek[i].x) < 1e-7)
                #expect(abs(result[i].y - cheek[i].y) < 1e-7)
                #expect(result[i].z > 0.003)
                #expect(depthOnly[i].x == cheek[i].x && depthOnly[i].y == cheek[i].y)
            }
        }
    }

    @Test func yawedCheekRetainsActualLiftAndLimitsGrazingRays() {
        var fit = SurfaceFit()
        let eye = SIMD3<Float>(-0.13, 0.045, 0.32)
        let weights: [Float] = [1, 1, 1]
        let depth: [Float] = [0.004, 0.004, 0.004]
        // Half-confidence depth accounts for only 2 mm of apparent flow.
        let apparent = points.map { point in
            let ray = point - eye
            return SIMD2<Float>(0, 0.001) - SIMD2(ray.x, ray.y) * (0.002 / ray.z)
        }
        let result = fit.refine(points, indices: triangle, optical: apparent, opticalSupport: weights,
                                depth: depth, depthSupport: [0.5, 0.5, 0.5], eye: eye)
        #expect(abs(result[0].x) < 1e-7)
        #expect(result[0].y > 0.00085)
        let grazing = fit.refine(points, indices: triangle, optical: [.zero, .zero, .zero], opticalSupport: weights,
                                 depth: depth, depthSupport: weights, eye: [1, 0, 0.1])
        #expect(grazing[0].x > 0 && grazing[0].x < 0.003)
        #expect(abs(grazing[0].y) < 0.00001)
    }

    @Test func boundedIndependentEvidenceAndConfidence() {
        var fit = SurfaceFit()
        let xy = [SIMD2<Float>](repeating: [0.03, 0.04], count: 3)
        let z: [Float] = [-0.03, -0.03, -0.03]
        let full: [Float] = [1, 1, 1]
        let out = fit.refine(points, indices: triangle, optical: xy, opticalSupport: full,
                             depth: z, depthSupport: full)
        let weak = fit.refine(points, indices: triangle, optical: xy, opticalSupport: [0.25, 0.25, 0.25],
                              depth: z, depthSupport: full)
        for i in points.indices {
            let delta = out[i] - points[i]
            #expect(length(SIMD2(delta.x, delta.y)) <= 0.003)
            #expect(delta.z >= -0.005 && delta.z < -0.004)
            #expect(weak[i].z == out[i].z)
            #expect(weak[i].x - points[i].x < delta.x * 0.3)
        }
        let raw = fit.refine(points, indices: triangle,
                             optical: [[.nan, 0], [0, .infinity], [0.001, 0]],
                             opticalSupport: [1, 1, .nan], depth: [.nan, .infinity, 1], depthSupport: [1, 1, 0])
        #expect(raw == points)
        #expect(fit.refine(points, indices: [0, 1, 3], depth: z, depthSupport: full) == points)
        #expect(fit.refine(points, indices: triangle, depth: z, depthSupport: [1]) == points)
    }

    @Test func faceSizedMeshKeepsSourcesLocalAndBlocksOcclusion() {
        var fit = SurfaceFit()
        let count = 1220, width = 35
        var mesh = [SIMD3<Float>](), indices = [UInt16]()
        for i in 0..<count {
            let x = Float(i % width - 17) * 0.004
            let y = Float(i / width - 17) * 0.005
            mesh.append([x, y, 0.05 - 6 * x * x])
            if i >= width && i % width != 0 {
                let v = UInt16(i), n = UInt16(width)
                indices += [v-n-1, v-n, v, v, v-1, v-n-1]
            }
        }
        let center = 17 * width + 17
        var z = [Float](repeating: 0, count: count), support = z
        z[center] = 0.003
        support[center] = 1
        let result = fit.refine(mesh, indices: indices, depth: z, depthSupport: support)
        #expect(result[center].z > mesh[center].z)
        #expect(result[center-1].z == result[center+1].z)
        #expect(result[center+2].z > mesh[center+2].z)
        #expect(result[center+5] == mesh[center+5])
        var visibility = [Float](repeating: 1, count: count)
        for i in stride(from: 18, to: count, by: width) { visibility[i] = 0 }
        let masked = fit.refine(mesh, indices: indices, depth: z, depthSupport: support, visibility: visibility)
        #expect(masked[center-1].z > mesh[center-1].z)
        #expect(masked[center+1] == mesh[center+1])
        #expect(masked[center+2] == mesh[center+2])
        visibility[center] = 0
        #expect(fit.refine(mesh, indices: indices, depth: z, depthSupport: support, visibility: visibility) == mesh)
    }
}
