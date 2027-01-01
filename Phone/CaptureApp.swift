import Foundation
import Observation
#if os(iOS)
import AVFoundation
import SwiftUI

@main
struct CaptureApp: App {
    var body: some Scene {
        WindowGroup {
            CaptureView().preferredColorScheme(.dark)
        }
    }
}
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

    init(pairingStore: any PairingStore = PairingKeychain(), limiter: PairingLimiter = .shared) {
        self.pairingStore = pairingStore
        self.limiter = limiter
        let saved = (try? pairingStore.load()) != nil
        remembersMac = saved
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

    private func makeStream(id: UUID) -> PhoneStream {
        PhoneStream(pairingStore: pairingStore, onStorageError: { [weak self] in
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

    func forgetMac() {
        disconnect()
        #if !APPCLIP
        defer { if !remembersMac { paused = true } }
        #endif
        do {
            try pairingStore.forget()
            remembersMac = false
            UserDefaults.standard.removeObject(forKey: Self.disconnectedKey)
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

#if os(iOS)
private struct CaptureView: View {
    #if targetEnvironment(simulator)
    @State private var camera = Camera.preview ?? Camera()
    #else
    @State private var camera = Camera()
    #endif
    @State private var confirmForget = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 40

    private var showsControls: Bool {
        !camera.paired && !camera.waitingForSavedMac && !camera.canResumeSavedMac
    }

    var body: some View {
        GeometryReader { layout in
            let wide = layout.size.width > layout.size.height
            if typeSize.isAccessibilitySize && !camera.paired {
                ScrollView {
                    VStack(spacing: 28) {
                        connection
                        if !camera.confirming && camera.approvedCode == nil {
                            artwork().frame(minHeight: min(210, layout.size.height * 0.28))
                        }
                        if showsControls { controls }
                        privacy
                    }
                    .padding(.vertical, 16)
                    .frame(minHeight: layout.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                VStack(spacing: 0) {
                    connection.padding(.top, wide ? 4 : 12)
                    if wide {
                        HStack(spacing: 12) {
                            artwork()
                            if camera.paired {
                                VStack(spacing: 12) {
                                    LiveCaption(camera: camera, centered: true)
                                    ReadingGuide(camera: camera)
                                }
                                .padding(.bottom, 14)
                                .frame(maxWidth: .infinity)
                            } else if showsControls {
                                ScrollView { controls.padding(.vertical, 8) }
                                    .scrollBounceBehavior(.basedOnSize)
                                    .defaultScrollAnchor(.center, for: .alignment)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .padding(.horizontal, 16)
                    } else {
                        // The same Metal surface stays mounted through pairing,
                        // tracking changes and every revision of a phrase.
                        let center = layout.size.height * (typeSize.isAccessibilitySize ? 0.20 : 0.34)
                        artwork(centerY: center)
                            .overlay {
                                if camera.paired {
                                    LiveCaption(camera: camera)
                                        .padding(.top, center + min(layout.size.width * 0.19, 86))
                                }
                            }
                        if camera.paired {
                            ReadingGuide(camera: camera, availableHeight: layout.size.height)
                                .padding(.bottom, min(86, layout.size.height * 0.105))
                        } else if showsControls {
                            controls.padding(.bottom, min(80, layout.size.height * 0.09))
                        }
                    }
                    if !camera.paired { privacy.padding(.bottom, wide ? 4 : 18) }
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            }
        }
        .background {
            if camera.paired {
                ReadingTouch(mode: camera.input, onEvent: camera.handle)
                    .accessibilityHidden(true)
            }
        }
        .background { ReadingLight(phase: camera.light) }
        .task(id: phase == .active && camera.state == .idle) {
            if phase == .active && camera.state == .idle { camera.listen() }
        }
        #if APPCLIP
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            if activity.webpageURL?.scheme == "https" { camera.openClip() }
        }
        #endif
        .onChange(of: phase) { _, phase in
            if phase == .active {
                camera.resumeAfterPermission()
            } else if phase == .background {
                camera.stop()
            } else if phase == .inactive {
                camera.becameInactive()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // Scene activation can precede UIApplication's active state.
            camera.resumeAfterPermission()
        }
        .alert("Forget this Mac?", isPresented: $confirmForget) {
            Button("Forget Mac", role: .destructive) { camera.forgetMac() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You’ll need to pair again.")
        }
        .alert("Pairing", isPresented: Binding(get: { camera.storageIssue != nil },
                                               set: { if !$0 { camera.storageIssue = nil } })) {
            Button("OK") { camera.storageIssue = nil }
        } message: {
            Text(camera.storageIssue ?? "")
        }
        .sensoryFeedback(.start, trigger: camera.sharing) { _, sharing in sharing }
        .sensoryFeedback(.stop, trigger: camera.sharing) { _, sharing in !sharing }
    }

    private var privacy: some View {
        Label("No audio or video is stored", systemImage: "lock.fill")
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 20)
    }

    private var connectionTitle: String {
        if camera.paired { return "Connected" }
        if camera.discovering {
            if case .failed = camera.link { return "Connection unavailable" }
            if camera.prompt != nil && !camera.approvedPrompt { return "Mac found" }
            if camera.approvedPrompt { return "Waiting for Mac" }
            if camera.reconnecting && camera.tracking { return "Preparing to read" }
            return "Looking for Mac"
        }
        if case .updateRequired = camera.link { return "Update required" }
        if camera.waitingForSavedMac { return "Waiting for Mac" }
        if camera.scannedSetup {
            if case .failed = camera.link { return "Connection unavailable" }
            if camera.pendingApproval != nil { return "Connect to Mac" }
            return camera.tracking ? "Preparing to read" : "Connecting to Mac"
        }
        if camera.approvedCode != nil { return "Waiting for Mac" }
        if camera.reconnecting {
            return camera.tracking ? "Preparing to read" : "Connecting to Mac"
        }
        if camera.confirming || camera.link == .pairing { return "Pairing with Mac" }
        if camera.link.hasPeer { return "Mac available" }
        if case .failed = camera.link { return "Connection unavailable" }
        if camera.searching { return "Looking for Mac" }
        #if !APPCLIP
        if !camera.remembersMac { return "Not connected" }
        #endif
        return "Waiting for Mac"
    }

    private var canForget: Bool {
        camera.remembersMac && camera.state == .idle && !camera.reconnecting && !camera.searching
    }

    private var canDisconnect: Bool {
        camera.link == .reading(sharing: false) && camera.light == .idle
    }

    private var connectionLabel: some View {
        HStack(spacing: 6) {
            if camera.paired || camera.waitingForSavedMac {
                Image(systemName: "laptopcomputer")
                    .accessibilityHidden(true)
            }
            Text(connectionTitle)
                .accessibilityLabel(camera.paired ? "Connected to Mac" : connectionTitle)
        }
        .padding(.horizontal, 24)
        .overlay(alignment: .trailing) {
            if canDisconnect || canForget {
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 4)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 44)
    }

    private var connection: some View {
        Group {
            if camera.needsScan {
                Color.clear.frame(height: 44).accessibilityHidden(true)
            } else if camera.canResumeSavedMac {
                Button(action: camera.resumeSavedMac) {
                    Label("Connect", systemImage: "laptopcomputer")
                        .padding(.horizontal, 24)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Connect to Mac")
                .accessibilityAction(named: "Forget Mac") { confirmForget = true }
                #if !APPCLIP
                .accessibilityAction(named: "Pair with Another Mac") { camera.discoverMac() }
                #endif
                .contextMenu {
                    #if !APPCLIP
                    Button("Pair with Another Mac", action: camera.discoverMac)
                    #endif
                    Button("Forget Mac", role: .destructive) { confirmForget = true }
                }
            } else if canDisconnect || canForget {
                Menu {
                    if canDisconnect {
                        Button("Disconnect", action: camera.disconnect)
                    } else if camera.waitingForSavedMac {
                        Button("Stop Waiting", action: camera.disconnect)
                    }
                    if canForget {
                        #if !APPCLIP
                        Button("Pair with Another Mac", action: camera.discoverMac)
                        #endif
                        Button("Forget Mac", role: .destructive) { confirmForget = true }
                    }
                } label: {
                    connectionLabel.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .accessibilityHint(canDisconnect ? "Show the option to disconnect." : "Manage the saved pairing.")
            } else {
                // During hands-free reading a tap here should also stop.
                connectionLabel.allowsHitTesting(false)
            }
        }
        .font(.readingPrompt)
        .foregroundStyle(camera.link.hasPeer || camera.canResumeSavedMac ? .primary : .secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: camera.canResumeSavedMac)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: camera.waitingForSavedMac)
    }

    private func artwork(centerY: CGFloat? = nil) -> some View {
        SignalView(camera: camera, centerY: centerY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    #if !APPCLIP
    @ViewBuilder private func comparison(_ prompt: PairingPrompt) -> some View {
        VStack(spacing: 12) {
            Text(verbatim: "Connect to \(prompt.macName)?")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(3)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: "\(prompt.code.prefix(3)) \(prompt.code.suffix(3))")
                .font(.system(size: min(codeSize, 64), weight: .medium, design: .rounded))
                .monospacedDigit().tracking(1.5)
                .foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.35)
                .accessibilityLabel("Code \(prompt.code.map(String.init).joined(separator: " "))")
        }
        if camera.approvedPrompt {
            Text("Click Pair on your Mac to finish.")
            ProgressView().frame(minHeight: 44)
        } else {
            Text("Check that this code matches the one on your Mac.")
                .foregroundStyle(.white.opacity(0.85))
            Text("While connected, that Mac knows whether your face is in view. It receives images of your face and lips while you read, and your face’s shape if you open Face preview."
                 + (camera.remembersMac ? " This replaces the Mac you paired before." : ""))
                .font(.footnote)
            VStack(spacing: 4) {
                primary("Allow Lip Reading") { camera.allowPairing(prompt.request) }
                HStack(spacing: 28) {
                    Button("Not My Mac") { camera.declineMac(prompt.request) }
                        .frame(minHeight: 44)
                    Button("Cancel", action: camera.disconnect)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
            }
        }
    }
    #else
    @ViewBuilder private func confirmation(_ code: String, request: UUID? = nil) -> some View {
        VStack(spacing: 10) {
            Text(request == nil ? "Click Pair on your Mac if prompted" : "Match the code on your Mac")
                .font(.subheadline.weight(.medium))
            Text("\(code.prefix(4)) \(code.suffix(4))")
                .font(.system(size: min(codeSize, 64), weight: .medium, design: .rounded))
                .monospacedDigit().tracking(1.2)
                .foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.35)
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
        }
        Text("Your Mac receives face movement while connected and images only while reading.")
        if let request {
            primary("Allow Lip Reading") { camera.allowReading(request) }
        } else {
            ProgressView().frame(minHeight: 48)
        }
    }
    #endif

    private var controls: some View {
        VStack(spacing: 18) {
            switch camera.state {
            case .idle:
                #if !APPCLIP
                if let prompt = camera.prompt { comparison(prompt) } else { idleControls }
                #else
                idleControls
                #endif
            case .requesting:
                ProgressView()
            case .denied:
                #if APPCLIP
                Text("Camera access is off")
                #else
                Text("Camera access is off. \(PairingChannel.current.appName) needs the camera to read your lips.")
                #endif
                primary("Open Settings", action: openSettings)
                #if !APPCLIP
                Button("Not Now") { camera.disconnect() }
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                #endif
            case .unsupported:
                Text("A TrueDepth camera is required")
            case .failed(let message):
                Text(message)
                primary("Try Again", action: camera.start)
            case .interrupted:
                Text("Tracking interrupted")
                primary("Cancel", action: camera.disconnect)
            case .running:
                streamControls
                if camera.link.hasPeer && !camera.paired {
                    Button("Cancel", action: camera.disconnect)
                        .buttonStyle(.plain)
                        .frame(minHeight: 44)
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : 320)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var idleControls: some View {
        if let request = camera.pendingApproval {
            Text("Your Mac receives face movement while connected and images only while reading.")
            primary("Allow Lip Reading") { camera.approveSetup(request) }
            Button("Cancel", action: camera.disconnect)
                .buttonStyle(.plain)
                .frame(minHeight: 44)
        } else if camera.reconnecting {
            ProgressView()
        } else {
            connectionControls
        }
    }

    private func openSettings() {
        if let settings = URL(string: UIApplication.openSettingsURLString) {
            // Offer Connect again even if Settings only deactivates this scene.
            if camera.scannedSetup { camera.stop() } else { camera.disconnect() }
            UIApplication.shared.open(settings)
        }
    }

    @ViewBuilder private var connectionControls: some View {
        if case .updateRequired(let refusal) = camera.link {
            Text(refusal.message)
            if refusal.device == .phone {
                primary("Open App Store") {
                    UIApplication.shared.open(refusal.appStore ?? URL(string: "itms-apps://apps.apple.com")!)
                }
                Button("Try Again", action: camera.start)
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
            } else {
                primary("Try Again", action: camera.start)
            }
        } else if case .failed(let message) = camera.link {
            Text(message)
            if camera.nearby && message == StreamState.localNetworkDenied {
                primary("Open Settings", action: openSettings)
            } else if message != StreamState.setupFailed {
                primary("Try Again", action: camera.start)
            }
            #if !APPCLIP
            if camera.remembersMac && !camera.discovering && message != StreamState.localNetworkDenied {
                Button("Pair with Another Mac", action: camera.discoverMac)
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
            }
            #endif
        } else if camera.needsScan {
            Text("Scan the code on your Mac")
        } else {
            searchControls
        }
    }

    @ViewBuilder private var searchControls: some View {
        #if !APPCLIP
        if camera.discovering {
            Text(camera.skippedMac ? "Looking for another Mac…"
                 : "Open \(PairingChannel.current.appName) on your Mac. Keep Wi-Fi on for both devices.")
            ProgressView()
            Button("Cancel", action: camera.disconnect)
                .buttonStyle(.plain)
                .frame(minHeight: 44)
        } else {
            primary("Find My Mac", action: camera.discoverMac)
        }
        #else
        if camera.searching {
            primary("Cancel", action: camera.disconnect)
        } else {
            primary("Connect to Mac", action: camera.start)
        }
        #endif
    }

    @ViewBuilder private var streamControls: some View {
        switch camera.link {
        case .stopped, .listening:
            primary("Cancel", action: camera.disconnect)
        case .updateRequired(let refusal):
            Text(refusal.message)
        case .failed(let error):
            Text(error)
            primary("Try Again", action: camera.listen)
        case .compare(let prompt):
            #if !APPCLIP
            comparison(prompt)
            #else
            ProgressView()
            #endif
        #if !APPCLIP
        case .connected, .confirm:
            Text("This Mac isn’t paired with your iPhone.")
        case .pairing, .reconnecting, .restoring:
            ProgressView()
        #else
        case .connected:
            if camera.checkMac { Text("Check LipSync on your Mac, then try again.") }
            primary(camera.checkMac ? "Try Again" : "Pair with Mac", action: camera.pair)
        case .pairing, .reconnecting, .restoring:
            if let code = camera.approvedCode {
                confirmation(code)
            } else {
                ProgressView()
            }
        case .confirm(let code, let request):
            confirmation(code, request: request)
        #endif
        case .reading, .starting, .finishing:
            EmptyView()
        }
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.body.weight(.semibold))
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 142, minHeight: 34)
                .padding(.horizontal, 5)
                .foregroundStyle(.white)
        }
        .controlSize(.regular)
        .buttonBorderShape(.capsule)
        .modifier(NativeButton())
    }
}

private struct NativeButton: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.buttonStyle(.glass)
        } else {
            content.buttonStyle(.bordered).tint(.white)
        }
    }
}

/// Isolate camera-rate updates from the buttons and connection status.
private struct SignalView: View {
    let camera: Camera
    let centerY: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { layout in
            let side = min(layout.size.width * 0.38, layout.size.height * 0.65, 174)
            let y = min(centerY ?? layout.size.height / 2, layout.size.height - side * 0.65)
            SignalSwarm(motion: camera.motion, sharing: camera.sharing,
                      expanded: camera.paired && camera.tracked)
                .frame(width: 2 * side, height: side)
                .position(x: layout.size.width / 2, y: y)
                .animation(reduceMotion ? nil : .smooth(duration: 0.42), value: layout.size.height)
        }
    }
}
#endif
