import Testing
import simd
@testable import LipSyncCore

struct OralFitTests {
    private typealias Color = SIMD3<UInt8>
    private let tongue: Color = [105, 123, 169]
    private let shadow: Color = [23, 127, 136]
    private let teeth: Color = [194, 125, 132]

    // Padded, full range 4:2:0 camera at 2 pixels per millimeter. The synthetic
    // colors are specified in head-local millimeters, including for landscape.
    private func fit(gap: Float = 14, angle: Float = 0, shapes: [String: Float] = [:],
                     paint: (Float, Float) -> Color) -> [String: Float] {
        var fitter = OralFit()
        _ = sample(&fitter, time: 0, gap: gap, angle: angle, shapes: shapes, paint: paint)
        return sample(&fitter, time: 0.016, gap: gap, angle: angle, shapes: shapes, paint: paint)
    }

    private func sample(_ fitter: inout OralFit, time: Double, gap: Float = 14, angle: Float = 0, yaw: Float = 0,
                        shapes: [String: Float] = [:], paint: (Float, Float) -> Color) -> [String: Float] {
        var vertices = [SIMD3<Float>](repeating: .zero, count: 1220)
        vertices[24].y = gap / 2000
        vertices[25].y = -gap / 2000
        var output = shapes
        withCamera(angle: angle, yaw: yaw, paint: paint) { camera in
            fitter.refine(vertices, time: time, camera: camera, shapes: &output)
        }
        return output
    }

    private func withCamera<T>(angle: Float = 0, yaw: Float = 0, paint: (Float, Float) -> Color,
                               body: (FaceCamera) -> T) -> T {
        let stride = 208
        var y = [UInt8](repeating: 0, count: stride * 192)
        var uv = [UInt8](repeating: 128, count: stride * 96)
        let c = cos(angle), s = sin(angle)
        for row in 0..<192 {
            for col in 0..<192 {
                let x = Float(col - 96) / 2, v = Float(96 - row) / 2
                let pixel = paint(x * c + v * s, v * c - x * s)
                y[row * stride + col] = pixel.x
                let i = row / 2 * stride + col / 2 * 2
                uv[i] = pixel.y
                uv[i + 1] = pixel.z
            }
        }
        var transform = simd_float4x4(simd_quatf(angle: angle, axis: [0, 0, 1]))
            * simd_float4x4(simd_quatf(angle: yaw, axis: [0, 1, 0]))
        transform.columns.3.z = -0.4
        return y.withUnsafeBufferPointer { ys in
            uv.withUnsafeBufferPointer { cs in
                let camera = FaceCamera(transform: transform,
                                        intrinsics: simd_float3x3([800,0,0],[0,800,0],[96,96,1]),
                                        width: 192, height: 192, strideY: stride, strideUV: stride,
                                        y: ys.baseAddress!, uv: cs.baseAddress!)
                return body(camera)
            }
        }
    }

    @Test func followsVisiblePatchWithoutExtension() throws {
        for angle: Float in [0, .pi / 2, -.pi / 2] {
            for side: Float in [-1, 1] {
                let fit = fit(angle: angle, shapes: ["tongueOut": 0]) { x, y in
                    if abs(x) > 26 { return [146, 110, 148] }
                    if y > 3 { return teeth }
                    return abs(x - 4 * side) < 7 && abs(y + 1) < 3 ? tongue : shadow
                }
                #expect(fit["tongueOut"] == 0)
                #expect(fit["internalTongueVisible"] == 1)
                #expect(fit.values.allSatisfy { (0...1).contains($0) })
                let x = try #require(fit["internalTongueX"])
                #expect((x - 0.5) * side > 0.04)
                #expect(try #require(fit["internalTongueY"]) < 0.5)
            }
        }
    }

    @Test func curvedExteriorMeasuresAnIndependentMidpointAndClearsItOnLoss() throws {
        for angle: Float in [0, .pi / 2, -.pi / 2] {
            for side: Float in [-1, 1] {
                var fitter = OralFit()
                let bent = sample(&fitter, time: 0, angle: angle, shapes:["tongueOut":0.8]) { x,y in
                    let t = min(1, max(0, (-y - 7) / 20))
                    let center = 8 * sin(.pi * t) * side
                    return (-27...3).contains(y) && abs(x - center) < 9 ? tongue : shadow
                }
                let x = try #require(bent["tongueMidX"])
                let width = try #require(bent["tongueMidWidth"])
                #expect(abs((x - 0.5) * 100 - 8 * side) < 2.1)
                #expect(abs(width * 30 - 9) < 2)
                #expect(abs((try #require(bent["opticalTongueX"]) - 0.5) * 36) < 5)
                let lost = sample(&fitter, time: 0.016, angle: angle, shapes:bent) { _,_ in shadow }
                #expect(lost["tongueMidX"] == nil && lost["tongueMidWidth"] == nil)
            }
        }
    }

    @Test func sideOccluderCannotLeaveTissueAcrossTheNewEdge() throws {
        for side: Float in [-1,1] {
            var fitter = OralFit()
            func next(_ tick: Int, _ edge: Float) -> [String:Float] {
                sample(&fitter,time:Double(tick)/60) { x,y in
                    if abs(x) > 25 { return shadow }
                    if x * side > edge { return teeth }
                    return abs(x) < 12 && abs(y) < 3 ? tongue : shadow
                }
            }
            _ = next(0,15)
            let before = next(1,15), occluded = next(2,2)
            let x = try #require(occluded["internalTongueX"])
            let width = try #require(occluded["internalTongueWidth"])
            #expect((before["internalTongueWidth"] ?? 0) > width)
            #expect((side * (x - 0.5) + width * 0.5) * 40 <= 3.5)
        }
    }

    @Test func isolatedRedCheekSamplesDoNotHideInteriorTissue() {
        let visible = fit { x,y in
            if (33...36).contains(abs(x)) { return tongue }
            return abs(x) < 9 && abs(y) < 3 ? tongue : shadow
        }
        #expect(visible["internalTongueVisible"] == 1)
    }

    @Test func rejectsAmbiguousColorAndOcclusion() {
        for color in [shadow, teeth, tongue, Color(18, 120, 154), Color(245, 121, 169)] {
            let sample = fit { x, _ in abs(x) < 20 ? color : [120, 118, 140] }
            #expect(sample.isEmpty)
        }
        let redLips = fit { x, y in
            if abs(x) > 26 { return [144, 110, 146] }
            return abs(x) > 16 || abs(y) > 4 ? tongue : shadow
        }
        #expect(redLips.isEmpty)
        let pinhole = fit { x, y in abs(x) < 1 && abs(y) < 1 ? tongue : shadow }
        #expect(pinhole.isEmpty)
        let tinyGap = fit(gap: 3) { x, _ in abs(x) < 10 ? tongue : shadow }
        #expect(tinyGap.isEmpty)
        let lipsClosed = fit(shapes: ["mouthClose": 1]) { x, _ in abs(x) < 10 ? tongue : shadow }
        #expect(lipsClosed == ["mouthClose": 1])
    }

    @Test func accountsForBrighterCavityAndRejectsLowContrast() {
        let brighter = fit { x, y in
            if abs(x) > 26 { return [155, 112, 144] }
            return abs(x) < 8 && abs(y) < 3 ? tongue : [60, 127, 133]
        }
        #expect(brighter["internalTongueVisible"] == 1)
        let weak = fit { x, y in
            if abs(x) > 26 { return [155, 112, 144] }
            return abs(x) < 8 && abs(y) < 3 ? [42, 112, 158] : [36, 122, 136]
        }
        #expect(weak.isEmpty)
    }

    @Test func clearsStaleOutputAndPreservesRawExtension() {
        let visible = fit { x, y in abs(x) < 9 && abs(y) < 3 ? tongue : shadow }
        #expect(visible["internalTongueVisible"] == 1)
        let lost = fit(shapes: visible) { _, _ in shadow }
        #expect(lost.isEmpty)
        let shapes: [String: Float] = ["tongueOut": 0.8, "opticalTongueX": 0.7]
        let extended = fit(shapes: shapes) { x, y in abs(x + 5) < 10 && (-25...2).contains(y) ? tongue : shadow }
        #expect(extended["tongueOut"] == 0.8)
        #expect(extended["opticalTongueVisible"] == 1)
        #expect((extended["opticalTongueX"] ?? 1) < 0.45)
        let empty = fit(shapes: extended) { _, _ in shadow }
        #expect(empty["tongueOut"] == 0.8)
        #expect(empty["opticalTongueVisible"] == nil)
        #expect(!empty.keys.contains { $0.hasPrefix("opticalTongue") })
        #expect(!empty.keys.contains { $0.hasPrefix("internalTongue") })
    }

    @Test func requiresTwoHitsAndBridgesOnlyBriefWeakEvidence() throws {
        var fitter = OralFit()
        func patch(_ x: Float, _ y: Float) -> Color {
            abs(x) < 9 && abs(y) < 3 ? tongue : shadow
        }
        func faint(_ x: Float, _ y: Float) -> Color {
            abs(x) < 9 && abs(y) < 3 ? [104, 119, 147] : shadow
        }
        #expect(sample(&fitter, time: 0, paint: patch).isEmpty)
        #expect(sample(&fitter, time: 0.016, paint: faint).isEmpty)
        #expect(sample(&fitter, time: 0.032, paint: patch).isEmpty)
        let stable = sample(&fitter, time: 0.048, paint: patch)
        #expect(stable["internalTongueVisible"] == 1)
        #expect(stable["internalTongueAge"] == 0)
        for time in [0.065, 0.098] {
            var expected = stable
            expected["internalTongueAge"] = Float(time - 0.048)
            #expect(sample(&fitter, time: time, paint: faint) == expected)
        }
        #expect(sample(&fitter, time: 0.111, paint: faint).isEmpty)
        #expect(sample(&fitter, time: 0.128, paint: patch).isEmpty)
        #expect(sample(&fitter, time: 0.144, paint: patch) == stable)
        let shifted = sample(&fitter, time: 0.160) { x, y in patch(x - 5, y) }
        let x = try #require(shifted["internalTongueX"])
        #expect(x > (try #require(stable["internalTongueX"])))
        #expect(x < 0.60)
        #expect(sample(&fitter, time: 0.250, paint: patch).isEmpty)
    }

    @Test func invalidApertureAndOcclusionHideWithoutGrace() {
        var fitter = OralFit()
        func patch(_ x: Float, _ y: Float) -> Color {
            abs(x) < 8 && abs(y) < 3 ? tongue : shadow
        }
        func visible(_ t: Double, jaw: Float = 0.62, gap: Float = 14) -> Bool {
            sample(&fitter, time: t, gap: gap, shapes: ["jawOpen": jaw], paint: patch)["internalTongueVisible"] == 1
        }
        #expect(!visible(0, jaw: 0.15))
        #expect(!visible(0.016, jaw: 0.15))
        #expect(!visible(0.032))
        #expect(visible(0.048))
        #expect(visible(0.064, jaw: 0.18))
        #expect(!visible(0.080, jaw: 0.15))
        #expect(!visible(0.096))
        #expect(visible(0.112))
        #expect(!visible(0.128, gap: 3))
        #expect(!visible(0.144))
        #expect(visible(0.160))
        #expect(sample(&fitter, time: 0.176) { _, _ in teeth }.isEmpty)
        #expect(!visible(0.192))
        #expect(visible(0.208))
        #expect(sample(&fitter, time: 0.224) { _, _ in shadow }.isEmpty)
        #expect(!visible(0.240))
        #expect(visible(0.256))
        let conflict = sample(&fitter, time: 0.272, shapes: ["tongueOut": 0.9], paint: patch)
        #expect(conflict["internalTongueVisible"] == 1)
        #expect(conflict["opticalTongueVisible"] == nil)
        let closed = sample(&fitter, time: 0.288, shapes: ["tongueOut": 0.9, "mouthClose": 1], paint: patch)
        #expect(closed == ["tongueOut": 0.9, "mouthClose": 1])
    }

    @Test func sidewaysTissueInSmallOpeningAgainstTeeth() throws {
        for angle: Float in [0, .pi / 2, -.pi / 2] {
            for side: Float in [-1, 1] {
                let fit = fit(gap: 6, angle: angle, shapes: ["jawOpen": 0.13, "tongueOut": 0.045]) { x, y in
                    if abs(x) > 26 { return [146, 110, 148] }
                    if y > 0.9 { return teeth }
                    return abs(x - side * 10) < 4.5 && y > -1.8 ? tongue : shadow
                }
                let x = try #require(fit["internalTongueX"])
                #expect((x - 0.5) * side > 0.16)
                #expect(fit["internalTongueVisible"] == 1)
                #expect(fit["internalTongueToothEdge"] == 1)
                #expect(fit["opticalTongueVisible"] == nil)
            }
        }
    }

    @Test func toothEdgeRequiresSharedBoundaryAndCurrentEvidence() {
        for side: Float in [-1, 1] {
            let adjacent = fit { x, y in
                if abs(x) > 26 { return shadow }
                if side * y > 1 { return teeth }
                return abs(x) < 7 && side * y > -3 ? tongue : shadow
            }
            #expect(adjacent["internalTongueToothEdge"] == 1)
            let edge = side > 0 ? "internalTongueUpperTeeth" : "internalTongueLowerTeeth"
            let opposite = side > 0 ? "internalTongueLowerTeeth" : "internalTongueUpperTeeth"
            #expect(adjacent[edge] == 1 && adjacent[opposite] == 0)
            let separated = fit { x, y in
                if side * y > 3 { return teeth }
                return abs(x) < 7 && side * y > -3 && side * y < 1 ? tongue : shadow
            }
            #expect(separated["internalTongueVisible"] == 1)
            #expect(separated["internalTongueToothEdge"] == nil)
            let glint = fit { x, y in
                if side * y > 1 && abs(x) < 1 { return teeth }
                return abs(x) < 7 && abs(y) < 3 ? tongue : shadow
            }
            #expect(glint["internalTongueVisible"] == 1)
            #expect(glint["internalTongueToothEdge"] == nil)
        }
        let unrelated = fit(gap: 6, shapes: ["jawOpen": 0.1]) { x, y in
            if x > 10 { return teeth }
            return abs(x) < 6 && abs(y) < 1.5 ? tongue : shadow
        }
        #expect(unrelated["internalTongueVisible"] == nil)

        var fitter = OralFit()
        func paint(_ x: Float, _ y: Float) -> Color {
            if y > 1 { return teeth }
            return abs(x) < 7 && y > -3 ? tongue : shadow
        }
        _ = sample(&fitter, time: 0, paint: paint)
        let edge = sample(&fitter, time: 0.016, paint: paint)
        #expect(edge["internalTongueToothEdge"] == 1)
        let faint = sample(&fitter, time: 0.032, shapes: edge) { x, y in
            abs(x) < 7 && (-3...1).contains(y) ? [104, 119, 147] : shadow
        }
        #expect(faint["internalTongueVisible"] == 1)
        #expect(faint["internalTongueToothEdge"] == nil)
        #expect(faint["internalTongueUpperTeeth"] == nil && faint["internalTongueLowerTeeth"] == nil)
        let turned = sample(&fitter, time: 0.048, yaw: 0.85, shapes: edge, paint: paint)
        #expect(turned.isEmpty)
        #expect(sample(&fitter, time: 0.064, paint: paint).isEmpty)
    }

    @Test func toothEdgeClipsTheObservedContourImmediately() throws {
        var fitter = OralFit()
        func aperture(_ time: Double, edge: Float) -> [String: Float] {
            sample(&fitter, time: time) { x, y in
                if abs(x) > 26 { return [146, 110, 148] }
                if y > (abs(x) < 4 ? edge : 3) { return teeth }
                if x < -4 && y < -1 { return teeth }
                return abs(x) < 11 && y > -4 ? tongue : shadow
            }
        }
        _ = aperture(0, edge: 3)
        let open = aperture(0.016, edge: 3)
        let clipped = aperture(0.032, edge: 0)
        let mid = TongueMesh.profileCount / 2
        let before = try #require(open[TongueMesh.topKey(mid)])
        let after = try #require(clipped[TongueMesh.topKey(mid)])
        let side = try #require(clipped[TongueMesh.topKey(1)])
        #expect(before - after > 0.13)
        #expect(side - after > 0.13)
        #expect(after < 0.56)
        let lower = try #require(clipped[TongueMesh.bottomKey(1)])
        #expect(lower > 0.34)
        let lowerMask = Int((try #require(clipped["internalTongueLowerTeeth"]) * 127).rounded())
        #expect(lowerMask & (1 << 1) != 0 && lowerMask & (1 << 5) == 0)
        // Exercise the full path from synthetic YCbCr to the Mac's numeric
        // snapshot and the geometry presented to Metal.
        var vertices = [SIMD3<Float>](repeating: .zero, count: TongueMesh.faceCount)
        vertices[24].y = 0.007
        vertices[25].y = -0.007
        let frame = FaceFrame(timestamp: 0.032, isTracked: true, pose: matrix_identity_float4x4,
                              shapes: clipped, vertices: vertices, indices: [24,25,26])
        let data = FaceWire.encode(frame, includeTopology: true)
        var topology = [UInt16]()
        let received = try FaceWire.decode(data.dropFirst(FaceWire.headerSize), topology: &topology)
        let snapshot = FaceMeasurements(received, includeMesh: true)
        #expect(snapshot.tongue?.lowerToothEdges?[1] == true)
        #expect(snapshot.tongue?.lowerToothEdges?[5] == false)
        #expect(snapshot.tongue?.upperToothEdges?[mid] == true)
        let surface = try #require(snapshot.geometry?.tongue?.verticesMeters)
        #expect(surface[TongueMesh.columns / 2].y <= -0.007 + after * 0.014 + 1e-6)
        #expect(surface[TongueMesh.columns + 2].y >= -0.007 + lower * 0.014 - 1e-6)
        for i in 0..<TongueMesh.profileCount {
            let low = try #require(clipped[TongueMesh.bottomKey(i)])
            let high = try #require(clipped[TongueMesh.topKey(i)])
            #expect(low > 0 && low < high && high < 1)
        }
    }

    @Test func followsOneRegionThroughExtensionAndRetraction() throws {
        for angle: Float in [0, .pi / 2] {
            var fitter = OralFit()
            for (i, amount) in [Float(0), 0.03, 0.10, 0.18, 0.7, 0.1, 0.03, 0].enumerated() {
                let external = (3...5).contains(i)
                let bottom: Float = external ? -25 : -3
                let frame = sample(&fitter, time: Double(i) / 60, angle: angle, shapes: ["tongueOut": amount]) { x, y in
                    if y > 3 { return teeth }
                    return abs(x - 5) < 9 && y > bottom ? tongue : shadow
                }
                #expect(frame["tongueOut"] == amount)
                #expect(frame.values.allSatisfy { (0...1).contains($0) })
                if i > 0 {
                    #expect(frame["internalTongueVisible"] == 1)
                    #expect(try #require(frame["internalTongueX"]) > 0.56)
                }
                #expect((frame["opticalTongueVisible"] == 1) == external)
                if external {
                    #expect(try #require(frame["opticalTongueX"]) > 0.58)
                    #expect(try #require(frame["opticalTongueDrop"]) > 0.32)
                }
            }
        }
    }

    @Test func weakerExteriorColorRequiresRecentConnectedEvidence() {
        var fitter = OralFit()
        let faint: Color = [110, 119, 149]
        func observe(_ time: Double, _ color: Color, amount: Float = 0.7) -> [String: Float] {
            sample(&fitter, time: time, shapes: ["tongueOut": amount]) { x, y in
                guard abs(x - 4) < 10, (-25...3).contains(y) else { return shadow }
                return y > -4 ? tongue : color
            }
        }
        #expect(observe(0, faint)["opticalTongueVisible"] == nil)
        let strong = observe(0.016, tongue)
        #expect(strong["opticalTongueVisible"] == 1)
        #expect(fitter.tipPixel != nil)
        #expect(observe(0.032, faint)["opticalTongueVisible"] == 1)
        #expect(fitter.tipPixel == nil)
        #expect(observe(0.064, faint)["opticalTongueVisible"] == nil)
        #expect(observe(0.080, tongue)["opticalTongueVisible"] == 1)
        #expect(observe(0.096, shadow)["opticalTongueVisible"] == nil)
        #expect(observe(0.112, tongue)["opticalTongueVisible"] == 1)
        let retracted = observe(0.128, faint, amount: 0.05)
        #expect(retracted["opticalTongueVisible"] == nil)
        #expect(retracted["internalTongueVisible"] == 1)
    }

    @Test func tipUsesCurrentDistalPixelsInNativeCameraOrientation() throws {
        for angle: Float in [0, .pi / 2, -.pi / 2] {
            var fitter = OralFit()
            for (tick, side) in [Float(-1), 1].enumerated() {
                let shape = sample(&fitter, time: Double(tick) / 60, angle: angle,
                                   shapes: ["tongueOut": 0.7]) { x, y in
                    let bend = min(1, max(0, (-y - 4) / 16))
                    return (-25...2).contains(y) && abs(x - 10 * side * bend) < 9 ? tongue : shadow
                }
                #expect(shape["opticalTongueVisible"] == 1)
                let tip = try #require(fitter.tipPixel)
                let u = (tip.x - 96) / 2, v = (96 - tip.y) / 2
                let x = u * cos(angle) + v * sin(angle)
                let y = v * cos(angle) - u * sin(angle)
                #expect(abs(x - 10 * side) < 1.5)
                #expect((-25.5 ... -22).contains(y))
                if tick == 0 {
                    let estimate = try #require(shape["opticalTongueX"])
                    #expect(abs((estimate - 0.5) * 36 - x) < 1)
                }
            }
        }
    }

    @Test func roundedTipCanEndOneRowBeyondItsBroadBase() throws {
        for angle: Float in [0,.pi / 2,-.pi / 2] {
            var fitter = OralFit()
            func inspect(_ tick: Int, obstruction: Bool) -> SIMD2<Float>? {
                _ = sample(&fitter, time:Double(tick)/60, angle:angle, shapes:["tongueOut":0.7]) { x,y in
                    if obstruction, (-30 ... -27).contains(y), abs(x) < 10 { return tongue }
                    let half: Float = y < -24.0 ? 1.4 : 9
                    return (-26...2).contains(y) && abs(x) < half ? tongue : shadow
                }
                return fitter.tipPixel
            }
            let pixel = try #require(inspect(0,obstruction:false))
            let u = (pixel.x - 96) / 2, v = (96 - pixel.y) / 2
            #expect(abs(u * cos(angle) + v * sin(angle)) < 2)
            #expect((-26.5 ... -24).contains(v * cos(angle) - u * sin(angle)))
            #expect(inspect(1,obstruction:true) == nil)
        }
    }

    @Test func lateralProposalMustMatchACurrentSideEdge() throws {
        let center = SIMD3<Float>(0.003, -0.004, 0)
        for angle: Float in [0, .pi / 2, -.pi / 2] {
            for sign: Float in [-1, 1] {
                let tip = withCamera(angle: angle, paint: { x, y in
                    let u = sign * (x - 3)
                    return (0..<17).contains(u) && abs(y + 1) < 4 ? tongue : shadow
                }) { camera in
                    OralFit.lateralTip(near: [0.019 * sign, 0.003], center: center, camera: camera)
                }
                let measured = try #require(tip)
                #expect(abs(measured.x - 0.017 * sign) < 0.002)
                #expect(abs(measured.y - 0.003) < 0.001)
            }
        }
    }

    @Test func lateralProposalRejectsWeakDetachedOrMissingEdges() {
        func detect(_ x: Float = 0.017, yaw: Float = 0,
                    paint: (Float, Float) -> Color) -> SIMD2<Float>? {
            withCamera(yaw: yaw, paint: paint) { camera in
                OralFit.lateralTip(near: [x, 0], center: .zero, camera: camera)
            }
        }
        #expect(detect { _, _ in shadow } == nil)
        #expect(detect { x, _ in abs(x) < 28 ? tongue : shadow } == nil)
        #expect(detect { x, _ in abs(x) < 17 ? [110, 119, 149] : shadow } == nil)
        #expect(detect { x, _ in (13...17).contains(x) ? tongue : shadow } == nil)
        #expect(detect(0.031) { x, y in (20...31).contains(x) && abs(y) < 4 ? tongue : shadow } == nil)
        #expect(detect(-0.031) { x, y in (20...31).contains(-x) && abs(y) < 4 ? tongue : shadow } == nil)
        for side: Float in [-1, 1] {
            let curved = detect(0.031 * side) { x, y in
                let u = x * side
                let bend = max(0, 21 - u) * 0.75
                return (0...31).contains(u) && abs(y - bend) < 4 ? tongue : shadow
            }
            #expect(curved != nil)
        }
        #expect(detect { x, y in abs(x) < 17 && abs(y) < 1.5 ? tongue : shadow } == nil)
        #expect(detect(0.030) { x, _ in abs(x) < 17 ? tongue : shadow } == nil)
        #expect(detect(yaw: 0.9) { x, _ in abs(x) < 17 ? tongue : shadow } == nil)
        #expect(detect(.nan) { x, _ in abs(x) < 17 ? tongue : shadow } == nil)
    }

    @Test func lateralModelProposalRequiresCurrentOpticalConfirmation() throws {
        var fit = OpticalFit()
        var vertices = [SIMD3<Float>](repeating: .zero, count: TongueMesh.faceCount)
        vertices[24].y = 0.007
        vertices[25].y = -0.007
        var visibility = [Float](repeating: 0, count: vertices.count)
        visibility[24] = 1
        visibility[25] = 1
        func observe(_ time: Double, color: Color, confidence: Float = 0.9,
                     amount: Float = 0.6, occluded: Bool = false) -> Bool {
            let proposal = TipModel.Detection(offset: [0.023, -0.003], confidence: confidence)
            var shapes = ["tongueOut": amount]
            if occluded { shapes["mouthOccluded"] = 1 }
            withCamera(angle: .pi / 2, paint: { x, y in
                (0...22).contains(x) && abs(y + 3) < 4 ? color : shadow
            }) { camera in
                _ = fit.fit(vertices, visibility: visibility, time: time, camera: camera,
                            proposal: proposal, shapes: &shapes)
            }
            return shapes["opticalTongueVisible"] == 1
        }
        #expect(observe(0, color: tongue))
        let offset = try #require(fit.lateral)
        // The model uses lip center, the renderer uses the lower lip.
        #expect(distance(offset, SIMD2(0.021, 0.004)) < 0.002)
        let tip = try #require(fit.tipPixel)
        #expect(distance(tip, SIMD2(102, 54)) < 4)
        #expect(!observe(0.016, color: shadow))
        #expect(fit.tipPixel == nil && fit.lateral == nil)
        #expect(!observe(0.032, color: tongue, confidence: 0.3))
        #expect(!observe(0.048, color: tongue, amount: 0.03))
        #expect(!observe(0.064, color: tongue, occluded: true))
        #expect(fit.tipPixel == nil && fit.lateral == nil)
    }

    @Test func tipClearsWhenCutOffOccludedOrOnlyVisibleInside() {
        var fitter = OralFit()
        func inspect(_ time: Double, bottom: Float, yaw: Float = 0, amount: Float = 0.7) -> SIMD2<Float>? {
            _ = sample(&fitter, time: time, yaw: yaw, shapes: ["tongueOut": amount]) { x, y in
                abs(x) < 10 && (bottom...3).contains(y) ? tongue : shadow
            }
            return fitter.tipPixel
        }
        #expect(inspect(0, bottom: -25) != nil)
        #expect(inspect(0.016, bottom: -48) == nil)
        #expect(inspect(0.032, bottom: -25) != nil)
        #expect(inspect(0.048, bottom: -25, yaw: 0.9) == nil)
        #expect(inspect(0.064, bottom: -25) != nil)
        #expect(inspect(0.080, bottom: -3) == nil)
        #expect(inspect(0.096, bottom: -25, amount: 0) == nil)
        #expect(inspect(0.112, bottom: -25) != nil)
        #expect(inspect(0.112, bottom: -25) == nil)
        let cropped = sample(&fitter, time: 0.128, shapes: ["tongueOut": 0.8]) { x, y in
            if (-25...2).contains(y) && abs(x - min(23, max(0, -1.5 * y - 6))) < 10 { return tongue }
            return shadow
        }
        #expect(cropped["opticalTongueVisible"] == 1)
        #expect(fitter.tipPixel == nil)
        #expect(inspect(0.144, bottom: -25) != nil)
        let blocked: [String: Float] = ["mouthOccluded": 1, "tongueOut": 0.8]
        let hidden = sample(&fitter, time: 0.160, shapes: blocked) { x, y in
            abs(x) < 10 && (-25...3).contains(y) ? tongue : shadow
        }
        #expect(hidden == blocked)
        #expect(fitter.tipPixel == nil)
    }

    @Test func disconnectedRedRegionsDoNotAverageOrSweepAcrossTheMouth() throws {
        let shape: [String: Float] = ["tongueOut": 0.75]
        let detached = fit(shapes: shape) { x, y in
            if abs(x) < 9 && ((0...4).contains(y) || (-26 ... -8).contains(y)) { return tongue }
            return shadow
        }
        #expect(detached["internalTongueVisible"] == 1)
        #expect(detached["opticalTongueVisible"] == nil)
        let external = fit(shapes: shape) { x, y in
            if (-26 ... -3).contains(y), abs(x - 6) < 8 { return tongue }
            if (-25 ... -11).contains(y), abs(x + 16) < 10 { return tongue }
            return shadow
        }
        #expect(try #require(external["opticalTongueX"]) > 0.58)
        var fitter = OralFit()
        func oneSide(_ t: Double, _ x: Float) -> [String: Float] {
            sample(&fitter, time: t) { u, v in abs(u - x) < 5 && abs(v) < 3 ? tongue : shadow }
        }
        #expect(oneSide(0, -10).isEmpty)
        #expect(try #require(oneSide(0.016, -10)["internalTongueX"]) < 0.35)
        #expect(oneSide(0.032, 10).isEmpty)
        #expect(try #require(oneSide(0.048, 10)["internalTongueX"]) > 0.65)
    }
}
