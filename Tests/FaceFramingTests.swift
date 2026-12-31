import simd
import Testing
@testable import LipSyncCore

struct FaceFramingTests {
    @Test func openJawAndTiltLeaveRoomAtBothEdges() {
        let face: [SIMD3<Float>] = [[0, 0.092, 0.025], [0, -0.084, 0.044],
                                    [0.072, 0.011, -0.026], [-0.072, 0.011, -0.026], [0, 0, 0.063]]
        var fit = FaceFraming(vertices: face, jawOpen: 0)
        let radius = fit.radius
        for jaw: Float in [0, 0.015, 0.024, 0] {
            var posed = face
            posed[1].y -= jaw
            for pitch: Float in [-0.7, 0, 0.7] {
                let rotation = simd_quatf(angle: pitch, axis: normalize(SIMD3<Float>(1, 0.2, 0.4)))
                for vertex in posed {
                    let p = rotation.act(vertex - fit.center)
                    fit.include(max(abs(p.x), abs(p.y)))
                    #expect(max(abs(p.x), abs(p.y)) <= 0.92 * fit.radius)
                }
            }
        }
        #expect(fit.radius == radius)
        fit.include(radius * 1.03)
        let larger = fit.radius
        #expect(larger > radius)
        fit.include(radius * 0.8)
        #expect(fit.radius == larger)
    }
}
