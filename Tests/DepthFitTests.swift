import CoreVideo
import Testing
import simd
@testable import LipSyncCore

struct DepthFitTests {
    // 1 depth pixel/mm at 40 cm. Sample all quadrants, away from boundaries.
    private struct Fixture {
        let map: CVPixelBuffer
        let intrinsics = simd_float3x3([800, 0, 0], [0, 800, 0], [96, 80, 1])
        var resolution = CGSize(width: 192, height: 160)
        var projection: SensorProjection {
            SensorProjection(intrinsics: intrinsics, resolution: resolution,
                             width: Int(resolution.width), height: Int(resolution.height))!
        }
        var vertices = [SIMD3<Float>]()
        var indices = [UInt16]()
        var visibility = [Float](repeating: 1, count: 35)
        var transform = matrix_identity_float4x4
        var fit = DepthFit()
        var shapes = [String: Float]()

        init(format: OSType = kCVPixelFormatType_DepthFloat32) throws {
            var buffer: CVPixelBuffer?
            let attrs = [kCVPixelBufferBytesPerRowAlignmentKey: 512] as CFDictionary
            try #require(CVPixelBufferCreate(nil, 96, 80, format, attrs, &buffer) == kCVReturnSuccess)
            map = try #require(buffer)
            transform.columns.3.z = -0.4
            for row in -2...2 {
                for col in -3...3 {
                    vertices.append([Float(col) * 0.01, -Float(row) * 0.01, 0])
                }
            }
            fill(0.4)
        }

        func fill(_ z: Float, x: Range<Int> = 0..<96, y: Range<Int> = 0..<80) {
            CVPixelBufferLockBaseAddress(map, [])
            defer { CVPixelBufferUnlockBaseAddress(map, []) }
            let p = CVPixelBufferGetBaseAddress(map)!
            let stride = CVPixelBufferGetBytesPerRow(map)
            let type = CVPixelBufferGetPixelFormatType(map)
            let disparity = type == kCVPixelFormatType_DisparityFloat16 || type == kCVPixelFormatType_DisparityFloat32
            let value = disparity ? 1 / z : z
            for row in y {
                for col in x {
                    if type == kCVPixelFormatType_DepthFloat16 || type == kCVPixelFormatType_DisparityFloat16 {
                        p.storeBytes(of: Float16(value), toByteOffset: row * stride + col * 2, as: Float16.self)
                    } else {
                        p.storeBytes(of: value, toByteOffset: row * stride + col * 4, as: Float.self)
                    }
                }
            }
        }

        // Paint a separated 3x3 patch for one known point at the actual
        // depth exposure. Keep the synthetic rasterizer independent of K code.
        func paint(_ vertex: SIMD3<Float>, pose: simd_float4x4, error: Float = 0) {
            let p = pose * SIMD4(vertex, 1)
            let x = Int((47.75 - 400 * p.x / p.z).rounded())
            let y = Int((39.75 + 400 * p.y / p.z).rounded())
            precondition((1..<95).contains(x) && (1..<79).contains(y))
            fill(-p.z + error, x: (x-1)..<(x+2), y: (y-1)..<(y+2))
        }

        mutating func run(_ t: Double, depthTime: Double? = nil, missing: Bool = false,
                          relative: Bool = false, quality: Float = 1, optical: [SIMD2<Float>] = [],
                          support: [Float] = []) -> DepthFit.Result {
            shapes = [:]
            let sensor = projection
            return fit.fit(vertices, indices: indices, visibility: visibility, time: t, map: missing ? nil : map,
                           depthTime: depthTime ?? t, transform: transform, relative: relative, quality: quality, optical: optical,
                           opticalSupport: support, projection: sensor, shapes: &shapes)
        }

        func tip(_ time: Double, depthTime: Double? = nil, pixel: SIMD2<Float> = [106, 90]) -> SIMD3<Float>? {
            fit.measuredPoint(at: pixel, near: [0, 0, -0.4], time: time, map: map,
                              depthTime: depthTime ?? time, projection: projection)
        }
    }

    @Test func rejectsStaticIdentityAndCommonBiasButFollowsLocalMotion() throws {
        var f = try Fixture()
        f.fill(0.394, x: 0..<40)
        let first = f.run(1)
        #expect(first.offsets.allSatisfy { $0 == 0 })
        // A 6 mm first-map discrepancy requires confirmation at its own vertices.
        #expect(first.weights[0] == 0)
        #expect(f.shapes["depthSupport"] == Float(20) / 35)
        f.fill(0.395, x: 0..<40)
        f.fill(0.401, x: 40..<96)
        #expect(f.run(1.06).offsets.allSatisfy { abs($0) < 0.00001 })
        #expect(f.shapes["depthSupport"] == 1)
        f.fill(0.391, x: 0..<40, y: 0..<35)
        f.fill(0.404, x: 70..<96, y: 50..<80)
        let moved = f.run(1.12)
        #expect(moved.offsets[0] > 0.002)
        #expect(moved.offsets[34] < -0.001)
        #expect(abs(moved.offsets[17]) < 0.00001)
        for tick in 1...40 {
            let held = f.run(1.12 + Double(tick) * 0.06)
            #expect(held.offsets.allSatisfy { abs($0) <= 0.005 })
        }
        #expect(f.run(3.58).offsets[0] > 0.003)
    }

    @Test(arguments: [Float(-1), Float(1)])
    func heldSubmillimeterMovementDoesNotBecomeTheNewRest(sign: Float) throws {
        var f = try Fixture()
        for row in 0..<4 {
            for col in 0..<6 {
                let i = UInt16(row * 7 + col)
                f.indices += [i, i+1, i+7, i+1, i+8, i+7]
            }
        }
        for t in 0...6 { _ = f.run(1 + Double(t) / 15) }
        f.fill(0.4 - sign * 0.0008, x: 0..<40)
        var peak: Float = 0, last: Float = 0
        for t in 7...41 {
            let field = f.run(1 + Double(t) / 15)
            peak = max(peak, field.offsets[8] * sign)
            last = field.offsets[8] * sign
            #expect(abs(field.offsets[12]) < 0.00001)
        }
        #expect(last > 0.00045 && last >= 0.95 * peak)
        f.fill(0.4)
        for t in 42...50 { last = min(last, f.run(1 + Double(t) / 15).offsets[8] * sign) }
        #expect(abs(last) < 0.00001)
    }

    @Test func trackedMotionNotDoubledAndNativeRotationRespected() throws {
        var f = try Fixture()
        f.transform = simd_float4x4(simd_quatf(angle: .pi / 2, axis: [0, 0, 1]))
        f.transform.columns.3.z = -0.4
        _ = f.run(1)
        f.fill(0.397, x: 21..<34, y: 65..<76)
        f.vertices[0].z = 0.003
        #expect(abs(f.run(1.04).offsets[0]) < 0.00001)
        f.fill(0.395, x: 21..<34, y: 65..<76)
        let measured = f.run(1.08)
        #expect(measured.offsets[0] > 0.0008)
        #expect(measured.offsets[34] == 0)
    }

    @Test func rejectsOcclusionsAndInvalidDepthWithoutPullingNeighbors() throws {
        var f = try Fixture()
        _ = f.run(1)
        f.fill(0.38, x: 14..<22, y: 16..<24)
        f.fill(0.389, x: 24..<32, y: 16..<24)
        f.fill(.nan, x: 34..<42, y: 16..<24)
        f.fill(.infinity, x: 44..<52, y: 16..<24)
        f.fill(0.3, x: 58..<59, y: 16..<24)
        f.visibility[5] = 0
        let filtered = f.run(1.06)
        #expect(filtered.weights[0...5].allSatisfy { $0 == 0 })
        #expect(filtered.weights[6] > 0)
        #expect(filtered.offsets.allSatisfy { $0 == 0 })
        f.fill(0.25)
        #expect(f.run(1.12).weights.allSatisfy { $0 == 0 })
        #expect(f.run(1.14, missing: true).weights.allSatisfy { $0 == 0 })
    }

    @Test func missingCheekPatchDoesNotRelearnPuffedExpressionAsRest() throws {
        var f = try Fixture()
        _ = f.run(1)
        f.fill(0.397, x: 0..<40)
        #expect(f.run(1.06).offsets[0] > 0.002)
        f.fill(.nan, x: 14..<22)
        #expect(f.run(1.12).weights[0] == 0)
        f.fill(0.397, x: 14..<22)
        #expect(f.run(1.18).offsets[0] > 0.002)
        f.fill(0.4)
        for i in 1...5 {
            let released = f.run(1.18 + 0.06 * Double(i))
            #expect(released.offsets[0] > -0.00001)
        }
        #expect(abs(f.run(1.54).offsets[0]) < 0.00001)
    }

    @Test func slopedSurfaceSurvivesSubpixelMotionAndLargeJumpClearsHold() throws {
        var f = try Fixture()
        for x in 44..<52 { f.fill(0.4 + Float(x - 48) * 0.0015, x: x..<(x + 1)) }
        _ = f.run(1)
        f.transform.columns.3.x = 0.00055
        f.vertices[17].z = -0.000825
        #expect(abs(f.run(1.06).offsets[17]) < 0.00001)
        f.transform.columns.3.x = 0.050
        #expect(f.run(1.08, missing: true).weights.allSatisfy { $0 == 0 })
    }

    @Test func sparseCadenceDoesNotLearnStaleDepthOrLeakBetweenAnchors() throws {
        var f = try Fixture()
        _ = f.run(1)
        f.fill(0.396, x: 0..<40)
        let measured = f.run(1.06).offsets[0]
        #expect(measured > 0.002)
        f.fill(0.41)
        #expect(f.run(1.08, depthTime: 1.06).offsets[0] == measured)
        #expect(f.shapes["depthHeld"] == 1)
        #expect(f.shapes["depthFresh"] == nil)
        #expect(f.run(1.12, missing: true).offsets[0] == measured)
        #expect(f.fit.holdFraction == 1)
        #expect(f.run(1.19, depthTime: 0).offsets[0] == measured)
        let fading = f.run(1.23, depthTime: 0)
        #expect(abs(f.fit.holdFraction - 0.5) < 0.00001)
        #expect(fading.offsets[0] == measured * f.fit.holdFraction)
        #expect(f.run(1.27, depthTime: 2).weights.allSatisfy { $0 == 0 })
        #expect(f.run(1.28, depthTime: 1.20).weights.allSatisfy { $0 == 0 })
        #expect(f.run(1.32).offsets.allSatisfy { $0 == 0 })
        #expect(f.fit.holdFraction == 1)
        f.fit.reset()
        #expect(f.run(1.34, missing: true).weights.allSatisfy { $0 == 0 })
    }

    @Test(arguments: [kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_DepthFloat32,
                      kCVPixelFormatType_DisparityFloat16, kCVPixelFormatType_DisparityFloat32])
    func supportsDepthAndDisparityWithRelativeScale(format: OSType) throws {
        var f = try Fixture(format: format)
        f.fill(0.44)
        let initial = f.run(1, relative: true)
        #expect(initial.weights[0] > 0 && initial.weights[0] < 1)
        #expect(f.shapes["depthRelative"] == 1)
        f.fill(0.442)
        f.fill(0.438, x: 0..<40)
        let moved = f.run(1.06, relative: true)
        #expect(moved.offsets[0] > 0.001)
        #expect(abs(moved.offsets[17]) < 0.0001)
        f.fill(0.40)
        #expect(f.run(1.12, relative: true).offsets == moved.offsets)
        #expect(f.shapes["depthHeld"] == 1)
        #expect(f.run(1.13, relative: false).offsets == moved.offsets)
        #expect(f.shapes["depthHeldRelative"] == 1 && f.shapes["depthRelative"] == nil)
        // A sustained change can establish a new reference after expiry.
        #expect(f.run(1.30, relative: true).offsets.allSatisfy { $0 == 0 })
        #expect(f.shapes["depthHeld"] == nil)
    }

    @Test(arguments: [false, true])
    func alternatingRejectedMapsDoNotPulseOrRefreshTheHold(relative: Bool) throws {
        var f = try Fixture()
        let neutral: Float = relative ? 0.44 : 0.40
        f.fill(neutral)
        _ = f.run(1, relative: relative)
        // A stationary face with a small nonzero residual. An all-zero
        // fixture would conceal a snap back to the ARKit surface.
        f.fill(neutral - 0.002, x: 0..<40)
        for tick in 1...5 { _ = f.run(1 + Double(tick) / 15, relative: relative) }
        let reference = f.run(1.4, relative: relative)
        #expect(reference.offsets[0] > 0.0015)
        for tick in 1...120 {
            let delivered = tick.isMultiple(of: 4)
            let rejected = !tick.isMultiple(of: 8)
            if delivered {
                if rejected {
                    // Alternate sparse maps, scale jumps and excessive bias.
                    f.fill(tick % 16 == 4 ? .nan : (relative ? 0.40 : 0.425))
                } else {
                    f.fill(neutral)
                    f.fill(neutral - 0.002, x: 0..<40)
                }
            }
            let current = f.run(1.4 + Double(tick) / 60, missing: !delivered, relative: relative)
            #expect(f.shapes["depthSupport"] == 1)
            #expect((f.shapes["depthHeld"] == 1) == rejected)
            #expect(abs(current.offsets[0] - reference.offsets[0]) < 0.00001)
            #expect(current.weights == reference.weights)
        }
        f.fill(.nan)
        for tick in 1...15 { _ = f.run(3.4 + Double(tick) / 60, relative: relative) }
        #expect(f.shapes["depthSupport"] == nil)
        #expect(f.shapes["depthHeld"] == nil)
    }

    @Test func cameraBiasDoesNotInflateTheFaceDuringSmallPoseChanges() throws {
        var f = try Fixture()
        _ = f.run(1)
        for tick in 1...12 {
            f.transform = simd_float4x4(simd_quatf(angle: 0.18, axis: [0, 1, 0]))
            f.transform.columns.3.z = -0.4
            let error: Float = tick.isMultiple(of: 2) ? -0.008 : 0.009
            f.fill(.nan)
            for vertex in f.vertices {
                let p = f.transform * SIMD4(vertex, 1)
                let x = Int(48 - 400 * p.x / p.z), y = Int(40 + 400 * p.y / p.z)
                f.fill(-p.z + error, x: (x - 2)..<(x + 3), y: (y - 2)..<(y + 3))
            }
            let stationary = f.run(1 + Double(tick) / 30)
            #expect(stationary.offsets.allSatisfy { abs($0) < 0.00001 })
            #expect(f.shapes["depthSupport"] == 1)
            #expect(f.shapes["depthHeld"] == nil)
        }
    }

    @Test func rejectsIsolatedPatchesWhileKeepingCoherentCheekMovement() throws {
        var f = try Fixture()
        for row in 0..<4 {
            for col in 0..<6 {
                let i = UInt16(row * 7 + col)
                f.indices += [i, i + 1, i + 7, i + 1, i + 8, i + 7]
            }
        }
        _ = f.run(1)
        // A noisy but internally uniform patch can pass every pixel-level test.
        f.fill(0.396, x: 44..<52, y: 36..<44)
        for tick in 1...6 {
            let quiet = f.run(1 + Double(tick) / 15)
            #expect(quiet.weights[17] > 0)
            #expect(quiet.offsets.allSatisfy { $0 == 0 })
        }
        // The same depth change across the adjacent surface is real evidence.
        f.fill(0.396, x: 31..<64, y: 26..<55)
        let lifted = f.run(1.46)
        #expect(lifted.offsets[17] > 0.0025)
        #expect(lifted.offsets[0] == 0)
        f.fill(0.404, x: 31..<64, y: 26..<55)
        #expect(f.run(1.52).offsets[17] < -0.0015)
    }

    @Test func distantFaceUsesOnlyConsistentLocalChanges() throws {
        var f = try Fixture()
        f.transform.columns.3.z = -0.65
        f.fill(0.676)
        let rest = f.run(1)
        #expect(rest.offsets.allSatisfy { $0 == 0 })
        #expect(rest.weights[0] > 0 && rest.weights[0] < 1)
        f.fill(0.673, x: 0..<39)
        #expect(f.run(1.06).offsets[0] > 0.001)
        // A new object well in front of the expected surface invalidates the field.
        f.fill(0.54)
        #expect(f.run(1.12).weights.allSatisfy { $0 == 0 })
    }

    @Test func invalidRegistrationAndVisibilitySuppressDepth() throws {
        var f = try Fixture()
        f.resolution = CGSize(width: 160, height: 192)
        #expect(f.run(1).weights.allSatisfy { $0 == 0 })
        f.resolution = CGSize(width: 192, height: 160)
        f.vertices[0] = [.nan, 0, 0]
        f.vertices[1] = [.infinity, 0, 0]
        f.vertices[2] = [0, 0, 1]
        #expect(f.run(1.03).weights[0...2].allSatisfy { $0 == 0 })
        f.visibility = []
        #expect(f.run(1.05).weights.allSatisfy { $0 == 0 })
    }

    @Test(arguments: [Float(0.50), 0.55, 0.65, 0.75])
    func persistentDistantBiasNeedsDistributedAgreement(range: Float) throws {
        var f = try Fixture()
        f.transform.columns.3.z = -range
        f.fill(.nan)
        // Exactly 60% viable patches. A third of them are on a distinct,
        // locally planar surface, enough to make the raw IQR exceed 9 mm.
        for i in 0..<21 {
            let j = (i * 12) % 35
            f.paint(f.vertices[j], pose: f.transform, error: i < 14 ? 0.034 : 0.046)
        }
        for t in [1.0, 1.06] {
            #expect(f.run(t).weights.allSatisfy { $0 == 0 })
            #expect(f.shapes["depthCandidates"] == 0.6)
            #expect((f.shapes["depthSpread"] ?? 0) > 0.009)
        }
        let acquired = f.run(1.12)
        #expect(acquired.offsets.allSatisfy { $0 == 0 })
        #expect(acquired.weights.filter { $0 > 0 }.count == 14)
        #expect(acquired.weights[0] > 0 && acquired.weights[0] < 1)
        f.paint(f.vertices[0], pose: f.transform, error: 0.031)
        let moved = f.run(1.18)
        #expect(moved.offsets[0] > 0.002)
        #expect(moved.offsets.dropFirst().allSatisfy { abs($0) < 0.00001 })
        #expect(f.shapes["depthHeld"] == nil)
    }

    @Test(arguments: [Float(0.55), 0.65, 0.75])
    func localizedOrAlternatingPatchesCannotCalibrateLargeBias(range: Float) throws {
        var f = try Fixture()
        f.transform.columns.3.z = -range
        f.fill(.nan)
        for point in f.vertices where point.x < 0 { f.paint(point, pose: f.transform, error: 0.034) }
        for tick in 0..<5 {
            #expect(f.run(1 + Double(tick) * 0.06).weights.allSatisfy { $0 == 0 })
        }
        for tick in 5..<12 {
            f.fill(range + (tick.isMultiple(of: 2) ? 0.034 : -0.034))
            #expect(f.run(1 + Double(tick) * 0.06).weights.allSatisfy { $0 == 0 })
        }
    }

    @Test func startupSpikeNeverBecomesAnInvertedExpression() throws {
        var f = try Fixture()
        f.fill(0.396, x: 0..<40)
        _ = f.run(1)
        f.fill(0.4)
        for tick in 1...7 {
            let quiet = f.run(1 + Double(tick) * 0.06)
            #expect(quiet.weights[0] > 0)
            #expect(quiet.offsets.allSatisfy { abs($0) < 0.00001 })
        }
    }

    @Test(arguments: [true, false])
    func distantIdentityCanAcquireWithoutAnInitiallySupportedField(relative: Bool) throws {
        var f = try Fixture()
        for i in f.vertices.indices {
            let error = Float(i == 17 ? 0 : (i < 17 ? -3 : 3)) * 0.001
            f.paint(f.vertices[i], pose: f.transform, error: error)
        }
        #expect(f.run(1, relative: relative).weights.allSatisfy { $0 == 0 })
        // The tentative identity expires when depth is absent for too long.
        #expect(f.run(1.3, relative: relative).weights.allSatisfy { $0 == 0 })
        let rest = f.run(1.36, relative: relative)
        #expect(rest.weights.allSatisfy { $0 > 0 })
        #expect(rest.offsets.allSatisfy { $0 == 0 })
    }

    @Test func heldCorrectionsExpirePerVertexAfterBlinkOrOcclusion() throws {
        var f = try Fixture()
        _ = f.run(1)
        f.fill(0.397, x: 0..<40)
        let raised = f.run(1.06)
        #expect(raised.offsets[0...2].allSatisfy { $0 > 0.002 })
        f.vertices[0].y -= 0.005
        f.visibility[1] = 0
        let blink = f.run(1.08, missing: true)
        #expect(blink.weights[0...1].allSatisfy { $0 == 0 })
        #expect(blink.offsets[2] == raised.offsets[2])
        f.vertices[0].y += 0.005
        f.visibility[1] = 1
        let reopened = f.run(1.10, missing: true)
        #expect(reopened.weights[0...1].allSatisfy { $0 == 0 })
        #expect(reopened.offsets[2] == raised.offsets[2])
    }

    @Test func registersAtDepthExposureDuringCombinedHeadAndLipMotion() throws {
        var f = try Fixture()
        _ = f.run(1)
        f.fill(.nan)
        var halfway = simd_float4x4(simd_quatf(angle: 0.09, axis: [0, 1, 0]))
        halfway.columns.3 = [0.005, 0, -0.4, 1]
        f.transform = simd_float4x4(simd_quatf(angle: 0.18, axis: [0, 1, 0]))
        f.transform.columns.3 = [0.010, 0, -0.4, 1]
        for i in f.vertices.indices {
            let delta: SIMD3<Float> = i == 0 ? [0, 0, 0.004] : (i == 2 ? [0, 0.008, 0] : .zero)
            f.paint(f.vertices[i] + delta / 2, pose: halfway, error: i == 1 ? -0.003 : 0)
            f.vertices[i] += delta
        }
        let aligned = f.run(1.02, depthTime: 1.01)
        #expect(f.shapes["depthHeld"] == nil)
        #expect(aligned.weights[0] > 0 && abs(aligned.offsets[0]) < 0.00001)
        #expect(aligned.weights[1] > 0 && aligned.offsets[1] > 0.0005)
        #expect(aligned.weights[2] == 0)
        #expect(aligned.offsets.dropFirst(3).allSatisfy { abs($0) < 0.00001 })
    }

    @Test func opticalRayFindsDepthAtTiltWithoutDoubleCountingLateralMotion() throws {
        var f = try Fixture()
        f.transform = simd_float4x4(simd_quatf(angle: 0.5, axis: [0, 1, 0]))
        f.transform.columns.3.z = -0.4
        f.fill(.nan)
        for point in f.vertices { f.paint(point, pose: f.transform) }
        _ = f.run(1)
        f.fill(.nan)
        var optical = [SIMD2<Float>](repeating: .zero, count: f.vertices.count)
        for i in f.vertices.indices {
            if i < 3 { optical[i].x = 0.003 }
            let shifted = f.vertices[i] + SIMD3<Float>(optical[i].x, 0, 0)
            f.paint(shifted, pose: f.transform, error: i == 1 ? -0.003 : 0)
        }
        var support = f.visibility
        support[2] = 0
        let measured = f.run(1.06, optical: optical, support: support)
        #expect(measured.weights[0] > 0 && abs(measured.offsets[0]) < 0.00001)
        #expect(measured.weights[1] > 0 && measured.offsets[1] > 0.0015)
        #expect(measured.weights[2] == 0)
    }

    @Test(arguments: [kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_DepthFloat32,
                      kCVPixelFormatType_DisparityFloat16, kCVPixelFormatType_DisparityFloat32])
    func exposedTipUsesRawCenterAndKeepsBiasSeparate(format: OSType) throws {
        var f = try Fixture(format: format)
        f.fill(0.410)
        // Pixel (106, 90) in color is (52.75, 44.75) in depth.
        f.fill(0.3906, x: 52..<55, y: 44..<47)
        f.fill(0.390, x: 53..<54, y: 45..<46)
        _ = f.run(1)
        let raw = try #require(f.tip(1))
        #expect(distance(raw, [0.004875, -0.004875, -0.390]) < 0.0002)
        let bias = try #require(f.fit.acceptedBias)
        #expect(abs(bias + 0.010) < 0.0002)
        #expect(f.tip(1.01) == nil)
        #expect(f.tip(1, depthTime: 1.01) == nil)
        #expect(f.tip(1, pixel: [.nan, 0]) == nil)
        let other = try Fixture()
        let swapped = f.fit.measuredPoint(at: [106, 90], near: [0, 0, -0.4], time: 1, map: other.map,
                                          depthTime: 1, projection: f.projection)
        #expect(swapped == nil)
        _ = f.run(1.02, missing: true)
        #expect(f.shapes["depthHeld"] == 1)
        #expect(f.fit.acceptedBias == nil)
        #expect(f.tip(1) == nil)
        #expect(f.tip(1.02, depthTime: 1) == nil)
    }

    @Test func metricTipRejectsAmbiguousUnsupportedOrInferredDepth() throws {
        var f = try Fixture()
        for (tick, invalid) in [Float.nan, .infinity, 0.20, 0.411, 0.40].enumerated() {
            let time = 1 + Double(tick) * 0.02
            f.fill(invalid, x: 52..<55, y: 44..<47)
            _ = f.run(time)
            #expect(f.tip(time) == nil)
        }
        for (tick, neighbor) in [Float.nan, 0.42, 0.381].enumerated() {
            let time = 1.2 + Double(tick) * 0.02
            f.fill(0.378, x: 52..<55, y: 44..<47)
            f.fill(neighbor, x: 52..<53, y: 44..<45)
            _ = f.run(time)
            #expect(f.tip(time) == nil)
        }
        f.fill(0.378, x: 52..<55, y: 44..<47)
        _ = f.run(1.26, depthTime: 1.25)
        #expect(f.fit.acceptedBias != nil)
        #expect(f.tip(1.26, depthTime: 1.25) == nil)
        for (tick, quality) in [Float(0.55), 0.8].enumerated() {
            let time = 1.3 + Double(tick) * 0.02
            _ = f.run(time, quality: quality)
            #expect(f.fit.acceptedBias != nil)
            #expect(f.tip(time) == nil)
        }
        f.fit.reset()
        _ = f.run(2, relative: true)
        #expect(f.shapes["depthSupport"] == 1)
        #expect(f.fit.acceptedBias == nil)
        #expect(f.tip(2) == nil)
    }
}
