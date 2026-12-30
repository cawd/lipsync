// Offline evaluation only. Each accepted clip becomes raw row-major UInt8
// [time, 88, 88] at 25 Hz. No audio, camera session or network is needed.
import AVFoundation
import VideoToolbox

private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct Metrics: Encodable {
    let id: String
    var decodedFrames = 0
    var sampledFrames = 0
    var trackedFrames = 0
    var outputFrames = 0
    var faceCoverage = 0.0
    var lumaMean: Double?
    var lumaStddev: Double?
    var rotationDegrees = 0
    var mirrored = false
    var width = 0
    var height = 0
    var error: String?
}

// AVAssetReaderTrackOutput yields encoded sensor orientation. Apply the
// track's display transform before handing a frame to the upright cropper.
// Keep the original timestamps and luma plane, including on rotated videos.
private final class Orientation {
    private var rotation: VTPixelRotationSession?
    private var destination: CVPixelBuffer?
    let degrees: Int
    let mirrored: Bool

    init(_ t: CGAffineTransform) throws {
        guard [t.a, t.b, t.c, t.d].allSatisfy(\.isFinite) else { throw Failure("Invalid track transform") }
        mirrored = t.a * t.d - t.b * t.c < 0
        let x = mirrored ? -t.a : t.a
        let y = t.b
        let turns = (Int((atan2(y, x) / (.pi / 2)).rounded()) + 4) % 4
        degrees = turns * 90
        let expected = CGAffineTransform(rotationAngle: CGFloat(turns) * .pi / 2)
        let sign: CGFloat = mirrored ? -1 : 1
        guard abs(t.a - sign * expected.a) < 0.001, abs(t.b - expected.b) < 0.001,
              abs(t.c - sign * expected.c) < 0.001, abs(t.d - expected.d) < 0.001 else {
            throw Failure("Unsupported track transform")
        }
        guard mirrored || turns != 0 else { return }
        let angles = [kVTRotation_0, kVTRotation_CW90, kVTRotation_180, kVTRotation_CCW90]
        guard VTPixelRotationSessionCreate(nil, &rotation) == noErr,
              let rotation,
              VTSessionSetProperty(rotation, key: kVTPixelRotationPropertyKey_Rotation, value: angles[turns]) == noErr,
              VTSessionSetProperty(rotation, key: kVTPixelRotationPropertyKey_FlipHorizontalOrientation,
                                   value: mirrored ? kCFBooleanTrue : kCFBooleanFalse) == noErr else {
            throw Failure("Could not configure video orientation")
        }
    }

    func upright(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
        guard let rotation else { return image }
        let swap = degrees == 90 || degrees == 270
        let width = swap ? CVPixelBufferGetHeight(image) : CVPixelBufferGetWidth(image)
        let height = swap ? CVPixelBufferGetWidth(image) : CVPixelBufferGetHeight(image)
        if destination == nil {
            let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary
            guard CVPixelBufferCreate(nil, width, height, CVPixelBufferGetPixelFormatType(image),
                                      attrs, &destination) == kCVReturnSuccess else {
                throw Failure("Could not allocate upright video buffer")
            }
        }
        guard let destination,
              VTPixelRotationSessionRotateImage(rotation, image, destination) == noErr else {
            throw Failure("Could not rotate video frame")
        }
        return destination
    }
}

private func extract(_ source: URL, metrics: inout Metrics) async throws -> Data {
    let asset = AVURLAsset(url: source, options: [
        AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
    ])
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
        throw Failure("No readable video track")
    }
    let orientation = try Orientation(try await track.load(.preferredTransform))
    metrics.rotationDegrees = orientation.degrees
    metrics.mirrored = orientation.mirrored
    let reader = try AVAssetReader(asset: asset)
    let format = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: format])
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { throw Failure("Unsupported video format") }
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? Failure("Cannot decode video") }
    defer { if reader.status == .reading { reader.cancelReading() } }

    var cropper = MouthCropper()
    var timeline = FrameTimeline()
    var start: Double?
    var sum = 0, squares = 0
    defer {
        // Coverage is the share of real sampled frames yielding usable crops.
        // Never count timeline interpolation toward successful tracking or luma.
        if metrics.sampledFrames > 0 {
            metrics.faceCoverage = Double(metrics.trackedFrames) / Double(metrics.sampledFrames)
        }
        if metrics.trackedFrames > 0 {
            let count = Double(metrics.trackedFrames * 88 * 88)
            let mean = Double(sum) / count
            metrics.lumaMean = mean
            metrics.lumaStddev = sqrt(max(0, Double(squares) / count - mean * mean))
        }
    }
    while let sample = output.copyNextSampleBuffer() {
        try autoreleasepool {
            let time = sample.presentationTimeStamp.seconds
            guard time.isFinite, let image = sample.imageBuffer, CVPixelBufferGetPixelFormatType(image) == format
            else { throw Failure("Invalid timestamp or pixel format") }
            if start == nil { start = time }
            if let start, time - start >= 15 { throw Failure("Video exceeds 15 seconds. Split it before evaluation.") }
            metrics.decodedFrames += 1
            let frame = try orientation.upright(image)
            metrics.width = CVPixelBufferGetWidth(frame)
            metrics.height = CVPixelBufferGetHeight(frame)
            timeline.append(at: time) {
                metrics.sampledFrames += 1
                guard let pixels = cropper.crop(frame, preview: nil) else { return nil }
                metrics.trackedFrames += 1
                pixels.withUnsafeBytes { bytes in
                    for byte in bytes.bindMemory(to: UInt8.self) {
                        let n = Int(byte)
                        sum += n
                        squares += n * n
                    }
                }
                return pixels
            }
        }
    }
    guard reader.status == .completed else { throw reader.error ?? Failure("Video decoding interrupted") }
    guard metrics.trackedFrames > 0 else { throw Failure("No usable mouth landmarks") }
    let frames = try timeline.finish()
    var result = Data(capacity: frames.count * 88 * 88)
    for frame in frames { result.append(frame) }
    return result
}

@main
private enum CropEvaluation {
    static func main() async {
        do {
            let args = CommandLine.arguments
            guard args.count == 3 else { throw Failure("Expected an input directory and a new output directory") }
            let input = URL(fileURLWithPath: args[1], isDirectory: true)
            let output = URL(fileURLWithPath: args[2], isDirectory: true)
            if try await run(input: input, output: output) > 0 { exit(1) }
        } catch {
            FileHandle.standardError.write(Data("crop-evaluation: \(error.localizedDescription)\n".utf8))
            exit(2)
        }
    }

    private static func inputs(_ input: URL) throws -> [URL] {
        let fm = FileManager.default
        let extensions: Set<String> = ["mov", "mp4", "m4v", "mpg", "mpeg", "avi", "mkv", "webm", "m2ts", "mts", "3gp"]
        guard let contents = fm.enumerator(at: input, includingPropertiesForKeys: [.isRegularFileKey],
                                           options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            throw Failure("Cannot enumerate input directory")
        }
        var videos = [URL]()
        for case let url as URL in contents where extensions.contains(url.pathExtension.lowercased()) {
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { videos.append(url) }
        }
        guard !videos.isEmpty else { throw Failure("No video files found") }
        return videos
    }

    private static func run(input: URL, output: URL) async throws -> Int {
        let fm = FileManager.default
        let videos = try inputs(input)
        func id(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }
        var ids = Set<String>()
        for video in videos {
            guard ids.insert(id(video).lowercased()).inserted else { throw Failure("Duplicate clip ID: \(id(video))") }
        }
        try fm.createDirectory(at: output, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let log = output.appendingPathComponent("metrics.jsonl")
        try Data().write(to: log, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var failed = 0
        for video in videos.sorted(by: { id($0) < id($1) }) {
            var metrics = Metrics(id: id(video))
            do {
                let pixels = try await extract(video, metrics: &metrics)
                try pixels.write(to: output.appendingPathComponent(metrics.id + ".gray"), options: .atomic)
                metrics.outputFrames = pixels.count / (88 * 88)
            } catch {
                failed += 1
                metrics.error = error.localizedDescription
            }
            var line = try encoder.encode(metrics)
            line.append(10)
            try handle.write(contentsOf: line)
            FileHandle.standardOutput.write(line)
        }
        let summary = "Cropped \(videos.count - failed) of \(videos.count) videos. Failures: \(failed).\n"
        FileHandle.standardError.write(Data(summary.utf8))
        return failed
    }
}
