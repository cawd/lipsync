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

@Observable @MainActor
final class Camera {
    private(set) var state = CaptureState.idle
    private(set) var link = StreamState.stopped {
        didSet {
            if !paired || link == .starting || sharing { caption = "" }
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
    private(set) var light = ReadingLight.Phase.idle
    private(set) var remembersMac: Bool
    private(set) var nearby: Bool
    private(set) var approvedCode: String?
    var storageIssue: String?
    private static let disconnectedKey = "LipSync.disconnected"
    private(set) var paused = false
    @ObservationIgnored private var connectionID = UUID()
    private var needsPairingCode = false
    var searching: Bool { state == .idle && needsPairingCode }
    var waitingForSavedMac: Bool {
        remembersMac && !paused && state == .idle && !searching && (link == .stopped || link == .listening)
    }

    init() {
        let saved = (try? PairingKeychain().load()) != nil
        remembersMac = saved
        paused = saved && UserDefaults.standard.bool(forKey: Self.disconnectedKey)
        #if APPCLIP
        nearby = PhoneStream.previewWireless
        // A cached network address locates the Mac but never authorizes a new pair.
        if PhoneStream.previewRequested {
            paused = false
            UserDefaults.standard.removeObject(forKey: Self.disconnectedKey)
            needsPairingCode = true
        }
        #else
        // The full app can inherit a Clip credential without its preferences.
        nearby = !saved || (UserDefaults.standard.object(forKey: "pairedWirelessly") as? Bool ?? true)
        #endif
    }

    @ObservationIgnored private lazy var stream = makeStream(id: connectionID)

    private func makeStream(id: UUID) -> PhoneStream {
        PhoneStream(pairingStore: PairingKeychain(), onStorageError: { [weak self] in
            DispatchQueue.main.async { self?.storageIssue = "Couldn’t save this pairing. You may need to pair again." }
        }) { [weak self] event in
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
        if state == .idle, case .confirm = event {
            endReading()
            return
        }
        if case .failed = event {
            if state != .idle { stop() }
            needsPairingCode = false
            link = event
            return
        }
        if event == .listening && state != .idle && link.hasPeer {
            // A replacement connection may already be queued. Tear down
            // capture and the interrupted phrase but keep the listener.
            capture?.stop()
            capture = nil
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
            remembersMac = (try? PairingKeychain().load()) != nil
            #if !APPCLIP
            UserDefaults.standard.set(nearby, forKey: "pairedWirelessly")
            #endif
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
        if case .restoring(let request) = link {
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
        if case .restoring = link {
            guard needsPairingCode || AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                disconnect()
                return
            }
            needsPairingCode = false
        } else if !needsPairingCode || link != .connected {
            return
        }
        beginCapture()
    }

    func listen() {
        // Never request wireless discovery on first launch or after Disconnect.
        guard !paused, !nearby || remembersMac || searching else { return }
        stream.start(nearby: nearby, allowPairing: searching)
        startIfReady()
    }

    #if APPCLIP
    func openClip() {
        // Spotlight can replay the old invocation. Never treat that as a
        // new request for camera access or revive a disconnected session.
        guard !paused, !nearby, state == .idle, !searching else { return }
        start()
    }
    #endif

    #if !APPCLIP
    func switchConnection() {
        disconnect()
        nearby.toggle()
    }
    #endif

    func start() {
        guard !tracking, state != .requesting else { return }
        paused = false
        UserDefaults.standard.removeObject(forKey: Self.disconnectedKey)
        needsPairingCode = true
        if state == .idle {
            // Keep the camera off until a Mac has responded.
            if case .failed = link { link = .stopped }
            listen()
        } else {
            beginCapture()
        }
    }

    private func beginCapture() {
        let (frames, sink) = AsyncStream<FaceFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        monitor = Task { [weak self] in
            var envelope = LipMotion()
            for await frame in frames {
                guard !Task.isCancelled else { return }
                if self?.state == .running {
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
                stream.start(nearby: nearby)
                requestCodeIfReady()
            } else {
                needsPairingCode = false
                if state != .interrupted { monitor?.cancel() }
                tracked = false
                motion = .init()
                approvedCode = nil
                checkMac = false
                link = .stopped
                if state != .idle { stream.stop() }
            }
        })
        capture?.start()
    }

    func stop() {
        needsPairingCode = false
        approvedCode = nil
        checkMac = false
        capture?.stop()
        stream.stop()
        capture = nil
        link = .stopped
        // Drop callbacks already queued by the old socket, including a late
        // successful restore delivered just as this scene comes back.
        connectionID = UUID()
        stream = makeStream(id: connectionID)
    }

    func disconnect() {
        paused = true
        if remembersMac { UserDefaults.standard.set(true, forKey: Self.disconnectedKey) }
        stop()
    }

    func forgetMac() {
        disconnect()
        do {
            try PairingKeychain().forget()
            remembersMac = false
            UserDefaults.standard.removeObject(forKey: Self.disconnectedKey)
            #if APPCLIP
            PhoneStream.forgetPreview()
            #else
            UserDefaults.standard.removeObject(forKey: "pairedWirelessly")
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
        if sharing || link == .starting { stream.stopReading(discard: true) }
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
            if input == .holding { light = .locked }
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

private struct CaptureView: View {
    @State private var camera = Camera()
    @State private var confirmForget = false
    @State private var recoveryHint = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 40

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
                        controls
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
                            } else {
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
                        } else {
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
        .task(id: camera.nearby && camera.waitingForSavedMac) {
            recoveryHint = false
            guard camera.nearby && camera.waitingForSavedMac else { return }
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            recoveryHint = true
        }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            if activity.webpageURL?.scheme == "https" { camera.openClip() }
        }
        #endif
        .onChange(of: phase) { _, phase in
            if phase == .background || (phase == .inactive && camera.tracking) {
                camera.stop()
            }
        }
        .alert("Forget this Mac?", isPresented: $confirmForget) {
            Button("Forget Mac", role: .destructive) { camera.forgetMac() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You’ll need to compare codes before connecting again.")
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
        if camera.paused { return "Disconnected" }
        if camera.approvedCode != nil { return "Waiting for Mac" }
        if camera.reconnecting || camera.waitingForSavedMac {
            return camera.tracking ? "Preparing to read" : "Reconnecting to Mac"
        }
        if camera.confirming || camera.link == .pairing { return "Pairing with Mac" }
        if camera.link.hasPeer { return "Mac available" }
        if case .failed = camera.link { return "Connection unavailable" }
        if camera.searching { return camera.nearby ? "Looking for Mac" : "Waiting for USB" }
        return "Waiting for Mac"
    }

    private var canForget: Bool {
        camera.remembersMac && camera.state == .idle && !camera.reconnecting && !camera.searching
    }

    private var canDisconnect: Bool {
        camera.waitingForSavedMac || (camera.link == .reading(sharing: false) && camera.light == .idle)
    }

    private var connectionLabel: some View {
        HStack(spacing: 6) {
            if camera.paired {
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
            if canDisconnect || canForget {
                Menu {
                    if canDisconnect {
                        Button("Disconnect", action: camera.disconnect)
                    }
                    if canForget {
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
        .foregroundStyle(camera.link.hasPeer ? .primary : .secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
    }

    private func artwork(centerY: CGFloat? = nil) -> some View {
        SignalView(camera: camera, centerY: centerY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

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

    private var controls: some View {
        VStack(spacing: 18) {
            switch camera.state {
            case .idle:
                if camera.reconnecting {
                    ProgressView()
                } else {
                    connectionControls
                }
            case .requesting:
                ProgressView()
            case .denied:
                Text("Camera access is off")
                primary("Open Settings", action: openSettings)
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

    private func openSettings() {
        if let settings = URL(string: UIApplication.openSettingsURLString) {
            // Offer Connect again even if Settings only deactivates this scene.
            camera.disconnect()
            UIApplication.shared.open(settings)
        }
    }

    @ViewBuilder private var connectionControls: some View {
        if case .failed(let message) = camera.link {
            Text(message)
            if camera.nearby && message == StreamState.localNetworkDenied {
                primary("Open Settings", action: openSettings)
            } else {
                primary("Try Again", action: camera.start)
            }
        } else if camera.waitingForSavedMac {
            if recoveryHint {
                Text("Scan the code on your Mac")
            } else {
                ProgressView()
            }
        } else if camera.searching {
            primary("Cancel", action: camera.disconnect)
        } else {
            primary("Connect to Mac", action: camera.start)
        }
        #if !APPCLIP
        Button(camera.nearby ? "Use USB" : "Use Wi-Fi", action: camera.switchConnection)
            .buttonStyle(.plain)
            .frame(minHeight: 44)
        #endif
    }

    @ViewBuilder private var streamControls: some View {
        switch camera.link {
        case .stopped, .listening:
            primary("Cancel", action: camera.disconnect)
        case .failed(let error):
            Text(error)
            primary("Try Again", action: camera.listen)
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
