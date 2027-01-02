import Foundation
import Observation
#if os(iOS)
import AVFoundation
import UIKit
#endif

@Observable @MainActor
final class Camera {
    private(set) var state = CaptureState.idle
    private(set) var link = StreamState.stopped {
        didSet {
            if !paired || link == .starting || sharing { caption = "" }
            if !link.hasPeer { notice = nil }
            if sharing {
                // A Mac-initiated phrase is hands-free from the outset.
                if oldValue != .starting { light = .locked }
            } else if link != .starting {
                light = .idle
            }
        }
    }
    private(set) var tracked = false
    private(set) var motion = LipMotion.Response()
    private(set) var checkMac = false
    private(set) var caption = ""
    private(set) var notice: String?
    private(set) var light = ReadingLight.Phase.idle
    private(set) var remembersMac: Bool
    private(set) var nearby: Bool
    private(set) var approvedCode: String?
    var storageIssue: String?
    private static let disconnectedKey = "LipSync.disconnected"
    private(set) var paused = false
    @ObservationIgnored private var connectionID = UUID()
    private var needsPairingCode = false
    private var requestedResume = false
    private(set) var scannedSetup = false
    private var approval = ScanApproval()
    var pendingApproval: UUID? {
        guard scannedSetup, case .restoring(let request) = link, !approval.granted else { return nil }
        return request
    }
    var searching: Bool { state == .idle && (needsPairingCode || discovering) }

    // Committed pairing with a nearby Mac. The camera stays off until the
    // user has compared the code and allowed lip reading.
    private(set) var discovering = false
    private(set) var skippedMac = false
    @ObservationIgnored private var pausedBeforeDiscovery = false
    @ObservationIgnored private let limiter: PairingLimiter
    var prompt: PairingPrompt? {
        if discovering, case .compare(let prompt) = link { return prompt }
        return nil
    }
    var approvedPrompt: Bool { prompt != nil && approval.granted }
    var waitingForSavedMac: Bool {
        remembersMac && !paused && state == .idle && !searching && (link == .stopped || link == .listening)
    }
    var canResumeSavedMac: Bool {
        paused && remembersMac && state == .idle && !needsScan
    }

    private let pairingStore: any PairingStore
    /// Most recent first. Empty when the store keeps a single pairing.
    private(set) var savedMacs: [SavedMacs.Mac] = []

    /// Whether pairing with a Mac of this name replaces a saved one.
    func replaces(_ name: String) -> Bool {
        pairingStore is SavedMacs ? savedMacs.contains { $0.name == name } : remembersMac
    }

    init(pairingStore: any PairingStore = PairingKeychain(), limiter: PairingLimiter = .shared) {
        self.pairingStore = pairingStore
        self.limiter = limiter
        let saved = (try? pairingStore.load()) != nil
        remembersMac = saved
        savedMacs = ((try? (pairingStore as? SavedMacs)?.all()) ?? []).reversed()
        paused = saved && UserDefaults.standard.bool(forKey: Self.disconnectedKey)
        #if APPCLIP
        nearby = PhoneStream.previewWireless
        scannedSetup = PhoneStream.hasSetupKey
        // A cached network address locates the Mac but never authorizes a new pair.
        if PhoneStream.previewRequested {
            paused = false
            UserDefaults.standard.removeObject(forKey: Self.disconnectedKey)
            needsPairingCode = true
        }
        #else
        nearby = true
        #endif
    }

    @ObservationIgnored private lazy var stream = makeStream(id: connectionID)
    /// The stream in use. It is replaced whenever the connection is reset.
    var currentStream: PhoneStream { stream }
    /// Observes each preview frame after `motion` is updated.
    @ObservationIgnored var onFrame: ((FaceFrame, LipMotion.Response) -> Void)?
    /// Called for every stream this camera creates.
    static var configureStream: ((PhoneStream) -> Void)?

    private func makeStream(id: UUID) -> PhoneStream {
        let stream = PhoneStream(pairingStore: pairingStore, onStorageError: { [weak self] in
            DispatchQueue.main.async { self?.storageIssue = "Couldn’t save this pairing. You may need to pair again." }
        }, onNotice: { [weak self] text in
            DispatchQueue.main.async {
                guard let self, self.connectionID == id else { return }
                self.notice = text
            }
        }, limiter: limiter) { [weak self] event in
            DispatchQueue.main.async {
                guard let self, self.connectionID == id, !self.paused,
                      self.state == .running || self.state == .idle || self.state == .requesting else { return }
                self.receive(event)
            }
        } onCaption: { [weak self] text in
            DispatchQueue.main.async {
                guard let self, self.connectionID == id, self.paired else { return }
                self.caption = text
            }
        }
        Self.configureStream?(stream)
        return stream
    }

    private func receive(_ event: StreamState) {
        if discovering {
            switch event {
            case .updateRequired:
                discovering = false
                paused = pausedBeforeDiscovery && remembersMac
            case .failed(let message):
                // Keep looking once Local Network access is allowed.
                if message != StreamState.localNetworkDenied { finishDiscovery() }
                link = event
                return
            case .compare:
                link = event
                if state == .idle { startIfReady() } else { requestCodeIfReady() }
                return
            case .restoring:
                link = event
                return
            case .listening, .reconnecting, .stopped:
                if approval.granted {
                    // Consent covered only that Mac and that code.
                    approval = ScanApproval()
                    if state != .idle { pauseCapture() }
                }
                link = event
                return
            case .reading:
                discovering = false
                skippedMac = false
                UserDefaults.standard.removeObject(forKey: Self.disconnectedKey)
            default: break
            }
        }
        if state == .idle, case .confirm = event {
            endReading()
            return
        }
        if case .updateRequired = event {
            if state != .idle { stop() }
            needsPairingCode = false
            link = event
            return
        }
        if case .failed = event {
            approval = ScanApproval()
            if state != .idle { stop() }
            needsPairingCode = false
            link = event
            return
        }
        if event == .listening && state != .idle && link.hasPeer {
            // A replacement connection may already be queued. Tear down
            // capture and the interrupted phrase but keep the listener.
            pauseCapture()
            link = .listening
            return
        }
        if case .restoring = event {
            if nearby, case .confirm(let code, _) = link { approvedCode = code }
            link = event
            if state == .idle { startIfReady() }
            else { requestCodeIfReady() }
            return
        }
        approvedCode = nil
        if case .reading(sharing: false) = event, confirming || reconnecting {
            scannedSetup = false
            approval = ScanApproval()
            remembersMac = (try? pairingStore.load()) != nil
            refreshSavedMacs()
            // Ready can arrive during a temporary camera pause. Reopen
            // the saved pair in the foreground with a fresh camera run.
            if state == .idle {
                stop()
                if UIApplication.shared.applicationState == .active { listen() }
                return
            }
        }
        switch link {
        case .pairing, .restoring: checkMac = event == .connected
        default: checkMac = false
        }
        link = event
        if event == .connected { startIfReady() }
        requestCodeIfReady()
    }

    @ObservationIgnored private var capture: FaceCapture?
    @ObservationIgnored private var monitor: Task<Void, Never>?

    // Either the socket or the camera can be ready first.
    private func requestCodeIfReady() {
        guard state == .running else { return }
        if discovering {
            if let prompt, approval.approves(prompt.request), UIApplication.shared.applicationState == .active {
                stream.approve(prompt.request)
            }
            return
        }
        if case .restoring(let request) = link {
            guard !scannedSetup || (approval.canResume && UIApplication.shared.applicationState == .active) else { return }
            stream.resume(request)
            return
        }
        guard needsPairingCode, link.hasPeer, link != .reconnecting else { return }
        needsPairingCode = false
        if link == .connected { stream.requestPairing() }
    }

    // Discovery can finish while the system permission sheet is still visible.
    // A saved pair can resume in the foreground once camera access is granted.
    private func startIfReady() {
        guard state == .idle, !paused, UIApplication.shared.applicationState == .active else { return }
        #if targetEnvironment(simulator)
        if simulated {
            if discovering && !approvedPrompt { return }
            state = .running
            tracked = true
            if !discovering { link = .reading(sharing: false) }
            if completesPairing {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(900))
                    guard let self, approvedPrompt else { return }
                    discovering = false
                    remembersMac = true
                    try? pairingStore.save(Data(count: 32), name: prompt?.macName)
                    refreshSavedMacs()
                    link = .reading(sharing: false)
                }
            }
            return
        }
        #endif
        if discovering {
            if approvedPrompt { beginCapture() }
            return
        }
        if scannedSetup {
            guard case .restoring = link, approval.granted, PhoneStream.hasSetupKey else { return }
            needsPairingCode = false
        } else if case .restoring = link {
            guard requestedResume || needsPairingCode ||
                    AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                disconnect()
                return
            }
            requestedResume = false
            needsPairingCode = false
        } else if !needsPairingCode || link != .connected {
            return
        }
        beginCapture()
    }

    func approveSetup(_ request: UUID) {
        guard state == .idle, pendingApproval == request else { return }
        approval.allow(request, on: link)
        startIfReady()
    }

    func resumeAfterPermission() {
        capture?.resumeAfterPermission()
        if state == .idle { startIfReady() }
        else if scannedSetup || discovering { requestCodeIfReady() }
    }

    // An iOS permission sheet can deactivate the scene just as ARKit starts.
    // Pause the sensor without throwing away consent for this invitation.
    func becameInactive() {
        guard tracking else { return }
        if scannedSetup || discovering { pauseCapture() } else { stop() }
    }

    private func pauseCapture() {
        capture?.stop()
        capture = nil
        needsPairingCode = scannedSetup
    }

    var needsScan: Bool {
        #if APPCLIP
        // Cancelling the invitation or forgetting the Mac invalidates the
        // launch route even though the Clip process may still be alive.
        (!nearby || (paused && !remembersMac)) &&
            ProcessInfo.processInfo.environment["LIPSYNC_PREVIEW_USB"] != "1"
        #else
        false
        #endif
    }

    func listen() {
        guard !needsScan else { return }
        if case .updateRequired = link { return }
        #if targetEnvironment(simulator)
        if previewing { return }
        #endif
        #if !APPCLIP
        if discovering {
            stream.discover()
            startIfReady()
            return
        }
        // A new iPhone looks for a Mac as soon as the app opens.
        if !remembersMac && !paused && state == .idle {
            if case .failed = link { return }
            discovering = true
            pausedBeforeDiscovery = false
            stream.discover()
            return
        }
        #endif
        // Never request wireless discovery on first launch or after Disconnect.
        guard !paused, !nearby || remembersMac || searching else { return }
        if scannedSetup && link == .failed(StreamState.setupFailed) { return }
        stream.start(nearby: nearby, allowPairing: searching)
        startIfReady()
    }

    #if APPCLIP
    func openClip() {
        // Spotlight can replay the old invocation. Never treat that as a
        // new request for camera access or revive a disconnected session.
        guard !needsScan, !paused, !nearby, state == .idle, !searching else { return }
        start()
    }
    #endif

    #if targetEnvironment(simulator)
    /// Layout check: `SIMCTL_CHILD_LIPSYNC_PREVIEW_MAC="Name" xcrun simctl launch …`
    static let preview: Camera? = {
        guard let name = ProcessInfo.processInfo.environment["LIPSYNC_PREVIEW_MAC"] else { return nil }
        struct Empty: PairingStore {
            func load() -> Data? { nil }
            func save(_ credential: Data) {}
            func forget() {}
        }
        let camera = Camera(pairingStore: Empty(), limiter: PairingLimiter())
        camera.discovering = true
        camera.previewing = true
        camera.link = .compare(PairingPrompt(request: UUID(), macName: name, code: "482915"))
        return camera
    }()
    @ObservationIgnored private var previewing = false
    /// Fixtures answer commands themselves, with no camera or Mac.
    @ObservationIgnored private var simulated = false
    @ObservationIgnored private var completesPairing = false

    private func simulateStop() {
        link = .finishing
        simulate(.reading(sharing: false), after: 600, from: .finishing)
    }

    private func simulate(_ next: StreamState, after ms: Int, from expected: StreamState) {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(ms))
            guard let self, self.link == expected else { return }
            self.link = next
            if next == .reading(sharing: true) { self.caption = "This is a preview caption" }
        }
    }

    /// Fixed states for checking the scripted interface without a camera.
    static func fixture(_ name: String) -> Camera? {
        struct Store: PairingStore {
            let saved: Bool
            func load() -> Data? { saved ? Data(count: 32) : nil }
            func save(_ credential: Data) {}
            func forget() {}
        }
        let saved = ["waiting", "paused", "ready", "reading", "finishing", "untracked"].contains(name)
        let several = name.hasPrefix("macs")
        let list = SavedMacs(storage: SavedMacsMemory(), earlier: nil)
        if several {
            for mac in ["iMac", "Mac Studio", "MacBook Pro"] { try? list.save(Data(count: 32), name: mac) }
        }
        let store: any PairingStore = several || name == "pair" ? list : Store(saved: saved)
        let camera = Camera(pairingStore: store, limiter: PairingLimiter())
        camera.previewing = true
        camera.simulated = true
        camera.paused = false
        switch name {
        case "searching":
            camera.discovering = true
            camera.link = .listening
        case "consent", "approved", "pair":
            let request = UUID()
            camera.completesPairing = name == "pair"
            camera.discovering = true
            camera.link = .compare(PairingPrompt(request: request, macName: "MacBook Pro", code: "482915"))
            if name == "approved" { camera.approval.allow(request, on: camera.link) }
        case "denied": camera.state = .denied
        case "failed": camera.link = .failed(StreamState.pairingTimedOut)
        case "update": camera.link = .updateRequired(UpdateRequirement(device: .phone, appStore: nil))
        case "waiting", "macs-waiting": camera.link = .listening
        case "paused", "macs-paused": camera.paused = true
        case "ready", "macs", "reading", "finishing", "untracked":
            camera.state = .running
            camera.tracked = name != "untracked"
            camera.link = .reading(sharing: name == "reading")
            if name == "finishing" { camera.link = .finishing }
            if name == "reading" || name == "finishing" { camera.caption = "This is a preview caption" }
        default: return nil
        }
        return camera
    }
    #endif

    /// Looks for a new Mac. A saved pairing stays until the new one succeeds.
    func discoverMac() {
        guard !tracking, state != .requesting else { return }
        if !discovering { pausedBeforeDiscovery = paused && remembersMac }
        stop()
        stream.forgetDeclined()
        skippedMac = false
        paused = false
        discovering = true
        listen()
    }

    func allowPairing(_ request: UUID) {
        guard state == .idle, prompt?.request == request, !approval.granted else { return }
        approval.allow(request, on: link)
        startIfReady()
    }

    func declineMac(_ request: UUID) {
        guard prompt?.request == request, !approval.granted else { return }
        skippedMac = true
        stream.decline(request)
    }

    private func finishDiscovery() {
        discovering = false
        skippedMac = false
        stop()
        paused = pausedBeforeDiscovery && remembersMac
        pausedBeforeDiscovery = false
    }

    func resumeSavedMac() {
        guard canResumeSavedMac else { return }
        // Resume only the saved pairing. Starting a new search would also
        // allow a different Mac to initiate a pairing request.
        paused = false
        UserDefaults.standard.removeObject(forKey: Self.disconnectedKey)
        needsPairingCode = false
        requestedResume = true
        listen()
    }

    private func refreshSavedMacs() {
        guard let list = pairingStore as? SavedMacs, let macs = try? list.all() else { return }
        savedMacs = macs.reversed()
    }

    /// Leaves the current Mac, if any, and connects to a saved one.
    func connect(to id: String) -> Bool {
        guard let list = pairingStore as? SavedMacs, state != .requesting, !discovering else { return false }
        if savedMacs.first?.id == id && (paired || waitingForSavedMac) { return true }
        guard savedMacs.contains(where: { $0.id == id }) else { return false }
        stop()
        guard (try? list.select(id)) == true else { return false }
        refreshSavedMacs()
        start()
        #if targetEnvironment(simulator)
        if simulated {
            state = .running
            tracked = true
            link = .restoring(UUID())
            simulate(.reading(sharing: false), after: 1200, from: link)
        }
        #endif
        return true
    }

    func start() {
        guard !tracking, state != .requesting else { return }
        #if !APPCLIP
        if discovering || !remembersMac { return discoverMac() }
        stop()
        paused = false
        UserDefaults.standard.removeObject(forKey: Self.disconnectedKey)
        requestedResume = true
        listen()
        #else
        startLegacy()
        #endif
    }

    #if APPCLIP
    private func startLegacy() {
        paused = false
        UserDefaults.standard.removeObject(forKey: Self.disconnectedKey)
        if scannedSetup, state != .idle { stop() }
        needsPairingCode = true
        if state == .idle {
            // Keep the camera off until a Mac has responded.
            switch link {
            case .failed, .updateRequired: link = .stopped
            default: break
            }
            listen()
        } else {
            beginCapture()
        }
    }
    #endif

    private func beginCapture() {
        let (frames, sink) = AsyncStream<FaceFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        monitor = Task { [weak self] in
            var envelope = LipMotion()
            for await frame in frames {
                guard !Task.isCancelled else { return }
                if self?.state == .running {
                    // session.run() can be interrupted before the sensor is ready.
                    // An untracked frame is enough, even while looking away.
                    if let self, self.scannedSetup && !self.approval.canResume || self.discovering {
                        self.approval.cameraReady()
                        self.requestCodeIfReady()
                    }
                    self?.capture?.updateOrientation()
                    self?.tracked = frame.isTracked
                    if !frame.isTracked { self?.lostFace() }
                    envelope.update(frame)
                    self?.motion = envelope.response
                    self?.onFrame?(frame, envelope.response)
                }
                try? await Task.sleep(for: .milliseconds(67))
            }
        }
        capture = FaceCapture(onFrame: { [stream] frame in
            stream.send(frame)
            sink.yield(frame)
        }, visualRequest: { [stream] in
            stream.visualRequest()
        }, onVisualFrame: { [stream] id, timestamp, fit, pair in
            stream.sendVisual(id, timestamp, fit, pair)
        }, onState: { [weak self] state in
            guard let self else { return }
            self.state = state
            UIApplication.shared.isIdleTimerDisabled = state == .running
            if state == .requesting {
                // Preserve the discovered peer through the camera prompt.
                return
            } else if state == .running {
                if !discovering { stream.start(nearby: nearby) }
                requestCodeIfReady()
            } else if state == .interrupted && (scannedSetup || discovering) {
                pauseCapture()
            } else {
                if state == .idle { approval.cameraStopped() }
                else { approval = ScanApproval() }
                needsPairingCode = false
                if state != .interrupted { monitor?.cancel() }
                tracked = false
                motion = .init()
                approvedCode = nil
                checkMac = false
                // A camera-only pause leaves the authenticated socket open.
                // Its pending request won't be emitted again on activation.
                if state != .idle {
                    link = .stopped
                    if discovering {
                        stream.endPairing(state == .denied ? .cameraDenied : .failed)
                        discovering = false
                        skippedMac = false
                        paused = pausedBeforeDiscovery && remembersMac
                        pausedBeforeDiscovery = false
                        connectionID = UUID()
                        stream = makeStream(id: connectionID)
                        return
                    }
                    stream.stop()
                }
            }
        })
        capture?.start()
    }

    func stop() {
        requestedResume = false
        approval = ScanApproval()
        approvedCode = nil
        checkMac = false
        pauseCapture()
        #if targetEnvironment(simulator)
        if simulated && capture == nil && state == .running { state = .idle; tracked = false }
        #endif
        stream.stop()
        link = .stopped
        // Drop callbacks already queued by the old socket, including a late
        // successful restore delivered just as this scene comes back.
        connectionID = UUID()
        stream = makeStream(id: connectionID)
    }

    func disconnect() {
        if discovering {
            stream.endPairing(.cancelled)
            finishDiscovery()
            // Stay put until the user asks to look again.
            if !remembersMac { paused = true }
            else if !paused && UIApplication.shared.applicationState == .active { listen() }
            return
        }
        paused = true
        #if APPCLIP
        PhoneStream.discardSetupKey()
        scannedSetup = false
        #endif
        if remembersMac { UserDefaults.standard.set(true, forKey: Self.disconnectedKey) }
        stop()
    }

    /// Forgets one saved Mac. Forgetting another leaves the current connection alone.
    func forgetMac(_ id: String) {
        guard let list = pairingStore as? SavedMacs else { return forgetMac() }
        if savedMacs.first?.id == id { return forgetMac() }
        do {
            try list.forget(id)
            refreshSavedMacs()
            storageIssue = nil
        } catch {
            storageIssue = "Couldn’t remove the pairing from Keychain. Try again."
        }
    }

    func forgetMac() {
        disconnect()
        #if !APPCLIP
        defer { if !remembersMac { paused = true } }
        #endif
        do {
            try pairingStore.forget()
            refreshSavedMacs()
            remembersMac = !savedMacs.isEmpty
            // The remaining Macs wait to be chosen.
            if remembersMac { UserDefaults.standard.set(true, forKey: Self.disconnectedKey) }
            else { UserDefaults.standard.removeObject(forKey: Self.disconnectedKey) }
            #if APPCLIP
            PhoneStream.forgetPreview()
            #endif
            storageIssue = nil
        } catch {
            storageIssue = "Couldn’t remove the pairing from Keychain. Try again."
        }
    }

    func pair() { stream.requestPairing(tryRemembered: checkMac) }
    func allowReading(_ request: UUID) { stream.allowReading(request) }
    func endReading() {
        if state != .requesting { needsPairingCode = false }
        light = .idle
        caption = ""
        stream.endReading()
    }

    private func lostFace() {
        // Loss may straddle the Mac's response. Cover both a pending
        // request and a sample that began on the previous camera frame.
        if sharing || link == .starting, stream.lostFace() { return }
        light = .idle
    }

    var input: ReadingTouch.Mode {
        switch light {
        case .holding: .holding
        case .locked: .locked
        case .idle: tracked && link == .reading(sharing: false) ? .idle : .disabled
        }
    }

    private func requestReading() {
        #if targetEnvironment(simulator)
        if simulated {
            link = .starting
            simulate(.reading(sharing: true), after: 150, from: .starting)
            return
        }
        #endif
        guard tracked, link == .reading(sharing: false), stream.startReading() else {
            light = .idle
            return
        }
        link = .starting
    }

    func handle(_ event: ReadingTouch.Event) {
        switch event {
        case .began(let point):
            if input == .idle { light = .holding(at: point, progress: 0) }
        case .hold:
            if input == .holding { requestReading() }
        case .moved(let point, let progress):
            if input == .holding { light = .holding(at: point, progress: progress) }
        case .locked:
            if input == .holding {
                light = .locked
                stream.lockReading()
            }
        case .stop, .ended, .cancelled:
            guard input == (event == .stop ? .locked : .holding) else { return }
            light = .idle
            #if targetEnvironment(simulator)
            if simulated { return simulateStop() }
            #endif
            if sharing || link == .starting { stream.stopReading(discard: event == .cancelled) }
        }
    }

    func toggleHandsFree() {
        if input == .idle {
            light = .locked
            requestReading()
            if link == .starting { stream.lockReading() }
        } else if input == .locked {
            handle(.stop)
        }
    }

    /// Starts a reading for the scripted interface, which owns the gesture.
    func beginReading(handsFree: Bool) -> Bool {
        guard input == .idle else { return false }
        light = handsFree ? .locked : .holding(at: .zero, progress: 0)
        requestReading()
        guard link == .starting else { return false }
        if handsFree { stream.lockReading() }
        return true
    }

    func discardReading() {
        guard input == .holding || input == .locked else { return }
        light = .idle
        #if targetEnvironment(simulator)
        if simulated { return simulateStop() }
        #endif
        if sharing || link == .starting { stream.stopReading(discard: true) }
    }

    var tracking: Bool { state == .running || state == .interrupted }
    var reconnecting: Bool {
        switch link {
        case .reconnecting, .restoring: true
        default: false
        }
    }
    var sharing: Bool { link == .reading(sharing: true) }
    var confirming: Bool {
        if case .confirm = link { return true }
        return false
    }
    var paired: Bool {
        switch link {
        case .reading, .starting, .finishing: true
        default: false
        }
    }
}
