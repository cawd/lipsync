import AVFoundation

enum CaptureProblem: LocalizedError {
    case cameraUnavailable, microphoneUnavailable, cancelled

    var errorDescription: String? {
        switch self {
        case .cameraUnavailable: return "Couldn’t start the front camera. Close other camera apps and try again."
        case .microphoneUnavailable: return "Couldn’t start the microphone. Turn off Whisper and try again."
        case .cancelled: return "Capture stopped. Start the camera and try again."
        }
    }
}

/// Each recording owns its own Vision state and resampler. No clips are saved to disk.
final class ClipRecorder {
    private var cropper = MouthCropper()
    private var timeline = FrameTimeline()
    private var audio = Data()
    private var firstAudioTime: Double?
    private var converter: AVAudioConverter?
    private let whisper: Bool

    init(whisper: Bool) { self.whisper = whisper }

    func appendVideo(_ sample: CMSampleBuffer, preview: ((MouthContour?) -> Void)?) {
        guard let image = sample.imageBuffer else { return }
        timeline.append(at: sample.presentationTimeStamp.seconds) { cropper.crop(image, preview: preview) }
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        guard whisper, audio.count < 16 * 32_000,
              let description = sample.formatDescription,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: stream),
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples)),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: true) else { return }
        input.frameLength = input.frameCapacity
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(input.frameLength),
                                                           into: input.mutableAudioBufferList) == noErr else { return }
        if converter?.inputFormat != format {
            converter = AVAudioConverter(from: format, to: target)
        }
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * 16_000 / format.sampleRate)) + 64
        guard let converter, let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied {
                state.pointee = .noDataNow
                return nil
            }
            supplied = true
            state.pointee = .haveData
            return input
        }
        let time = sample.presentationTimeStamp.seconds
        guard status != .error, output.frameLength > 0, time.isFinite,
              let bytes = output.audioBufferList.pointee.mBuffers.mData else { return }
        if firstAudioTime == nil { firstAudioTime = time }
        audio.append(bytes.assumingMemoryBound(to: UInt8.self), count: Int(output.frameLength) * 2)
    }

    /// FrameTimeline.finish() is a nonmutating read. Data's copy-on-write
    /// storage lets capture continue without duplicating the pixel buffers.
    func snapshot() -> MouthClip? {
        guard let frames = try? timeline.finish() else { return nil }
        let clip = MouthClip(frames: frames)
        guard (try? clip.validate()) != nil else { return nil }
        return clip
    }

    func finish() throws -> MouthClip {
        let frames = try timeline.finish()
        let pcm = whisper ? try timeline.alignAudio(audio, startingAt: firstAudioTime) : nil
        return MouthClip(frames: frames, audio: pcm)
    }
}
