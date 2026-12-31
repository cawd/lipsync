import Foundation
import simd

extension FaceFrame {
    /// Computed on demand. Reading numbers never changes calibration or display state.
    var measurements: FaceMeasurements { FaceMeasurements(self) }
}

/// A snapshot of a single USB frame. A missing measurement is nil, even
/// when the corresponding display surface can still be rendered.
struct FaceMeasurements: Encodable, Sendable {
    let version = 1
    let tracked: Bool
    let timestampSeconds: Double?
    let generation: UInt16?
    let poseColumns: [SIMD4<Float>]?
    let signals: [String: Float]
    let eyes: Eyes?
    let mouth: Mouth?
    let nose: Nose?
    let tongue: Tongue?
    let tracking: Tracking?
    let geometry: Geometry?

    init(_ frame: FaceFrame, includeMesh: Bool = false, layout: MouthCavity? = nil) {
        tracked = frame.isTracked
        timestampSeconds = frame.timestamp > 0 ? frame.timestamp : nil
        signals = tracked ? frame.shapes : [:]
        generation = signals["fitGeneration"].flatMap { UInt16(exactly: ($0 * Float(UInt16.max)).rounded()) }
        poseColumns = tracked ? (0..<4).map { frame.pose[$0] } : nil
        eyes = tracked ? Eyes(frame) : nil
        let cavity = layout ?? MouthCavity(frame: frame)
        mouth = tracked ? Mouth(frame, rim: cavity.rim) : nil
        nose = tracked ? Nose(frame) : nil
        tongue = tracked ? Tongue(frame, openingMM: mouth?.meshOpeningMM) : nil
        tracking = tracked ? Tracking(frame) : nil
        geometry = tracked && includeMesh ? Geometry(frame, cavity: cavity) : nil
    }

    struct Eyes: Encodable, Sendable {
        struct Eye: Encodable, Sendable {
            let centerMM, gazeUnit: SIMD3<Float>?
            let blink: Float?

            init(_ f: FaceFrame, left: Bool) {
                let eye = EyePose(f, left: left)
                centerMM = eye.map { $0.center * 1000 }
                gazeUnit = eye?.direction
                blink = f.signal(left ? "eyeBlinkLeft" : "eyeBlinkRight")
            }
        }
        let left, right: Eye
        init(_ f: FaceFrame) {
            left = Eye(f, left: true)
            right = Eye(f, left: false)
        }
    }

    struct Mouth: Encodable, Sendable {
        let jawOpen, smileLeft, smileRight: Float?
        let upperInnerLipMM, lowerInnerLipMM: SIMD3<Float>?
        let leftInnerCornerMM, rightInnerCornerMM: SIMD3<Float>?
        let meshOpeningMM, meshWidthMM, imageSpanFraction: Float?

        init(_ f: FaceFrame, rim: [Int]) {
            jawOpen = f.signal("jawOpen")
            smileLeft = f.signal("mouthSmileLeft")
            smileRight = f.signal("mouthSmileRight")
            imageSpanFraction = f.signal("visionLipSpan")
            // In ARKit face space +X points toward the person's left.
            let outline = rim.compactMap { f.vertices.indices.contains($0) ? f.vertices[$0] : nil }
            if let left = outline.max(by: { $0.x < $1.x }), let right = outline.min(by: { $0.x < $1.x }) {
                leftInnerCornerMM = left * 1000
                rightInnerCornerMM = right * 1000
                meshWidthMM = (left.x - right.x) * 1000
            } else {
                leftInnerCornerMM = nil
                rightInnerCornerMM = nil
                meshWidthMM = nil
            }
            if f.vertices.count == TongueMesh.faceCount {
                let a = f.vertices[24] * 1000, b = f.vertices[25] * 1000
                upperInnerLipMM = a.y > b.y ? a : b
                lowerInnerLipMM = a.y > b.y ? b : a
                meshOpeningMM = abs(a.y - b.y)
            } else {
                upperInnerLipMM = nil
                lowerInnerLipMM = nil
                meshOpeningMM = nil
            }
        }
    }

    struct Nose: Encodable, Sendable {
        let wrinkleLeft, wrinkleRight, imageSpanFraction: Float?
        init(_ f: FaceFrame) {
            wrinkleLeft = f.signal("noseSneerLeft")
            wrinkleRight = f.signal("noseSneerRight")
            imageSpanFraction = f.signal("visionNoseSpan")
        }
    }

    struct Tongue: Encodable, Sendable {
        enum Source: String, Encodable, Sendable { case hidden, interiorContour, exteriorContour, coefficient }
        enum TipDepth: String, Encodable, Sendable {
            case measured, noMap, rejectedMap, filtered, relative, lowQuality, unsynchronized, rejectedPoint
        }
        let source: Source
        let extensionScore: Float?
        let tipImageUV: SIMD2<Float>?
        let tipDepth: TipDepth?
        let measuredTipCameraMM: SIMD3<Float>?
        let modelAgeMS, modelScore: Float?
        let modelMatched: Bool?
        let fittedOffsetMM: SIMD2<Float>?
        let midXMM, midWidthMM: Float?
        let interiorAgeMS, interiorXMM, interiorWidthMM, interiorHeightMM, interiorYFraction: Float?
        let outlineInLipGap: [SIMD2<Float>]?
        let possibleToothEdge: Bool?
        let upperToothEdges, lowerToothEdges: [Bool]?

        init(_ f: FaceFrame, openingMM: Float?) {
            switch TongueMesh.mode(for: f) {
            case .hidden: source = .hidden
            case .interior: source = .interiorContour
            case .extended: source = f.signal("opticalTongueVisible") == 1 ? .exteriorContour : .coefficient
            }
            extensionScore = f.signal("tongueOut")
            let contour = f.signal("internalTongueVisible") == 1
            interiorAgeMS = f.signal("internalTongueAge").map { $0 * 1000 }
            interiorXMM = f.signal("internalTongueX").map { ($0 - 0.5) * 40 }
            interiorWidthMM = f.signal("internalTongueWidth").map { $0 * 40 }
            interiorYFraction = f.signal("internalTongueY")
            interiorHeightMM = f.signal("internalTongueHeight").flatMap { fraction in
                openingMM.map { $0 * fraction }
            }
            possibleToothEdge = contour && (interiorAgeMS ?? 0) == 0 ? f.signal("internalTongueToothEdge") == 1 : nil
            func edges(_ key: String) -> [Bool]? {
                guard let value = f.signal(key), let bits = UInt8(exactly: (value * 127).rounded()) else { return nil }
                return (0..<TongueMesh.profileCount).map { bits & (1 << $0) != 0 }
            }
            upperToothEdges = possibleToothEdge == true ? edges("internalTongueUpperTeeth") : nil
            lowerToothEdges = possibleToothEdge == true ? edges("internalTongueLowerTeeth") : nil
            let bounds: [SIMD2<Float>] = (0..<TongueMesh.profileCount).compactMap { i in
                guard let lo = f.signal(TongueMesh.bottomKey(i)), let hi = f.signal(TongueMesh.topKey(i)),
                      lo < hi else { return nil }
                return [lo, hi]
            }
            outlineInLipGap = contour && bounds.count == TongueMesh.profileCount ? bounds : nil
            if let u = f.signal("tipU"), let v = f.signal("tipV") {
                tipImageUV = [u,v]
            } else { tipImageUV = nil }
            if tipImageUV != nil, let x = f.signal("tipCameraX"), let y = f.signal("tipCameraY"),
               let z = f.signal("tipCameraZ"), z > 0 {
                measuredTipCameraMM = SIMD3(2*x-1, 2*y-1, -z) * 1000
            } else { measuredTipCameraMM = nil }
            // Report why a confirmed image tip may lack a metric depth.
            // A valid surface elsewhere on the face is insufficient.
            if tipImageUV == nil { tipDepth = nil }
            else if measuredTipCameraMM != nil { tipDepth = .measured }
            else if f.signal("depthAvailable") != 1 { tipDepth = .noMap }
            else if f.signal("depthFiltered") == 1 { tipDepth = .filtered }
            else if f.signal("depthRelative") == 1 { tipDepth = .relative }
            else if f.signal("depthLowQuality") == 1 { tipDepth = .lowQuality }
            else if f.signal("depthHeld") == 1 || f.signal("depthFresh") != 1 || (f.signal("depthSupport") ?? 0) <= 0 {
                tipDepth = .rejectedMap
            } else if (f.signal("depthSkew") ?? 1) > 0.005 { tipDepth = .unsynchronized }
            else { tipDepth = .rejectedPoint }
            modelAgeMS = f.signal("tipInferenceAge").map { $0 * 1000 }
            modelScore = f.signal("tipModelScore")
            modelMatched = f.signal("tipInference") == 1 ? f.signal("tipModelMatch") == 1 : nil
            if source == .exteriorContour, let x = f.signal("tongueTipX"), let y = f.signal("tongueTipY") {
                fittedOffsetMM = (SIMD2(x,y) - 0.5) * 100
            } else { fittedOffsetMM = nil }
            midXMM = f.signal("tongueMidX").map { ($0 - 0.5) * 100 }
            midWidthMM = f.signal("tongueMidWidth").map { $0 * 60 }
        }
    }

    struct Tracking: Encodable, Sendable {
        enum Depth: String, Encodable, Sendable { case unavailable, rejected, fresh, held }
        let depth: Depth
        let depthAgeMS, depthSkewMS, depthBiasMagnitudeMM, depthSpreadMM: Float?
        let imageSupport, depthSupport, visionAgeMS, lipSupport, noseSupport, eyeSupport, browSupport: Float?
        let motionBeforeMM, motionAfterMM: Float?

        init(_ f: FaceFrame) {
            imageSupport = f.signal("opticalSupport")
            depthSupport = f.signal("depthSupport")
            if f.signal("depthHeld") == 1 { depth = .held }
            else if f.signal("depthFresh") == 1 && (depthSupport ?? 0) > 0 { depth = .fresh }
            else { depth = f.signal("depthAvailable") == 1 ? .rejected : .unavailable }
            depthAgeMS = f.signal("depthAge").map { $0 * 1000 }
            depthSkewMS = f.signal("depthSkew").map { $0 * 1000 }
            depthBiasMagnitudeMM = f.signal("depthBias").map { $0 * 1000 }
            depthSpreadMM = f.signal("depthSpread").map { $0 * 1000 }
            visionAgeMS = f.signal("visionAge").map { $0 * 1000 }
            lipSupport = f.signal("visionLipSupport")
            noseSupport = f.signal("visionNoseSupport")
            eyeSupport = f.signal("visionEyeSupport")
            browSupport = f.signal("visionBrowSupport")
            motionBeforeMM = f.signal("motionBefore").map { $0 * 1000 }
            motionAfterMM = f.signal("motionAfter").map { $0 * 1000 }
        }
    }

    struct Geometry: Encodable, Sendable {
        struct Surface: Encodable, Sendable {
            let verticesMeters: [SIMD3<Float>]
            let triangleIndices: [UInt16]
        }
        let face: Surface
        let tongue, eyes, modeledCavity: Surface?

        init(_ f: FaceFrame, cavity: MouthCavity) {
            face = Surface(verticesMeters: f.vertices, triangleIndices: f.indices)
            let t = TongueMesh.points(for: f)
            tongue = t.isEmpty ? nil : Surface(verticesMeters: t, triangleIndices: TongueMesh.triangles)
            let lids = EyeMesh(frame: f)
            let e = lids.vertices(for: f)
            eyes = e.isEmpty ? nil : Surface(verticesMeters: e.map(\.point), triangleIndices: lids.triangles)
            let backing = cavity.vertices(for: f)
            modeledCavity = backing.isEmpty ? nil : Surface(verticesMeters: backing, triangleIndices: cavity.triangles)
        }
    }
}
