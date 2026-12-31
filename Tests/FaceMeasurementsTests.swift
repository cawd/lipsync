import Foundation
import simd
import Synchronization
import Testing
@testable import LipSyncCore

struct FaceMeasurementsTests {
    private func frame(_ signals: [String: Float] = [:], time: Double = 2.5) -> FaceFrame {
        var vertices = [SIMD3<Float>](repeating: .zero, count: TongueMesh.faceCount)
        vertices[24] = [0, -0.024, 0.058]
        vertices[25] = [0, -0.033, 0.059]
        vertices[26] = [-0.019, -0.030, 0.052]
        vertices[27] = [-0.011, -0.033, 0.057]
        vertices[28] = [0.011, -0.033, 0.057]
        vertices[29] = [0.021, -0.027, 0.052]
        let rim: [UInt16] = [24,26,27,25,28,29]
        var indices = [UInt16]()
        for i in rim.indices {
            indices += [0,rim[i],rim[(i+1)%rim.count]]
        }
        return FaceFrame(timestamp: time, isTracked: true, pose: matrix_identity_float4x4,
                         shapes: signals, vertices: vertices, indices: indices)
    }

    @Test func completeLineRoundTripWithSignedGeometryAndZeros() throws {
        var signals: [String:Float] = [
            "jawOpen":0.42, "eyeBlink_R":0, "noseSneer_L":0.7, "mouthSmile_R":0.9,
            "visionNoseSpan":0.11, "visionLipSpan":0.16, "visionEyeSupport":0.2,
            "visionAge":0.02, "depthAge":0.031, "depthHeld":1, "depthFresh":1,
            "depthSupport":0.8, "depthBias":0.003, "fitGeneration":1
        ]
        var eye = matrix_identity_float4x4
        eye.columns.3 = [0.03,0.01,0.04,1]
        EyePose.encode(left: eye, right: matrix_identity_float4x4, into: &signals)
        // New diagnostic channels must not starve the full mesh packet.
        for i in 0..<128 { signals["channel\(i)"] = 0.1 }
        let f = frame(signals)
        var cache = [UInt16]()
        let wire = FaceWire.encode(f, includeTopology: true)
        let received = try FaceWire.decode(wire.dropFirst(FaceWire.headerSize), topology: &cache)
        let m = received.measurements
        #expect(m.signals == signals)
        #expect(m.generation == UInt16.max)
        #expect(m.eyes?.right.blink == 0)
        #expect(m.eyes?.left.blink == nil)
        #expect(m.nose?.wrinkleLeft == 0.7)
        #expect(m.nose?.imageSpanFraction == 0.11)
        #expect(m.mouth?.smileRight == 0.9)
        let mouth = try #require(m.mouth)
        #expect(abs(try #require(mouth.meshOpeningMM) - 9) < 1e-4)
        #expect(abs(try #require(mouth.meshWidthMM) - 40) < 1e-4)
        #expect(try #require(mouth.leftInnerCornerMM).x > 20)
        #expect(try #require(mouth.rightInnerCornerMM).x < -18)
        #expect(distance(try #require(m.eyes?.left.centerMM), [30,10,40]) < 1e-4)
        #expect(m.tracking?.depth == .held)
        #expect(m.tracking?.depthAgeMS == 31)
        #expect(m.tracking?.visionAgeMS == 20)
        #expect(m.geometry == nil)
        let data = try JSONEncoder().encode(m)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String:Any])
        #expect(json["geometry"] == nil)
        #expect((json["poseColumns"] as? [[Double]])?.count == 4)
        #expect((json["signals"] as? [String:Double])?.count == signals.count)
        #expect(try #require(json["tongue"] as? [String:Any])["measuredTipCameraMM"] == nil)
    }

    @Test func observationAndVisualizationHaveSeparateProvenance() throws {
        var s: [String: Float] = ["tongueOut":0.75]
        #expect(frame(s).measurements.tongue?.source == .coefficient)
        s.merge(["opticalTongueVisible":1, "opticalTongueX":0.8, "opticalTongueWidth":0.45,
                 "opticalTongueDrop":0.5, "tipU":0.48, "tipV":0.61, "tongueReach":0.45,
                 "tongueTipX":0.73, "tongueTipY":0.30, "tongueMidWidth":0.4, "tongueMidX":0.64]) { $1 }
        let two = FaceMeasurements(frame(s), includeMesh: true)
        #expect(two.tongue?.source == .exteriorContour)
        #expect(two.tongue?.tipImageUV == [0.48,0.61])
        #expect(two.tongue?.measuredTipCameraMM == nil)
        #expect(two.tongue?.tipDepth == .noMap)
        #expect(two.tongue?.midWidthMM == 24)
        let xy = try #require(two.tongue?.fittedOffsetMM)
        #expect(distance(xy,[23,-20]) < 0.0001)
        let surface = try #require(two.geometry?.tongue)
        #expect(surface.triangleIndices == TongueMesh.triangles)
        #expect(surface.verticesMeters == TongueMesh.points(for: frame(s)))
        let tip = try #require(surface.verticesMeters.last)
        #expect(distance(SIMD2(tip.x, tip.y + 0.033) * 1000,xy) < 0.01)
        #expect(two.geometry?.modeledCavity != nil)
        s["tipCameraX"] = 0.51
        s["tipCameraY"] = 0.48
        #expect(frame(s).measurements.tongue?.measuredTipCameraMM == nil)
        s["tipCameraZ"] = 0.42
        let xyz = try #require(frame(s).measurements.tongue?.measuredTipCameraMM)
        #expect(frame(s).measurements.tongue?.tipDepth == .measured)
        #expect(distance(xyz, [20,-40,-420]) < 0.0001)
        s["tipU"] = nil
        #expect(frame(s).measurements.tongue?.measuredTipCameraMM == nil)
        #expect(frame(s).measurements.tongue?.tipDepth == nil)
    }

    @Test func tipDepthAndModelDiagnosticsDoNotImplyMetricEvidence() {
        var s: [String:Float] = ["tipU":0.52,"tipV":0.3,"depthAvailable":1,"depthSupport":0.6,
            "depthSkew":0.001,"depthFresh":1,"tipInference":1,"tipInferenceAge":0.032,"tipModelScore":0.71]
        let point = frame(s).measurements.tongue
        #expect(point?.tipDepth == .rejectedPoint && point?.measuredTipCameraMM == nil)
        #expect(point?.modelAgeMS == 32 && point?.modelScore == 0.71 && point?.modelMatched == false)
        s["depthSkew"] = 0.006
        #expect(frame(s).measurements.tongue?.tipDepth == .unsynchronized)
        s["depthHeld"] = 1
        #expect(frame(s).measurements.tongue?.tipDepth == .rejectedMap)
        s["depthLowQuality"] = 1
        #expect(frame(s).measurements.tongue?.tipDepth == .lowQuality)
        s["depthRelative"] = 1
        #expect(frame(s).measurements.tongue?.tipDepth == .relative)
        s["depthFiltered"] = 1
        #expect(frame(s).measurements.tongue?.tipDepth == .filtered)
    }

    @Test func interiorContourDoesNotImplyATipOrContact() throws {
        var s: [String:Float] = ["internalTongueVisible":1,"internalTongueHeight":0.5,"internalTongueAge":0.032,
            "internalTongueWidth":0.3,"internalTongueX":0.4,"internalTongueY":0.5]
        for i in 0..<TongueMesh.profileCount {
            s[TongueMesh.bottomKey(i)] = 0.2
            s[TongueMesh.topKey(i)] = Float(i) * 0.05 + 0.50
        }
        let m = try #require(frame(s).measurements.tongue)
        #expect(m.source == .interiorContour)
        #expect(m.outlineInLipGap?.count == 7)
        #expect(m.interiorAgeMS == 32 && m.interiorYFraction == 0.5)
        #expect(abs(try #require(m.interiorXMM) + 4) < 1e-4)
        #expect(abs(try #require(m.interiorHeightMM) - 4.5) < 1e-4)
        #expect(m.interiorWidthMM == 12)
        #expect(m.measuredTipCameraMM == nil && m.tipImageUV == nil)
        #expect(m.possibleToothEdge == nil)
        s["internalTongueAge"] = 0
        #expect(frame(s).measurements.tongue?.possibleToothEdge == false)
        s["internalTongueToothEdge"] = 1
        s["internalTongueUpperTeeth"] = 70.0 / 127
        s["internalTongueLowerTeeth"] = 1.0 / 127
        #expect(frame(s).measurements.tongue?.possibleToothEdge == true)
        #expect(frame(s).measurements.tongue?.upperToothEdges == [false,true,true,false,false,false,true])
        #expect(frame(s).measurements.tongue?.lowerToothEdges == [true,false,false,false,false,false,false])
        let lost = FaceMeasurements(.absent(at: 0), includeMesh: true)
        #expect(lost.timestampSeconds == nil && !lost.tracked)
        #expect(lost.signals.isEmpty && lost.tongue == nil && lost.poseColumns == nil && lost.geometry == nil)
    }

    @Test func slowOutputCoalescesFramesAndPreservesTrackingLoss() throws {
        #expect(MeasurementStream.requested(arguments: ["LipSync", "--include-mesh"]) == nil)
        let lines = Mutex<[Data]>([])
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let stream = MeasurementStream(includeMesh: false) { data in
            let n = lines.withLock { values in values.append(data); return values.count }
            if n == 1 {
                started.signal()
                _ = resume.wait(timeout: .now() + 3)
            }
            if n == 3 { done.signal() }
        }
        stream.submit(frame(time: 1))
        try #require(started.wait(timeout: .now() + 3) == .success)
        for i in 2...100 { stream.submit(frame(time: Double(i))) }
        stream.submit(.absent(at: 101))
        stream.submit(frame(time: 102))
        stream.submit(frame(time: 103))
        resume.signal()
        try #require(done.wait(timeout: .now() + 3) == .success)
        let data = lines.withLock { $0 }
        let decoded = try data.map { line -> [String:Any] in
            #expect(line.last == 10)
            return try #require(JSONSerialization.jsonObject(with: line) as? [String:Any])
        }
        #expect(decoded.compactMap { $0["timestampSeconds"] as? Double } == [1,101,103])
        #expect(decoded.compactMap { $0["tracked"] as? Bool } == [true,false,true])
    }
}
