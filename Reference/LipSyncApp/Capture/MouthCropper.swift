import AVFoundation
import Vision

/// Vision pixel coordinates (bottom-left origin) in the upright, unmirrored buffer.
/// No camera images are passed to the UI for drawing or retained by this value.
struct MouthContour: Sendable {
    let visionPoints: [CGPoint]
    let imageSize: CGSize
}

/// Queue-confined. Vision's normalized points are bottom-left relative to the
/// face. CameraEngine supplies upright, unmirrored full-range NV12 video.
struct MouthCropper {
    struct WideFrame: Sendable {
        let pixels: Data
        let landmarks: Landmarks

        struct Landmarks: Codable, Sendable {
            // Pixel coordinates measured from the top left of the original image.
            let center, leftEye, rightEye: CGPoint
            let nose: CGPoint?
            let lips: [CGPoint]
            let size: CGSize
            let dx, dy: CGFloat
            // Absent from older Practice recordings or when Vision lacks
            // allPoints. Eye corners follow image order from left to right.
            var eyeCorners: [CGPoint]?
            var faceMean: CGPoint?
        }
    }

    private var previous: Alignment?
    private let request = VNDetectFaceLandmarksRequest()

    // Keep following the original face for a recording. Selecting the largest
    // box independently on every frame can alternate between two people.
    static func faceIndex(_ boxes: [CGRect], following prior: CGRect?) -> Int? {
        guard let prior else {
            return boxes.indices.max { boxes[$0].width < boxes[$1].width }
        }
        var best: Int?
        var highest: CGFloat = 0
        for (index, box) in boxes.enumerated() {
            // A sliver of overlap between neighboring faces is insufficient.
            guard box.contains(CGPoint(x: prior.midX, y: prior.midY)) ||
                    prior.contains(CGPoint(x: box.midX, y: box.midY)) else { continue }
            let overlap = box.intersection(prior)
            let shared = overlap.width * overlap.height
            let score = shared / (box.width * box.height + prior.width * prior.height - shared)
            if score > highest { best = index; highest = score }
        }
        return best
    }

    private struct Alignment {
        let faceIndex: Int
        let faceBounds: CGRect
        let center: CGPoint
        let contour: MouthContour
        let leftEye, rightEye: CGPoint
        let nose: CGPoint?
        let x: CGFloat
        let y: CGFloat

        init?(face: VNFaceObservation, index: Int, width: Int, height: Int) {
            faceIndex = index
            let size = CGSize(width: width, height: height)
            func centerOf(_ points: [CGPoint]) -> CGPoint {
                let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
                return CGPoint(x: sum.x / CGFloat(points.count), y: size.height - sum.y / CGFloat(points.count))
            }
            guard let landmarks = face.landmarks,
                  let mouth = landmarks.outerLips?.pointsInImage(imageSize: size), !mouth.isEmpty,
                  let first = landmarks.leftEye?.pointsInImage(imageSize: size), !first.isEmpty,
                  let second = landmarks.rightEye?.pointsInImage(imageSize: size), !second.isEmpty else { return nil }
            var left = centerOf(first), right = centerOf(second)
            if left.x > right.x { swap(&left, &right) }
            guard right.x - left.x >= 32 else { return nil }

            // Auto-AVSR's 20words_mean_face reference has ~54.3 px between
            // eye centers. Use the eye vector for scale and in-plane rotation
            // to avoid changing the crop's size as the lips open and close.
            faceBounds = face.boundingBox
            leftEye = left
            rightEye = right
            if let points = landmarks.nose?.pointsInImage(imageSize: size), !points.isEmpty {
                nose = centerOf(points)
            } else { nose = nil }
            center = centerOf(mouth)
            contour = MouthContour(visionPoints: mouth, imageSize: size)
            x = (right.x - left.x) / 54.3
            y = (right.y - left.y) / 54.3
        }
    }

    private func locate(_ image: CVPixelBuffer) -> Alignment? {
        let width = CVPixelBufferGetWidthOfPlane(image, 0)
        let height = CVPixelBufferGetHeightOfPlane(image, 0)
        let handler = VNImageRequestHandler(cvPixelBuffer: image, orientation: .up)
        guard (try? handler.perform([request])) != nil,
              let faces = request.results,
              let index = Self.faceIndex(faces.map(\.boundingBox), following: previous?.faceBounds)
        else { return nil }
        return Alignment(face: faces[index], index: index, width: width, height: height)
    }

    // Idle preview skips resampling entirely. While holding, crop() below
    // emits landmarks from its own Vision request, never a second pass.
    func contour(_ image: CVPixelBuffer) -> MouthContour? {
        guard let location = locate(image) else { return nil }
        let radius = 43.5 * (abs(location.x) + abs(location.y))
        let frame = CGRect(origin: .zero, size: location.contour.imageSize)
        return frame.insetBy(dx: radius + 1, dy: radius + 1).contains(location.center) ? location.contour : nil
    }

    mutating func crop(_ image: CVPixelBuffer, wide: ((WideFrame) -> Void)? = nil,
                       smoothing: ((Patch) -> Void)? = nil, preview: ((MouthContour?) -> Void)?) -> Data? {
        var contour: MouthContour?
        defer { preview?(contour) }
        guard let current = locate(image) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(image, 0)
        let height = CVPixelBufferGetHeightOfPlane(image, 0)
        let prior = previous ?? current
        let dx = (current.x + prior.x) / 2
        let dy = (current.y + prior.y) / 2
        let center = current.center
        let side = wide == nil ? 88 : 128
        // Only the central 88 pixels are required for recognition. The outer
        // practice margin may run off the sensor when the user is close.
        let radius = 43.5 * (abs(dx) + abs(dy))
        guard center.x >= radius, center.y >= radius,
              center.x + radius < CGFloat(width - 1), center.y + radius < CGFloat(height - 1),
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let plane = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return nil }
        // Failed crops must not shift the next crop or select a new face.
        previous = current
        contour = current.contour
        let luma = plane.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let pixels = Self.sample(luma, width: width, height: height, stride: stride,
                                 center: center, dx: dx, dy: dy, side: side)
        let geometry: Geometry?
        if (smoothing != nil || wide != nil), let marks = request.results?[current.faceIndex].landmarks {
            geometry = Geometry(marks, contour: current.contour)
        } else { geometry = nil }
        if let smoothing, let geometry,
           let patch = Patch(luma, width: width, height: height, stride: stride, geometry: geometry) {
            smoothing(patch)
        }
        guard let wide else { return pixels }
        let lips = current.contour.visionPoints.map { CGPoint(x: $0.x, y: CGFloat(height) - $0.y) }
        wide(WideFrame(pixels: pixels, landmarks: .init(center: center, leftEye: current.leftEye,
            rightEye: current.rightEye, nose: current.nose, lips: lips,
            size: current.contour.imageSize, dx: dx, dy: dy,
            eyeCorners: geometry.map { Array($0.stable.prefix(4)) }, faceMean: geometry?.face)))
        return Self.centerCrop(pixels)
    }

    // Replicate the last available pixel only outside the camera bounds.
    static func sample(_ luma: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int,
                       center: CGPoint, dx: CGFloat, dy: CGFloat, side: Int, offset: CGPoint = .zero) -> Data {
        precondition(width >= 2 && height >= 2 && stride >= width)
        let half = CGFloat(side - 1) / 2
        var pixels = Data(count: side * side)
        pixels.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            for row in 0..<side {
                let v = CGFloat(row) - half
                for column in 0..<side {
                    let u = CGFloat(column) - half
                    let x = min(max(center.x + dx * u - dy * v - offset.x, 0), CGFloat(width - 1))
                    let y = min(max(center.y + dy * u + dx * v - offset.y, 0), CGFloat(height - 1))
                    let ix = min(Int(x), width - 2), iy = min(Int(y), height - 2)
                    let a = x - CGFloat(ix), b = y - CGFloat(iy)
                    let p = luma + (iy * stride + ix)
                    let top = CGFloat(p[0]) * (1 - a) + CGFloat(p[1]) * a
                    let bottom = CGFloat(p[stride]) * (1 - a) + CGFloat(p[stride + 1]) * a
                    destination[row * side + column] = UInt8((top * (1 - b) + bottom * b).rounded())
                }
            }
        }
        return pixels
    }

    static func centerCrop(_ wide: Data) -> Data {
        precondition(wide.count == 128 * 128)
        var result = Data(capacity: 88 * 88)
        for row in 20..<108 {
            let start = wide.startIndex + row * 128 + 20
            result.append(wide[start..<(start + 88)])
        }
        return result
    }
}

extension MouthCropper {
    /// Optional geometry from the same Vision result as a successful native
    /// crop. Only the six corners and two centroids survive the camera callback.
    struct Geometry {
        // Eye and mouth corners 36, 39, 42, 45, 48, 54 in Auto-AVSR's
        // 20words_mean_face.npy. See scripts/crop_replication.swift.
        static let reference = [
            CGPoint(x: 92.522, y: 94.369), CGPoint(x: 112.772, y: 94.944), CGPoint(x: 145.525, y: 94.535),
            CGPoint(x: 166.677, y: 93.566), CGPoint(x: 107.168, y: 157.196), CGPoint(x: 152.193, y: 156.987)]
        let stable: [CGPoint]
        let lips, face: CGPoint

        private static func mean(_ points: [CGPoint]) -> CGPoint {
            let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
            return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
        }

        init(stable: [CGPoint], lips: CGPoint, face: CGPoint) {
            precondition(stable.count == 6)
            self.stable = stable
            self.lips = lips
            self.face = face
        }

        init?(_ marks: VNFaceLandmarks2D, contour: MouthContour) {
            let size = contour.imageSize
            func upright(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: size.height - p.y) }
            func corners(_ points: [CGPoint]) -> [CGPoint] {
                [points.min { $0.x < $1.x }!, points.max { $0.x < $1.x }!]
            }
            guard let a = marks.leftEye?.pointsInImage(imageSize: size), !a.isEmpty,
                  let b = marks.rightEye?.pointsInImage(imageSize: size), !b.isEmpty,
                  let all = marks.allPoints?.pointsInImage(imageSize: size), !all.isEmpty else { return nil }
            let eyes = [a.map(upright), b.map(upright)].sorted { Self.mean($0).x < Self.mean($1).x }
            let mouth = contour.visionPoints.map(upright)
            self.init(stable: corners(eyes[0]) + corners(eyes[1]) + corners(mouth),
                      lips: Self.mean(mouth), face: Self.mean(all.map(upright)))
        }

        /// Smooth face-relative landmarks but preserve the current head position.
        func fit(_ window: ArraySlice<Geometry>) -> (center: CGPoint, dx: CGFloat, dy: CGFloat) {
            let average = Self.mean(window.map(\.face))
            let dx = face.x - average.x, dy = face.y - average.y
            func restore(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + dx, y: p.y + dy) }
            let targets = (0..<6).map { k in restore(Self.mean(window.map { $0.stable[k] })) }
            let center = restore(Self.mean(window.map(\.lips)))
            let reference = Self.mean(Self.reference), target = Self.mean(targets)
            var dot: CGFloat = 0, cross: CGFloat = 0, norm: CGFloat = 0
            for (r, t) in zip(Self.reference, targets) {
                let u = r.x - reference.x, v = r.y - reference.y, x = t.x - target.x, y = t.y - target.y
                dot += u * x + v * y
                cross += u * y - v * x
                norm += u * u + v * v
            }
            return (center, dot / norm, cross / norm)
        }
    }

    /// A bounded, transient lower-face patch at sensor resolution. No retained
    /// CVPixelBuffer, full frame or disk backing. Large faces use native crops
    /// if the fitted square would exceed the retained patch.
    struct Patch {
        let geometry: Geometry
        private let bytes: Data
        private let offset: CGPoint
        private let width, height: Int

        init?(_ luma: UnsafePointer<UInt8>, width w: Int, height h: Int, stride: Int, geometry g: Geometry) {
            let eye = g.stable[0], other = g.stable[3]
            let distance = hypot(other.x - eye.x, other.y - eye.y)
            guard distance.isFinite, distance > 0, g.lips.x >= 0, g.lips.x < CGFloat(w),
                  g.lips.y >= 0, g.lips.y < CGFloat(h), eye.y >= 0, eye.y < CGFloat(h),
                  other.y >= 0, other.y < CGFloat(h) else { return nil }
            let radius = Int(min(256, 1.5 * distance))
            let left = max(0, Int(g.lips.x) - radius), right = min(w, Int(g.lips.x) + radius)
            let top = max(0, Int(g.lips.y) - radius, Int(min(eye.y, other.y)))
            let bottom = min(h, Int(g.lips.y) + radius)
            let columns = right - left, rows = bottom - top
            guard columns >= 2, rows >= 2, stride >= w else { return nil }
            var data = Data(count: rows * columns)
            data.withUnsafeMutableBytes { (dest: UnsafeMutableRawBufferPointer) in
                for row in 0..<rows {
                    let source = luma + (top + row) * stride + left
                    dest.baseAddress!.advanced(by: row * columns).copyMemory(from: source, byteCount: columns)
                }
            }
            geometry = g
            bytes = data
            offset = CGPoint(x: left, y: top)
            width = columns
            height = rows
        }

        func render(_ window: ArraySlice<Geometry>) -> Data? {
            let (center, a, b) = geometry.fit(window)
            let radius = 43.5 * (abs(a) + abs(b))
            guard center.x - radius >= offset.x, center.y - radius >= offset.y,
                  center.x + radius <= offset.x + CGFloat(width - 1),
                  center.y + radius <= offset.y + CGFloat(height - 1) else { return nil }
            return bytes.withUnsafeBytes { raw in
                MouthCropper.sample(raw.bindMemory(to: UInt8.self).baseAddress!,
                                    width: width, height: height, stride: width,
                                    center: center, dx: a, dy: b, side: 88, offset: offset)
            }
        }
    }
}
