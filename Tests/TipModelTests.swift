import CoreML
import simd
import Testing
@testable import LipSyncCore

struct TipModelTests {
    @Test func currentRayFollowsWideOrReversingTipsAcrossHeadAndDeviceRotation() throws {
        let k = simd_float3x3([900,0,0],[0,900,0],[640,360,1])
        let sensor = try #require(SensorProjection(intrinsics: k, resolution: CGSize(width:1280,height:720),
                                                  width:1280, height:720, lensCenter: CGPoint(x:640,y:360),
                                                  lensTable:[0,0.015,0.03]))
        var v = [SIMD3<Float>](repeating: .zero, count: 1220)
        v[24] = [0.003, -0.018, 0.051]
        v[25] = [0.005, -0.035, 0.050]
        var fit = TipFit()
        for (i, angle) in [Float(0), .pi / 2, -.pi / 2].enumerated() {
            var transform = simd_float4x4(simd_quatf(angle:angle, axis:[0,0,1]) *
                                         simd_quatf(angle:0.32, axis:[0,1,0]))
            transform.columns.3 = [0.018,0.03,-0.46,1]
            let x: Float = i == 1 ? 0.023 : -0.023
            let tip = SIMD3<Float>(0.004 + x, -0.055, 0.051 + 0.012 * 0.7)
            let pixel = try #require(sensor.project(transform * SIMD4(tip,1)))
            var s: [String:Float] = ["tongueOut":0.7, "opticalTongueVisible":1,
                                     "opticalTongueX":i == 0 ? 0 : 0.5, "opticalTongueDrop":0.5]
            fit.refine(v, proposal: nil, pixel: pixel, lateral:nil,
                       transform:transform, projection:sensor, time:Double(i)/60,
                       depth: DepthFit(), map:nil, depthTime:0, imageSize:[1280,720], shapes:&s)
            let px = try #require(s["tongueTipX"])
            let py = try #require(s["tongueTipY"])
            #expect(abs((px-0.5)*0.1 - x) < 1e-6)
            #expect(abs((py-0.5)*0.1 + 0.020) < 1e-6)
            #expect(s["tipCameraZ"] == nil)
        }
    }

    @Test func missingMeasurementClearsPreviousTipAndReachKeys() throws {
        let k = simd_float3x3([900,0,0],[0,900,0],[640,360,1])
        let sensor = try #require(SensorProjection(intrinsics:k, resolution:CGSize(width:1280,height:720),
                                                   width:1280,height:720))
        var v = [SIMD3<Float>](repeating: .zero, count: 1220)
        v[24].y = 0.01
        var fit = TipFit()
        var s: [String:Float] = ["tongueOut":0.7, "opticalTongueVisible":1,
                                 "opticalTongueX":0.5, "opticalTongueDrop":0.5,
                                 "tipCameraX":0.4, "tipCameraY":0.4, "tipCameraZ":0.4,
                                 "tipModelMatch":1, "tongueReach":0.35, "tipU":0.6, "tipV":0.3]
        for visible in [true,false] {
            if !visible { s["opticalTongueVisible"] = nil }
            fit.refine(v, proposal:nil, pixel:nil, lateral:nil,
                       transform:matrix_identity_float4x4, projection:sensor, time:visible ? 1 : 1.016,
                       depth:DepthFit(), map:nil, depthTime:0, imageSize:[1280,720], shapes:&s)
            #expect(!s.keys.contains { $0.hasPrefix("tip") })
            #expect(s["tongueReach"] == nil)
            #expect((s["tongueTipX"] != nil) == visible)
        }
    }

    @Test func uprightCropAcrossRotations() throws {
        let origin: SIMD2<Float> = [500,350]
        for axis: SIMD2<Float> in [[1,0],[0,1],[-1,0],[0,-1],normalize([2,-1])] {
            let crop = try #require(TipModel.Crop(center: origin, right: axis * 2000))
            let affine = crop.transform(height: 720)
            // 15 mm to the right, 20 mm down in the upright image.
            let p = origin + axis * 30 + SIMD2(-axis.y,axis.x) * 40
            let q = CGPoint(x: CGFloat(p.x)+0.5, y: 719.5-CGFloat(p.y)).applying(affine)
            #expect(abs(q.x - 760) < 0.001)
            #expect(abs(q.y - 480) < 0.001)
            let back = crop.pixel(at: [0.015,-0.020])
            #expect(distance(back,p) < 0.0001)
        }
    }

    @Test func frontExportValidatesCornersAndTipVisibility() throws {
        let tensor = try MLMultiArray(shape: [1,17,33600], dataType: .float32)
        tensor.withUnsafeMutableBytes { bytes, _ in _ = bytes.initializeMemory(as: UInt8.self, repeating: 0) }
        func set(_ channel: Int, _ value: Float) { tensor[channel * 33600 + 13] = NSNumber(value: value) }
        let proposal: [Float] = [640,700,350,220,0.9, 448,650,0.9, 832,650,0.9, 800,880,0.8, 640,544,0.9]
        for (i,v) in proposal.enumerated() { set(i,v) }
        let good = try #require(TipModel.decode(tensor, gap: 0.014))
        #expect(distance(good.offset, [0.02,-0.03]) < 1e-6)
        #expect(abs(good.confidence - 0.72) < 1e-6)
        for (c,v) in [(4,Float(0.1)),(5,814),(13,0.35),(14,900),(11,Float.nan),(12,370)] {
            set(c,v)
            #expect(TipModel.decode(tensor, gap: 0.014) == nil)
            set(c,proposal[c])
        }
    }

    @Test func lateralTipMovesTheMeshWith2DOnlyOverUSB() throws {
        let k = simd_float3x3([900,0,0],[0,900,0],[640,360,1])
        let sensor = try #require(SensorProjection(intrinsics:k, resolution:CGSize(width:1280,height:720),
                                                   width:1280,height:720))
        var v = [SIMD3<Float>](repeating: .zero, count: 1220)
        v[24] = [0,-0.02,0.05]
        v[25] = [0,-0.035,0.05]
        var fit = TipFit()
        for x: Float in [-0.029,0.028] {
            var s: [String:Float] = ["tongueOut":0.7, "opticalTongueX":0.5, "opticalTongueVisible":1,
                                     "opticalTongueWidth":0.5, "opticalTongueDrop":0.02]
            fit.refine(v, proposal: nil, pixel: [600,400], lateral: [x,0.004],
                       transform: matrix_identity_float4x4, projection: sensor, time: Double(x+1),
                       depth: DepthFit(), map: nil, depthTime: 0, imageSize: [1280,720], shapes: &s)
            let f = FaceFrame(timestamp: 1, isTracked: true, pose: matrix_identity_float4x4,
                              shapes:s, vertices:v, indices:[0,1,2])
            let data = FaceWire.encode(f, includeTopology: true)
            var topology = [UInt16]()
            let received = try FaceWire.decode(data.dropFirst(8), topology: &topology)
            #expect(received.shapes["tipU"] != nil)
            #expect(received.shapes["tipV"] != nil)
            #expect(received.shapes["tipCameraZ"] == nil)
            #expect(received.shapes["tongueReach"] == nil)
            let tip = try #require(TongueMesh.points(for: received).last)
            #expect(abs(tip.x - x) < 0.00001)
            #expect(abs(tip.y + 0.031) < 0.00001)
        }
    }
}
