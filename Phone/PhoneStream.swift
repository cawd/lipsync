import Foundation
import Network
import Synchronization
#if !APPCLIP
import dnssd
#endif

enum StreamState: Equatable, Sendable {
    static let setupFailed = "Scan the code on your Mac again."
    static let localNetworkDenied = "Allow Local Network access for LipSync in Settings."
    static let cancelledOnMac = "Pairing was cancelled on your Mac."
    static let pairingTimedOut = "Pairing timed out. Try again."
    static let pairingInterrupted = "The connection was interrupted. Try again."
    static let pairingFailed = "Your Mac couldn’t finish pairing. Check your Mac and try again."

    case stopped, listening, connected, failed(String)
    case pairing, reconnecting, restoring(UUID), starting, finishing
    case confirm(code: String, request: UUID)
    case reading(sharing: Bool)
    case updateRequired(UpdateRequirement)
    /// Committed pairing. `approved` means the user clicked Pair on the Mac.
    case compare(PairingPrompt)

    var hasPeer: Bool {
        switch self {
        case .connected, .pairing, .reconnecting, .restoring, .confirm, .compare, .reading, .starting, .finishing: true
        default: false
        }
    }
}

struct PairingPrompt: Equatable, Sendable {
    let request: UUID
    let macName: String
    let code: String
    var approved = false
}

/// A Clip launch has exactly one short-lived setup key. A retry must prove
/// possession of that same key again before it can publish .restoring.
struct ScanApproval {
    private(set) var granted = false
    private var receivedFrame = false
    private var compared: UUID?

    mutating func allow(_ request: UUID, on link: StreamState) {
        if case .compare(let prompt) = link, prompt.request == request {
            granted = true
            compared = request
            return
        }
        guard link == .restoring(request), PhoneStream.hasSetupKey else { return }
        granted = true
    }

    func approves(_ request: UUID) -> Bool { granted && receivedFrame && compared == request }

    mutating func cameraStopped() { receivedFrame = false }
    mutating func cameraReady() { receivedFrame = true }

    var canResume: Bool { granted && receivedFrame && PhoneStream.hasSetupKey }
}

/// Observers for the scriptable iPhone interface. All are inert by default.
/// They run on the stream queue, before the matching state or caption
/// callback, and must return quickly.
struct PhoneStreamHooks: Sendable {
    /// Added to the features offered in negotiation. List `jsChannel` to
    /// open the script channel; only valid `js.` names are added besides it.
    var extraFeatures: [String] = []
    /// More `js.` features, read at each negotiation.
    var currentFeatures: @Sendable () -> [String] = { [] }
    /// Once when a session is ready, and with `(nil, false)` when it ends.
    var onSession: @Sendable (ProtocolAgreement?, _ legacy: Bool) -> Void = { _, _ in }
    var onSettings: @Sendable (PhoneSettings) -> Void = { _ in }
    /// One record with a tag from 200 to 255 on a session with `jsChannel`.
    var onExtension: @Sendable (UInt8, Data) -> Void = { _, _ in }
    var onEvent: @Sendable (PhoneStreamEvent) -> Void = { _ in }
}

enum PhoneStreamEvent: Equatable, Sendable {
    case began(phoneStarted: Bool, continuous: Bool)
    case ended
    case caption(final: Bool)
    case preview(Bool)
    case stats(fps: Double, samples: Int, dropped: Int, queued: Int)
}

/// One listener at a time. USB uses the phone's loopback interface.
/// Nearby only sends authenticated sensor records.
final class PhoneStream: Sendable {
    #if !APPCLIP
    static let hasSetupKey = false
    #endif
    #if APPCLIP
    // Only the Xcode preview supplies a Mac and port. The Clip accepts
    // incoming Wi-Fi connections, never browsing or advertising a service.
    private struct PreviewRoute: Sendable {
        let address: Data
        let port: NWEndpoint.Port

        init?(host: String?, port: String?) {
            guard let host, let ip = IPv4Address(host), isPrivate(ip.rawValue),
                  let port, let number = UInt16(port), number >= 1024,
                  let endpoint = NWEndpoint.Port(rawValue: number) else { return nil }
            address = ip.rawValue
            self.port = endpoint
        }

        var settings: [String: String] {
            ["address": address.map(String.init).joined(separator: "."), "port": String(port.rawValue)]
        }
    }

    private static let routeKey = "LipSync.previewRoute.v1"
    private static let requestedRoute: PreviewRoute? = {
        let environment = ProcessInfo.processInfo.environment
        guard environment["LIPSYNC_PREVIEW_USB"] != "1" else { return nil }
        return PreviewRoute(host: environment["LIPSYNC_PREVIEW_MAC"], port: environment["LIPSYNC_PREVIEW_PORT"])
    }()

    // A remembered address only narrows the listener. A fresh authenticated
    // handshake is still required before resuming the camera or sending data.
    private static let preview: PreviewRoute? = {
        if let requestedRoute { return requestedRoute }
        let environment = ProcessInfo.processInfo.environment
        guard environment["LIPSYNC_PREVIEW_USB"] != "1",
              environment["LIPSYNC_PREVIEW_MAC"] == nil, environment["LIPSYNC_PREVIEW_PORT"] == nil,
              let saved = UserDefaults.standard.dictionary(forKey: routeKey) as? [String: String],
              (try? PairingKeychain().load()) != nil else { return nil }
        return PreviewRoute(host: saved["address"], port: saved["port"])
    }()

    static var previewRequested: Bool { requestedRoute != nil }
    static var previewWireless: Bool { preview != nil }

    // The development Mac delivers this separately from the QR URL. Share
    // its lifetime across replacement streams, but never persist it.
    private static let setup = Mutex<Data?>({
        guard previewRequested, let hex = ProcessInfo.processInfo.environment["LIPSYNC_SETUP_KEY"] else { return nil }
        return SetupKey.decode(hex) ?? Data()
    }())
    private static let setupDeadline = ContinuousClock.now + .seconds(150)
    static var hasSetupKey: Bool { setup.withLock { $0 != nil } && .now < setupDeadline }
    static func discardSetupKey() { setup.withLock { $0 = nil } }

    static func forgetPreview() {
        UserDefaults.standard.removeObject(forKey: routeKey)
    }

    private static func isPrivate(_ address: Data) -> Bool {
        address[0] == 10 || (address[0] == 172 && (16...31).contains(address[1])) ||
            (address[0] == 192 && address[1] == 168)
    }

    private static let probing = previewWireless &&
        ProcessInfo.processInfo.environment["LIPSYNC_CLIP_PROBE"] == "1"

    // Opt-in devicectl console check. Do not log codes, frames or captions.
    private static func logProbe(_ event: String) {
        FileHandle.standardError.write(Data("LipSync Wi-Fi \(event)\n".utf8))
    }

    private static func probe(_ phase: StreamState) {
        switch phase {
        case .listening:
            logProbe("listening")
            var head: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&head) == 0, let head else { return }
            defer { freeifaddrs(head) }
            var entry: UnsafeMutablePointer<ifaddrs>? = head
            while let item = entry?.pointee {
                entry = item.ifa_next
                guard String(cString: item.ifa_name) == "en0", let sa = item.ifa_addr,
                      sa.pointee.sa_family == AF_INET else { continue }
                var ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                let bytes = withUnsafeBytes(of: &ip) { Data($0) }
                if isPrivate(bytes) { logProbe(bytes.map(String.init).joined(separator: ".")) }
            }
        case .connected, .reconnecting: logProbe("connected")
        case .failed, .updateRequired: logProbe("failed")
        case .reading(sharing: false): logProbe("ready")
        case .reading(sharing: true): logProbe("begin")
        default: break
        }
    }

    private static func matchesPreviewMac(_ endpoint: NWEndpoint) -> Bool {
        guard let preview else { return false }
        switch endpoint {
        case .hostPort(.ipv4(let ip), _): return ip.rawValue == preview.address
        case .hostPort(.ipv6(let ip), _): return ip.isIPv4Mapped && ip.asIPv4?.rawValue == preview.address
        default: return false
        }
    }
    #endif

    private struct Hold {
        let id: UInt64
        // Only a local token crosses the AR queue, so an old callback cannot
        // leak into a later session even if a peer reuses the same hold ID.
        let token: UInt64
        let phoneStarted: Bool
        var deadline = DispatchTime.now() + .seconds(8)
        var sampleLimit: UInt64 = 200
        // Sensor timestamps only detect interior gaps. Also bound the wait
        // before the first pair and after the last pair at release.
        var nextPairBy = DispatchTime.now() + .milliseconds(200)
        var sequence: UInt64 = 0
        var firstTimestamp: Double?
        var timestamp: Double?
        var fit: UInt16?
        var inFlight = 0
        var continuous = false
        var locked = false
        // Recent timestamps of the current uninterrupted run.
        var recent = [Double]()
        var format = CaptureFormat.v1
        var settings = PhoneSettings()
        var acceptsPerHold = true
        var dropped = 0
        var lastDrop = -Double.infinity
        var reported: DispatchTime?

        var usableCadence: Bool {
            let slowest = settings[.minimumFramesPerSecond]
            if continuous {
                guard sequence > 0 else { return false }
                guard let first = recent.first, let last = recent.last else { return true }
                return last - first <= Double(recent.count - 1) / slowest + 0.04
            }
            guard sequence > 0, let firstTimestamp, let timestamp else { return false }
            // Allow one dropped 25 Hz slot plus small jitter, but never pass
            // a sustained slow capture to the reader as normal-speed motion.
            return timestamp - firstTimestamp <= Double(sequence - 1) / slowest + 0.04
        }

        // Two seconds of samples ride out a brief Wi-Fi stall.
        var inFlightLimit: Int { continuous ? Int(settings[.queuedSamples]) : 4 }

        mutating func extendLease() {
            let seconds = settings[.leaseSeconds]
            deadline = .now() + .milliseconds(Int(seconds * 1000))
            sampleLimit = sequence + UInt64(seconds * Double(format.framesPerSecond))
        }
    }

    private struct Session {
        var listener: NWListener?
        var nearby = false
        var peer: NWConnection?
        var ready = false
        var preview = false
        var motion = LipMotion()
        var needsTopology = true
        var sending = false
        var pending: FaceFrame?
        var channel: ReadingChannel?
        var autoConnect = true
        var allowPairing = false
        var enrolling = false
        var resumeApproval: Data?
        var resumed: Data?
        var discovers = false
        var exchange: NearbyPairing?
        var prompt: PairingPrompt?
        var request: UUID?
        var startToken: UInt64?
        var released = false
        var lockPending = false
        var lostWhileStarting = false
        var continuousHold = false
        var hold: Hold?
        var settings = PhoneSettings()
        var refusal: UpdateRequirement?
        var phase = StreamState.stopped
        var deadline: DispatchTime?
        // Script channel. `observed` is set once hooks heard of this session.
        var observed = false
        var outbox: ScriptChannel.Outbox?
        var pumping = false
        var writing = false
        var blocked = false
        var credit = 4.0
        var credited = 0.0
        var latest: FaceFrame?
        var watches = false
        #if APPCLIP
        var trackingReported = false
        #endif
    }

    private let session = Mutex(Session())
    private let queue = DispatchQueue(label: "LipSync.PhoneStream", qos: .userInitiated)
    private let onState: @Sendable (StreamState) -> Void
    private let onCaption: @Sendable (String) -> Void
    private let pairingStore: (any PairingStore)?
    private let onStorageError: @Sendable () -> Void
    private let onNotice: @Sendable (String?) -> Void
    private let offer: ProtocolOffer
    private let limiter: PairingLimiter
    /// Macs the user said aren't theirs, until the user starts over.
    private let declined = Mutex(Set<Data>())
    private let hooks = Mutex<PhoneStreamHooks?>(nil)

    init(pairingStore: (any PairingStore)? = nil, onStorageError: @escaping @Sendable () -> Void = {},
         offer: ProtocolOffer = .current, onNotice: @escaping @Sendable (String?) -> Void = { _ in },
         limiter: PairingLimiter = .shared,
         onState: @escaping @Sendable (StreamState) -> Void,
         onCaption: @escaping @Sendable (String) -> Void) {
        self.pairingStore = pairingStore
        self.offer = offer
        self.limiter = limiter
        self.onNotice = onNotice
        self.onStorageError = onStorageError
        self.onState = onState
        self.onCaption = onCaption
    }

    deinit { close() }

    // MARK: Script channel

    /// Replaces the observers. Features apply from the next negotiation.
    func attach(_ next: PhoneStreamHooks) {
        hooks.withLock { $0 = next }
        session.withLock { $0.watches = true }
        queue.async { [weak self] in
            guard let self else { return }
            let (open, agreement, settings, preview) = session.withLock {
                ($0.observed, $0.channel?.agreement, $0.settings, $0.preview)
            }
            guard open else { return }
            next.onSession(agreement, agreement == nil)
            if settings != PhoneSettings() { next.onSettings(settings) }
            if preview { next.onEvent(.preview(true)) }
        }
    }

    /// Queues one optional record. False when refused; never disconnects.
    func sendExtension(tag: UInt8, body: Data) -> Bool {
        enqueue { $0.enqueue(tag: tag, body: body) }
    }

    /// Queues a whole encoded `ScriptChannel` message, or none of it.
    func sendChannel(_ payload: Data) -> Bool {
        enqueue { $0.enqueue(message: payload) }
    }

    /// Whether a message of about `bytes` would be queued now.
    func admitsChannel(_ bytes: Int) -> Bool { session.withLock { $0.outbox?.admits(bytes) == true } }

    /// The newest camera frame, kept only while observers are attached.
    func latestFrame() -> FaceFrame? { session.withLock { $0.latest } }

    private var observer: PhoneStreamHooks? { hooks.withLock { $0 } }

    private func emit(_ event: @autoclosure () -> PhoneStreamEvent) {
        if let observer { observer.onEvent(event()) }
    }

    /// A phone with no script interface doesn't offer the channel.
    private var offered: ProtocolOffer {
        let observer = observer
        let extra = observer?.extraFeatures ?? []
        var result = offer
        if !extra.contains(ProtocolFeature.jsChannel.rawValue) {
            result.features.removeAll { $0 == ProtocolFeature.jsChannel.rawValue }
        }
        return result.adding(scriptFeatures: extra + (observer?.currentFeatures() ?? []))
    }

    private func enqueue(_ admit: (inout ScriptChannel.Outbox) -> Bool) -> Bool {
        let (accepted, wake) = session.withLock { state -> (Bool, NWConnection?) in
            guard let peer = state.peer, state.outbox != nil, admit(&state.outbox!) else { return (false, nil) }
            guard !state.pumping else { return (true, nil) }
            state.pumping = true
            return (true, peer)
        }
        if let wake { queue.async { [weak self, weak wake] in if let wake { self?.pump(wake) } } }
        return accepted
    }

    private func observeSession() {
        guard let observer, let agreement = session.withLock({ state -> ProtocolAgreement?? in
            guard !state.observed, let channel = state.channel else { return nil }
            state.observed = true
            let agreement = channel.agreement
            if agreement?.supports(.jsChannel) == true { state.outbox = ScriptChannel.Outbox() }
            return .some(agreement)
        }) else { return }
        observer.onSession(agreement, agreement == nil)
    }

    private func endObservedSession() {
        let (open, holding) = session.withLock { state in
            defer { state.observed = false; state.outbox = nil }
            return (state.observed, state.hold != nil)
        }
        guard open, let observer else { return }
        if holding { observer.onEvent(.ended) }
        observer.onSession(nil, false)
    }

    private enum Pace { case idle, wait(Double), send(Data) }

    /// Releases channel records one at a time and only between samples.
    /// The window keeps a stalled link or a busy Mac from collecting more
    /// than a few of them in the Mac's inbox.
    private func pump(_ peer: NWConnection) {
        let now = ScriptChannel.now
        let pace = session.withLock { state -> Pace in
            guard state.peer === peer, !state.writing else { return .idle }
            guard state.outbox?.isEmpty == false else { state.pumping = false; return .idle }
            guard state.outbox?.windowOpen == true else { state.blocked = true; return .idle }
            let spacing = state.hold == nil ? 0.02 : 0.04
            let limit = state.hold == nil ? 4.0 : 1.0
            state.credit = min(limit, state.credit + (now - state.credited) / spacing)
            state.credited = now
            if let hold = state.hold, hold.inFlight > 0 { return .wait(0.005) }
            guard state.credit >= 1 else { return .wait((1 - state.credit) * spacing) }
            guard let record = state.outbox?.next(), let channel = state.channel,
                  channel.agreement?.supports(.jsChannel) == true else {
                state.outbox = nil
                state.pumping = false
                return .idle
            }
            guard let data = try? channel.packet(.unknown(tag: record.tag, body: record.body)) else {
                return .wait(spacing)
            }
            state.credit -= 1
            state.writing = true
            return .send(data)
        }
        switch pace {
        case .idle: break
        case .wait(let delay):
            queue.asyncAfter(deadline: .now() + delay) { [weak self, weak peer] in
                if let peer { self?.pump(peer) }
            }
        case .send(let data):
            peer.send(content: data, completion: .contentProcessed { [weak self, weak peer] error in
                guard let self, let peer else { return }
                if error != nil { self.disconnect(peer); return }
                self.session.withLock { if $0.peer === peer { $0.writing = false } }
                self.pump(peer)
            })
        }
    }

    private func stats(_ hold: Hold) -> PhoneStreamEvent {
        var fps = 0.0
        let window = hold.recent.suffix(hold.format.framesPerSecond + 1)
        if let first = window.first, let last = window.last, last > first {
            fps = Double(window.count - 1) / (last - first)
        } else if let first = hold.firstTimestamp, let last = hold.timestamp, last > first {
            fps = Double(hold.sequence - 1) / (last - first)
        }
        return .stats(fps: fps, samples: Int(hold.sequence), dropped: hold.dropped, queued: hold.inFlight)
    }

    // All transitions run on the stream queue. The UI can lag the socket,
    // so validate commands against this state before sending anything.
    private func publish(_ phase: StreamState, timeout: Int? = nil) {
        #if APPCLIP
        if Self.probing { Self.probe(phase) }
        #endif
        let deadline = timeout.map { DispatchTime.now() + .seconds($0) }
        session.withLock { state in
            state.phase = phase
            state.deadline = deadline
            if phase != .starting { state.startToken = nil }
        }
        onState(phase)
        if let deadline { expire(at: deadline) }
    }

    private func expire(at deadline: DispatchTime) {
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, let peer = self.session.withLock({
                $0.deadline == deadline ? $0.peer : nil
            }) else { return }
            if self.session.withLock({ $0.prompt != nil }) {
                self.leave(.timedOut)
                return self.endDiscovery(StreamState.pairingTimedOut)
            }
            self.disconnect(peer)
        }
    }

    func start(autoConnect: Bool = true, nearby: Bool = false, allowPairing: Bool = false) {
        #if APPCLIP
        let nearby = Self.previewWireless
        #endif
        queue.async { [self] in
            if session.withLock({ $0.nearby != nearby }) { close() }
            session.withLock {
                $0.autoConnect = autoConnect
                $0.nearby = nearby
                $0.allowPairing = allowPairing
            }
            guard session.withLock({ $0.listener == nil }) else { return }
            listen()
        }
    }

    private func makeListener() throws -> NWListener {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        #if !LIPSYNC_LOOPBACK_TEST
        if session.withLock({ $0.nearby }) {
            tcp.connectionDropTime = 5
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 5
            tcp.keepaliveInterval = 1
            tcp.keepaliveCount = 3
            let parameters = NWParameters(tls: nil, tcp: tcp)
            parameters.acceptLocalOnly = true
            #if APPCLIP
            guard let preview = Self.preview else { throw NWError.posix(.EINVAL) }
            parameters.requiredInterfaceType = .wifi
            return try NWListener(using: parameters, on: preview.port)
            #else
            parameters.includePeerToPeer = true
            parameters.prohibitedInterfaceTypes = [.cellular]
            let listener = try NWListener(using: parameters)
            listener.service = .init(name: session.withLock { $0.discovers } ? NearbyPairing.pairingServiceName()
                                        : UUID().uuidString,
                                     type: PairingChannel.current.serviceType)
            return listener
            #endif
        }
        #endif
        // The App Clip never advertises. Protocol tests use the same local
        // binding while exercising the complete nearby handshake and records.
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback),
                                                     port: .init(rawValue: FaceWire.port)!)
        return try NWListener(using: parameters)
    }

    private func listen(retries: Int = 0) {
        do {
            let listener = try makeListener()
            session.withLock { $0.listener = listener }
            #if APPCLIP
            // The Mac can leave setup without ever opening another socket.
            // Bound the entire invitation, including time spent listening
            // between attempts. A successful pair consumes the key.
            if Self.setup.withLock({ $0 != nil }) {
                guard Self.hasSetupKey else { return failSetup() }
                Task { [weak self, weak listener] in
                    do { try await Task.sleep(until: Self.setupDeadline, clock: .continuous) }
                    catch { return }
                    self?.queue.async { [weak self, weak listener] in
                        guard let self, let listener, self.session.withLock({ $0.listener === listener }),
                              Self.setup.withLock({ $0 != nil }) else { return }
                        self.failSetup()
                    }
                }
            }
            #endif
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.session.withLock({ $0.listener === listener }) else { return }
                switch state {
                case .ready:
                    if self.session.withLock({ $0.peer == nil }) { self.publish(.listening) }
                case .waiting(let error), .failed(let error):
                    #if !APPCLIP
                    if error == .dns(Int32(kDNSServiceErr_PolicyDenied)) ||
                       error == .dns(Int32(kDNSServiceErr_NotPermitted)) || error == .posix(.EACCES) ||
                       error == .posix(.EPERM) {
                        self.close()
                        self.publish(.failed(StreamState.localNetworkDenied))
                        return
                    }
                    #endif
                    let nearby = self.session.withLock { $0.nearby }
                    if nearby, case .waiting = state {
                        // Network.framework keeps this listener and resumes it
                        // when Wi-Fi returns. Never carry a hold across a drop.
                        if let peer = self.session.withLock({ $0.peer }) { self.disconnect(peer) }
                        else { self.publish(.listening) }
                        return
                    }
                    if case .failed(.posix(let reason)) = state, retries < 3,
                       reason == .EADDRINUSE || (nearby && [.ENETDOWN, .EADDRNOTAVAIL, .ENETUNREACH].contains(reason)) {
                        // Cancellation releases the port asynchronously on a
                        // quick stop/start. A later stop invalidates this retry.
                        if let peer = self.session.withLock({ $0.peer }) { self.disconnect(peer) }
                        self.queue.asyncAfter(deadline: .now() + .milliseconds(250 << retries)) { [weak self, weak listener] in
                            guard let self, let listener, self.session.withLock({ $0.listener === listener }) else { return }
                            self.session.withLock { $0.listener = nil }
                            listener.cancel()
                            self.listen(retries: retries + 1)
                        }
                        return
                    }
                    self.close()
                    self.publish(.failed(error.localizedDescription))
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] peer in
                guard let self, let listener, self.session.withLock({ $0.listener === listener && $0.peer == nil }) else {
                    if let self, let listener, self.session.withLock({ $0.listener === listener && $0.discovers }) {
                        peer.start(queue: self.queue)
                        self.dismiss(peer, with: NearbyPairing.end(.busy))
                        return
                    }
                    peer.cancel()
                    return
                }
                #if APPCLIP && !LIPSYNC_LOOPBACK_TEST
                if Self.previewWireless && !Self.matchesPreviewMac(peer.endpoint) {
                    peer.cancel()
                    return
                }
                #endif
                self.accept(peer)
            }
            listener.start(queue: queue)
        } catch {
            publish(.failed(error.localizedDescription))
        }
    }

    func stop() {
        queue.async { [self] in
            close()
            publish(.stopped)
        }
    }

    private func close() {
        endObservedSession()
        let (listener, peer) = session.withLock { state in
            let old = (state.listener, state.peer)
            state = Session(watches: state.watches)
            return old
        }
        listener?.cancel()
        peer?.forceCancel()
    }

    private func accept(_ peer: NWConnection) {
        session.withLock { $0.peer = peer }
        peer.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self, let peer else { return }
            switch state {
            case .ready:
                guard self.session.withLock({ $0.peer === peer }) else { return }
                #if APPCLIP
                if Self.setup.withLock({ $0 != nil }) {
                    guard Self.hasSetupKey, self.beginResume(peer, enrolling: true) else {
                        return self.failSetup()
                    }
                    self.receive(peer)
                    return
                }
                #endif
                if self.session.withLock({ $0.discovers }) {
                    // A Mac that only wants to reconnect never greets.
                    self.publish(.reconnecting, timeout: 4)
                    self.receive(peer)
                    return
                }
                // Never send a mesh to a new peer on the strength of a
                // previous socket. Wait for Connect or verified resumption.
                if self.session.withLock({ $0.autoConnect }), self.beginResume(peer) {
                    self.receive(peer)
                    return
                }
                self.session.withLock { $0.ready = !$0.nearby && self.pairingStore == nil }
                self.awaitPairing()
                self.receive(peer)
            case .failed, .waiting, .cancelled: self.disconnect(peer)
            default: break
            }
        }
        peer.start(queue: queue)
    }

    private func disconnect(_ peer: NWConnection) {
        guard session.withLock({ $0.peer === peer }) else { return }
        if let refusal = session.withLock({ $0.refusal }) { return refuse(refusal) }
        if session.withLock({ $0.exchange?.approvedHere == true }) { return endDiscovery(StreamState.pairingInterrupted) }
        endObservedSession()
        session.withLock {
            $0 = Session(listener: $0.listener, nearby: $0.nearby,
                         autoConnect: $0.autoConnect, allowPairing: $0.allowPairing, discovers: $0.discovers,
                         watches: $0.watches)
        }
        peer.forceCancel()
        publish(.listening)
    }

    // Retrying cannot help until one of the apps is updated.
    private func refuse(_ refusal: UpdateRequirement) {
        close()
        publish(.updateRequired(refusal))
    }

    /// False when a Mac from before negotiation is too old for this build.
    private func acceptsLegacyMac() -> Bool {
        guard session.withLock({ $0.channel?.negotiates == false }),
              case .updateRequired(let refusal) = ProtocolOutcome.negotiate(mac: .legacy, phone: offer)
        else { return true }
        refuse(refusal)
        return false
    }

    // An unverified peer mustn't keep the nearby listener occupied indefinitely.
    private func awaitPairing() {
        // Match the Mac's grace period for the first camera prompt.
        let timeout: Int? = session.withLock { $0.nearby ? ($0.allowPairing ? 95 : 30) : nil }
        publish(.connected, timeout: timeout)
    }

    // Reading is a separate, opt-in exchange. Geometry-only viewers send
    // nothing and get the same unmodified mesh packets as before.
    private func receive(_ peer: NWConnection, payloadSize: Int? = nil) {
        let count = payloadSize ?? ReadingWire.headerSize
        peer.receive(minimumIncompleteLength: count, maximumLength: count) {
            [weak self, weak peer] data, _, complete, error in
            guard let self, let peer, self.session.withLock({ $0.peer === peer }) else { return }
            guard error == nil, !complete, let data, data.count == count else {
                self.disconnect(peer)
                return
            }
            do {
                if payloadSize == nil {
                    self.receive(peer, payloadSize: try ReadingWire.payloadSize(data))
                } else {
                    try self.handle(data, from: peer)
                    if self.session.withLock({ $0.peer === peer }) { self.receive(peer) }
                }
            } catch { self.disconnect(peer) }
        }
    }

    private func handle(_ payload: Data, from peer: NWConnection) throws {
        let phase = session.withLock { $0.phase }
        if session.withLock({ $0.refusal != nil }) { return }
        if session.withLock({ $0.discovers }), handleDiscovery(payload, phase: phase, from: peer) { return }
        #if APPCLIP
        if session.withLock({ $0.enrolling }) {
            guard let key = Self.setup.withLock({ $0 }), Self.hasSetupKey,
                  payload != ReadingWire.pairingUnavailablePayload else { return failSetup() }
            if phase == .reconnecting {
                guard let response = try? session.withLock({ try $0.channel?.resumeApproval(for: payload, using: key) })
                else { return failSetup() }
                // Hold the proof until the user consents on this phone.
                session.withLock { $0.resumeApproval = response }
                publish(.restoring(UUID()), timeout: 150)
                return
            }
        }
        #endif
        if phase == .reconnecting {
            if payload == ReadingWire.pairingUnavailablePayload {
                if session.withLock({ $0.nearby && !$0.allowPairing }) { return disconnect(peer) }
                return resumeUnavailable()
            }
            guard let credential = try? pairingStore?.load(),
                  let response = try? session.withLock({ try $0.channel?.resumeApproval(for: payload, using: credential) })
            else {
                // During automatic discovery immediately release a different Mac.
                // On an explicit Connect, fall back to comparing a new code.
                if session.withLock({ $0.nearby && !$0.allowPairing }) { return disconnect(peer) }
                return resumeUnavailable()
            }
            session.withLock { $0.resumeApproval = response; $0.resumed = credential }
            publish(.restoring(UUID()), timeout: 95)
            return
        }
        if case .restoring = phase, payload == ReadingWire.pairingUnavailablePayload {
            if session.withLock({ $0.nearby && $0.resumeApproval == nil }) { return disconnect(peer) }
            return resumeUnavailable()
        }
        if session.withLock({ $0.channel == nil }) {
            if session.withLock({ $0.nearby && $0.phase != .pairing }) { return disconnect(peer) }
            if payload == ReadingWire.pairingUnavailablePayload,
               session.withLock({ $0.phase == .pairing }) {
                awaitPairing()
                return
            }
            let request = UUID()
            guard let (reply, confirmation) = try session.withLock({ state -> (Data, StreamState)? in
                let channel = ReadingChannel(role: .phone, offer: offered)
                guard case .hello(false) = try channel.receive(payload), !channel.dual,
                      let code = channel.fingerprint else { return nil }
                state.channel = channel
                state.request = request
                return (channel.hello(), .confirm(code: code, request: request))
            }) else { disconnect(peer); return }
            publish(confirmation, timeout: session.withLock { $0.nearby } ? 90 : nil)
            sendBytes(reply, to: peer)
            return
        }
        guard session.withLock({ $0.request == nil }) else { disconnect(peer); return }
        switch try session.withLock({ try $0.channel?.receive(payload) }) {
        case .negotiate:
            guard let (reply, outcome) = try session.withLock({ state -> (Data, ProtocolOutcome?)? in
                guard let channel = state.channel else { return nil }
                return (try channel.negotiate(), channel.outcome)
            }) else { return disconnect(peer) }
            if case .updateRequired(let refusal) = outcome {
                // Let the Mac read this reply and hang up, so both screens agree.
                session.withLock {
                    $0.refusal = refusal
                    $0.ready = false
                }
                queue.asyncAfter(deadline: .now() + 3) { [weak self, weak peer] in
                    if let peer { self?.disconnect(peer) }
                }
            }
            sendBytes(reply, to: peer)
        case .settings(let settings):
            session.withLock { $0.settings = settings }
            onNotice(settings.shownNotice)
            observer?.onSettings(settings)
        case let .unknown(tag, body):
            if tag == ScriptChannel.tag, let total = ScriptChannel.receiptTotal(body) {
                let resume = session.withLock { state in
                    guard state.outbox?.confirm(total) == true, state.blocked else { return false }
                    state.blocked = false
                    return true
                }
                if resume { pump(peer) }
            } else if ScriptChannel.carries(tag), session.withLock({ $0.outbox != nil }) {
                observer?.onExtension(tag, body)
            }
        case .ready:
            guard acceptsLegacyMac() else { return }
            guard session.withLock({ state in
                if case .restoring = state.phase, state.resumeApproval == nil {
                    state.ready = true
                    state.allowPairing = false
                    return true
                }
                return state.phase == .starting || state.phase == .finishing
            }) else {
                disconnect(peer)
                return
            }
            if case .restoring = phase, session.withLock({ $0.nearby }) {
                // A new nearby Mac must also approve its matching code. The
                // credential lives only in this channel until its encrypted
                // Ready arrives, so a disconnect preserves the previous pair.
                saveApprovedPair()
                if session.withLock({ $0.discovers }) {
                    limiter.reset()
                    declined.withLock { $0 = [] }
                    // From now on this phone only reconnects.
                    session.withLock { state in
                        state.discovers = false
                        state.exchange = nil
                        state.prompt = nil
                        if state.listener?.service != nil {
                            state.listener?.service = .init(name: UUID().uuidString,
                                                            type: PairingChannel.current.serviceType)
                        }
                    }
                }
                #if APPCLIP
                if session.withLock({ $0.enrolling }) {
                    Self.discardSetupKey()
                    session.withLock { $0.enrolling = false }
                }
                #endif
            }
            observeSession()
            publish(.reading(sharing: false))
        case .preview(let enabled):
            guard session.withLock({ $0.nearby && $0.ready }) else { return disconnect(peer) }
            session.withLock {
                $0.preview = enabled
                $0.needsTopology = true
            }
            emit(.preview(enabled))
        case .begin(let id, false):
            guard session.withLock({ $0.phase == .reading(sharing: false) || $0.phase == .starting }) else {
                disconnect(peer)
                return
            }
            let hold = session.withLock { state -> Hold? in
                // A release can beat the round trip. Never make even a
                // single sample available to the AR queue in that case.
                if state.startToken != nil && state.released { return nil }
                var hold = Hold(id: id, token: state.startToken ?? UInt64.random(in: 1 ... .max),
                                phoneStarted: state.startToken != nil)
                if let channel = state.channel, channel.agreement != nil {
                    hold.continuous = channel.isContinuous(id)
                    hold.acceptsPerHold = false
                    hold.format = channel.captureFormat
                    hold.settings = state.settings
                    hold.extendLease()
                } else {
                    hold.continuous = state.channel?.captions == true && ReadingWire.offersContinuous(id)
                }
                hold.locked = hold.continuous && hold.phoneStarted && state.lockPending
                state.released = false
                state.hold = hold
                return hold
            }
            guard let hold else {
                publish(.finishing, timeout: 185)
                sendMessage(.end(id), to: peer)
                return
            }
            if hold.continuous && hold.acceptsPerHold { sendMessage(.acceptContinuous(id), to: peer) }
            if hold.locked { sendMessage(.lock(id), to: peer) }
            if hold.phoneStarted && !hold.continuous && session.withLock({ $0.lostWhileStarting }) {
                finish(hold.token, reject: true)
                return
            }
            emit(.began(phoneStarted: hold.phoneStarted, continuous: hold.continuous))
            publish(.reading(sharing: true))
            watch(hold)
        case .renew(let id):
            // A reading can span several bounded decoder windows. Never
            // prolong a released touch. Older Macs renew only phone gestures.
            session.withLock { state in
                guard var hold = state.hold, hold.id == id, !state.released,
                      DispatchTime.now() < hold.deadline,
                      hold.continuous || (hold.phoneStarted && DispatchTime.now() < hold.nextPairBy)
                else { return }
                hold.extendLease()
                state.hold = hold
            }
        case .caption(_, let text, let final):
            // Progress while a long backlog decodes keeps this wait alive.
            if !final, let deadline = session.withLock({ state -> DispatchTime? in
                guard state.phase == .finishing, state.continuousHold else { return nil }
                state.deadline = .now() + .seconds(Int(state.settings[.finishTimeoutSeconds]))
                return state.deadline
            }) {
                expire(at: deadline)
                return
            }
            // ReadingChannel binds each caption to its phrase. A draft
            // already in flight at release mustn't revise the waiting text.
            if session.withLock({ final ? $0.phase == .finishing : $0.hold != nil && !$0.released }) {
                #if APPCLIP
                if Self.probing && final { Self.logProbe("final") }
                #endif
                emit(.caption(final: final))
                onCaption(text)
            }
        case .stop(let id):
            // A local crop failure may already have rejected this hold.
            if let token = session.withLock({ $0.hold?.id == id ? $0.hold?.token : nil }) {
                finish(token, reject: false)
            }
        default: disconnect(peer)
        }
    }

    private func watch(_ hold: Hold) {
        queue.asyncAfter(deadline: hold.deadline) { [weak self] in
            guard let self, let active = session.withLock({ $0.hold }), active.token == hold.token else { return }
            if active.deadline > .now() { watch(active) }
            else { finish(active.token, reject: true) }
        }
    }

    private func beginResume(_ peer: NWConnection, enrolling: Bool = false) -> Bool {
        guard enrolling || (try? pairingStore?.load()) != nil else { return false }
        guard let offer = try? session.withLock({ state -> Data in
            let channel = ReadingChannel(role: .phone, offer: offered)
            let offer = try channel.resumeOffer(enrolling: enrolling)
            state.enrolling = enrolling
            state.channel = channel
            return offer
        }) else { return false }
        publish(.reconnecting)
        sendBytes(offer, to: peer)
        // Older viewers ignore the offer. Keep the normal Connect flow available.
        queue.asyncAfter(deadline: .now() + 3) { [weak self, weak peer] in
            guard let self, let peer, self.session.withLock({
                $0.peer === peer && $0.phase == .reconnecting
            }) else { return }
            if self.session.withLock({ $0.nearby }) { self.disconnect(peer) }
            else { self.resumeUnavailable() }
        }
        return true
    }

    // MARK: Committed pairing

    /// Advertises this iPhone as ready to pair with a new Mac.
    func discover() {
        queue.async { [self] in
            if session.withLock({ $0.discovers && $0.listener != nil }) { return }
            close()
            if let wait = limiter.wait() { return publish(.failed(PairingLimiter.message(wait: wait))) }
            session.withLock {
                $0.nearby = true
                $0.discovers = true
            }
            listen()
        }
    }

    func forgetDeclined() { declined.withLock { $0 = [] } }

    private func handleDiscovery(_ payload: Data, phase: StreamState, from peer: NWConnection) -> Bool {
        let (active, complete, compared) = session.withLock {
            ($0.exchange != nil, $0.exchange?.isComplete == true, $0.exchange?.code != nil)
        }
        if active, NearbyPairing.isEnd(payload) {
            guard let reason = session.withLock({ $0.exchange?.endReason(payload) }) else { disconnect(peer); return true }
            switch reason {
            case .cancelled: endDiscovery(StreamState.cancelledOnMac)
            case .timedOut: endDiscovery(StreamState.pairingTimedOut)
            case .failed, .cameraDenied: endDiscovery(StreamState.pairingFailed)
            // This Mac moved on. Wait for another.
            case .declined, .busy, .limited:
                if let id = session.withLock({ $0.exchange?.mac?.id }) { declined.withLock { _ = $0.insert(id) } }
                disconnect(peer)
            }
            return true
        }
        if complete {
            if payload == ReadingWire.pairingUnavailablePayload { endDiscovery(StreamState.pairingFailed); return true }
            return false
        }
        do {
            guard active else {
                // Anything but a greeting, including the older exchange, is refused.
                guard let id = NearbyPairing.greeter(payload) else { disconnect(peer); return true }
                if declined.withLock({ $0.contains(id) }) {
                    leave(.declined)
                    return true
                }
                if let wait = limiter.wait() {
                    leave(.limited)
                    endDiscovery(PairingLimiter.message(wait: wait))
                    return true
                }
                let commitment = try session.withLock { state in
                    let next = NearbyPairing(role: .phone, offer: offered)
                    let commitment = try next.commit(to: payload)
                    state.exchange = next
                    state.channel = next.channel
                    return commitment
                }
                publish(.reconnecting, timeout: 8)
                sendBytes(commitment, to: peer)
                return true
            }
            if !compared {
                let opening = try session.withLock { try $0.exchange?.open(after: payload) ?? Data() }
                guard limiter.record() else {
                    leave(.limited)
                    endDiscovery(PairingLimiter.message(wait: limiter.wait()))
                    return true
                }
                let prompt = session.withLock {
                    PairingPrompt(request: UUID(), macName: $0.exchange?.mac?.name ?? "Mac", code: $0.exchange?.code ?? "")
                }
                session.withLock { $0.prompt = prompt }
                sendBytes(opening, to: peer)
                publish(.compare(prompt), timeout: 95)
                return true
            }
            let done = try session.withLock { state -> Bool in
                guard let exchange = state.exchange else { throw NearbyPairing.Failure.unexpected }
                try exchange.acceptApproval(payload)
                return exchange.isComplete
            }
            if done {
                if let request = session.withLock({ $0.prompt?.request }) {
                    // The Mac now loads its reader.
                    publish(.restoring(request), timeout: 185)
                }
            } else if let prompt = session.withLock({ state -> PairingPrompt? in
                state.prompt?.approved = true
                return state.prompt
            }) {
                publish(.compare(prompt), timeout: 125)
            }
        } catch {
            disconnect(peer)
        }
        return true
    }

    /// The user confirmed the digits and the camera is running.
    func approve(_ request: UUID) {
        queue.async { [self] in
            guard let peer = session.withLock({ state -> NWConnection? in
                guard state.prompt?.request == request, let exchange = state.exchange,
                      exchange.isComparing, !exchange.approvedHere else { return nil }
                return state.peer
            }) else { return }
            guard let (approval, done) = try? session.withLock({ state -> (Data, Bool) in
                guard let exchange = state.exchange else { throw NearbyPairing.Failure.unexpected }
                let approval = try exchange.approve()
                return (approval, exchange.isComplete)
            }) else {
                return disconnect(peer)
            }
            sendBytes(approval, to: peer)
            if done { publish(.restoring(request), timeout: 185) }
        }
    }

    /// "Not my Mac": skip this Mac and wait for another.
    func decline(_ request: UUID) {
        queue.async { [self] in
            guard let id = session.withLock({ state -> Data? in
                guard state.prompt?.request == request, state.exchange?.approvedHere == false else { return nil }
                return state.exchange?.mac?.id
            }) else { return }
            declined.withLock {
                if $0.count >= 64 { $0 = [] }
                $0.insert(id)
            }
            leave(.declined)
        }
    }

    /// Tells the Mac why pairing ended and stops looking.
    func endPairing(_ reason: NearbyPairing.End) {
        queue.async { [self] in
            if session.withLock({ $0.exchange != nil }) { leave(reason, quietly: true) }
            close()
            publish(.stopped)
        }
    }

    private func endDiscovery(_ message: String) {
        close()
        publish(.failed(message))
    }

    private func leave(_ reason: NearbyPairing.End, quietly: Bool = false) {
        guard let (peer, packet) = session.withLock({ state -> (NWConnection, Data)? in
            guard let peer = state.peer else { return nil }
            let packet = state.exchange?.end(reason) ?? NearbyPairing.end(reason)
            state = Session(listener: state.listener, nearby: state.nearby, discovers: state.discovers,
                            watches: state.watches)
            return (peer, packet)
        }) else { return }
        dismiss(peer, with: packet)
        if !quietly { publish(.listening) }
    }

    /// Sends a last packet and lets the Mac hang up after reading it.
    private func dismiss(_ peer: NWConnection, with packet: Data) {
        peer.stateUpdateHandler = nil
        peer.send(content: packet, completion: .contentProcessed { _ in })
        queue.asyncAfter(deadline: .now() + 2) { peer.forceCancel() }
    }

    #if APPCLIP
    private func failSetup() {
        close()
        publish(.failed(StreamState.setupFailed))
    }
    #endif

    private func resumeUnavailable() {
        session.withLock {
            $0.channel = nil
            $0.resumeApproval = nil
        }
        awaitPairing()
    }

    // The camera owner must still be in the foreground and ready. A
    // delayed callback cannot approve another connection.
    func resume(_ request: UUID) {
        queue.async { [self] in
            #if APPCLIP
            if session.withLock({ $0.enrolling }), !Self.hasSetupKey { return failSetup() }
            #endif
            guard let (peer, approval) = session.withLock({ state -> (NWConnection, Data)? in
                guard state.phase == .restoring(request), let peer = state.peer,
                      let approval = state.resumeApproval else { return nil }
                state.resumeApproval = nil
                state.ready = !state.nearby
                return (peer, approval)
            }) else { return }
            sendBytes(approval, to: peer)
        }
    }

    func requestPairing(tryRemembered: Bool = false) {
        queue.async { [self] in
            guard let peer = session.withLock({ $0.phase == .connected ? $0.peer : nil }) else { return }
            if tryRemembered, beginResume(peer) { return }
            #if !APPCLIP
            session.withLock { $0.ready = !$0.nearby }
            #endif
            // The Mac reader can take up to 90 seconds to load.
            publish(.pairing, timeout: 95)
            sendBytes(ReadingWire.pairingRequest(), to: peer)
        }
    }

    private func saveApprovedPair() {
        guard let pairingStore else { return }
        let (approved, name) = session.withLock { ($0.channel?.approvedCredential, $0.prompt?.macName) }
        let (used, reported) = session.withLock { ($0.channel?.approvedCredential ?? $0.resumed, $0.channel?.agreement?.macName) }
        defer {
            // Only a label, so a failed write doesn't disturb the session.
            if let used, let reported { try? pairingStore.rename(used, to: MacIdentity.clean(reported)) }
        }
        if let credential = approved {
            do { try pairingStore.save(credential, name: name) }
            catch { onStorageError(); return }
            #if APPCLIP
            if pairingStore is PairingKeychain && !Self.previewWireless { Self.forgetPreview() }
            #endif
        }
        #if APPCLIP
        // A saved pair may have moved to a new address. Commit the route
        // only after encrypted Ready, including authenticated resumptions.
        if let route = Self.requestedRoute, pairingStore is PairingKeychain {
            UserDefaults.standard.set(route.settings, forKey: Self.routeKey)
        }
        #endif
    }

    func allowReading(_ request: UUID) {
        queue.async { [self] in
            guard let peer = session.withLock({ $0.request == request ? $0.peer : nil }) else { return }
            do {
                try session.withLock { state in
                    try state.channel?.confirmPairing()
                    state.request = nil
                }
                guard let data = try session.withLock({ try $0.channel?.packet(.allowCaptions) })
                else { return disconnect(peer) }
                if !session.withLock({ $0.nearby }) {
                    guard acceptsLegacyMac() else { return }
                    saveApprovedPair()
                }
                sendBytes(data, to: peer)
                if session.withLock({ $0.peer === peer }) {
                    // A negotiating Mac answers with its offer and then Ready.
                    if session.withLock({ $0.nearby || $0.channel?.negotiates == true }) {
                        // Allow a separate window for confirmation and reader warmup.
                        publish(.restoring(request), timeout: 185)
                    } else {
                        guard acceptsLegacyMac() else { return }
                        session.withLock { $0.ready = true }
                        observeSession()
                        publish(.reading(sharing: false))
                    }
                }
            } catch { disconnect(peer) }
        }
    }

    @discardableResult
    func startReading() -> Bool {
        // Reserve the gesture synchronously, even if its release is queued
        // before the start request reaches the stream queue.
        let token = UInt64.random(in: 1 ... .max)
        guard session.withLock({ state in
            guard state.phase == .reading(sharing: false), state.startToken == nil,
                  state.hold == nil else { return false }
            state.startToken = token
            state.released = false
            state.lockPending = false
            state.lostWhileStarting = false
            return true
        }) else { return false }
        queue.async { [self] in
            guard let peer = session.withLock({
                $0.startToken == token ? $0.peer : nil
            }) else { return }
            // The Mac assigns the hold ID. No crops until its begin arrives.
            publish(.starting, timeout: 3)
            sendMessage(.requestStart, to: peer)
        }
        return true
    }

    /// An updated Mac waits for the face and continues the same reading.
    /// Returns false when the reading has to end, as with older Macs.
    func lostFace() -> Bool {
        let (bridged, token) = session.withLock { state -> (Bool, UInt64?) in
            if let hold = state.hold {
                if hold.continuous { return (true, nil) }
                state.released = true
                return (false, hold.token)
            }
            guard state.startToken != nil else { return (false, nil) }
            // The Mac's reply decides. Until then keep the gesture.
            state.lostWhileStarting = true
            return (true, nil)
        }
        if let token { queue.async { [self] in finish(token, reject: true) } }
        return bridged
    }

    /// Tell the Mac that this gesture no longer has a finger down.
    func lockReading() {
        let token = session.withLock { state -> UInt64? in
            guard !state.released, state.hold != nil || state.startToken != nil else { return nil }
            state.lockPending = true
            return state.hold?.token ?? state.startToken
        }
        guard let token else { return }
        queue.async { [self] in
            guard let (id, peer) = session.withLock({ state -> (UInt64, NWConnection)? in
                guard let hold = state.hold, hold.token == token, hold.continuous, hold.phoneStarted,
                      !hold.locked, !state.released, let peer = state.peer else { return nil }
                state.hold?.locked = true
                return (hold.id, peer)
            }) else { return }
            sendMessage(.lock(id), to: peer)
        }
    }

    func stopReading(discard: Bool = false) {
        guard let token = session.withLock({ state -> UInt64? in
            guard state.hold != nil || state.startToken != nil else { return nil }
            state.released = true
            return state.hold?.token
        }) else { return }
        queue.async { [self] in finish(token, reject: discard) }
    }

    /// Discard the active channel and any pending reading, retaining saved trust.
    func endReading() {
        queue.async { [self] in
            if let peer = session.withLock({ $0.channel != nil || $0.phase == .pairing ? $0.peer : nil }) {
                disconnect(peer)
            }
        }
    }

    func visualRequest() -> UInt64? {
        session.withLock {
            guard let hold = $0.hold, !$0.released, DispatchTime.now() < hold.deadline else { return nil }
            return hold.token
        }
    }

    func sendVisual(_ token: UInt64, _ timestamp: Double, _ fit: UInt16, _ pair: Data) {
        // Never coalesce visual samples. Bound the queue before dispatch.
        // A negotiated link skips samples while the face is away or the
        // queue is full, and the Mac starts a new run after the gap.
        let arrival = DispatchTime.now()
        let pending = session.withLock { state -> Int in
            guard var hold = state.hold, !state.released, hold.token == token,
                  hold.inFlight <= hold.inFlightLimit else { return 0 }
            if hold.continuous && (pair.isEmpty || hold.inFlight == hold.inFlightLimit) {
                // An absent face reports at camera rate. Count sample slots.
                if state.watches, hold.inFlight == hold.inFlightLimit ||
                    timestamp - hold.lastDrop >= 1 / Double(hold.format.framesPerSecond) {
                    state.hold?.dropped += 1
                    state.hold?.lastDrop = timestamp
                }
                return 0
            }
            hold.inFlight += 1
            state.hold = hold
            return hold.inFlight
        }
        guard pending > 0 else { return }
        queue.async { [self] in
            guard let (hold, peer) = session.withLock({ state -> (Hold, NWConnection)? in
                guard let hold = state.hold, hold.token == token, let peer = state.peer else { return nil }
                return (hold, peer)
            }) else { return }
            guard pending <= hold.inFlightLimit, hold.continuous || arrival <= hold.nextPairBy,
                  DispatchTime.now() < hold.deadline,
                  hold.sequence < hold.sampleLimit, pair.count == hold.format.sampleBytes,
                  timestamp.isFinite, timestamp >= 0,
                  hold.continuous || hold.fit == nil || hold.fit == fit,
                  hold.timestamp.map({
                      timestamp > $0 && (hold.continuous || timestamp - $0 <= hold.format.maxGap)
                  }) ?? true else {
                finish(token, reject: true)
                return
            }
            if hold.continuous {
                var next = hold
                if hold.fit != fit || hold.timestamp.map({ timestamp - $0 > hold.format.maxGap }) == true {
                    next.recent.removeAll()
                }
                next.recent.append(timestamp)
                next.sequence += 1
                // Judge cadence over the latest four seconds of this run.
                let window = 4 * hold.format.framesPerSecond
                if next.recent.count > window {
                    next.recent.removeFirst(next.recent.count - window)
                    guard next.usableCadence else { return finish(token, reject: true) }
                }
                session.withLock { $0.hold?.recent = next.recent }
            }
            session.withLock {
                $0.hold?.nextPairBy = arrival + .milliseconds(200)
                if hold.sequence == 0 { $0.hold?.firstTimestamp = timestamp }
                $0.hold?.timestamp = timestamp
                $0.hold?.fit = fit
                $0.hold?.sequence += 1
            }
            sendMessage(.sample(holdID: hold.id, sequence: hold.sequence, timestamp: timestamp,
                                fitGeneration: fit, cropPair: pair), to: peer, sample: token)
            if hold.reported.map({ arrival >= $0 }) ?? true, let observer,
               let current = session.withLock({ state -> Hold? in
                   state.hold?.reported = arrival + 1
                   return state.hold
               }) {
                observer.onEvent(stats(current))
            }
        }
    }

    private func finish(_ token: UInt64, reject: Bool) {
        guard let (hold, peer) = session.withLock({ state -> (Hold, NWConnection)? in
            guard let hold = state.hold, hold.token == token, let peer = state.peer else { return nil }
            state.hold = nil
            state.continuousHold = hold.continuous
            return (hold, peer)
        }) else { return }
        if let observer {
            observer.onEvent(stats(hold))
            observer.onEvent(.ended)
        }
        // Allow one in-flight read, a possible queued window and the final
        // tail, each with the reader's 90s timeout.
        publish(.finishing, timeout: hold.phoneStarted || hold.continuous ? Int(hold.settings[.finishTimeoutSeconds]) : 185)
        let now = DispatchTime.now()
        let invalid = reject || !hold.usableCadence || now >= hold.deadline ||
            (!hold.continuous && now > hold.nextPairBy)
        #if APPCLIP
        if Self.probing { Self.logProbe(invalid ? "rejected" : "end") }
        #endif
        sendMessage(invalid ? .reject(hold.id) : .end(hold.id), to: peer)
    }

    private func sendMessage(_ message: ReadingMessage, to peer: NWConnection, sample: UInt64? = nil) {
        guard let data = try? session.withLock({ try $0.channel?.packet(message) }) else {
            disconnect(peer)
            return
        }
        sendBytes(data, to: peer, sample: sample)
    }

    private func sendBytes(_ data: Data, to peer: NWConnection, sample: UInt64? = nil) {
        peer.send(content: data, completion: .contentProcessed { [weak self, weak peer] error in
            guard let self, let peer else { return }
            if error != nil { self.disconnect(peer); return }
            if let sample {
                self.session.withLock {
                    if $0.peer === peer && $0.hold?.token == sample { $0.hold?.inFlight -= 1 }
                }
            }
        })
    }

    // Coalesce *before* dispatch so a slow encoder or client cannot queue AR frames.
    func send(_ frame: FaceFrame) {
        let peer = session.withLock { state -> NWConnection? in
            if state.watches { state.latest = frame }
            guard state.ready else { return nil }
            state.pending = frame
            guard !state.sending else { return nil }
            state.sending = true
            return state.peer
        }
        if let peer { queue.async { [self] in flush(peer) } }
    }

    private func sensorRecord(_ frame: FaceFrame, includeTopology: Bool) -> Data? {
        guard session.withLock({ $0.nearby }) else {
            return FaceWire.encode(frame, includeTopology: includeTopology)
        }
        let message: ReadingMessage
        if session.withLock({ $0.preview }) {
            let mesh = FaceWire.encode(frame, includeTopology: includeTopology)
            guard !mesh.isEmpty else { return nil }
            message = .mesh(mesh)
        } else {
            let fit = frame.isTracked ? frame.signal("fitGeneration").flatMap {
                UInt16(exactly: ($0 * Float(UInt16.max)).rounded())
            } : nil
            // Presence and track changes keep the Mac's readiness up to date.
            // Only the active pill needs the three expression values.
            let motion = session.withLock { state -> LipMotion.Response in
                guard fit != nil, state.hold != nil, !state.released else {
                    state.motion = LipMotion()
                    return .init()
                }
                state.motion.update(frame)
                return state.motion.response
            }
            message = .tracking(timestamp: frame.timestamp, generation: fit, activity: Float(motion.activity),
                                opening: motion.opening, lateral: motion.lateral)
        }
        return try? session.withLock { try $0.channel?.packet(message) }
    }

    private func flush(_ peer: NWConnection) {
        let next = session.withLock { state -> (FaceFrame, Bool)? in
            guard state.peer === peer else { return nil }
            guard let frame = state.pending else {
                state.sending = false
                return nil
            }
            state.pending = nil
            let includeTopology = state.needsTopology && frame.isTracked && (!state.nearby || state.preview)
            if includeTopology { state.needsTopology = false }
            return (frame, includeTopology)
        }
        guard let (frame, includeTopology) = next else { return }
        guard let data = sensorRecord(frame, includeTopology: includeTopology), !data.isEmpty else {
            return disconnect(peer)
        }
        #if APPCLIP
        let tracked = frame.isTracked
        #endif
        peer.send(content: data, completion: .contentProcessed { [weak self, weak peer] error in
            guard let self, let peer else { return }
            #if APPCLIP
            if Self.probing, tracked, error == nil, self.session.withLock({ state in
                guard state.peer === peer, !state.trackingReported else { return false }
                state.trackingReported = true
                return true
            }) { Self.logProbe("tracking") }
            #endif
            if error == nil { self.flush(peer) } else { self.disconnect(peer) }
        })
    }
}
