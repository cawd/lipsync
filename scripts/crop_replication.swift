// Public SoniSpeech study only. Writes native and landmark-smoothed 88 × 88
// crops of the same utterances. Build together with the unchanged production
// MouthCropper.swift and FrameTimeline.swift. See scripts/crop_replication.py.
import AVFoundation
import Vision

private struct Cue: Decodable { let id: String; let start, end: Double }
private struct Report: Encodable { let id: String; var native = 0, smoothed = 0, landmarks = 0; var error: String? }

/// One detected frame. The luma patch covers the lower face at source scale.
private struct Shot {
    let luma: [UInt8], left: Int, top: Int, width: Int, height: Int
    let stable: [CGPoint], lips: CGPoint, face: CGPoint
}

private func mean(_ points: [CGPoint]) -> CGPoint {
    let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
    return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
}

private struct Landmarks {
    // Eye and mouth corners 36, 39, 42, 45, 48, 54 of Auto-AVSR's
    // 20words_mean_face.npy, ordered left to right in the image.
    static let reference = [
        CGPoint(x: 92.522, y: 94.369), CGPoint(x: 112.772, y: 94.944), CGPoint(x: 145.525, y: 94.535),
        CGPoint(x: 166.677, y: 93.566), CGPoint(x: 107.168, y: 157.196), CGPoint(x: 152.193, y: 156.987)]
    private let request = VNDetectFaceLandmarksRequest()
    private var prior: CGRect?

    mutating func shot(_ image: CVPixelBuffer) -> Shot? {
        let w = CVPixelBufferGetWidthOfPlane(image, 0), h = CVPixelBufferGetHeightOfPlane(image, 0)
        let size = CGSize(width: w, height: h)
        guard (try? VNImageRequestHandler(cvPixelBuffer: image, orientation: .up).perform([request])) != nil,
              let faces = request.results,
              let index = MouthCropper.faceIndex(faces.map(\.boundingBox), following: prior),
              let marks = faces[index].landmarks else { return nil }
        func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint]? {
            guard let values = region?.pointsInImage(imageSize: size), !values.isEmpty else { return nil }
            return values.map { CGPoint(x: $0.x, y: size.height - $0.y) }
        }
        guard let a = points(marks.leftEye), let b = points(marks.rightEye),
              let lips = points(marks.outerLips), let all = points(marks.allPoints) else { return nil }
        func corners(_ p: [CGPoint]) -> [CGPoint] { [p.min { $0.x < $1.x }!, p.max { $0.x < $1.x }!] }
        let eyes = [a, b].sorted { mean($0).x < mean($1).x }
        let stable = corners(eyes[0]) + corners(eyes[1]) + corners(lips), center = mean(lips)
        let radius = Int(1.5 * hypot(stable[3].x - stable[0].x, stable[3].y - stable[0].y))
        let left = max(0, Int(center.x) - radius), top = max(0, Int(center.y) - radius)
        let right = min(w, Int(center.x) + radius), bottom = min(h, Int(center.y) + radius)
        guard right - left > 88, bottom - top > 88,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return nil }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        var luma = [UInt8]()
        luma.reserveCapacity((right - left) * (bottom - top))
        for y in top..<bottom {
            luma.append(contentsOf: UnsafeRawBufferPointer(start: base + y * stride + left, count: right - left))
        }
        prior = faces[index].boundingBox
        return Shot(luma: luma, left: left, top: top, width: right - left, height: bottom - top,
                    stable: stable, lips: center, face: mean(all))
    }

    /// Average each landmark over up to 13 frames, restore this frame's face
    /// position, then fit scale and rotation by least squares.
    static func render(_ shots: [Shot], _ i: Int) -> Data {
        let margin = min(6, i, shots.count - 1 - i), window = shots[(i - margin)...(i + margin)], shot = shots[i]
        let face = mean(window.map(\.face)), dx = shot.face.x - face.x, dy = shot.face.y - face.y
        func restored(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + dx, y: p.y + dy) }
        let target = (0..<6).map { k in restored(mean(window.map { $0.stable[k] })) }
        let center = restored(mean(window.map(\.lips)))
        let mr = mean(reference), mt = mean(target)
        var dot: CGFloat = 0, cross: CGFloat = 0, norm: CGFloat = 0
        for (r, t) in zip(reference, target) {
            let u = r.x - mr.x, v = r.y - mr.y, x = t.x - mt.x, y = t.y - mt.y
            dot += u * x + v * y; cross += u * y - v * x; norm += u * u + v * v
        }
        let a = dot / norm, b = cross / norm
        var pixels = Data(capacity: 88 * 88)
        for row in 0..<88 {
            for column in 0..<88 {
                let u = CGFloat(column) - 43.5, v = CGFloat(row) - 43.5
                let x = min(CGFloat(shot.width - 1), max(0, center.x + a * u - b * v - CGFloat(shot.left)))
                let y = min(CGFloat(shot.height - 1), max(0, center.y + b * u + a * v - CGFloat(shot.top)))
                let ix = min(shot.width - 2, Int(x)), iy = min(shot.height - 2, Int(y))
                let fx = x - CGFloat(ix), fy = y - CGFloat(iy), p = iy * shot.width + ix
                let upper = CGFloat(shot.luma[p]) * (1 - fx) + CGFloat(shot.luma[p + 1]) * fx
                let lower = CGFloat(shot.luma[p + shot.width]) * (1 - fx) + CGFloat(shot.luma[p + shot.width + 1]) * fx
                pixels.append(UInt8((upper * (1 - fy) + lower * fy).rounded()))
            }
        }
        return pixels
    }
}

@main private enum CropReplication {
    static func main() async throws {
        let args = CommandLine.arguments
        let asset = AVURLAsset(url: URL(fileURLWithPath: args[1]))
        let cues = try JSONDecoder().decode([Cue].self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
        let folder = URL(fileURLWithPath: args[3])
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              try await track.load(.preferredTransform) == .identity else { throw CocoaError(.fileReadCorruptFile) }
        for cue in cues {
            let format = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: format])
            output.alwaysCopiesSampleData = false
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, cue.start - 0.1), preferredTimescale: 90_000),
                                           end: CMTime(seconds: cue.end + 0.1, preferredTimescale: 90_000))
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            var cropper = MouthCropper(), landmarks = Landmarks(), shots = [Shot](), first: CMTime?
            // Two production timelines. The second carries shot indices, so
            // detection gaps are repeated and rejected by identical rules.
            var native = FrameTimeline(), indices = FrameTimeline()
            while let sample = output.copyNextSampleBuffer() {
                let time = sample.presentationTimeStamp
                guard time.seconds >= cue.start, time.seconds < cue.end, let image = sample.imageBuffer else { continue }
                if first == nil { first = time }
                let elapsed = (time - first!).seconds
                autoreleasepool {
                    native.append(at: elapsed) { cropper.crop(image, preview: nil) }
                    indices.append(at: elapsed) {
                        guard let shot = landmarks.shot(image) else { return nil }
                        shots.append(shot)
                        return withUnsafeBytes(of: Int32(shots.count - 1)) { Data($0) }
                    }
                }
            }
            guard reader.status == .completed else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            var report = Report(id: cue.id)
            report.landmarks = shots.count
            do {
                let a = try native.finish(), b = try indices.finish()
                let rendered = shots.indices.map { Landmarks.render(shots, $0) }
                let smooth = b.map { bytes in rendered[Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })] }
                try Data(a.joined()).write(to: folder.appendingPathComponent("native/\(cue.id).gray"), options: .atomic)
                try Data(smooth.joined()).write(to: folder.appendingPathComponent("smoothed/\(cue.id).gray"), options: .atomic)
                report.native = a.count
                report.smoothed = b.count
            } catch { report.error = error.localizedDescription }
            print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
            fflush(stdout)
        }
    }
}
