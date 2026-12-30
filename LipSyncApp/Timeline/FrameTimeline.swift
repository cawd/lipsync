import Foundation

/// A clip's camera and microphone share the capture session's clock. Normalize
/// both streams to the same 25 Hz timeline before sending them to the decoder.
struct FrameTimeline {
    enum Problem: LocalizedError {
        case tooShort, trackingLost, audioMissing

        var errorDescription: String? {
            switch self {
            case .tooShort: return "Hold a little longer with your face in view."
            case .trackingLost: return "Lost sight of your mouth. Face the camera in good light and try again."
            case .audioMissing: return "Whisper audio was interrupted. Try again or turn off Whisper."
            }
        }
    }

    private var frames: [Data] = []
    private var firstVideoTime: Double?
    private var lastSlot = -1
    private var detected = 0
    private var trackingLost = false

    mutating func append(at time: Double, crop: () -> Data?) {
        guard time.isFinite else { return }
        if firstVideoTime == nil { firstVideoTime = time }
        guard let start = firstVideoTime else { return }
        // At 30 fps every sixth sample can land on a 25 Hz half-slot.
        // Resolve ties consistently regardless of the capture clock's origin.
        let elapsedMicroseconds = ((time - start) * 1_000_000).rounded()
        let position = (elapsedMicroseconds / 40_000).rounded()
        guard position > Double(lastSlot), position < 375 else { return }
        lastSlot = Int(position)
        // Fill brief gaps with the nearest preceding frame. Avoid generating
        // a plausible-looking clip from a long stretch without a visible face.
        if lastSlot - frames.count > 5 { trackingLost = true }
        guard let pixels = crop() else { return }
        while frames.count < lastSlot { frames.append(frames.last ?? pixels) }
        frames.append(pixels)
        detected += 1
    }

    /// Audio-aligned clips need every slot. Silent holds can end at the last
    /// successful crop, but missing observations still count against tracking.
    func finish(padTrailingMisses: Bool = true) throws -> [Data] {
        guard lastSlot >= 4 else { throw Problem.tooShort }
        guard !trackingLost, detected >= 5, detected * 2 >= lastSlot + 1,
              lastSlot - frames.count < 5, let last = frames.last else { throw Problem.trackingLost }
        guard padTrailingMisses, frames.count <= lastSlot else { return frames }
        return frames + Array(repeating: last, count: lastSlot + 1 - frames.count)
    }

    /// Trim or silence-pad mono PCM16 to exactly 640 samples per output frame.
    func alignAudio(_ audio: Data, startingAt time: Double?) throws -> Data {
        guard let time, let videoTime = firstVideoTime else { throw Problem.audioMissing }
        let delta = time - videoTime
        guard abs(delta) < 0.25 else { throw Problem.audioMissing }
        let offset = Int((delta * 16_000).rounded()) * 2
        let needed = (lastSlot + 1) * 640 * 2
        let samples = audio.dropFirst(max(0, -offset))
        guard samples.count >= needed / 2 else { throw Problem.audioMissing }
        var pcm = Data(count: max(0, offset))
        pcm.append(samples)
        pcm.count = needed
        return pcm
    }
}
