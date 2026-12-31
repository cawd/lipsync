// Offline public SoniSpeech development sessions only. Read video without
// audio or references and replay the exact slot selection in soni_scale.py.
import AVFoundation
import Accelerate
import Vision

private struct Cue: Decodable {
    let id: String
    let start, end: Double
    let frames: Int
}

private struct Report: Encodable {
    let id: String
    var frames = 0, probes = 0, detections = 0
    var minSide = Double.greatestFiniteMagnitude, maxSide = 0.0
    var missing = false
}

private struct Image {
    let pixels: Data
    let width, height, stride: Int

    init?(_ input: CVPixelBuffer) {
        width = 960
        height = 540
        stride = 960
        guard CVPixelBufferGetWidthOfPlane(input, 0) == 1920,
              CVPixelBufferGetHeightOfPlane(input, 0) == 1080,
              CVPixelBufferLockBaseAddress(input, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(input, .readOnly) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(input, 0) else { return nil }
        var src = vImage_Buffer(data: y, height: 1080, width: 1920,
                                rowBytes: CVPixelBufferGetBytesPerRowOfPlane(input, 0))
        var scaled = Data(count: stride * height)
        let status = scaled.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            var dst = vImage_Buffer(data: raw.baseAddress, height: 540, width: 960, rowBytes: 960)
            return vImageScale_Planar8(&src, &dst, nil, vImage_Flags(kvImageDoNotTile))
        }
        guard status == kvImageNoError else { return nil }
        pixels = scaled
    }

    // Model a 96-square face sampled at 1.6 times the longer box dimension.
    // Emit only its central 88, with bilinear interpolation and replicated edges.
    func append(_ box: SIMD3<Double>, to output: inout Data) {
        let scale = 1.6 * box.z / 96
        pixels.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: UInt8.self)
            for v in -44..<44 {
                let y = min(max(0, box.y + Double(v) * scale), Double(height - 1))
                let iy = min(Int(y), height - 2)
                let fy = y - Double(iy)
                for u in -44..<44 {
                    let x = min(max(0, box.x + Double(u) * scale), Double(width - 1))
                    let ix = min(Int(x), width - 2)
                    let fx = x - Double(ix), p = iy * stride + ix
                    let a = (1 - fx) * Double(src[p]) + fx * Double(src[p + 1])
                    let b = (1 - fx) * Double(src[p + stride]) + fx * Double(src[p + stride + 1])
                    output.append(UInt8(((1 - fy) * a + fy * b).rounded()))
                }
            }
        }
    }
}

private func box(_ image: CVPixelBuffer, request: VNDetectFaceLandmarksRequest) -> SIMD3<Double>? {
    let handler = VNImageRequestHandler(cvPixelBuffer: image, orientation: .up)
    guard (try? handler.perform([request])) != nil, let faces = request.results, faces.count == 1,
          let face = faces.first, let lips = face.landmarks?.outerLips, lips.pointCount > 0 else { return nil }
    let size = CGSize(width: 960, height: 540)
    let b = VNImageRectForNormalizedRect(face.boundingBox, 960, 540)
    let side = max(b.width, b.height)
    guard side >= 64, lips.pointsInImage(imageSize: size).allSatisfy({
        abs($0.x - b.midX) < 0.70 * side && abs($0.y - b.midY) < 0.70 * side
    }) else { return nil }
    return SIMD3(b.midX, size.height - b.midY, side)
}

private func render(_ images: [Image], _ anchors: [(Int, SIMD3<Double>)], _ report: inout Report) -> Data? {
    // Estimate the box at 5 Hz and both endpoints. Never interpolate pixels.
    guard let first = anchors.first, let last = anchors.last,
          first.0 <= 5, images.count - 1 - last.0 <= 5, anchors.count * 2 >= report.probes else { return nil }
    var boxes = [SIMD3<Double>](repeating: first.1, count: images.count)
    for (a, b) in zip(anchors, anchors.dropFirst()) {
        guard b.0 - a.0 <= 10 else { return nil }
        for t in a.0...b.0 {
            let weight = Double(t - a.0) / Double(b.0 - a.0)
            boxes[t] = a.1 + weight * (b.1 - a.1)
        }
    }
    for i in last.0..<images.count { boxes[i] = last.1 }
    var result = Data(capacity: images.count * 88 * 88)
    for i in images.indices {
        var smooth = SIMD3<Double>.zero
        for j in i-4...i+4 { smooth += boxes[min(max(0, j), images.count - 1)] }
        smooth /= 9
        report.minSide = min(report.minSide, smooth.z)
        report.maxSide = max(report.maxSide, smooth.z)
        images[i].append(smooth, to: &result)
    }
    return result
}

@main private enum DualCrops {
    static func main() async throws {
        let args = CommandLine.arguments
        let asset = AVURLAsset(url: URL(fileURLWithPath: args[1]), options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let cues = try JSONDecoder().decode([Cue].self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
        let out = URL(fileURLWithPath: args[3])
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              try await track.load(.preferredTransform) == .identity,
              try await track.load(.naturalSize) == CGSize(width: 1920, height: 1080)
        else { throw CocoaError(.fileReadCorruptFile) }
        let reader = try AVAssetReader(asset: asset)
        let fmt = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let stream = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: fmt
        ])
        stream.alwaysCopiesSampleData = false
        guard reader.canAdd(stream) else { throw CocoaError(.fileReadUnknown) }
        reader.add(stream)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        defer { reader.cancelReading() }
        var sample = stream.copyNextSampleBuffer()
        for cue in cues {
            guard cue.id.range(of: #"^test_00(0[5-9]|1[0-4])[0-9]$"#, options: .regularExpression) != nil,
                  (5...375).contains(cue.frames) else { throw CocoaError(.fileReadCorruptFile) }
            var timeline = FrameTimeline(), report = Report(id: cue.id)
            var images = [Image](), anchors = [(Int, SIMD3<Double>)]()
            let request = VNDetectFaceLandmarksRequest()
            var first: CMTime?
            while let s = sample, s.presentationTimeStamp.seconds < cue.end {
                if s.presentationTimeStamp.seconds >= cue.start {
                    let pts = s.presentationTimeStamp
                    if first == nil { first = pts }
                    guard let first, let image = s.imageBuffer, CVPixelBufferGetPixelFormatType(image) == fmt
                    else { throw CocoaError(.fileReadCorruptFile) }
                    autoreleasepool {
                        // The archived study preceded FrameTimeline's microsecond tie fix.
                        // Preserve the original floating-point rounding, including interior slots.
                        let slot = ((pts - first).seconds * 25).rounded()
                        timeline.append(at: slot / 25) {
                            guard let frame = Image(image) else { return nil }
                            let i = images.count
                            if i % 5 == 0 || i == cue.frames - 1 {
                                report.probes += 1
                                if let position = box(image, request: request) { anchors.append((i, position)) }
                            }
                            images.append(frame)
                            return withUnsafeBytes(of: Int32(i)) { Data($0) }
                        }
                    }
                }
                sample = stream.copyNextSampleBuffer()
            }
            if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
            let slots = try timeline.finish()
            guard images.count == cue.frames, slots.count == cue.frames,
                  slots.enumerated().allSatisfy({ i, bytes in
                      bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) } == Int32(i)
                  }) else { throw CocoaError(.fileReadCorruptFile) }
            report.frames = slots.count
            report.detections = anchors.count
            if let pixels = render(images, anchors, &report) {
                try pixels.write(to: out.appendingPathComponent(cue.id + ".face"), options: .withoutOverwriting)
            } else { report.missing = true }
            var line = try JSONEncoder().encode(report)
            line.append(10)
            FileHandle.standardOutput.write(line)
        }
    }
}
