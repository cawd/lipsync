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
    private(set) var remembersMac = (try? PairingKeychain().load()) != nil
    var storageIssue: String?
    @ObservationIgnored private var paused = false

    @ObservationIgnored private lazy var stream = PhoneStream(pairingStore: PairingKeychain(), onStorageError: { [weak self] in
        DispatchQueue.main.async { self?.storageIssue = "Couldn’t save this pairing. You may need to pair again." }
    }) { [weak self] state in
        DispatchQueue.main.async {
            guard let self, self.state == .running || self.state == .idle else { return }
            if self.state == .idle, case .confirm = state {
                self.endReading()
                return
            }
            if state == .listening && self.tracking && self.link.hasPeer && !self.needsPairingCode {
                self.stop()
                return
            }
            if case .restoring = state {
                guard !self.paused, UIApplication.shared.applicationState == .active,
                      AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                    self.disconnect()
                    return
                }
                self.link = state
                self.needsPairingCode = false
                if self.state == .idle { self.beginCapture() }
                else { self.requestCodeIfReady() }
                return
            }
            if case .reading(sharing: false) = state, self.confirming {
                self.remembersMac = (try? PairingKeychain().load()) != nil
            }
            switch self.link {
            case .pairing, .restoring: self.checkMac = state == .connected
            default: self.checkMac = false
            }
            self.link = state
            self.requestCodeIfReady()
        }
    } onCaption: { [weak self] text in
        DispatchQueue.main.async {
            guard let self, self.paired else { return }
            self.caption = text
        }
    }
    @ObservationIgnored private var capture: FaceCapture?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var needsPairingCode = false

    // Either the socket or the camera can be ready first.
    private func requestCodeIfReady() {
        guard state == .running else { return }
        if case .restoring(let request) = link {
            stream.resume(request)
            return
        }
        guard needsPairingCode, link.hasPeer, link != .reconnecting else { return }
        needsPairingCode = false
        if link == .connected { stream.requestPairing(tryRemembered: paused) }
        paused = false
    }

    func listen() { stream.start(autoConnect: !paused) }

    func start() {
        guard !tracking, state != .requesting else { return }
        if !link.hasPeer { paused = false }
        needsPairingCode = true
        beginCapture()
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
            if state == .running {
                stream.start()
                requestCodeIfReady()
            } else {
                if state != .requesting { needsPairingCode = false }
                if state != .interrupted && state != .requesting { monitor?.cancel() }
                tracked = false
                motion = .init()
                link = .stopped
                checkMac = false
                stream.stop()
            }
        })
        capture?.start()
    }

    func stop() {
        needsPairingCode = false
        if let capture { capture.stop() }
        else { stream.stop() }
        capture = nil
        link = .stopped
    }

    func disconnect() {
        paused = true
        stop()
    }

    func forgetMac() {
        disconnect()
        do {
            try PairingKeychain().forget()
            remembersMac = false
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
                        if !camera.confirming {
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
        .onChange(of: phase) { _, phase in
            if phase == .background || (phase == .inactive && camera.state != .requesting) {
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
        if camera.paired { return "Connected to Mac" }
        if camera.reconnecting { return "Reconnecting to Mac" }
        if camera.confirming || camera.link == .pairing { return "Pairing with Mac" }
        if camera.link.hasPeer { return "Mac available" }
        if case .failed = camera.link { return "Connection unavailable" }
        return "Waiting for Mac"
    }

    private var connection: some View {
        VStack(spacing: 5) {
            HStack(spacing: 8) {
                if !typeSize.isAccessibilitySize {
                    Image(systemName: "macbook").accessibilityHidden(true)
                }
                Text(connectionTitle)
            }
            if camera.paired { SharingStatus(camera: camera) }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(camera.link.hasPeer ? .primary : .secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 60)
        .frame(maxWidth: .infinity, minHeight: 44)
        .allowsHitTesting(false)
        .overlay(alignment: .leading) {
            if camera.state == .running && camera.link != .listening && camera.link != .stopped {
                Button(action: camera.disconnect) {
                    Label("Disconnect", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 15, weight: .semibold))
                }
                .controlSize(.large)
                .buttonBorderShape(.circle)
                .modifier(NativeButton())
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .accessibilityHint("Stops tracking and disconnects from your Mac.")
                .padding(.leading, 16)
            }
        }
    }

    private func artwork(centerY: CGFloat? = nil) -> some View {
        SignalView(camera: camera, centerY: centerY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func confirmation(_ code: String) -> some View {
        VStack(spacing: 10) {
            Text("Match the code on your Mac")
                .font(.subheadline.weight(.medium))
            Text("\(code.prefix(4)) \(code.suffix(4))")
                .font(.system(size: min(codeSize, 64), weight: .medium, design: .rounded))
                .monospacedDigit().tracking(1.2)
                .foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.35)
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
        }
    }

    private var controls: some View {
        VStack(spacing: 18) {
            switch camera.state {
            case .idle:
                if camera.reconnecting {
                    ProgressView()
                } else {
                    if !camera.link.hasPeer {
                        Text("Connect via USB and open LipSync on your Mac.")
                    }
                    primary("Connect to Mac", action: camera.start)
                    if camera.remembersMac {
                        Button("Forget Mac…") { confirmForget = true }
                            .buttonStyle(.plain)
                            .frame(minHeight: 44)
                    }
                }
            case .requesting:
                ProgressView()
            case .denied:
                Text("Camera access is off")
                primary("Open Settings") {
                    if let settings = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(settings)
                    }
                }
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

    @ViewBuilder private var streamControls: some View {
        switch camera.link {
        case .stopped, .listening:
            Text("Connect via USB and open LipSync on your Mac.")
            primary("Cancel", action: camera.disconnect)
        case .failed(let error):
            Text(error)
            primary("Try Again", action: camera.listen)
        case .connected:
            if camera.checkMac { Text("Check LipSync on your Mac, then try again.") }
            primary(camera.checkMac ? "Try Again" : "Pair with Mac", action: camera.pair)
        case .pairing, .reconnecting, .restoring:
            ProgressView("Preparing lip reading…")
        case .confirm(let code, let request):
            confirmation(code)
            Text("This iPhone will reconnect to your Mac over USB. Face and lip images are shared only while reading.")
            primary("Allow Lip Reading") { camera.allowReading(request) }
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
