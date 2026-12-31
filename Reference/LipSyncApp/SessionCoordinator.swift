import AVFoundation
import LipSyncShared
import SwiftUI

@MainActor
final class SessionCoordinator: ObservableObject {
    @Published private(set) var phase: SessionPhase = .off
    @Published private(set) var result: DecodeResult?
    @Published private(set) var savingCorrection = false
    @Published private(set) var message: String?
    @Published private(set) var floatingAvailable = false
    @Published private(set) var cameraAllowed = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    @Published private(set) var cameraDenied = false
    @Published private(set) var whisper = UserDefaults.standard.bool(forKey: "whisper")
    @Published var calibrating = false

    let camera = CameraEngine()
    let picture = WarmPicture()
    @Published private(set) var usesMac = UserDefaults.standard.bool(forKey: "useMacForTesting")
    @Published private(set) var preview: String?
    let localModelInstalled = CoreMLDecoder.isInstalled
    private let local = CoreMLDecoder()
    private let server = ServerDecoder()
    private var decoder: any LipDecoder { usesMac ? server : local }
    private var previewTask: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var includeContext: Bool {
        usesMac ? ServerConfiguration.contextEnabled : UserDefaults.standard.bool(forKey: "localContext")
    }
    private let ipc = try? SharedIPC()
    private var observer: AnyObject?
    private var poll: Task<Void, Never>?
    private var decoding: Task<Void, Never>?
    private var correctionUpload: Task<Void, Never>?
    private var correctionClip: MouthClip?
    private var warmID: UUID?
    private var startedForCalibration = false
    private var supportsMultitasking = false
    private var lastActivity = Date()
    private var lastHeartbeat = Date.distantPast
    private var background = false

    private struct Request {
        let id: UUID
        let context: String
        let keyboard: Bool
    }
    private var request: Request?

    var running: Bool { warmID != nil }
    var keyboardConnected: Bool { ipc != nil }
    var recordingHere: Bool { phase == .recording && request?.keyboard == false }
    var canCorrect: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return result?.mock == false && (!usesMac || correctionClip != nil) && phase == .ready && !calibrating
        #endif
    }

    func setMacMode(_ enabled: Bool) {
        guard !running else { return }
        usesMac = enabled
        UserDefaults.standard.set(enabled, forKey: "useMacForTesting")
        whisper = enabled && UserDefaults.standard.bool(forKey: "whisper")
        result = nil
        message = nil
        heartbeat()
    }

    init() {
        if !usesMac { whisper = false }
        refreshPermissions()
        picture.onClose = { [weak self] in self?.stop() }
        picture.onFailure = { [weak self] in
            self?.message = "Picture in Picture isn’t available. Keep LipSync open to type here."
            if self?.background == true { self?.stop(reason: "Picture in Picture couldn’t start.") }
        }
        observer = ipc?.observe { [weak self] in self?.readCommands() }
        heartbeat()
    }

    func refreshPermissions() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        cameraAllowed = status == .authorized
        cameraDenied = status == .denied || status == .restricted
    }

    func allowCamera() async {
        _ = await AVCaptureDevice.requestAccess(for: .video)
        refreshPermissions()
    }

    func setWhisper(_ enabled: Bool) async {
        guard usesMac, !running else { return }
        if enabled {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                message = "Allow microphone access in Settings to use Whisper."
                return
            }
            guard !running else { return }
        }
        message = nil
        whisper = enabled
        UserDefaults.standard.set(enabled, forKey: "whisper")
    }

    func start(calibration: Bool = false) {
        guard usesMac || !calibration else { return }
        guard usesMac || localModelInstalled else {
            message = DecodeError.modelUnavailable.localizedDescription
            return
        }
        guard !usesMac || !ServerConfiguration.address.isEmpty else {
            message = "Connect your Mac before starting the camera."
            return
        }
        if running {
            if calibration && phase == .ready && !calibrating {
                startedForCalibration = false
                openCalibration()
            }
            return
        }
        let id = UUID()
        warmID = id
        startedForCalibration = calibration
        message = nil
        result = nil
        transition(to: .starting)
        Task { [self] in
            await allowCamera()
            guard warmID == id else { return }
            guard cameraAllowed else {
                stop(reason: "Allow camera access in Settings to start.")
                return
            }
            if !calibration && whisper && AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
                stop(reason: "Allow microphone access in Settings or turn off Whisper.")
                return
            }
            if !calibration { prepareDecoder() }
            do {
                let supported = try await camera.start(whisper: whisper && !calibration)
                guard warmID == id else { return }
                supportsMultitasking = supported
                if calibration {
                    openCalibration()
                } else {
                    floatingAvailable = supported && picture.prepare(camera: camera)
                }
                transition(to: .ready)
                haptic()
                startPolling()
            } catch {
                if warmID == id { stop(reason: error.localizedDescription) }
            }
        }
    }

    private func prepareDecoder() {
        preparation?.cancel()
        let onDevice = !usesMac
        preparation = Task.detached(priority: .userInitiated) { [local] in
            guard !Task.isCancelled else { return }
            LocalCleanup.warmUp()
            if onDevice && !Task.isCancelled { await local.warmUp() }
        }
    }

    private func startPolling() {
        poll = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private(set) var sample: MouthClip?
    private var initializedSample = false

    func startSample() {
        guard !running else { return }
        do {
            let documents = URL.documentsDirectory
            let setup = documents.appendingPathComponent("test-server.json")
            if warmID == nil && !initializedSample && UserDefaults.standard.object(forKey: "LipSyncTestMac") != nil {
                usesMac = UserDefaults.standard.bool(forKey: "LipSyncTestMac")
                initializedSample = true
            }
            if usesMac && FileManager.default.fileExists(atPath: setup.path) {
                defer { try? FileManager.default.removeItem(at: setup) }
                struct Connection: Decodable { let address: String; let token: String }
                let server = try JSONDecoder().decode(Connection.self, from: Data(contentsOf: setup))
                try ServerConfiguration(address: server.address, token: server.token, includeContext: false).save()
            }
            if !usesMac {
                guard localModelInstalled else { throw DecodeError.modelUnavailable }
                prepareDecoder()
            }
            sample = try MouthClip.sample(at: documents.appendingPathComponent("sample.gif"))
            warmID = UUID()
            message = nil
            transition(to: .ready)
            startPolling()
        } catch { message = error.localizedDescription }
    }
    #endif

    func stop(reason: String? = nil) {
        guard running else { return }
        if let request, request.keyboard {
            send(Transcript(requestID: request.id, text: "", error: reason ?? "Camera stopped."))
        }
        warmID = nil
        #if DEBUG && targetEnvironment(simulator)
        sample = nil
        #endif
        request = nil
        poll?.cancel()
        decoding?.cancel()
        discardCorrection()
        picture.clear(camera: camera)
        camera.stop()
        preparation?.cancel()
        preparation = nil
        Task { await local.unload() }
        floatingAvailable = false
        calibrating = false
        message = reason
        transition(to: reason == nil ? .off : .failed)
        haptic()
    }

    func sceneChanged(_ scene: ScenePhase) {
        background = scene == .background
        Task { await local.setForeground(scene == .active) }
        if scene == .active {
            refreshPermissions()
            if running { tick() }
        }
        guard background, let id = warmID else { return }
        if calibrating || !floatingAvailable {
            stop(reason: "Keep LipSync open when Picture in Picture is unavailable.")
            return
        }
        // Let the system complete the automatic inline-to-PiP transition.
        Task {
            try? await Task.sleep(for: .seconds(2))
            if background && warmID == id && !picture.isActive {
                stop(reason: "Picture in Picture didn’t start. Start it here before switching apps.")
            }
        }
    }

    private func tick() {
        readCommands()
        guard running else { return }
        let elapsed = Date().timeIntervalSince(lastActivity)
        if elapsed >= 180 {
            stop(reason: "Camera asleep after three minutes of inactivity.")
        } else if phase == .recording && !calibrating && elapsed >= 15 {
            finish()
        } else if Date().timeIntervalSince(lastHeartbeat) >= 2 {
            heartbeat()
        }
    }

    private func transition(to phase: SessionPhase) {
        if phase != .recording {
            previewTask?.cancel()
            previewTask = nil
        }
        if phase != .decoding { preview = nil }
        self.phase = phase
        lastActivity = Date()
        heartbeat()
    }

    private func heartbeat() {
        lastHeartbeat = Date()
        let status = SessionStatus(phase: calibrating ? .recording : phase,
                                   message: calibrating ? "Calibrating in LipSync" : message,
                                   requestID: request?.id,
                                   includeContext: includeContext,
                                   preview: request?.keyboard == true ? preview : nil)
        do { try ipc?.publish(status) }
        catch { message = "Can’t reach the keyboard. Check App Group access." }
    }

    private func readCommands() {
        guard let commands = try? ipc?.drainCommands() else { return }
        for command in commands where abs(command.createdAt.timeIntervalSinceNow) <= 10 {
            switch command.kind {
            case .stop:
                stop()
            case .begin:
                guard phase == .ready && !calibrating else {
                    send(Transcript(requestID: command.requestID, text: "", error: "Camera isn’t ready. Open LipSync."))
                    continue
                }
                begin(Request(id: command.requestID, context: includeContext ? String(command.context.suffix(240)) : "", keyboard: true))
            case .finish:
                if command.requestID == request?.id { finish() }
            case .cancel:
                if command.requestID == request?.id {
                    decoding?.cancel()
                    camera.cancel()
                    request = nil
                    transition(to: .ready)
                }
            }
        }
    }

    private func send(_ transcript: Transcript) {
        do { try ipc?.publish(transcript) }
        catch { message = "Couldn’t send text to the keyboard. Try again." }
    }

    func hold() {
        guard phase == .ready && !calibrating else { return }
        begin(Request(id: UUID(), context: "", keyboard: false))
        haptic()
    }

    func release() {
        guard recordingHere else { return }
        finish()
        haptic()
    }

    private func begin(_ request: Request) {
        discardCorrection()
        self.request = request
        message = nil
        result = nil
        camera.begin()
        transition(to: .recording)
        if localModelInstalled { startPreview(for: request.id) }
    }

    private func startPreview(for id: UUID) {
        previewTask = Task { [weak self] in
            let start = ContinuousClock.now
            var previousCount = 0
            while !Task.isCancelled {
                // One prediction in flight, no growing queue of stale partials.
                let constrained = ProcessInfo.processInfo.isLowPowerModeEnabled ||
                    ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
                let interval = constrained ? 1400 : (previousCount == 0 ? 680 : 480)
                do { try await Task.sleep(for: .milliseconds(interval)) } catch { return }
                guard let self, self.phase == .recording, self.request?.id == id else { return }
                let snapshot: MouthClip?
                #if DEBUG && targetEnvironment(simulator)
                if let sample = self.sample {
                    let elapsed = start.duration(to: .now).components
                    let count = Int(elapsed.seconds) * 25 + Int(elapsed.attoseconds / 40_000_000_000_000_000)
                    snapshot = MouthClip(frames: Array(sample.frames.prefix(count)))
                } else { snapshot = await self.camera.snapshot() }
                #else
                snapshot = await self.camera.snapshot()
                #endif
                guard let snapshot, snapshot.frames.count >= previousCount + 5 else { continue }
                previousCount = snapshot.frames.count
                // Only the recent window is speculative. Release uses every frame.
                let window = MouthClip(frames: Array(snapshot.frames.suffix(100)))
                guard let text = try? await self.local.preview(window) else { continue }
                guard !Task.isCancelled, self.request?.id == id, self.phase == .recording else { return }
                let draft = previousCount > 100 ? "… " + text : text
                if self.preview != draft {
                    self.preview = draft
                    if self.request?.keyboard == true { self.heartbeat() }
                }
            }
        }
    }

    private func capturedClip() async throws -> MouthClip {
        #if DEBUG && targetEnvironment(simulator)
        if let sample { return sample }
        #endif
        return try await camera.finish()
    }

    private func finish() {
        guard phase == .recording, let active = request else { return }
        transition(to: .decoding)
        decoding = Task {
            guard request?.id == active.id, !Task.isCancelled else { return }
            do {
                let clip = try await capturedClip()
                try Task.checkCancellation()
                let raw = try await decoder.decode(clip, context: active.context)
                try Task.checkCancellation()
                let output = await LocalCleanup.clean(raw, context: active.context)
                try Task.checkCancellation()
                guard request?.id == active.id else { return }
                if active.keyboard {
                    send(Transcript(requestID: active.id, text: output.text, alternatives: output.alternatives))
                } else {
                    #if !targetEnvironment(simulator)
                    if !background && !output.mock && usesMac {
                        correctionClip = MouthClip(frames: clip.frames)
                    }
                    #endif
                    result = output
                }
                if output.mock { message = "Test server · Sample text" }
            } catch {
                guard request?.id == active.id else { return }
                message = error.localizedDescription
                if active.keyboard {
                    send(Transcript(requestID: active.id, text: "", error: error.localizedDescription))
                }
            }
            request = nil
            transition(to: .ready)
        }
    }

    private func discardCorrection() {
        correctionUpload?.cancel()
        correctionUpload = nil
        savingCorrection = false
        if correctionClip != nil { result = nil }
        correctionClip = nil
    }

    func correct(_ draft: String) {
        guard canCorrect, !savingCorrection, let output = result else { return }
        let clip = correctionClip
        let phrase = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        lastActivity = Date()
        message = nil
        savingCorrection = true
        correctionUpload = Task {
            guard !Task.isCancelled else { return }
            do {
                let original = output.original ?? output.text
                if usesMac {
                    guard let clip else { throw DecodeError.invalidFrames }
                    let training = try await server.correct(clip, phrase: phrase, original: original)
                    try Task.checkCancellation()
                    switch training {
                    case .started: message = "Saved. Training started on your Mac."
                    case .queued: message = "Saved. Training is queued on your Mac."
                    case .saved: message = "Saved for learning on your Mac."
                    }
                    correctionClip = nil
                } else {
                    try await local.remember(original: original, phrase: phrase)
                    try Task.checkCancellation()
                    message = "Saved on this iPhone."
                }
                result = DecodeResult(text: phrase, alternatives: [], mock: false, original: original)
                haptic()
            } catch {
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
            }
            savingCorrection = false
            correctionUpload = nil
        }
    }

    private func openCalibration() {
        picture.clear(camera: camera)
        floatingAvailable = false
        calibrating = true
        transition(to: .ready)
    }

    func beginCalibration() {
        guard calibrating, phase == .ready else { return }
        camera.begin(visualOnly: true)
        transition(to: .recording)
    }

    func finishCalibration() async throws -> MouthClip {
        guard calibrating, phase == .recording else { throw CaptureProblem.cancelled }
        defer { if calibrating { transition(to: .ready) } }
        return try await camera.finish()
    }

    func cancelCalibration() {
        guard calibrating else { return }
        camera.cancel()
        transition(to: .ready)
    }

    func closeCalibration() {
        guard running else { return }
        camera.cancel()
        if startedForCalibration {
            stop()
        } else {
            floatingAvailable = supportsMultitasking && picture.prepare(camera: camera)
            transition(to: .ready)
        }
    }

    private func haptic() {
        if !background { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    }
}
