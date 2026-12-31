#if os(iOS) || SWIFT_PACKAGE
import CoreVideo
import ImageIO
import Synchronization
import Vision
import simd

/// Owned by the capture queue. Only the Vision request runs asynchronously.
/// A single read-only pixel buffer may be in flight. No ARFrame crosses queues.
final class FaceLandmarks {
    private final class Mailbox: Sendable {
        let latest = Mutex<Detection?>(nil)
    }
    private static let queue = DispatchQueue(label: "LipSync.landmarks", qos: .userInitiated)
    private static let slot = DispatchSemaphore(value: 1)
    private var mailbox = Mailbox()
    private var lastRequest = -Double.infinity
    private var tracker = Tracker()
    private var rim = Set<Int>()
    private var lids = Set<Int>()
    private var usedLens = false

    func reset() {
        mailbox = Mailbox() // Any outstanding request belongs to the previous face.
        lastRequest = -.infinity
        tracker = Tracker()
        rim.removeAll()
        lids.removeAll()
    }

    func refine(_ rgb: OpticalFit.Motion, vertices: [SIMD3<Float>], indices: [UInt16],
                visibility: [Float], time: Double, image: CVPixelBuffer,
                transform: simd_float4x4, projection: SensorProjection,
                shapes: inout [String: Float]) -> OpticalFit.Motion {
        shapes["visionDetected"] = nil
        shapes["visionResult"] = nil
        if usedLens != projection.hasLens {
            reset()
            usedLens = projection.hasLens
        }
        guard vertices.count == TongueMesh.faceCount, visibility.count == vertices.count,
              time.isFinite, time > lastRequest else { return rgb }
        let p = simd_inverse(transform).columns.3
        let direction = normalize(SIMD3(p.x, p.y, p.z))
        // The inner rim can face inward on a closed or slightly open mouth.
        // Its visibility must never gate observations on the outer lip.
        guard direction.z > 0.84 else {
            if lastRequest.isFinite { reset() }
            return rgb
        }
        if rim.isEmpty {
            let loops = FaceRims(indices: indices).loops
            rim = Set(loops.first { $0.contains(24) || $0.contains(25) } ?? [24, 25])
            for loop in loops where loop.count < 100 && !rim.contains(loop[0]) {
                guard loop.allSatisfy({ $0 < vertices.count }) else { continue }
                let center = loop.reduce(SIMD3<Float>.zero) { $0 + vertices[$1] } / Float(loop.count)
                if (0.012...0.060).contains(abs(center.x)), center.y > max(vertices[24].y, vertices[25].y) + 0.020 {
                    lids.formUnion(loop)
                }
            }
        }
        let visibility = Self.openEyes(visibility, vertices: vertices, lids: lids, shapes: shapes)
        if let result = mailbox.latest.withLock({ value in
            defer { value = nil }
            return value
        }), time - result.frame.time < 0.12 {
            shapes["visionResult"] = 1
            if result.landmarks.contains(where: { $0.region.feature == .lips }) { shapes["visionDetected"] = 1 }
            tracker.observe(result)
        }
        if time - lastRequest >= 1.0 / 15 - 0.0005, Self.slot.wait(timeout: .now()) == .success {
            lastRequest = time
            let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
            if let sensor = projection.resized(width: width, height: height),
               let frame = Frame(vertices, rim: rim, lids: lids, visibility: visibility, time: time, direction: direction,
                                 transform: transform, projection: sensor, size: SIMD2(Float(width), Float(height))) {
                let job = Job(image: image, frame: frame)
                Self.queue.async { [mailbox] in
                    defer { Self.slot.signal() }
                    let detection = autoreleasepool { job.detect() }
                    mailbox.latest.withLock { $0 = detection }
                }
            } else {
                Self.slot.signal()
            }
        }
        return tracker.fuse(rgb, vertices: vertices, visibility: visibility, direction: direction,
                            time: time, shapes: &shapes)
    }

    /// During a blink Vision can still return an inferred oval. ARKit's eye
    /// transforms identify the closed side in face coordinates regardless of
    /// device rotation or display mirroring. Keep the other eye and both brows.
    static func openEyes(_ visibility: [Float], vertices: [SIMD3<Float>], lids: Set<Int>,
                         shapes: [String: Float]) -> [Float] {
        let left = (shapes["eyeBlink_L"] ?? shapes["eyeBlinkLeft"] ?? 0) > 0.75
        let right = (shapes["eyeBlink_R"] ?? shapes["eyeBlinkRight"] ?? 0) > 0.75
        guard left || right else { return visibility }
        var output = visibility
        let lx = (shapes["eyeLX"] ?? 0.5) - 0.5, rx = (shapes["eyeRX"] ?? 0.5) - 0.5
        for i in lids where vertices.indices.contains(i) && output.indices.contains(i) {
            let x = vertices[i].x
            if (left && right) || (left && lx*x > 0) || (right && rx*x > 0) { output[i] = 0 }
        }
        return output
    }

    enum Feature: Int, CaseIterable {
        case lips, eyes, brows, nose
        var support: String {
            switch self {
            case .lips: "visionLipSupport"
            case .eyes: "visionEyeSupport"
            case .brows: "visionBrowSupport"
            case .nose: "visionNoseSupport"
            }
        }
    }

    /// Left and right ordinals are distinct, even when one contour drops out.
    /// Projected position identifies the physical side before mirroring.
    enum Region: Int {
        case innerLips, outerLips, leftEye, rightEye, leftBrow, rightBrow, nose
        var feature: Feature {
            switch self {
            case .innerLips, .outerLips: .lips
            case .leftEye, .rightEye: .eyes
            case .leftBrow, .rightBrow: .brows
            case .nose: .nose
            }
        }
    }

    /// The four transforms between top-left sensor pixels and Vision's upright
    /// lower-left unit square are self-inverse. Never use display mirroring.
    struct View {
        let size: SIMD2<Float>
        let orientation: CGImagePropertyOrientation

        init(size: SIMD2<Float>, up: SIMD2<Float>) {
            self.size = size
            if abs(up.x) > abs(up.y) {
                orientation = up.x > 0 ? .left : .right
            } else {
                orientation = up.y > 0 ? .down : .up
            }
        }

        private func orient(_ p: SIMD2<Float>) -> SIMD2<Float> {
            switch orientation {
            case .left: [p.y, p.x]
            case .right: [1 - p.y, 1 - p.x]
            case .down: [1 - p.x, p.y]
            default: [p.x, 1 - p.y]
            }
        }
        func upright(_ pixel: SIMD2<Float>) -> SIMD2<Float> { orient((pixel + 0.5) / size) }
        func native(_ point: CGPoint, in box: CGRect) -> SIMD2<Float> {
            let unit = SIMD2(Float(box.minX + point.x * box.width), Float(box.minY + point.y * box.height))
            return orient(unit) * size - 0.5
        }
    }

    struct Candidate {
        let index: Int
        let feature: Feature
        let inner: Bool
        let point: SIMD3<Float>
        let pixel: SIMD2<Float>
        let metersPerPixel: simd_float2x2
    }

    /// Both the Vision face box and the local Jacobians use the exact sensor
    /// pose and lens of the frame that will be processed in the background.
    struct Frame {
        let time: Double
        let direction: SIMD3<Float>
        let view: View
        let box: CGRect
        let horizontal: SIMD2<Float>
        let candidates: [Candidate]

        init?(_ vertices: [SIMD3<Float>], rim: Set<Int>, lids: Set<Int> = [], visibility: [Float], time: Double,
              direction: SIMD3<Float>, transform: simd_float4x4, projection: SensorProjection,
              size: SIMD2<Float>) {
            func project(_ p: SIMD3<Float>) -> SIMD2<Float>? { projection.project(transform * SIMD4(p, 1)) }
            guard vertices.count > 25, visibility.count == vertices.count, lids.allSatisfy(vertices.indices.contains),
                  let origin = project(.zero), let top = project([0, 0.02, 0]),
                  let right = project([0.02, 0, 0]), distance(origin, right) > 1 else { return nil }
            let view = View(size: size, up: top - origin)
            let center = (vertices[24] + vertices[25]) * 0.5
            let gap = abs(vertices[24].y - vertices[25].y)
            let upper = center.y + gap * 0.5
            let eyeLine = lids.isEmpty ? upper + 0.055 :
                lids.reduce(Float(0)) { $0 + vertices[$1].y } / Float(lids.count)
            func region(_ i: Int, _ p: SIMD3<Float>) -> Feature? {
                if lids.contains(i) { return .eyes }
                if rim.contains(i) { return gap > 0.002 ? .lips : nil }
                if abs(p.x - center.x) < 0.037, abs(p.y - center.y) < gap * 0.5 + 0.014,
                   abs(p.z - center.z) < 0.022 { return .lips }
                if abs(p.x) < 0.029, p.y > upper + 0.010, p.y < eyeLine + 0.008 { return .nose }
                if !lids.isEmpty, p.y > eyeLine + 0.003, p.y < eyeLine + 0.045,
                   (0.008...0.065).contains(abs(p.x)) { return .brows }
                return nil
            }
            var low = SIMD2<Float>(repeating: 1), high = SIMD2<Float>.zero
            var samples = [Candidate]()
            for (i, point) in vertices.enumerated() {
                guard let pixel = project(point) else { continue }
                let unit = view.upright(pixel)
                low = min(low, unit)
                high = max(high, unit)
                guard visibility[i] > 0.25, let feature = region(i, point),
                      let x = project(point + SIMD3(0.001, 0, 0)),
                      let y = project(point + SIMD3(0, 0.001, 0)) else { continue }
                let jacobian = simd_float2x2(x - pixel, y - pixel)
                guard abs(simd_determinant(jacobian)) > 0.8 else { continue }
                samples.append(Candidate(index: i, feature: feature, inner: rim.contains(i), point: point, pixel: pixel,
                                         metersPerPixel: simd_inverse(jacobian) * 0.001))
            }
            guard samples.count >= 4, all((high - low) * min(size.x, size.y) .> 90) else { return nil }
            self.time = time
            self.direction = direction
            self.horizontal = normalize(right - origin) / max(size.x, size.y)
            self.view = view
            self.box = CGRect(x: CGFloat(low.x), y: CGFloat(low.y),
                              width: CGFloat(high.x - low.x), height: CGFloat(high.y - low.y))
            self.candidates = samples
        }
    }

    struct Landmark {
        let ordinal: Int
        let region: Region
        let pixel: SIMD2<Float>
        let confidence: Float
        var key: Int { region.rawValue * 128 + ordinal }
    }

    struct Detection {
        let frame: Frame
        let landmarks: [Landmark]
    }

    // Vision's per-point precision and its 0...1 confidence have different
    // scales. Use the latter for weights and gate individual points with
    // the calibrated reprojection error and agreement with optical tracking.
    static func confidence(face: Float, landmarks: Float) -> Float {
        guard (0.5...1).contains(face), (0.5...1).contains(landmarks) else { return 0 }
        return face * landmarks
    }

    /// The immutable camera buffer is retained through perform(), never mutated
    /// or shared with a second request. Vision objects stay on this worker.
    private struct Job: @unchecked Sendable {
        let image: CVPixelBuffer
        let frame: Frame

        func detect() -> Detection {
            let request = VNDetectFaceLandmarksRequest()
            request.revision = VNDetectFaceLandmarksRequestRevision3
            request.constellation = .constellation76Points
            // Let Vision estimate the face box and roll using the camera.
            // Match to the projected ARKit face before using any landmark.
            let handler = VNImageRequestHandler(cvPixelBuffer: image, orientation: frame.view.orientation)
            guard (try? handler.perform([request])) != nil,
                  let observation = request.results?.max(by: {
                      Self.overlap($0.boundingBox, frame.box) < Self.overlap($1.boundingBox, frame.box)
                  }), Self.overlap(observation.boundingBox, frame.box) > 0.4,
                  let face = observation.landmarks else {
                return Detection(frame: frame, landmarks: [])
            }
            let score = FaceLandmarks.confidence(face: observation.confidence, landmarks: face.confidence)
            guard score > 0 else { return Detection(frame: frame, landmarks: []) }
            var landmarks = [Landmark]()
            let regions: [(Region, VNFaceLandmarkRegion2D?)] = [
                (.innerLips, face.innerLips), (.outerLips, face.outerLips), (.nose, face.nose),
                (.leftEye, face.leftEye), (.rightEye, face.rightEye),
                (.leftBrow, face.leftEyebrow), (.rightBrow, face.rightEyebrow)
            ]
            for (region, contour) in regions {
                guard let contour else { continue }
                for (j, point) in contour.normalizedPoints.enumerated() {
                    let pixel = frame.view.native(point, in: observation.boundingBox)
                    landmarks.append(Landmark(ordinal: j, region: region, pixel: pixel, confidence: score))
                }
            }
            return Detection(frame: frame, landmarks: landmarks)
        }

        private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
            let intersection = a.intersection(b)
            guard !intersection.isEmpty else { return 0 }
            let area = intersection.width * intersection.height
            return area / (a.width * a.height + b.width * b.height - area)
        }
    }

    /// Associate each ordinal with one mesh vertex on the same contour.
    /// Compare changes in their offset, so an individual's natural difference
    /// from ARKit's generic mesh never becomes a permanent correction.
    struct Tracker {
        private struct Anchor {
            let index: Int
            let offset: SIMD2<Float>
        }
        private struct Match {
            let key: Int
            let candidate: Candidate
            let delta: SIMD2<Float>
            let weight: Float
        }
        private var anchors = [Int: Anchor]()
        private var matches = [Match]()
        private var direction = SIMD3<Float>.zero
        private var referenceDirection = SIMD3<Float>.zero
        private var time = -Double.infinity
        private var total = SIMD4<Int>.zero
        private var spans = [Span]()

        /// An outline width in the roll-corrected sensor image, as a fraction
        /// of the long edge. Both observed endpoints must survive association.
        private struct Span {
            let first, last: Int
            let value: Float
            let name: String

            init?(_ result: Detection, region: Region) {
                let axis = result.frame.horizontal
                let points = result.landmarks.filter { $0.region == region }
                func before(_ a: Landmark, _ b: Landmark) -> Bool { dot(a.pixel, axis) < dot(b.pixel, axis) }
                guard result.frame.direction.z > 0.95, points.count >= 4,
                      let lo = points.min(by: before), let hi = points.max(by: before) else { return nil }
                value = dot(hi.pixel - lo.pixel, axis)
                guard value > 0, value <= 1 else { return nil }
                first = lo.key
                last = hi.key
                name = region == .nose ? "visionNoseSpan" : "visionLipSpan"
            }
        }

        mutating func observe(_ result: Detection) {
            let frame = result.frame
            if frame.time <= time || frame.time - time > 0.24 || distance(referenceDirection, frame.direction) > 0.16 {
                anchors.removeAll()
                referenceDirection = frame.direction
            }
            time = frame.time
            direction = frame.direction
            total = .zero
            spans = [Region.outerLips, .nose].compactMap { Span(result, region: $0) }
            matches.removeAll(keepingCapacity: true)
            var next = [Int: Anchor]()
            var used = Set<Int>()
            // Resolve existing anchors first. An ordinal returning after a
            // blink cannot steal a still-visible neighbor's vertex.
            let tracked = result.landmarks.filter { anchors[$0.key] != nil }
            let untracked = result.landmarks.filter { anchors[$0.key] == nil }
            for mark in tracked + untracked {
                guard mark.confidence > 0.2, mark.confidence <= 1,
                      all(mark.pixel .>= 0), all(mark.pixel .< frame.view.size - 1) else { continue }
                let key = mark.key, feature = mark.region.feature
                total[feature.rawValue] += 1
                let prior = anchors[key]
                var best: Candidate?
                var offset = SIMD2<Float>.zero
                var radius: Float = prior == nil ? 0.004 : 0.007
                for c in frame.candidates where c.feature == feature && c.inner == (mark.region == .innerLips) {
                    if let prior, prior.index != c.index { continue }
                    guard !used.contains(c.index) else { continue }
                    let d = c.metersPerPixel * (mark.pixel - c.pixel)
                    if length(d) < radius { radius = length(d); offset = d; best = c }
                }
                guard let best else { continue }
                let reference = prior ?? Anchor(index: best.index, offset: offset)
                let delta = offset - reference.offset
                guard length(delta) < 0.004 else { continue }
                used.insert(best.index)
                next[key] = reference
                guard prior != nil else { continue }
                let maximum: Float = feature == .lips ? 0.55 : 0.4
                let confidence = maximum * mark.confidence * min(1, (0.004 - length(delta)) / 0.002)
                matches.append(Match(key: key, candidate: best, delta: delta, weight: confidence))
            }
            anchors = next
        }

        mutating func fuse(_ rgb: OpticalFit.Motion, vertices: [SIMD3<Float>], visibility: [Float],
                           direction: SIMD3<Float>, time: Double, shapes: inout [String: Float]) -> OpticalFit.Motion {
            let age = time - self.time
            for feature in Feature.allCases { shapes[feature.support] = nil }
            shapes["visionAge"] = nil
            shapes["visionNoseSpan"] = nil
            shapes["visionLipSpan"] = nil
            defer { spans.removeAll(keepingCapacity: true) }
            guard (0..<0.12).contains(age), !matches.isEmpty, distance(self.direction, direction) < 0.08,
                  vertices.count > 25, visibility.count == vertices.count,
                  rgb.weights.isEmpty || (rgb.weights.count == vertices.count &&
                    rgb.offsets.count == vertices.count && rgb.normals.count == vertices.count) else {
                matches.removeAll(keepingCapacity: true)
                return rgb
            }
            matches.removeAll { match in
                let i = match.candidate.index
                return !vertices.indices.contains(i) || !(0.25...1).contains(visibility[i]) ||
                       (match.candidate.inner && abs(vertices[24].y - vertices[25].y) <= 0.002) ||
                       !(distance(vertices[i], match.candidate.point) < 0.001)
            }
            var output = rgb
            let fade = min(1, Float((0.12 - age) / 0.045))
            var used = SIMD4<Int>.zero
            var endpoints = [Int: Float]()
            for match in matches {
                let i = match.candidate.index
                // During speech ARKit may already have caught up to a result
                // before Vision finishes. Drop it instead of replaying it.
                let movement = distance(vertices[i], match.candidate.point)
                var confidence = match.weight * visibility[i] * fade * min(1, (0.001 - movement) / 0.0007)
                if output.weights.isEmpty {
                    output.weights = .init(repeating: 0, count: vertices.count)
                    output.offsets = .init(repeating: .zero, count: vertices.count)
                    output.normals = output.offsets
                }
                let optical = output.weights[i]
                var delta = match.delta / max(1, length(match.delta) / 0.002)
                if optical > 0 {
                    let normal = output.normals[i]
                    let observed = normal == .zero ? delta : normal * dot(normal, delta)
                    // Combine two estimates of the same residual, never add them.
                    let old = output.offsets[i]
                    let disagreement = distance(old, observed)
                    guard disagreement < 0.0015 else { continue }
                    confidence *= min(1, (0.0015 - disagreement) / 0.001)
                    // An optical edge cannot veto independently measured
                    // movement along its tangent. Apply Vision's confidence
                    // on that axis even when the optical edge is stronger.
                    let tangent = delta - observed
                    delta = old + (observed - old) * (confidence / (confidence + optical))
                    delta += tangent * (confidence / max(confidence, optical))
                    output.normals[i] = .zero
                }
                output.offsets[i] = delta
                output.weights[i] = max(optical, confidence)
                used[match.candidate.feature.rawValue] += 1
                if !spans.isEmpty { endpoints[match.key] = match.candidate.point.x }
            }
            for feature in Feature.allCases where used[feature.rawValue] > 0 {
                shapes[feature.support] = Float(used[feature.rawValue]) / Float(total[feature.rawValue])
                shapes["visionAge"] = Float(age)
            }
            for span in spans {
                if let lo = endpoints[span.first], let hi = endpoints[span.last], lo < 0, hi > 0 {
                    shapes[span.name] = span.value
                }
            }
            return output
        }
    }
}
#endif
