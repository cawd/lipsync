import Foundation
import Observation
import Synchronization
import UIKit

/// Latest values, readable from the JS thread.
final class CoreCache: Sendable {
    static let shared = CoreCache()
    private let state = Mutex((snapshot: BridgeSnapshot(), caption: BridgeCaption()))
    var snapshot: BridgeSnapshot { state.withLock { $0.snapshot } }
    var caption: BridgeCaption { state.withLock { $0.caption } }
    func store(_ snapshot: BridgeSnapshot) { state.withLock { $0.snapshot = snapshot } }
    func store(_ caption: BridgeCaption) { state.withLock { $0.caption = caption } }

    private let contact = Mutex<[Double]>([])
    /// [contact radius in points, force in 0...1] of a lone finger, or empty.
    var touch: [Double] { contact.withLock { $0 } }
    func store(touch: [Double]) { contact.withLock { $0 = touch } }
}

/// Owns the app lifecycle and translates between Camera and script.
@MainActor
final class CoreController {
    static let shared = CoreController()

    let camera = LipSyncCore.camera
    let touches = TouchObserver()
    let consent = ConsentCoordinator()
    private var emit: ((_ event: String, _ body: [String: Any]) -> Void)?
    private var owner: UUID?

    private var snapshot = BridgeSnapshot()
    private var caption = BridgeCaption()
    private var tracker = BridgeReadingTracker()
    private var policy = BridgePolicy(defaults: .standard)
    private var session: BridgeSnapshot.Session?
    private var values: [String: Double] = [:]
    private var captionFinal = false
    private var scheduled = false
    private var app = "inactive"
    private var listening = false
    private var userConnected = false
    private var suspended = false
    private var release: Task<Void, Never>?
    private var observers: [any NSObjectProtocol] = []

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Lifecycle

    func start() {
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ work: @escaping @MainActor (CoreController) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { work(CoreController.shared) }
            })
        }
        on(UIApplication.didBecomeActiveNotification) { $0.becameActive() }
        on(UIApplication.willResignActiveNotification) { $0.becameInactive() }
        on(UIApplication.didEnterBackgroundNotification) { $0.enteredBackground() }
        on(UIWindow.didBecomeKeyNotification) { $0.touches.attachToWindows() }
        on(UIWindow.didBecomeVisibleNotification) { $0.touches.attachToWindows() }
        touches.onAllReleased = { [unowned self] in touchesReleased() }
        if UIApplication.shared.applicationState == .active { becameActive() }
        observe()
        publish()
    }

    private func becameActive() {
        app = "active"
        touches.attachToWindows()
        Haptics.prepare()
        camera.resumeAfterPermission()
        listening = false
        autoListen()
        publish()
    }

    private func becameInactive() {
        app = "inactive"
        listening = false
        touches.reset()
        camera.becameInactive()
        publish()
    }

    private func enteredBackground() {
        app = "background"
        listening = false
        userConnected = false
        touches.reset()
        camera.stop()
        publish()
    }

    /// Mirrors `.task(id: phase == .active && camera.state == .idle)`.
    private func autoListen() {
        let ready = app == "active" && camera.state == .idle
        defer { listening = ready }
        guard ready, !listening else { return }
        guard !suspended else { return }
        if policy.allowsAutomatic(remembersMac: camera.remembersMac,
                                  inProgress: camera.discovering || userConnected) {
            camera.listen()
        }
    }

    func suspend() {
        suspended = true
        userConnected = false
        camera.stop()
        publish()
    }

    func unsuspend() {
        guard suspended else { return }
        suspended = false
        listening = false
        schedule()
    }

    func attach(_ id: UUID, emit: @escaping (String, [String: Any]) -> Void) {
        if owner != nil { scriptDetached() }
        unsuspend()
        owner = id
        self.emit = emit
    }

    func detach(_ id: UUID) {
        // A reloaded runtime can attach before the old one is destroyed.
        if owner == id { scriptDetached() }
    }

    /// Script went away. Nothing it was holding may keep running.
    private func scriptDetached() {
        emit = nil
        owner = nil
        release?.cancel()
        if camera.input == .holding { camera.handle(.cancelled) }
        publish()
    }

    // MARK: Observation

    private func observe() {
        withObservationTracking {
            _ = build()
            _ = camera.caption
        } onChange: {
            Task { @MainActor in
                let controller = CoreController.shared
                controller.observe()
                controller.schedule()
            }
        }
    }

    private func schedule() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let controller = CoreController.shared
                controller.scheduled = false
                controller.autoListen()
                controller.publish()
            }
        }
    }

    func sessionChanged(_ agreement: ProtocolAgreement?, legacy: Bool) {
        guard agreement != nil || legacy else {
            session = nil
            values = [:]
            schedule()
            return
        }
        let format = agreement?.capture ?? .v1
        session = BridgeSnapshot.Session(
            protocolVersion: agreement?.version ?? ProtocolOffer.legacyVersion,
            features: (agreement?.features ?? []).sorted(),
            macAppVersion: agreement?.peerAppVersion ?? "",
            legacy: legacy || agreement == nil,
            capture: .init(id: format.id, side: format.side, views: format.views, fps: format.framesPerSecond))
        schedule()
    }

    func settingsChanged(_ settings: PhoneSettings) {
        values = settings.values.filter { $0.value.isFinite }
        schedule()
    }

    func received(_ event: PhoneStreamEvent) {
        switch event {
        case let .began(phoneStarted, continuous): tracker.began(phoneStarted: phoneStarted, continuous: continuous)
        case .caption(let final): captionFinal = final
        case .preview(let on): session?.macPreview = on
        default: return
        }
        schedule()
    }

    private func publish() {
        if camera.paired { userConnected = false }
        var next = build()
        let link: BridgeReadingTracker.Link = switch camera.link {
        case .reading(let sharing): sharing ? .active : .ready
        case .starting: .starting
        case .finishing: .finishing
        default: .unavailable
        }
        let input: BridgeReadingTracker.Input = switch camera.input {
        case .idle: .idle
        case .holding: .holding
        case .locked: .locked
        case .disabled: .disabled
        }
        next.reading = tracker.update(link: link, input: input,
                                      continuousByDefault: session?.features.contains("continuous") ?? false,
                                      now: (Date().timeIntervalSince1970 * 1000).rounded())
        next.seq = snapshot.seq
        if next != snapshot || snapshot.seq == 0 {
            next.seq += 1
            snapshot = next
            CoreCache.shared.store(next)
            emit?("onSnapshot", BridgeJSON.object(next))
        }
        let empty = camera.caption.isEmpty
        let text = BridgeCaption(readingId: empty ? nil : tracker.latestID,
                                 text: camera.caption, final: !empty && captionFinal)
        if text != caption {
            caption = text
            CoreCache.shared.store(text)
            emit?("onCaption", BridgeJSON.object(text))
        }
        if camera.input != .holding { release?.cancel() }
        consent.update()
    }

    private func build() -> BridgeSnapshot {
        var s = BridgeSnapshot()
        s.app = app
        s.policy = policy
        switch camera.state {
        case .idle: s.capture.state = "idle"
        case .requesting: s.capture.state = "requesting"
        case .running: s.capture.state = "running"
        case .denied: s.capture.state = "denied"
        case .unsupported: s.capture.state = "unsupported"
        case .interrupted: s.capture.state = "interrupted"
        case .failed(let message):
            s.capture.state = "failed"
            s.capture.error = message
        }
        s.capture.tracked = camera.tracked
        _ = camera.input

        switch camera.link {
        case .stopped: s.link.state = "stopped"
        case .listening: s.link.state = "listening"
        case .connected: s.link.state = "connected"
        case .pairing: s.link.state = "pairing"
        case .reconnecting: s.link.state = "reconnecting"
        case .restoring: s.link.state = "restoring"
        case .starting: s.link.state = "starting"
        case .finishing: s.link.state = "finishing"
        case .confirm: s.link.state = "confirm"
        case .reading: s.link.state = "reading"
        case .compare: s.link.state = "compare"
        case .failed(let message):
            s.link.state = "failed"
            s.link.failure = failure(message)
        case .updateRequired(let refusal):
            s.link.state = "updateRequired"
            s.link.updateRequired = .init(device: refusal.device == .phone ? "phone" : "mac",
                                          message: refusal.message, hasStoreLink: refusal.appStore != nil)
        }
        s.link.hasPeer = camera.link.hasPeer
        s.link.connected = camera.paired
        s.link.reconnecting = camera.reconnecting

        s.pairing.macs = camera.savedMacs.map { .init(id: $0.id, name: $0.name) }
        s.pairing.remembersMac = camera.remembersMac
        s.pairing.paused = camera.paused
        s.pairing.discovering = camera.discovering
        s.pairing.searching = camera.searching
        s.pairing.skippedMac = camera.skippedMac
        s.pairing.waitingForSavedMac = camera.waitingForSavedMac
        s.pairing.canResumeSavedMac = camera.canResumeSavedMac
        if let prompt = camera.prompt {
            s.pairing.prompt = .init(id: prompt.request.uuidString, macName: prompt.macName, code: prompt.code,
                                     approvedHere: camera.approvedPrompt, approvedOnMac: prompt.approved,
                                     replacesSavedMac: camera.replaces(prompt.macName))
        }
        if let issue = camera.storageIssue {
            s.pairing.storageIssue = .init(code: issue.contains("remove") ? "forgetFailed" : "saveFailed", message: issue)
        }
        s.session = camera.paired ? session : nil
        s.settings = .init(values: values, notice: camera.notice)
        return s
    }

    private func failure(_ message: String) -> BridgeSnapshot.Failure {
        let code = switch message {
        case StreamState.localNetworkDenied: "localNetworkDenied"
        case StreamState.cancelledOnMac: "cancelledOnMac"
        case StreamState.pairingTimedOut: "pairingTimedOut"
        case StreamState.pairingInterrupted: "pairingInterrupted"
        case StreamState.pairingFailed: "pairingFailed"
        case StreamState.setupFailed: "setupFailed"
        default: message.hasPrefix("Too many pairing attempts") ? "tooManyAttempts" : "other"
        }
        var result = BridgeSnapshot.Failure(code: code, message: message)
        if code == "tooManyAttempts" {
            // Keep the first estimate so the snapshot stays stable.
            if let previous = snapshot.link.failure, previous.message == message { return previous }
            result.retryAfterMs = PairingLimiter.shared.wait().map { ($0 * 1000).rounded() }
        }
        return result
    }

    // MARK: Commands

    var interacted: Bool {
        touches.gate.recent(at: now, assistive: TouchObserver.assistive)
    }

    private func run(_ work: () -> Bool) -> Bool {
        guard !suspended else { return false }
        let result = work()
        publish()
        return result
    }

    func discover() -> Bool {
        run {
            // Adding a Mac leaves the current one. Cancelling returns to it.
            if camera.paired && camera.input != .holding && camera.input != .locked { camera.stop() }
            guard !camera.tracking, camera.state != .requesting else { return false }
            userConnected = true
            camera.discoverMac()
            return true
        }
    }

    func retry() -> Bool {
        run {
            guard !camera.tracking, camera.state != .requesting else { return false }
            if camera.remembersMac && !camera.discovering && (camera.paused || !policy.autoReconnect) {
                guard interacted else { return false }
            }
            userConnected = true
            camera.start()
            return true
        }
    }

    func resume() -> Bool {
        run {
            guard camera.canResumeSavedMac, interacted else { return false }
            userConnected = true
            camera.resumeSavedMac()
            return true
        }
    }

    func connect(_ id: String) -> Bool {
        run {
            guard interacted else { return false }
            userConnected = true
            return camera.connect(to: id)
        }
    }

    func disconnect() -> Bool {
        run {
            userConnected = false
            camera.disconnect()
            // Cancelling a search would otherwise reconnect to the saved Mac unasked.
            if !policy.autoReconnect && camera.remembersMac && !camera.paused { camera.disconnect() }
            return true
        }
    }

    func decline(_ id: String) -> Bool {
        run {
            guard let request = UUID(uuidString: id), camera.prompt?.request == request,
                  !camera.approvedPrompt else { return false }
            camera.declineMac(request)
            return true
        }
    }

    /// Only native consent controls call this.
    func approve(_ request: UUID) -> Bool {
        run {
            camera.allowPairing(request)
            return camera.approvedPrompt
        }
    }

    func forget() async -> Bool { await forget(camera.savedMacs.first?.id) }

    func forget(_ id: String?) async -> Bool {
        let mac = camera.savedMacs.first { $0.id == id }
        guard camera.remembersMac, id == nil || mac != nil,
              let host = Self.presenter(), !(host is UIAlertController) else { return false }
        let title = mac.map { "Forget \($0.name)?" } ?? "Forget this Mac?"
        let confirmed = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            let alert = UIAlertController(title: title, message: nil,
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done.resume(returning: false) })
            alert.addAction(UIAlertAction(title: "Forget Mac", style: .destructive) { _ in done.resume(returning: true) })
            host.present(alert, animated: true)
        }
        guard confirmed else { return false }
        return run {
            guard let id else {
                userConnected = false
                camera.forgetMac()
                return !camera.remembersMac
            }
            if camera.savedMacs.first?.id == id { userConnected = false }
            camera.forgetMac(id)
            return !camera.savedMacs.contains { $0.id == id }
        }
    }

    func dismissIssue() {
        camera.storageIssue = nil
        publish()
    }

    func startReading(hold: Bool) -> Bool {
        run {
            guard camera.input == .idle,
                  touches.gate.authorizeStart(hold: hold, at: now, assistive: TouchObserver.assistive)
            else { return false }
            guard camera.beginReading(handsFree: !hold) else { return false }
            if hold && !touches.gate.touching { touchesReleased() }
            return true
        }
    }

    func lockReading() -> Bool {
        run {
            guard camera.input == .holding else { return false }
            camera.handle(.locked)
            return true
        }
    }

    func stopReading(discard: Bool) -> Bool {
        run {
            switch camera.input {
            case .holding: camera.handle(discard ? .cancelled : .ended)
            case .locked:
                if discard { camera.discardReading() } else { camera.handle(.stop) }
            case .idle, .disabled: return false
            }
            return true
        }
    }

    private func touchesReleased() {
        guard camera.input == .holding else { return }
        release?.cancel()
        release = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, self.camera.input == .holding else { return }
            self.camera.handle(.ended)
            self.publish()
        }
    }

    func setPolicy(autoDiscover: Bool?, autoReconnect: Bool?) -> BridgePolicy {
        if let autoDiscover { policy.autoDiscover = autoDiscover }
        if let autoReconnect { policy.autoReconnect = autoReconnect }
        policy.save(to: .standard)
        publish()
        return policy
    }

    func openSettings() async -> Bool {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return false }
        _ = disconnect()
        return await UIApplication.shared.open(url)
    }

    func openAppStore() async -> Bool {
        var link = UpdateRequirement.appStoreLink(UpdateRequirement.configuredAppStore)
        if case .updateRequired(let refusal) = camera.link { link = refusal.appStore ?? link }
        guard let url = link ?? URL(string: "itms-apps://apps.apple.com") else { return false }
        return await UIApplication.shared.open(url)
    }

    func open(_ text: String) async -> Bool {
        guard interacted, let url = URL(string: text), BridgeEgress.isLink(url) else { return false }
        return await UIApplication.shared.open(url)
    }

    func share(_ text: String) -> Bool {
        guard interacted, !text.isEmpty, let host = Self.presenter() else { return false }
        host.present(UIActivityViewController(activityItems: [text], applicationActivities: nil), animated: true)
        return true
    }

    private static var windows: [UIWindow] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
    }

    static func keyWindow() -> UIWindow? {
        let normal = windows.filter { $0.windowLevel == .normal && !$0.isHidden }
        return normal.first { $0.isKeyWindow } ?? normal.first ?? windows.first
    }

    static func presenter() -> UIViewController? {
        var top = keyWindow()?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
