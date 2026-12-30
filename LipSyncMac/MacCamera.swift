import AVFoundation

/// Keep the configured graph between holds, with the camera stopped. Session
/// mutation and frame processing share a serial queue away from the hotkey.
final class MacCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private enum Problem: LocalizedError {
        case permission, unavailable, interrupted

        var errorDescription: String? {
            switch self {
            case .permission: return "Allow LipSync in System Settings → Privacy & Security → Camera."
            case .unavailable: return "No compatible camera available. Connect a camera or close other camera apps."
            case .interrupted: return "Camera interrupted. Hold the shortcut again to retry."
            }
        }
    }

    private let queue = DispatchQueue(label: "LipSync.mac.camera", qos: .userInitiated)
    private var hold: UUID?
    private var pending: CheckedContinuation<Void, Error>?
    private var session: AVCaptureSession?
    private var output: AVCaptureVideoDataOutput?
    private var startedAt: CMTime?
    private var limitedRange = false
    private var cropper = MouthCropper()
    private var frames = HoldFrames()
    struct Observation: Sendable {
        let time: Double
        let frame: MouthCropper.WideFrame
    }
    struct Attempt: Sendable {
        let observations: [Observation]
        let limitedRange: Bool
        let clip: MouthClip?
        let issue: String?
    }
    private var practice = false
    private var observations = [Observation]()
    private var activity = MouthActivity()
    private var lastSeen: ContinuousClock.Instant?

    /// Load the face detector with a neutral, synthetic image. This never
    /// enumerates devices, asks for camera permission or opens a session.
    func warmUp() {
        DispatchQueue.global(qos: .utility).async {
            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                      nil, &buffer) == kCVReturnSuccess, let buffer,
                  CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return }
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) {
                    memset(base, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                            * CVPixelBufferGetHeightOfPlane(buffer, plane))
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            _ = MouthCropper().contour(buffer)
        }
    }

    func begin(practice: Bool = false) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    if self.hold != nil { self.reset() }
                    self.practice = practice
                    self.hold = id
                    self.pending = continuation
                    switch AVCaptureDevice.authorizationStatus(for: .video) {
                    case .authorized:
                        self.startIfHeld(id, allowed: true)
                    case .notDetermined:
                        AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
                            guard let self else { return }
                            self.queue.async { self.startIfHeld(id, allowed: allowed) }
                        }
                    default:
                        self.startIfHeld(id, allowed: false)
                    }
                }
                if Task.isCancelled { cancel(id) }
            }
        } onCancel: {
            self.cancel(id)
        }
    }

    private func startIfHeld(_ id: UUID, allowed: Bool) {
        // Releasing the key while the permission sheet is open invalidates the
        // hold. A late grant must never turn on the camera for an old request.
        guard hold == id, let pending else { return }
        self.pending = nil
        do {
            guard allowed else { throw Problem.permission }
            let existing = session?.inputs.first as? AVCaptureDeviceInput
            if existing?.device.isConnected != true { try configure() }
            guard let session, let output else { throw Problem.unavailable }
            let smooth = !practice && UserDefaults.standard.bool(forKey: "smoothFinalCrop")
            frames = HoldFrames(smoothing: smooth, limitedRange: limitedRange)
            output.setSampleBufferDelegate(self, queue: queue)
            startedAt = CMClockGetTime(CMClockGetHostTimeClock())
            session.startRunning()
            guard session.isRunning else { throw Problem.interrupted }
            pending.resume()
        } catch {
            reset()
            // Permission changes and disconnected devices require a fresh graph.
            output = nil
            session = nil
            pending.resume(throwing: error)
        }
    }

    private func configure() throws {
        let builtIn = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified)
        guard let device = builtIn ?? AVCaptureDevice.default(for: .video) else { throw Problem.unavailable }
        let input = try AVCaptureDeviceInput(device: device)
        let session = AVCaptureSession()
        let output = AVCaptureVideoDataOutput()
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { throw Problem.unavailable }
        session.addInput(input)
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        guard session.canAddOutput(output) else { throw Problem.unavailable }
        session.addOutput(output)

        let formats = output.availableVideoPixelFormatTypes
        let full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let video = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        guard formats.contains(full) || formats.contains(video) else { throw Problem.unavailable }
        limitedRange = !formats.contains(full)
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: limitedRange ? video : full]
        output.alwaysDiscardsLateVideoFrames = true
        if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        // Fixed-rate webcams often expose only 30 fps. FrameTimeline samples
        // those by timestamp, dropping duplicates before Vision runs.
        if device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
            $0.minFrameRate <= 25 && $0.maxFrameRate >= 25
        }) {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let interval = CMTime(value: 1, timescale: 25)
            device.activeVideoMinFrameDuration = interval
            device.activeVideoMaxFrameDuration = interval
        }
        self.session = session
        self.output = output
    }

    func snapshot() async -> MouthClip? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: try? self.clip()) }
        }
    }

    func tracking() async -> [Double]? {
        await withCheckedContinuation { continuation in
            queue.async {
                let recent = self.lastSeen.map { $0.duration(to: .now) < HoldFrames.trackingTimeout } ?? false
                continuation.resume(returning: recent && self.session?.isRunning == true ? self.activity.levels : nil)
            }
        }
    }

    func finish(at releasedAt: ContinuousClock.Instant = .now) async throws -> HoldClips {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                // Publish the immutable clips immediately. Decoding can overlap
                // stopRunning(), which still serializes before the next press.
                continuation.resume(with: Result { try self.activeFrames().release(at: releasedAt) })
                self.reset()
            }
        }
    }

    func finishPractice() async -> Attempt {
        await withCheckedContinuation { continuation in
            queue.async {
                let clip: MouthClip?
                let issue: String?
                do {
                    let recording = try self.clip()
                    guard recording.frames.count >= 20 else { throw FrameTimeline.Problem.tooShort }
                    clip = recording
                    issue = nil
                } catch {
                    clip = nil
                    issue = error.localizedDescription
                }
                continuation.resume(returning: Attempt(observations: self.observations,
                    limitedRange: self.limitedRange, clip: clip, issue: issue))
                self.reset()
            }
        }
    }

    func cancel() { cancel(nil) }

    private func cancel(_ id: UUID?) {
        queue.async {
            if id == nil || self.hold == id { self.reset() }
        }
    }

    private func activeFrames() throws -> HoldFrames {
        guard hold != nil, startedAt != nil, let session else { throw CancellationError() }
        guard session.isRunning else { throw Problem.interrupted }
        return frames
    }

    private func clip() throws -> MouthClip {
        MouthClip(frames: try activeFrames().finish())
    }

    private func reset() {
        hold = nil
        pending?.resume(throwing: CancellationError())
        pending = nil
        if startedAt != nil {
            startedAt = nil
            output?.setSampleBufferDelegate(nil, queue: nil)
            session?.stopRunning()
        }
        observations = []
        practice = false
        frames = HoldFrames()
        activity = MouthActivity()
        cropper = MouthCropper()
        lastSeen = nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard output === self.output, let startedAt, let clock = session?.synchronizationClock,
              let image = sampleBuffer.imageBuffer else { return }
        // A reused output can still have an old callback waiting in the queue.
        let timestamp = CMSyncConvertTime(sampleBuffer.presentationTimeStamp,
                                          from: clock, to: CMClockGetHostTimeClock())
        guard timestamp.isNumeric, timestamp >= startedAt else { return }
        let elapsed = timestamp.seconds - startedAt.seconds
        let smoothing = frames.smoothing
        frames.capture(at: timestamp.seconds) { crop(image, at: elapsed, smoothing: smoothing) }
    }

    private func crop(_ image: CVPixelBuffer, at time: Double, smoothing: Bool) -> HoldFrames.Frame? {
        let record: ((MouthCropper.WideFrame) -> Void)? = practice ? { frame in
            if self.observations.count < 375 {
                self.observations.append(Observation(time: time, frame: frame))
            }
        } : nil
        var patch: MouthCropper.Patch?
        let retainPatch: ((MouthCropper.Patch) -> Void)? = smoothing ? { patch = $0 } : nil
        guard var pixels = cropper.crop(image, wide: record, smoothing: retainPatch, preview: nil) else { return nil }
        lastSeen = .now
        if limitedRange { HoldFrames.expand(&pixels) }
        activity.update(pixels)
        return (pixels, patch)
    }
}

/// Stabilization is a recognition experiment. Confirmations, corrections and
/// the saved visual index always share the original 25 Hz native crops.
struct HoldClips: Sendable {
    let recognition: MouthClip
    let native: MouthClip
}

/// Keep complete observations at both ends of a silent hold. Timing and
/// mid-phrase gap rejection still belong to the shared 25 Hz timeline.
struct HoldFrames {
    typealias Frame = (pixels: Data, patch: MouthCropper.Patch?)
    static let trackingTimeout: Duration = .milliseconds(250)
    private var first: (time: Double, frame: Frame)?
    private var started = false
    private var lastDelivery: ContinuousClock.Instant?
    private var timeline = FrameTimeline()
    private var window: SmoothWindow?
    var smoothing: Bool { window?.usable == true }

    init(smoothing: Bool = false, limitedRange: Bool = false) {
        if smoothing { window = SmoothWindow(limitedRange: limitedRange) }
    }

    // Expand studio-range luma after bilinear sampling in either arm.
    static func expand(_ pixels: inout Data) {
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for i in bytes.indices {
                bytes[i] = UInt8(clamping: ((Int(bytes[i]) - 16) * 255 + 109) / 219)
            }
        }
    }

    mutating func append(at time: Double, crop: () -> Data?) {
        capture(at: time) { crop().map { ($0, nil) } }
    }

    mutating func capture(at time: Double, deliveredAt: ContinuousClock.Instant = .now, crop: () -> Frame?) {
        guard time.isFinite else { return }
        lastDelivery = deliveredAt
        if !started {
            // Autoexposure or detector startup can delay the first usable
            // pair. Keep its leading frame without synthesizing a long freeze.
            guard let frame = crop() else { return }
            guard let first, time > first.time, time - first.time <= 0.2 else {
                self.first = (time, frame)
                return
            }
            started = true
            self.first = nil
            timeline.append(at: first.time) { window?.append(first.frame) ?? first.frame.pixels }
            timeline.append(at: time) { window?.append(frame) ?? frame.pixels }
            return
        }
        timeline.append(at: time) {
            guard let frame = crop() else { return nil }
            return window?.append(frame) ?? frame.pixels
        }
    }

    func finish(releasedAt: ContinuousClock.Instant? = nil) throws -> [Data] {
        // Only the timeline knows which side of a half-slot won at 30 fps.
        let frames = try timeline.finish(padTrailingMisses: false)
        // A stalled camera sends no missing slots. Compare delivery with key-up
        // so queue delays after release cannot turn a valid hold into a failure.
        if let releasedAt, let lastDelivery, lastDelivery.duration(to: releasedAt) >= Self.trackingTimeout {
            throw FrameTimeline.Problem.trackingLost
        }
        return window?.resolve(frames, final: releasedAt != nil) ?? frames
    }

    func release(at time: ContinuousClock.Instant) throws -> HoldClips {
        let recognition = MouthClip(frames: try finish(releasedAt: time))
        // Resolve the same tags as a draft without rerunning Vision or the
        // smoother. With stabilization off both views share the same storage.
        let native = smoothing ? MouthClip(frames: try finish()) : recognition
        return HoldClips(recognition: recognition, native: native)
    }
}

/// The shared timeline holds observation indices so brief gaps repeat the
/// same observation in either arm. A release flushes at most six more patches.
/// No full frames survive the capture callback.
struct SmoothWindow {
    let limitedRange: Bool
    private var native: [Data] = []
    private var rendered: [Data] = []
    private var history: [MouthCropper.Geometry] = []
    private var pending: [MouthCropper.Patch] = []
    private(set) var usable = true
    var pendingCount: Int { pending.count }

    init(limitedRange: Bool) { self.limitedRange = limitedRange }

    mutating func append(_ frame: HoldFrames.Frame) -> Data {
        let tag = withUnsafeBytes(of: UInt16(native.count)) { Data($0) }
        native.append(frame.pixels)
        guard usable else { return tag }
        guard let patch = frame.patch else {
            invalidate()
            return tag
        }
        history.append(patch.geometry)
        pending.append(patch)
        if pending.count == 7 {
            guard let pixels = render(0) else {
                invalidate()
                return tag
            }
            rendered.append(pixels)
            pending.removeFirst()
            if history.count == 13 { history.removeFirst() }
        }
        return tag
    }

    private mutating func invalidate() {
        usable = false
        history = []
        pending = []
        rendered = []
    }

    private func render(_ index: Int) -> Data? {
        let current = history.count - pending.count + index
        let margin = min(6, current, history.count - 1 - current)
        guard var bytes = pending[index].render(history[(current-margin)...(current+margin)]) else { return nil }
        if limitedRange { HoldFrames.expand(&bytes) }
        return bytes
    }

    func resolve(_ tags: [Data], final: Bool) -> [Data] {
        var values = native
        if final && usable {
            let tail = pending.indices.compactMap { render($0) }
            // One missing transform falls back to native for the entire clip.
            if tail.count == pending.count { values = rendered + tail }
        }
        return tags.map { tag in values[Int(tag.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) })] }
    }
}
