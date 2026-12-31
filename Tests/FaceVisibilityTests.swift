import simd
import Testing
@testable import LipSyncCore

struct FaceVisibilityTests {
    @Test func cheeksAndForeheadRemainVisibleInEitherOrientation() {
        let face: [SIMD3<Float>] = [[0.057, 0, -0.04], [0.072, 0, -0.04], [0.059, 0.008, -0.04],
                                    [-0.006, 0.083, 0], [0.006, 0.083, 0], [0, 0.092, 0]]
        for angle: Float in [0, .pi / 2, -.pi / 2] {
            var camera = simd_float4x4(simd_quatf(angle: angle, axis: [0, 0, 1]))
            camera.columns.3.z = -0.35
            for indices: [UInt16] in [[0, 1, 2, 3, 4, 5], [2, 1, 0, 5, 4, 3]] {
                let weights = FaceVisibility.weights(face, indices: indices, transform: camera)
                #expect(weights.allSatisfy { $0 == 1 })
            }
        }
    }

    @Test func hiddenOrBackFacingVerticesCannotSteerTheFit() {
        var camera = matrix_identity_float4x4
        camera.columns.3.z = -0.4
        let points: [SIMD3<Float>] = [[-0.03,-0.03,0], [0.03,-0.03,0], [0,0.03,0],
                                      [-0.01,0,-0.01], [0.01,0,-0.01], [0,0.01,-0.01],
                                      [0.05,0,0], [0.05,0.01,0], [0.06,0,0]]
        let indices = points.indices.map(UInt16.init)
        let weights = FaceVisibility.weights(points, indices: indices, transform: camera)
        #expect(weights == [1,1,1,0,0,0,0,0,0])
        camera.columns.3.z = -0.9
        camera.columns.0.x = .nan
        #expect(FaceVisibility.weights(points, indices: indices, transform: camera).allSatisfy { $0 == 0 })
    }
}
