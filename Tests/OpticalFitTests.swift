import Foundation
import Testing
import simd
@testable import LipSyncCore

struct OpticalFitTests {
    // A synthetic 2 pixels/mm camera. Bytes use padded strides like a real CVPixelBuffer.
    private struct Fixture {
        let stride = 336
        var y = [UInt8](repeating: 128, count: 336 * 320)
        var uv = [UInt8](repeating: 128, count: 336 * 160)
        var transform = matrix_identity_float4x4
        var points = [SIMD3<Float>](repeating: [0, 0, -0.06], count: 1220)
        var indices = [UInt16]()

        init() {
            transform.columns.3.z = -0.4
            points[24] = [0, 0.004, 0]
            points[25] = [0, -0.004, 0]
            for k in 0..<6 {
                let i = UInt16(k * 3)
                points[Int(i)] = [0.012, -0.001, 0]
                points[Int(i+1)] = [0.014, 0, 0]
                points[Int(i+2)] = [0.012, 0.001, 0]
                indices += [i, i+1, i+2]
            }
        }

        mutating func edge(_ yPixel: Int) {
            for row in 0..<320 {
                for x in 170..<204 {
                    y[row * stride + x] = UInt8(clamping: 110 + max(-60, min(60, (row - yPixel) * 26)))
                }
            }
        }

        func camera<T>(projection: SensorProjection? = nil, _ body: (FaceCamera) -> T) -> T {
            y.withUnsafeBufferPointer { ys in
                uv.withUnsafeBufferPointer { cs in
                    body(FaceCamera(transform: transform,
                                    intrinsics: simd_float3x3([800,0,0],[0,800,0],[160,160,1]),
                                    projection: projection,
                                    width: 320, height: 320, strideY: stride, strideUV: stride,
                                    y: ys.baseAddress!, uv: cs.baseAddress!))
                }
            }
        }

        func run(_ fit: inout OpticalFit, _ time: Double, tongue: Float = 0) -> FaceFrame {
            camera { cam in
                var shapes = ["tongueOut": tongue]
                let visible = FaceVisibility.weights(points, indices: indices, transform: transform)
                let motion = fit.fit(points, visibility: visible, time: time, camera: cam, shapes: &shapes)
                var surface = SurfaceFit()
                let corrected = surface.refine(points, indices: indices, optical: motion.offsets,
                                               opticalSupport: motion.weights, visibility: visible,
                                               opticalNormals: motion.normals)
                return FaceFrame(timestamp: time, isTracked: true, pose: matrix_identity_float4x4,
                                 shapes: shapes, vertices: corrected, indices: indices)
            }
        }

        // Only one vertex is visible. A local measurement must not disappear
        // because unrelated parts of the face offer little texture.
        func measure(_ fit: inout OpticalFit, _ time: Double, visibility: Float = 1) -> OpticalFit.Motion {
            camera { cam in
                var shapes = [String: Float]()
                return fit.fit([points[1]], visibility: [visibility], time: time, camera: cam, shapes: &shapes)
            }
        }
    }

    @Test func projectsInNativeCameraSpace() {
        var input = Fixture()
        for angle: Float in [0, .pi / 2, -.pi / 2] {
            let rotation = simd_float4x4(simd_quatf(angle: angle, axis: [0, 0, 1]))
            input.transform = rotation
            input.transform.columns.3.z = -0.4
            input.camera { cam in
                let expected = SIMD2<Float>(160 + 20 * cos(angle), 160 - 20 * sin(angle))
                #expect(distance(cam.project([0.01, 0, 0])!, expected) < 0.001)
                #expect(cam.project([0, 0, 0.5]) == nil)
                #expect(cam.project([.nan, 0, 0]) == nil)
                #expect(cam.project([0.25, 0, 0]) == nil)
            }
        }
    }

    @Test func changingToACalibratedLensSeedsANewPatch() throws {
        var input = Fixture(), fit = OpticalFit()
        input.edge(160)
        _ = input.measure(&fit, 0)
        input.edge(158)
        let raised = input.measure(&fit, 0.016)
        #expect(try #require(raised.offsets.first).y > 0.0009)
        let lens = try #require(SensorProjection(
            intrinsics: simd_float3x3([800,0,0],[0,800,0],[160,160,1]),
            resolution: CGSize(width: 320, height: 320), width: 320, height: 320,
            lensCenter: CGPoint(x: 160.5, y: 160.5), lensTable: [0.1, 0.1]))
        input.camera(projection: lens) { cam in
            #expect(cam.project([0.01, 0, 0]) == SIMD2<Float>(182, 160))
            var shapes = [String: Float]()
            let seeded = fit.fit([input.points[1]], visibility: [1], time: 0.032, camera: cam, shapes: &shapes)
            #expect(seeded.seeded == [true])
            #expect(seeded.weights.isEmpty)
        }
    }

    @Test func unilateralLiftAndFallback() {
        var input = Fixture(), fit = OpticalFit()
        input.edge(160)
        let first = input.run(&fit, 1)
        #expect(first.vertices == input.points)
        input.edge(159)
        let next = input.run(&fit, 1.016)
        #expect(next["opticalSupport"] > 0)
        #expect(next.vertices[1].y > 0.0001)
        #expect(next.vertices[1].y < 0.001)
        #expect(next.vertices[1].z == input.points[1].z)
        #expect(next.vertices[24] == input.points[24])
        input.y = [UInt8](repeating: 8, count: 336 * 320)
        #expect(input.run(&fit, 1.032).vertices == input.points)
        input.edge(159)
        #expect(input.run(&fit, 1.3).vertices == input.points)
        fit.reset()
        #expect(input.run(&fit, 1.316).vertices == input.points)
    }

    @Test func alreadyTrackedMotionIsNotDoubled() {
        var input = Fixture(), fit = OpticalFit()
        input.edge(160)
        _ = input.run(&fit, 0)
        input.edge(158)
        for i in 0..<18 { input.points[i].y += 0.001 }
        let result = input.run(&fit, 1.0 / 60.0)
        #expect(abs(result.vertices[1].y - 0.001) < 0.000001)
    }

    @Test func heldEdgeReturnsToRestAndIgnoresExposureChanges() {
        var input = Fixture(), fit = OpticalFit()
        input.edge(160)
        _ = input.run(&fit, 0)
        input.edge(159)
        let raised = input.run(&fit, 0.016).vertices[1].y
        #expect((0.0003...0.00075).contains(raised))
        var held: Float = 0
        for tick in 2...122 {
            held = input.run(&fit, Double(tick) / 60).vertices[1].y
        }
        #expect(held > 0.85 * raised)
        input.edge(160)
        let rest = input.run(&fit, 123.0 / 60).vertices[1].y
        #expect(abs(rest) < 0.0001)
        input.y = input.y.map { $0 + 20 }
        let bright = input.run(&fit, 124.0 / 60).vertices[1].y
        #expect(abs(rest - bright) < 0.00001)
    }

    @Test func rotatedSensorStillMeasuresUpwardMotion() {
        for direction: Float in [-1, 1] {
            var input = Fixture(), fit = OpticalFit()
            input.transform = simd_float4x4(simd_quatf(angle: direction * .pi / 2, axis: [0,0,1]))
            input.transform.columns.3.z = -0.4
            for offset in [0, 1] {
                for row in 0..<320 {
                    for col in 150..<170 {
                        let d = col - 160 + offset * Int(direction)
                        input.y[row * input.stride + col] = UInt8(120 + max(-60, min(60, d * 26)))
                    }
                }
                let result = input.run(&fit, Double(offset) / 60)
                if offset == 1 {
                    #expect(result.vertices[1].y > 0.00025)
                    #expect(abs(result.vertices[1].x - input.points[1].x) < 0.00001)
                }
            }
        }
    }

    @Test func outerCheekMovesAndReleasesWithoutPullingTheOtherSide() {
        for fps in [30.0, 60.0] {
            var input = Fixture(), fit = OpticalFit()
            // Outside the original crop on both X and Z. Give the two cheeks
            // separate surface triangles and move the texture on only one side.
            for i in 0..<18 {
                input.points[i] += SIMD3(0.050, 0, -0.040)
                input.points[i + 30] = input.points[i] - SIMD3(0.126, 0, 0)
            }
            input.indices += input.indices.map { $0 + 30 }
            for (tick, offset) in [0, 1, 1, 0].enumerated() {
                for row in 145...175 {
                    for col in 15...305 {
                        let d = row - 160 + (col > 160 ? offset : 0)
                        input.y[row * input.stride + col] = UInt8(120 + max(-60, min(60, d * 25)))
                    }
                }
                let observed = input.run(&fit, Double(tick) / fps)
                if offset == 1 {
                    #expect(observed.vertices[1].y > 0.00025)
                    #expect(observed.vertices[0].y > input.points[0].y)
                } else {
                    #expect(abs(observed.vertices[1].y) < 0.0001)
                }
                #expect(observed.vertices[31] == input.points[31])
            }
        }
    }

    @Test func cameraTurnBreaksAnOldCorrespondence() {
        var input = Fixture(), fit = OpticalFit()
        input.edge(160)
        _ = input.run(&fit, 0)
        input.edge(159)
        #expect(input.run(&fit, 0.016)["opticalSupport"] > 0)
        input.transform = simd_float4x4(simd_quatf(angle: 0.3, axis: [0,1,0]))
        input.transform.columns.3.z = -0.4
        let turned = input.run(&fit, 0.032)
        #expect(turned.vertices == input.points)
        #expect(turned["opticalSupport"] == 0)
    }

    @Test func pairedNostrilEdgesMoveOutwardSeparately() {
        var input = Fixture(), fit = OpticalFit()
        for i in 0..<18 {
            let direction: Float = i < 9 ? -1 : 1
            input.points[i] = [direction * 0.012 + Float(i % 3 - 1) * 0.001,
                               i % 3 == 1 ? 0.022 : 0.023, 0]
        }
        for tick in 0...1 {
            for row in 100..<126 {
                for col in 110..<210 {
                    let d = abs(col - 160) - (24 + tick)
                    input.y[row * input.stride + col] = UInt8(110 + max(-60, min(60, d * 30)))
                }
            }
            let result = input.run(&fit, Double(tick) / 60)
            if tick == 1 {
                #expect(result.vertices[1].x < input.points[1].x - 0.0002)
                #expect(result.vertices[10].x > input.points[10].x + 0.0002)
                #expect(result.vertices[24] == input.points[24])
            }
        }
    }

    @Test func simultaneousEyelidNostrilAndLipEdgesMoveIndependently() throws {
        var input = Fixture(), fit = OpticalFit()
        // Face coordinates in mm. Close just one lid, flare the nostrils by
        // different amounts, and lift one lip corner as the other lowers.
        let centers = [(-34, 43), (34, 43), (-11, 18), (11, 18), (-23, -22), (23, -22)]
        let pixels = [-2, 0, -1, 2, 2, -1]
        let points = centers.map { SIMD3<Float>(Float($0.0), Float($0.1), 0) * 0.001 }
        let visible = [Float](repeating: 1, count: points.count)
        for tick in 0...2 {
            let moving = tick == 1
            for (i, c) in centers.enumerated() {
                let (x, y) = (160 + c.0 * 2, 160 - c.1 * 2)
                for row in -12...12 {
                    for col in -12...12 {
                        let d = ((2...3).contains(i) ? col : -row) - (moving ? pixels[i] : 0)
                        input.y[(y + row) * input.stride + x + col] = UInt8(110 + max(-60, min(60, d * 26)))
                    }
                }
            }
            let motion = input.camera { camera in
                var shapes = [String: Float]()
                return fit.fit(points, visibility: visible, time: Double(tick) / 60, camera: camera, shapes: &shapes)
            }
            if tick == 0 { continue }
            try #require(motion.offsets.count == points.count)
            for i in points.indices {
                let shift = Float(moving ? pixels[i] : 0) * 0.0005
                let expected = (2...3).contains(i) ? SIMD2<Float>(shift, 0) : SIMD2<Float>(0, shift)
                #expect(distance(motion.offsets[i], expected) < 0.00006)
                #expect(motion.weights[i] > 0.95)
            }
        }
    }

    @Test func expressionCyclesStayAnchoredAndARKitCanCatchUp() throws {
        for fps in [30.0, 60.0] {
            var input = Fixture(), fit = OpticalFit()
            input.edge(160)
            _ = input.measure(&fit, 0)
            var tick = 0
            for _ in 1...16 {
                for pixels in [1, 2, 3, 4, 5, 5, 4, 2, 1, 0] {
                    tick += 1
                    input.edge(160 - pixels)
                    let motion = input.measure(&fit, Double(tick) / fps)
                    let offset = try #require(motion.offsets.first)
                    #expect(abs(offset.y - Float(pixels) * 0.0005) < 0.00009)
                    #expect(abs(offset.x) < 0.000001)
                }
            }
            input.edge(158)
            let raised = input.measure(&fit, Double(tick + 1) / fps)
            #expect(try #require(raised.offsets.first).y > 0.0009)
            input.points[1].y += 0.001
            let caughtUp = input.measure(&fit, Double(tick + 2) / fps)
            #expect(try length(#require(caughtUp.offsets.first)) < 0.00005)
        }
    }

    @Test func edgeConstrainsItsNormalAndCornerConstrainsBothAxes() throws {
        for corner in [false, true] {
            var input = Fixture(), fit = OpticalFit()
            for tick in 0...1 {
                for row in 146...174 {
                    for col in 174...202 {
                        let x = col - 188 + tick, y = row - 160 + tick
                        let a = max(-45, min(45, 18 * x)), b = max(-45, min(45, 18 * y))
                        let diagonal = max(-60, min(60, 20 * (x + y)))
                        input.y[row * input.stride + col] = UInt8(128 + (corner ? a + b : diagonal))
                    }
                }
                let motion = input.measure(&fit, Double(tick) / 60)
                if tick == 0 { continue }
                let normal = try #require(motion.normals.first)
                let offset = try #require(motion.offsets.first)
                #expect(distance(offset, [-0.0005, 0.0005]) < 0.00012)
                if corner {
                    #expect(normal == .zero)
                } else {
                    #expect(abs(dot(normal, normalize(SIMD2<Float>(1, -1)))) > 0.999)
                    #expect(abs(offset.x + offset.y) < 0.000001)
                }
            }
        }
    }

    @Test func gainAndBiasDoNotMoveAnOffCenterEdgeOrReduceItsSupport() throws {
        var input = Fixture(), fit = OpticalFit()
        input.edge(158)
        _ = input.measure(&fit, 0)
        let original = input.y
        for tick in 1...20 {
            input.y = tick.isMultiple(of: 2) ? original : original.map { 65 + $0 / 2 }
            let motion = input.measure(&fit, Double(tick) / 60, visibility: 0.6)
            #expect(try length(#require(motion.offsets.first)) < 0.000005)
            #expect(try #require(motion.weights.first) > 0.59)
        }
    }

    @Test func noisyHeldEdgePreservesConfidenceAndUnweightedDisplacement() throws {
        var input = Fixture(), fit = OpticalFit()
        input.edge(160)
        _ = input.measure(&fit, 0)
        input.edge(159)
        let clean = input.y
        for tick in 1...240 {
            for row in 150...170 {
                for col in 178...198 {
                    let i = row * input.stride + col
                    let noise = (row * 17 + col * 7 + tick * 13) % 5 - 2
                    input.y[i] = UInt8(Int(clean[i]) + noise)
                }
            }
            let motion = input.measure(&fit, Double(tick) / 60, visibility: 0.45)
            let offset = try #require(motion.offsets.first)
            #expect(distance(offset, [0, 0.0005]) < 0.00005)
            #expect(try #require(motion.weights.first) > 0.44)
        }
    }

    @Test func edgeLeavingSearchRadiusLosesSupport() throws {
        var input = Fixture(), fit = OpticalFit()
        for tick in 0...8 {
            input.edge(160 - tick)
            let motion = input.measure(&fit, Double(tick) / 60)
            if tick == 6 {
                #expect(try #require(motion.offsets.first).y > 0.0029)
            }
            if tick == 8 { #expect(motion.weights.isEmpty) }
            if let offset = motion.offsets.first { #expect(length(offset) <= 0.003001) }
        }
    }

    @Test func lossOfTextureOrVisibilityClearsThePriorCorrection() throws {
        for occluded in [false, true] {
            var input = Fixture(), fit = OpticalFit()
            input.edge(160)
            _ = input.measure(&fit, 0)
            input.edge(158)
            let before = input.measure(&fit, 0.016)
            #expect(try #require(before.offsets.first).y > 0.0009)
            if !occluded { input.y = .init(repeating: 128, count: input.y.count) }
            #expect(input.measure(&fit, 0.032, visibility: occluded ? 0 : 1).weights.isEmpty)
            input.edge(158)
            let reseeded = input.measure(&fit, 0.048)
            #expect(reseeded.weights.isEmpty)
            #expect(reseeded.seeded == [true])
            let resumed = input.measure(&fit, 0.064)
            #expect(resumed.seeded == [false])
            #expect(try length(#require(resumed.offsets.first)) < 0.000005)
        }
    }

    @Test func depthMotionIsNotCountedAsExpansionAfterAnEdgeIsReacquired() throws {
        var input = Fixture(), fit = OpticalFit(), surface = SurfaceFit()
        let points: [SIMD3<Float>] = [[0.049, 0.012, 0], [0.050, 0.011, 0], [0.051, 0.012, 0]]
        for tick in 0...5 {
            // At 50 mm off axis, moving 4 mm closer shifts this edge about
            // one pixel to the right. Lose and reacquire it while held.
            let close = (1...4).contains(tick)
            for row in 120...150 {
                for col in 244...276 {
                    let d = col - (close ? 261 : 260)
                    input.y[row * input.stride + col] = UInt8(110 + max(-60, min(60, d * 26)))
                }
            }
            let weights = [Float](repeating: tick == 2 ? 0 : 1, count: 3)
            let depth = [Float](repeating: close ? 0.004 : 0, count: 3)
            let motion = input.camera { camera in
                var shapes = [String: Float]()
                return fit.fit(points, visibility: weights, time: Double(tick) / 60, camera: camera, shapes: &shapes)
            }
            if tick == 1 || tick == 5 {
                let offset = try #require(motion.offsets.first)
                #expect(abs(offset.x - (close ? 0.0005 : -0.0005)) < 0.00007)
            }
            let result = surface.refine(points, indices: [0, 1, 2], optical: motion.offsets,
                                        opticalSupport: motion.weights, depth: depth, depthSupport: weights,
                                        visibility: weights, eye: [0, 0, 0.4], opticalNormals: motion.normals,
                                        opticalSeeded: motion.seeded)
            for i in points.indices {
                #expect(abs(result[i].x - points[i].x) < 0.00007)
                #expect(result[i].y == points[i].y)
            }
        }
    }

    @Test func lipColorAndDetachedBlobsCannotSteerTongue() {
        var input = Fixture(), fit = OpticalFit()
        for row in Array(80...86) + Array(94...107) {
            for col in 82...101 { input.uv[row * input.stride + 2 * col + 1] = 168 }
        }
        let result = input.run(&fit, 0, tongue: 1)
        #expect(result["opticalTongueVisible"] == 0)
        #expect(result.shapes["opticalTongueX"] == nil)
    }

    @Test func tongueRequiresBothExtensionAndColor() {
        var input = Fixture(), fit = OpticalFit()
        for row in 86...104 {
            for col in 82...101 { input.uv[row * input.stride + 2 * col + 1] = 168 }
        }
        #expect(input.run(&fit, 0).shapes["opticalTongueX"] == nil)
        let bent = input.run(&fit, 0.016, tongue: 1)
        #expect(bent["opticalTongueX"] > 0.55)
        #expect(TongueMesh.points(for: bent).last!.x > 0.001)
        input.uv = [UInt8](repeating: 128, count: 336 * 160)
        let faded = input.run(&fit, 0.032, tongue: 1)
        #expect(faded["opticalTongueX"] < bent["opticalTongueX"])
        input.transform.columns.3.z = 0.3
        let invalid = input.run(&fit, 0.048, tongue: 1)
        #expect(invalid.shapes["opticalTongueX"] == nil)
        #expect(invalid.vertices == input.points)
    }
}
