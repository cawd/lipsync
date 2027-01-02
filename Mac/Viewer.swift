import Foundation
import SystemConfiguration
import Observation
import Synchronization

private protocol CaptureReceiver: ReadingReceiver {
    func start()
    func stop()
}

extension USBReceiver: CaptureReceiver {}
extension NearbyReceiver: CaptureReceiver {}
extension NearbyReceiver: PairingReceiver {}

@MainActor @Observable
final class Viewer {
    let reading: ReadingSession
    private let defaults: UserDefaults
    private let socketPath: String
    /// New pairings use the committed six-digit exchange. The development
    /// Clip preview and older tests keep the original one.
    let findsNearby: Bool
    #if LIPSYNC_LOOPBACK_TEST || LIPSYNC_CLIP_PREVIEW || LIPSYNC_MESH_PHONE
    static let defaultFindsNearby = false
    #else
    static let defaultFindsNearby = true
    #endif

    init(reading: ReadingSession? = nil, defaults: UserDefaults = .standard,
         socketPath: String = "/var/run/usbmuxd", findsNearby: Bool = Viewer.defaultFindsNearby) {
        self.findsNearby = findsNearby
        self.defaults = defaults
        self.socketPath = socketPath
        #if LIPSYNC_MESH_PHONE
        self.reading = reading ?? ReadingSession(legacyMeshPhone: true, historyURL: ReadingSession.localHistory)
        #else
        self.reading = reading ?? ReadingSession(historyURL: ReadingSession.localHistory, pairingStore: PairingKeychain())
        #endif
        self.reading.onLinkChanged = { [weak self] linked in
            if linked { self?.joinedSince = .now } else { self?.wentAway() }
        }
        if findsNearby {
            var name = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
            // The iPhone replaces a saved Mac of the same name, so a preview needs its own.
            if Bundle.main.bundleIdentifier?.hasSuffix(".preview") == true {
                name = "Preview: " + name
            }
            self.reading.macIdentity = MacIdentity(name: name)
        }
    }

    private(set) var link = USBState.disconnected
    private(set) var frame = FaceFrame.absent(at: 0)
    private(set) var tracked = false
    private(set) var nearby = false
    private(set) var compactMotion: LipMotion.Response?
    private(set) var searching = false
    var showingSetup = false {
        didSet { if !showingSetup { replacing = false } }
    }
    @ObservationIgnored private var replacing = false
    var setupNearby = true
    private var offerClip = false
    private static let pausePreference = "LipSync.phonePaused"
    private(set) var phonePaused = false {
        didSet { defaults.set(phonePaused, forKey: Self.pausePreference) }
    }
    var previewRequested = false {
        didSet { reading.requestPreview(needsMesh) }
    }
    private var needsMesh: Bool { previewRequested || output != nil }
    @ObservationIgnored private var topology = [UInt16]()
    @ObservationIgnored private var lastArrival = ContinuousClock.now
    @ObservationIgnored private var receiver: (any CaptureReceiver)?
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    private let output = MeasurementStream.requested()
    /// When the current connection became ready.
    @ObservationIgnored private(set) var readySince = ContinuousClock.now
    /// When this Mac began waiting for its iPhone. Probing nearby iPhones
    /// leaves it alone. Only the end of a proven connection or a route the
    /// user starts begins a new wait.
    private(set) var awaySince = ContinuousClock.now
    /// When a proven connection ended that wait.
    @ObservationIgnored private(set) var joinedSince: ContinuousClock.Instant?

    private func wentAway() {
        awaySince = .now
        joinedSince = nil
    }

    private enum Event: Sendable {
        case state(USBState)
        case frame(FaceFrame, ContinuousClock.Instant)
        case reading(Data, ContinuousClock.Instant)
        case overrun
        case exhausted
        case resume(Bool)
    }

    /// Coalesce only adjacent mesh updates on the same track. A reading record,
    /// tracking change or connection boundary must stay in arrival order.
    private final class Inbox: Sendable {
        let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let pending = Mutex<[Event]>([])

        func push(_ event: Event) {
            pending.withLock { queue in
                if case .overrun = queue.last { return }
                if case .frame(let old, _) = queue.last, case .frame(let new, _) = event,
                   old.isTracked == new.isTracked, old["fitGeneration"] == new["fitGeneration"] {
                    queue.removeLast()
                }
                // A 25 Hz hold alternates samples and mesh updates. Absorb
                // a brief main-thread stall without dropping channel records.
                if queue.count == 128 { queue = [.overrun] }
                else { queue.append(event) }
            }
            wake.yield()
        }

        func drain() -> [Event] {
            pending.withLock { queue in
                defer { queue = [] }
                return queue
            }
        }
    }

    /// A first launch shouldn't trigger a local network prompt by itself.
    func launch(offerClip: Bool = false) {
        #if LIPSYNC_MESH_PHONE
        start()
        #else
        self.offerClip = offerClip
        if defaults.bool(forKey: Self.pausePreference) {
            phonePaused = reading.remembersPhone
            if phonePaused {
                nearby = true
                return
            }
        }
        #if LIPSYNC_CLIP_PREVIEW
        if offerClip {
            if savedPreview != nil { reconnectPreview() }
            else { presentSetup() }
            return
        }
        #endif
        if reading.remembersPhone && !offerClip {
            start(nearby: true)
        } else {
            presentSetup()
        }
        #endif
    }

    // Stop the receiver itself so its network retries can't undo a deliberate
    // disconnect. Preserve the authenticated route and the saved credential.
    func disconnectPhone() {
        guard !showingSetup, [.ready, .recording, .finishing, .decoding].contains(reading.phase) else { return }
        phonePaused = reading.remembersPhone
        reading.quietDisconnect = true
        stop()
        reading.quietDisconnect = false
    }

    func reconnectPhone() {
        guard phonePaused, !showingSetup, reading.phase == .off else { return }
        phonePaused = false
        #if LIPSYNC_CLIP_PREVIEW
        if offerClip {
            if savedPreview != nil { reconnectPreview() }
            else { presentSetup() }
            return
        }
        #endif
        start(nearby: !offerClip)
    }

    /// Looks for the saved iPhone again after the reader couldn't start,
    /// even while an automatic retry is loading.
    func retryReader() {
        guard reading.readerFailed, !showingSetup, !phonePaused, [.off, .preparing].contains(reading.phase) else { return }
        stop()
        start(nearby: true)
    }

    func presentSetup() {
        guard reading.phase == .off || reading.phase == .ready else { return }
        #if LIPSYNC_CLIP_PREVIEW
        if offerClip {
            // A new QR launch replaces the Clip process. Never present it
            // while a session is ready, even if the UI action raced a resume.
            guard reading.phase == .off else { return }
            stop()
            showingSetup = true
            searching = false
            setupNearby = false
            return
        }
        #endif
        showingSetup = true
        // An invocation link lets a first-time user scan and connect from
        // the phone alone. Leave an existing user's active route untouched.
        setupNearby = !offerClip || (reading.remembersPhone && (nearby || reading.phase != .off))
        if !setupNearby { connect() }
    }

    func showPairing() {
        // A new phone on USB can request a code while a returning user is
        // choosing how to connect. Show the request on the same setup page.
        if !searching {
            setupNearby = nearby
            showingSetup = true
            searching = true
        }
    }

    func connect() {
        guard showingSetup, [.off, .ready].contains(reading.phase) else { return }
        #if LIPSYNC_CLIP_PREVIEW
        if offerClip { presentSetup(); return }
        #endif
        // A saved iPhone that was only away may still be waiting for this Mac.
        // Leaving a connected or paused one asks for a different iPhone.
        let resumes = reading.remembersPhone && reading.phase == .off && !phonePaused && !replacing
        replacing = !resumes && reading.remembersPhone
        stop()
        searching = true
        if findsNearby && setupNearby {
            reading.seekPhone()
            start(nearby: true, seeks: true, resumes: resumes)
            return
        }
        reading.startPairingSearch()
        start(nearby: setupNearby)
    }

    var usesNearbySetup: Bool {
        #if LIPSYNC_CLIP_PREVIEW
        if offerClip { return false }
        #endif
        return findsNearby && setupNearby && showingSetup
    }

    /// Opening setup starts looking at once, unless that would cut off a
    /// connected iPhone.
    /// Whether the window holding the setup page can be seen.
    @ObservationIgnored var setupOnScreen: () -> Bool = { true }

    var wantsSearch: Bool { usesNearbySetup && !searching && reading.phase == .off }

    #if LIPSYNC_CLIP_PREVIEW
    private static let previewPreference = "LipSync.previewDestination"
    @ObservationIgnored private var setupExpiry: Task<Void, Never>?

    // The address is a routing hint only. Authentication still requires the
    // Keychain credential and a new, mutually verified reading channel.
    private var savedPreview: ClipPreview.Destination? {
        guard reading.remembersPhone,
              let stored = defaults.dictionary(forKey: Self.previewPreference),
              let host = stored["host"] as? String, NearbyReceiver.isPrivateHost(host),
              let number = stored["port"] as? Int,
              let port = UInt16(exactly: number), port >= 49152 else { return nil }
        return ClipPreview.Destination(host: host, port: port)
    }

    func reconnectPreview() {
        guard offerClip, !phonePaused, !showingSetup, !searching, reading.phase == .off,
              !reading.reconnecting, link != .connected, link != .waitingForConnect,
              let destination = savedPreview else { return }
        stop()
        start(nearby: true, direct: (destination.host, destination.port))
    }

    func connectPreview(_ destination: ClipPreview.Destination) {
        guard offerClip, showingSetup, !searching, reading.phase == .off else { return }
        ClipCode.preview.stop()
        stop()
        setupNearby = true
        searching = true
        if let key = destination.setupKey {
            // Network retries share the original deadline. Cancel the entire
            // route on expiry before allowing any other connection method.
            let deadline = ContinuousClock.now + .seconds(150)
            reading.startClipSetup(key: key, deadline: deadline)
            setupExpiry = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled, searching else { return }
                stop()
                link = .error("Connection timed out. Scan again.")
            }
        } else {
            reading.startPairingSearch()
        }
        start(nearby: true, direct: (destination.host, destination.port))
    }
    #endif

    func cancelSetup(dismiss: Bool) {
        if searching {
            reading.cancelSeeking()
            stop()
            searching = false
        }
        #if LIPSYNC_CLIP_PREVIEW
        if offerClip {
            setupNearby = false
            showingSetup = !dismiss
            if dismiss, receiver == nil { reconnectPreview() }
            return
        }
        #endif
        // Stay on the chooser after Cancel. Only resume the previous route
        // once the user actually returns to the workspace.
        if dismiss, !phonePaused, receiver == nil, reading.remembersPhone {
            start(nearby: !offerClip)
        }
        if !dismiss { setupNearby = true }
        showingSetup = !dismiss
    }

    func forgetPhone() {
        reading.forgetPhone()
        if !reading.remembersPhone {
            phonePaused = false
            #if LIPSYNC_CLIP_PREVIEW
            defaults.removeObject(forKey: Self.previewPreference)
            #endif
            stop()
        }
    }

    /// Pairing belongs to the app, independent of any visible window or panel.
    private func start(nearby: Bool = false, direct: (host: String, port: UInt16)? = nil, seeks: Bool = false,
                       resumes: Bool = false) {
        guard receiver == nil else { return }
        self.nearby = nearby
        wentAway()
        let inbox = Inbox()
        let onState: @Sendable (USBState) -> Void = { inbox.push(.state($0)) }
        let onReading: @Sendable (Data) -> Void = { inbox.push(.reading($0, .now)) }
        let receiver: any CaptureReceiver
        if nearby {
            receiver = NearbyReceiver(direct: direct, autoResume: direct != nil && !searching, seeks: seeks,
                                      resumes: resumes, onResume: { inbox.push(.resume($0)) },
                                      onExhausted: { inbox.push(.exhausted) },
                                      onState: onState, onReading: onReading)
        } else {
            receiver = USBReceiver(socketPath: socketPath,
                onFrame: { inbox.push(.frame($0, .now)) }, onState: onState, onReading: onReading)
        }
        self.receiver = receiver
        reading.receiver = receiver
        reading.nearby = nearby
        reading.onNearbyUpdate = { [weak self] message, arrival in
            try self?.apply(message, arrival: arrival)
        }
        reading.onSearchEnded = { [weak self] in self?.closeRoute() }
        reading.showsPairingCode = { [weak self] in
            self.map { $0.showingSetup && $0.searching && $0.setupOnScreen() } ?? false
        }
        reading.onReady = { [weak self] in
            guard let self else { return }
            self.readySince = .now
            (self.receiver as? NearbyReceiver)?.finishedSeeking()
            if self.phonePaused { self.phonePaused = false }
            #if LIPSYNC_CLIP_PREVIEW
            self.setupExpiry?.cancel()
            self.setupExpiry = nil
            if let direct, self.reading.remembersPhone, self.reading.pairingIssue == nil {
                self.defaults.set(["host": direct.host, "port": Int(direct.port)], forKey: Self.previewPreference)
                (self.receiver as? NearbyReceiver)?.authenticated()
            }
            #endif
            if self.searching { self.showingSetup = false }
            self.searching = false
            self.reading.requestPreview(self.needsMesh)
        }
        listener = Task { [weak self] in
            for await _ in inbox.signals {
                guard !Task.isCancelled, let self else { return }
                for event in inbox.drain() {
                    guard !Task.isCancelled else { return }
                    consume(event)
                }
            }
        }
        receiver.start()
    }

    /// Ends the route and leaves the reason on screen.
    private func closeRoute() {
        listener?.cancel()
        listener = nil
        receiver?.stop()
        receiver = nil
        reading.receiver = nil
        link = .disconnected
    }

    func stop() {
        #if LIPSYNC_CLIP_PREVIEW
        setupExpiry?.cancel()
        setupExpiry = nil
        #endif
        listener?.cancel()
        listener = nil
        receiver?.stop()
        receiver = nil
        reading.disconnected()
        reading.endPairingSearch()
        reading.receiver = nil
        link = .disconnected
        topology.removeAll()
        clearFace()
    }

    private func apply(_ message: ReadingMessage, arrival: ContinuousClock.Instant) throws {
        switch message {
        case let .tracking(_, generation, activity, opening, lateral):
            guard arrival.duration(to: .now) < trackingTimeout else { return clearFace() }
            lastArrival = arrival
            if frame.isTracked { frame = .absent(at: 0) }
            compactMotion = .init(activity: Double(activity), opening: opening, lateral: lateral)
            reading.trackGeneration(generation)
            if tracked != (generation != nil) { setTracked(generation != nil) }
        case let .mesh(packet):
            let size = try FaceWire.payloadSize(packet.prefix(FaceWire.headerSize))
            guard size == packet.count - FaceWire.headerSize else { throw CocoaError(.fileReadCorruptFile) }
            let next = try FaceWire.decode(Data(packet.dropFirst(FaceWire.headerSize)), topology: &topology)
            // An in-flight delta can still depend on the previous topology.
            if needsMesh { consume(.frame(next, arrival)) }
        default: break
        }
    }

    private func consume(_ event: Event) {
        switch event {
        case .overrun:
            reading.disconnected()
            receiver?.resetConnection()
            link = .error("The stream fell behind. Reconnecting")
            clearFace()
        case .resume(let reached):
            reading.awaitSavedPhone(reached)
        case .exhausted:
            reading.noOtherPhone()
        case .reading(let payload, let arrival):
            reading.receive(payload, arrival: arrival)
        case .state(let state):
            link = state
            if state != .connected {
                topology.removeAll()
                let sought = reading.seeksPhone
                reading.disconnected()
                if sought {
                    if state == .waitingForConnect { reading.greetPhone() }
                    clearFace()
                    return
                }
                // A drop during reader warm-up invalidates both approvals.
                // A fresh handshake is still welcome while setup is open.
                if searching && nearby && reading.message == ReadingSession.connectionEnded {
                    reading.startPairingSearch()
                }
                clearFace()
            }
        case .frame(let next, let arrival):
            if link != .connected { link = .connected }
            guard arrival.duration(to: .now) < trackingTimeout else {
                if tracked { clearFace() }
                return
            }
            lastArrival = arrival
            compactMotion = nil
            frame = next
            reading.track(next)
            output?.submit(next)
            if next.isTracked != tracked { setTracked(next.isTracked) }
        }
    }

    /// Silence after which a face counts as gone. The phone reports a lost
    /// face itself, so this only catches a stalled stream. Peer-to-peer Wi-Fi
    /// delivers in bursts about half a second apart. Phones that bridge gaps
    /// can ride those out. Older phones and USB keep the short limit.
    private var trackingTimeout: Duration {
        nearby && reading.agreement?.supports(.continuous) == true ? .seconds(2) : .milliseconds(250)
    }

    private func clearFace() {
        compactMotion = nil
        let wasTracked = frame.isTracked
        frame = .absent(at: 0)
        setTracked(false)
        reading.track(frame)
        if wasTracked { output?.submit(frame) }
    }

    private func setTracked(_ value: Bool) {
        tracked = value
        watchdog?.cancel()
        watchdog = nil
        guard value else { return }
        watchdog = Task { [weak self] in
            while let arrival = self?.lastArrival, let timeout = self?.trackingTimeout {
                do { try await Task.sleep(until: arrival + timeout, clock: .continuous) }
                catch { return }
                guard !Task.isCancelled else { return }
                if self?.lastArrival == arrival {
                    self?.clearFace()
                    return
                }
            }
        }
    }
}

/// What the workspace shows while no iPhone is connected.
enum IdleConnection: Equatable {
    case unpaired, waiting, paused, reconnecting
    case failed(String)

    @MainActor static func state(link: USBState, nearby: Bool, remembers: Bool, paused: Bool,
                      reconnecting: Bool, message: String?) -> IdleConnection? {
        if paused { return .paused }
        let reason = message == ReadingSession.connectionEnded ? nil : message
        if (!remembers && link == .disconnected) || (nearby && !reconnecting && link == .connected) {
            return reason.map(IdleConnection.failed) ?? .unpaired
        }
        guard nearby, remembers else { return nil }
        if reconnecting { return .reconnecting }
        if case .error(let issue) = link { return .failed(issue) }
        return .waiting
    }
}

extension Viewer {
    var idleConnection: IdleConnection? {
        guard findsNearby else { return nil }
        if phonePaused { return .paused }
        guard reading.phase == .off, reading.updateRequired == nil else { return nil }
        return .state(link: link, nearby: nearby, remembers: reading.remembersPhone, paused: false,
                      reconnecting: reading.reconnecting, message: reading.message)
    }
}
