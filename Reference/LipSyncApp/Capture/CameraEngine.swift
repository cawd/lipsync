import AVFoundation

/// All session mutation, delegate callbacks, and clip boundaries share one
/// queue. A finish queued after begin always sees the same recording.
final class CameraEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "LipSync.capture", qos: .userInitiated)
    private var recorder: ClipRecorder?
    private var whisper = false
    private var renderer: AVSampleBufferVideoRenderer?

    // At most one foreground view subscribes. PiP has its own renderer and
    // does not keep idle Vision work running when the app moves off screen.
    private struct InlinePreview {
        let id: UUID
        let renderer: AVSampleBufferVideoRenderer
        let report: @Sendable (MouthContour?) -> Void
        let tracker = MouthCropper()
    }
    private var preview: InlinePreview? {
        didSet { oldValue?.renderer.flush(removingDisplayedImage: true, completionHandler: nil) }
    }
    private var lastPreviewTime = -Double.infinity

    func showPreview(id: UUID, renderer: AVSampleBufferVideoRenderer,
                     report: @escaping @Sendable (MouthContour?) -> Void) {
        queue.async {
            self.preview = InlinePreview(id: id, renderer: renderer, report: report)
            self.lastPreviewTime = -Double.infinity
        }
    }

    func hidePreview(id: UUID) {
        queue.async {
            guard self.preview?.id == id else { return }
            self.preview = nil
        }
    }

    func start(whisper: Bool) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let audio = AVAudioSession.sharedInstance()
                    try audio.setCategory(whisper ? .playAndRecord : .playback, mode: .default, options: [.mixWithOthers])
                    try audio.setActive(true, options: [])
                    if whisper { try audio.setAllowHapticsAndSystemSoundsDuringRecording(true) }
                    try self.configure(whisper: whisper)
                    self.session.startRunning()
                    guard self.session.isRunning else { throw CaptureProblem.cameraUnavailable }
                    self.whisper = whisper
                    continuation.resume(returning: self.session.isMultitaskingCameraAccessEnabled)
                } catch {
                    self.tearDown()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func configure(whisper: Bool) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.automaticallyConfiguresApplicationAudioSession = false
        if session.canSetSessionPreset(.hd1280x720) {
            session.sessionPreset = .hd1280x720
        }
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
            throw CaptureProblem.cameraUnavailable
        }
        let input = try AVCaptureDeviceInput(device: camera)
        let output = AVCaptureVideoDataOutput()
        guard session.canAddInput(input) else { throw CaptureProblem.cameraUnavailable }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw CaptureProblem.cameraUnavailable }
        session.addOutput(output)
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        // The portrait sensor on newer front cameras needs a different angle
        // than older devices. Resolve it once for this portrait-only session.
        let orientation = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: nil)
        let angle = orientation.videoRotationAngleForHorizonLevelCapture
        guard let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(angle) else {
            throw CaptureProblem.cameraUnavailable
        }
        connection.videoRotationAngle = angle
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        if camera.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 25 && $0.maxFrameRate >= 25 }) {
            try camera.lockForConfiguration()
            let interval = CMTime(value: 1, timescale: 25)
            camera.activeVideoMinFrameDuration = interval
            camera.activeVideoMaxFrameDuration = interval
            camera.unlockForConfiguration()
        }

        if whisper {
            guard let microphone = AVCaptureDevice.default(for: .audio) else { throw CaptureProblem.microphoneUnavailable }
            let micInput = try AVCaptureDeviceInput(device: microphone)
            let micOutput = AVCaptureAudioDataOutput()
            guard session.canAddInput(micInput) else { throw CaptureProblem.microphoneUnavailable }
            session.addInput(micInput)
            guard session.canAddOutput(micOutput) else { throw CaptureProblem.microphoneUnavailable }
            session.addOutput(micOutput)
            micOutput.setSampleBufferDelegate(self, queue: queue)
        }
        if session.isMultitaskingCameraAccessSupported {
            session.isMultitaskingCameraAccessEnabled = true
        }
    }

    func stop() { queue.async { self.tearDown() } }

    private func tearDown() {
        recorder = nil
        preview = nil
        renderer?.flush()
        renderer = nil
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        session.outputs.forEach { session.removeOutput($0) }
        session.inputs.forEach { session.removeInput($0) }
        session.commitConfiguration()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func setRenderer(_ renderer: AVSampleBufferVideoRenderer?) {
        queue.async {
            self.renderer?.flush()
            self.renderer = renderer
        }
    }

    func begin(visualOnly: Bool = false) {
        queue.async {
            guard self.session.isRunning else { return }
            self.recorder = ClipRecorder(whisper: self.whisper && !visualOnly)
        }
    }

    func snapshot() async -> MouthClip? {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.recorder?.snapshot())
            }
        }
    }

    func finish() async throws -> MouthClip {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let clip = self.recorder
                self.recorder = nil
                do {
                    guard let clip else { throw CaptureProblem.cancelled }
                    continuation.resume(returning: try clip.finish())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func cancel() { queue.async { self.recorder = nil } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput {
            if let renderer, renderer.isReadyForMoreMediaData { renderer.enqueue(sampleBuffer) }
            if let display = preview?.renderer, display.isReadyForMoreMediaData { display.enqueue(sampleBuffer) }
            if let recorder {
                recorder.appendVideo(sampleBuffer, preview: preview?.report)
            } else if let preview, let image = sampleBuffer.imageBuffer {
                let time = sampleBuffer.presentationTimeStamp.seconds
                if time - lastPreviewTime >= 0.075 {
                    lastPreviewTime = time
                    preview.report(preview.tracker.contour(image))
                }
            }
        } else {
            recorder?.appendAudio(sampleBuffer)
        }
    }
}
