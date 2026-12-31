
import AVFoundation

struct Cue: Decodable { let id: String; let start, end: Double }
struct Report: Encodable {
    let id: String
    var sampled_frames = 0, tracked_frames = 0, output_frames = 0
    var error: String?
}

@main enum Extract {
    static func main() async throws {
        let args = CommandLine.arguments
        let asset = AVURLAsset(url: URL(fileURLWithPath: args[1]), options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let cues = try JSONDecoder().decode([Cue].self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
        let out = URL(fileURLWithPath: args[3])
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              try await track.load(.preferredTransform) == .identity else { throw CocoaError(.fileReadCorruptFile) }
        let reader = try AVAssetReader(asset: asset)
        let fmt = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let stream = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: fmt])
        stream.alwaysCopiesSampleData = false
        guard reader.canAdd(stream) else { throw CocoaError(.fileReadUnknown) }
        reader.add(stream)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        var sample = stream.copyNextSampleBuffer()
        for cue in cues {
            var cropper = MouthCropper(), timeline = FrameTimeline(), report = Report(id: cue.id)
            var first: CMTime?
            while let s = sample, s.presentationTimeStamp.seconds < cue.end {
                if s.presentationTimeStamp.seconds >= cue.start {
                    let pts = s.presentationTimeStamp
                    if first == nil { first = pts }
                    guard let first, let image = s.imageBuffer, CVPixelBufferGetPixelFormatType(image) == fmt else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    autoreleasepool {
                        timeline.append(at: (pts - first).seconds) {
                            report.sampled_frames += 1
                            let pixels = cropper.crop(image, preview: nil)
                            if pixels != nil { report.tracked_frames += 1 }
                            return pixels
                        }
                    }
                }
                sample = stream.copyNextSampleBuffer()
            }
            if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
            do {
                let frames = try timeline.finish()
                var data = Data(capacity: frames.count * 7744)
                for frame in frames { data.append(frame) }
                try data.write(to: out.appendingPathComponent(cue.id + ".gray"), options: .atomic)
                report.output_frames = frames.count
            } catch let error as FrameTimeline.Problem {
                report.error = error.localizedDescription
            }
            var line = try JSONEncoder().encode(report)
            line.append(10)
            FileHandle.standardOutput.write(line)
        }
        reader.cancelReading()
    }
}
