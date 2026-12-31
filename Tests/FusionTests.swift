import AVFoundation
import simd
import Testing
@testable import LipSyncCore

struct FusionTests {
    private let points: [SIMD3<Float>] = [[0.038,0.002,0], [0.042,0.002,0], [0.040,0.005,0]]
    private let indices: [UInt16] = [0,1,2]
    private let weights: [Float] = [1,1,1]

    @Test func confidenceIsAppliedOnceAndAnEdgeDoesNotConstrainItsTangent() {
        var fit = SurfaceFit()
        let n = normalize(SIMD2<Float>(1,1))
        let observations = [SIMD2<Float>](repeating: [0.001,0], count: 3)
        let result = fit.refine(points, indices: indices, optical: observations,
                                opticalSupport: [0.5,0.5,0.5], opticalNormals: [n,n,n])
        for i in points.indices {
            let delta = result[i] - points[i]
            #expect(distance(delta, [0.00025,0.00025,0]) < 1e-7)
        }
    }

    @Test func reacquiringAnEdgeDuringHeldCheekDoesNotInventLateralMotion() {
        var fit = SurfaceFit()
        let z: [Float] = [0.003,0.003,0.003]
        let eye: SIMD3<Float> = [-0.11,0,0.34]
        _ = fit.refine(points, indices: indices, depth: z, depthSupport: weights, eye: eye,
                       opticalSeeded: [true,true,true])
        let output = fit.refine(points, indices: indices, optical: [.zero,.zero,.zero], opticalSupport: weights,
                                depth: z, depthSupport: weights, eye: eye)
        #expect(abs(output[0].x - points[0].x) < 1e-7)
        #expect(abs(output[0].z - 0.003) < 1e-7)
    }

    @Test func noOvershootWhenARKitCatchesUpToTheCamera() {
        var filter = MotionStabilizer()
        var moved = points
        moved[0].y += 0.002
        for tick in 0...20 {
            let raw = tick < 11 ? points : moved
            let result = filter.stabilize(raw, refined: tick == 0 ? points : moved,
                                          pose: matrix_identity_float4x4, time: Double(tick)/60)
            #expect(result.points[0].y <= moved[0].y + 1e-7)
            #expect(result.points[1] == points[1])
        }
        let lost = filter.stabilize(points, refined: moved, pose: matrix_identity_float4x4, time: 0.35,
                                    visibility: [0,1,1])
        #expect(lost.points == points)
    }

    @Test func seedWhileDepthFadesDoesNotMoveWhenDepthReturns() {
        var fit = SurfaceFit()
        for f: Float in [0.8, 0.25, 0.1, 0, 1] {
            let output = fit.refine(points, indices: indices, optical: [.zero,.zero,.zero],
                                    opticalSupport: weights, depth: weights.map { $0 * f * 0.003 },
                                    depthSupport: weights, eye: [-0.11,0,0.34],
                                    opticalSeeded: .init(repeating: f == 0.8, count: 3), depthFraction: f)
            #expect(abs(output[0].x - points[0].x) < 1e-7)
        }
    }

    private func lid() -> ([SIMD3<Float>], [UInt16]) {
        var face = [SIMD3<Float>](), mesh = [UInt16]()
        for r: Float in [1, 2.5] {
            for i in 0..<12 {
                let t = Float(i) * .pi / 6
                face.append([0.03 + 0.012 * r * cos(t), 0.02 + 0.004 * r * sin(t), 0.05])
            }
        }
        for a in UInt16(0)..<12 {
            let b = (a + 1) % 12
            mesh += [a,b,a+12,b,b+12,a+12]
        }
        return (face,mesh)
    }

    @Test func apertureStopsFoldingAndLeavesAnOccludedRimAlone() {
        let (face, mesh) = lid()
        let aperture = Apertures(face, indices: mesh)
        var moved = face
        moved[3].y = moved[9].y - 0.001
        aperture.constrain(&moved, to: face)
        #expect(moved == face)
        var visibility = [Float](repeating: 1, count: face.count)
        visibility[9] = 0
        moved[3].y -= 0.001
        aperture.constrain(&moved, to: face, visibility: visibility)
        #expect(moved == face)
    }

    @Test func gazeSurvivesTransportAndOnlyMovesIris() throws {
        let (face, mesh) = lid()
        func frame(_ angle: Float) throws -> FaceFrame {
            var left = simd_float4x4(simd_quatf(angle: angle, axis: [0,1,0]))
            left.columns.3 = [0.03,0.02,0.038,1]
            var signals = [String: Float]()
            EyePose.encode(left: left, right: matrix_identity_float4x4, into: &signals)
            let current = FaceFrame(timestamp: 1, isTracked: true, pose: matrix_identity_float4x4,
                                    shapes: signals, vertices: face, indices: mesh)
            let wire = FaceWire.encode(current, includeTopology: true)
            var topology = [UInt16]()
            return try FaceWire.decode(wire.dropFirst(FaceWire.headerSize), topology: &topology)
        }
        let center = try frame(0), right = try frame(0.32)
        let eye = EyeMesh(frame: center)
        let straight = eye.vertices(for: center), turned = eye.vertices(for: right)
        try #require(straight.count == 25 && turned.count == 25)
        #expect(eye.triangles.count == 108)
        #expect(straight.map(\.point) == turned.map(\.point))
        #expect(length(straight[0].uv) < 1e-6)
        #expect(turned[0].uv.x < -0.003)
        #expect(abs(turned[0].uv.y) < 1e-6)
    }

    @Test func repairingAnInvertedTriangleCannotReverseANarrowLidGap() {
        var (face, mesh) = lid()
        for i in 0..<12 { face[i].y = (face[i].y - 0.02) * 0.1 }
        let rim = Apertures(face, indices: mesh)
        let upper = face[3]
        // Isolate a triangle whose apex lies just above the upper lid.
        face += [upper + [0.001,0,0], upper + [0,0.001,0]]
        mesh = [3,24,25]
        var moved = face
        moved[3].y += 0.0025
        moved[9].y += 0.0025
        moved[1].x += 0.0002
        let independent = moved[1]
        rim.constrain(&moved, to: face)
        FaceIntegrity.limit(&moved, reference: face, indices: mesh, apertures: rim)
        #expect(moved[3].y > moved[9].y)
        #expect(cross(moved[24]-moved[3], moved[25]-moved[3]).z > 0)
        #expect(moved[1] == independent)
    }

    @Test(arguments: [30, 60])
    func shortUnilateralMotionAndRelease(fps: Int) {
        for magnitude: Float in [0.0005,0.001] {
            var filter = MotionStabilizer()
            var lifted = points
            lifted[0].y += magnitude
            var peak: Float = 0, end: Float = 0
            for i in 0...fps/3 {
                let mesh = (1...max(2,fps/20)).contains(i) ? lifted : points
                let result = filter.stabilize(points, refined: mesh, pose: matrix_identity_float4x4, time: Double(i)/Double(fps))
                end = result.points[0].y - points[0].y
                peak = max(end,peak)
                #expect(result.points[1] == points[1])
            }
            #expect(peak > 0.5 * magnitude)
            #expect(end < 0.02 * magnitude)
        }
    }

    @Test func foldingTriangleDoesNotDisturbNeighboringFeatures() {
        let face: [SIMD3<Float>] = [[-0.002,0,0],[0.002,0,0],[0,0.001,0]] + points
        var bad = face
        bad[0].y += 0.003
        bad[1].y += 0.003
        bad[2].y -= 0.003
        bad[3].y += 0.0001
        let unaffected = bad[3]
        FaceIntegrity.limit(&bad, reference: face, indices: [0,1,2,3,4,5])
        let newNormal = cross(bad[1] - bad[0],bad[2] - bad[0])
        #expect(newNormal.z > 0.00000039)
        #expect(bad[3] == unaffected)
    }

    @Test func anchorGapAndLossClearTemporallyBorrowedEvidence() throws {
        var buffer: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, 128, 128, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                        nil, &buffer) == kCVReturnSuccess)
        let rgb = try #require(buffer)
        CVPixelBufferLockBaseAddress(rgb, [])
        for i in 0..<2 {
            memset(CVPixelBufferGetBaseAddressOfPlane(rgb,i), 128,
                   CVPixelBufferGetBytesPerRowOfPlane(rgb,i)*CVPixelBufferGetHeightOfPlane(rgb,i))
        }
        CVPixelBufferUnlockBaseAddress(rgb, [])
        var fusion = FaceFusion()
        var pose = matrix_identity_float4x4
        pose.columns.3.z = -0.4
        let k = simd_float3x3([420,0,0],[0,420,0],[64,64,1])
        var id = UUID()
        func next(_ t: Double) -> FaceFrame {
            fusion.frame(anchorID: id, time: t, vertices: points, indices: indices, pose: pose,
                         transform: pose, intrinsics: k, resolution: CGSize(width:128,height:128),
                         image: rgb, map: nil, depthTime: 0, coefficients: ["mouthSmile_L":0.5])
        }
        let first = next(1)
        #expect(next(1.02)["fitGeneration"] == first["fitGeneration"])
        let gap = next(1.3)
        #expect(gap["fitGeneration"] != first["fitGeneration"])
        id = UUID()
        let replaced = next(1.32)
        #expect(replaced["fitGeneration"] != gap["fitGeneration"])
        fusion.reset()
        let resumed = next(1.34)
        #expect(resumed["fitGeneration"] != replaced["fitGeneration"])
        #expect(resumed.vertices == points)
        #expect(resumed["mouthSmileLeft"] == 0.5)
        #expect(resumed["motionAfter"] == 0)
    }
}
