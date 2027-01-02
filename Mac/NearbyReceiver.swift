import Foundation
import Network
import Synchronization
import dnssd

/// A scan or Bonjour locates candidates only. ReadingSession checks the peer's
/// identity and decrypts its records. Never accept the USB-only plaintext mesh here.
final class NearbyReceiver: Sendable {
    static let localNetworkDenied = "Allow LipSync in System Settings → Privacy & Security → Local Network."

    private struct Session {
        var browser: NWBrowser?
        var pathMonitor: NWPathMonitor?
        var peer: NWConnection?
        var writable = false
        var recent: [NWEndpoint] = []
        var backoff = 1
        var setupPackets = 0
        var deadline = DispatchTime.distantFuture
        var directDeadline: DispatchTime?
        var autoResume = false
        var quiet: Bool { autoResume && (directDeadline ?? .distantFuture) <= .now() }
        var permissionPending = false
        var pendingSelection = false
        var lastState: USBState?
        var seeking = false
        var skipped = Set<String>()
        var lingering = false
        // While seeking, also try iPhones waiting for their saved Mac.
        var resumes = false
        var resuming = false
        var tried = [String: Int]()
    }

    /// Tries per advertised name. An iPhone picks a new name each time it listens.
    private static let resumeTries = 2

    private let queue = DispatchQueue(label: "LipSync.Nearby", qos: .userInitiated)
    private let session = Mutex(Session())
    private let direct: (host: String, port: UInt16)?
    private let autoResume: Bool
    private let seeks: Bool
    private let resumes: Bool
    private let onResume: @Sendable (Bool) -> Void
    private let onExhausted: @Sendable () -> Void
    private let onState: @Sendable (USBState) -> Void
    private let onReading: @Sendable (Data) -> Void

    /// With `seeks`, connect only to iPhones waiting to pair until
    /// `finishedSeeking()`. Otherwise leave those iPhones alone.
    /// With `resumes`, a search also tries iPhones waiting for a saved Mac,
    /// after those waiting to pair. `onResume` reports reaching and losing one.
    init(direct: (host: String, port: UInt16)? = nil, autoResume: Bool = false, seeks: Bool = false,
         resumes: Bool = false, onResume: @escaping @Sendable (Bool) -> Void = { _ in },
         onExhausted: @escaping @Sendable () -> Void = {},
         onState: @escaping @Sendable (USBState) -> Void,
         onReading: @escaping @Sendable (Data) -> Void) {
        self.seeks = seeks
        self.resumes = seeks && resumes
        self.onResume = onResume
        self.onExhausted = onExhausted
        self.direct = direct
        self.autoResume = autoResume
        self.onState = onState
        self.onReading = onReading
    }

    func start() {
        if let direct {
            guard let address = IPv4Address(direct.host), Self.isLocal(address),
                  direct.port > 0, let port = NWEndpoint.Port(rawValue: direct.port) else {
                onState(.error("Invalid iPhone address. Scan the code again."))
                return
            }
            session.withLock { state in
                guard state.peer == nil else { return }
                state.autoResume = autoResume
                let monitor = NWPathMonitor()
                state.pathMonitor = monitor
                monitor.pathUpdateHandler = { [weak self] path in
                    if path.status == .satisfied { self?.retryIfOffline() }
                }
                monitor.start(queue: queue)
                connect(&state, to: .hostPort(host: .ipv4(address), port: port))
            }
        } else {
            session.withLock { state in
                guard state.browser == nil, state.peer == nil else { return }
                state.seeking = seeks
                state.resumes = resumes
                browse(&state, after: 0)
            }
        }
    }

    private func retryIfOffline() {
        session.withLock { state in
            guard let peer = state.peer, state.autoResume, !state.writable,
                  state.lastState == .disconnected else { return }
            peer.forceCancel()
            state.directDeadline = nil
            connect(&state, to: peer.endpoint)
        }
    }

    static func isPrivateHost(_ host: String) -> Bool {
        IPv4Address(host).map(isLocal) == true
    }

    /// A successful TCP handshake alone never qualifies a phone for ongoing
    /// retries. The reader calls this once the authenticated channel is ready.
    func authenticated() {
        session.withLock { state in
            guard direct != nil, state.peer != nil else { return }
            state.autoResume = true
            state.directDeadline = nil
        }
    }

    private static func isLocal(_ address: IPv4Address) -> Bool {
        #if LIPSYNC_LOOPBACK_TEST
        if address == .loopback { return true }
        #endif
        let bytes = address.rawValue
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168)
    }

    private static func name(_ endpoint: NWEndpoint) -> String {
        if case .service(let name, _, _, _) = endpoint { return name }
        return "\(endpoint)"
    }

    static func accepts(_ endpoint: NWEndpoint, seeking: Bool, skipped: Set<String> = []) -> Bool {
        let name = name(endpoint)
        guard seeking else { return !NearbyPairing.isPairingService(name) }
        #if LIPSYNC_LOOPBACK_TEST
        return !skipped.contains(name)
        #else
        return NearbyPairing.isPairingService(name) && !skipped.contains(name)
        #endif
    }

    /// Whether a search may try this iPhone as the saved one.
    static func resumable(_ endpoint: NWEndpoint, tried: [String: Int]) -> Bool {
        let name = name(endpoint)
        return !NearbyPairing.isPairingService(name) && tried[name, default: 0] < resumeTries
    }

    private func candidates(_ endpoints: [NWEndpoint], in state: Session) -> [NWEndpoint] {
        let found = endpoints.filter { Self.accepts($0, seeking: state.seeking, skipped: state.skipped) }
        guard state.seeking, state.resumes else { return found }
        let pairing = found.filter { NearbyPairing.isPairingService(Self.name($0)) }
        guard pairing.isEmpty else { return pairing }
        return endpoints.filter { Self.resumable($0, tried: state.tried) }
    }

    #if LIPSYNC_LOOPBACK_TEST
    /// The name the loopback iPhone would advertise.
    static let testService = Mutex<String?>(nil)
    #endif

    func finishedSeeking() {
        session.withLock {
            $0.seeking = false
            $0.skipped = []
            $0.resumes = false
            $0.resuming = false
            $0.tried = [:]
            $0.browser?.cancel()
            $0.browser = nil
        }
    }

    func skipPeer() {
        guard let peer = session.withLock({ state -> NWConnection? in
            guard let peer = state.peer else { return nil }
            state.skipped.insert(Self.name(peer.endpoint))
            return peer
        }) else { return }
        queue.async { [weak self] in self?.disconnected(peer) }
    }

    /// Gives a final packet time to arrive. The iPhone hangs up after it.
    private func close(_ peer: NWConnection, lingering: Bool) {
        guard lingering else { return peer.forceCancel() }
        peer.stateUpdateHandler = nil
        peer.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
            self.queue.asyncAfter(deadline: .now() + 1) { peer.forceCancel() }
        }
        queue.asyncAfter(deadline: .now() + 2) { peer.forceCancel() }
    }

    func stop() {
        session.withLock { state in
            state.browser?.cancel()
            state.pathMonitor?.cancel()
            if let peer = state.peer { close(peer, lingering: state.lingering) }
            state = Session()
        }
    }

    deinit { stop() }

    func resetConnection() {
        guard let peer = session.withLock({ $0.peer }) else { return }
        queue.async { [weak self] in self?.disconnected(peer) }
    }

    func sendControl(_ packet: Data) -> Bool {
        guard !packet.isEmpty, let peer = session.withLock({ $0.writable ? $0.peer : nil }) else { return false }
        // A rejected pairing request shouldn't keep occupying the only link.
        // An unrecognized resume offer can still fall back to manual pairing.
        let declined = packet == ReadingWire.pairingUnavailable() &&
            session.withLock { $0.lastState == .connected || $0.resuming }
        let ending = NearbyPairing.isEnd(packet.dropFirst(ReadingWire.headerSize))
        if ending { session.withLock { $0.lingering = true } }
        peer.send(content: packet, completion: .contentProcessed { [weak self, weak peer] error in
            if error != nil || declined, let peer { self?.disconnected(peer) }
        })
        return true
    }

    private func report(_ state: USBState) {
        let changed = session.withLock { value in
            guard value.peer != nil || value.browser != nil, value.lastState != state else { return false }
            value.lastState = state
            return true
        }
        if changed { onState(state) }
    }

    private func browse(_ state: inout Session, after delay: Int) {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: PairingChannel.current.serviceType, domain: "local."), using: parameters)
        state.browser = browser
        state.pendingSelection = false
        browser.stateUpdateHandler = { [weak self, weak browser] status in
            guard let self, let browser, session.withLock({ $0.browser === browser }) else { return }
            switch status {
            case .ready: report(.waitingForApp)
            case .waiting(let error), .failed(let error):
                if error == .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)) ||
                    error == .dns(DNSServiceErrorType(kDNSServiceErr_NotPermitted)) || error == .posix(.EACCES) {
                    report(.error(Self.localNetworkDenied))
                } else {
                    report(.error("Can’t search for iPhone. Check Wi-Fi on this Mac."))
                }
                // A waiting browser recovers automatically after permission is granted.
                if case .failed = status {
                    session.withLock { state in
                        guard state.browser === browser else { return }
                        browse(&state, after: 8)
                    }
                }
            default: break
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, !results.isEmpty else { return }
            giveWay(to: results.map(\.endpoint), from: browser)
            guard session.withLock({ state in
                guard state.browser === browser, state.peer == nil, !state.pendingSelection,
                      !candidates(results.map(\.endpoint), in: state).isEmpty
                else { return false }
                state.pendingSelection = true
                return true
            }) else { return }
            // Collect the first group of results before choosing a phone.
            queue.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self, weak browser] in
                guard let self, let browser else { return }
                let endpoints = browser.browseResults.map(\.endpoint)
                connect(using: browser, endpoints: session.withLock { candidates(endpoints, in: $0) })
            }
        }
        if state.seeking && !state.skipped.isEmpty {
            queue.asyncAfter(deadline: .now() + .seconds(delay + 3)) { [weak self, weak browser] in
                guard let self, let browser, session.withLock({ $0.browser === browser && !$0.pendingSelection })
                else { return }
                onExhausted()
            }
        }
        queue.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self, weak browser] in
            guard let self, let browser, session.withLock({ $0.browser === browser }) else { return }
            #if LIPSYNC_LOOPBACK_TEST
            // Exercise the production stream against the isolated test phone
            // without advertising to or discovering any actual devices.
            var test = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .init(rawValue: FaceWire.port)!)
            if resumes {
                let name = Self.testService.withLock { $0 } ?? NearbyPairing.pairingServiceName()
                test = .service(name: name, type: "_lipsync._tcp", domain: "local.", interface: nil)
            }
            connect(using: browser, endpoints: session.withLock { candidates([test], in: $0) })
            #else
            browser.start(queue: queue)
            #endif
        }
    }

    /// An iPhone ready to pair goes ahead of a saved one not yet proven.
    private func giveWay(to endpoints: [NWEndpoint], from browser: NWBrowser) {
        let yielded = session.withLock { state -> NWConnection? in
            guard state.browser === browser, state.resuming, state.lastState != .connected,
                  endpoints.contains(where: {
                      NearbyPairing.isPairingService(Self.name($0)) && !state.skipped.contains(Self.name($0))
                  }) else { return nil }
            return state.peer
        }
        if let yielded { disconnected(yielded) }
    }

    private func connect(using browser: NWBrowser, endpoints: [NWEndpoint]) {
        session.withLock { state in
            guard state.browser === browser, state.peer == nil else { return }
            state.pendingSelection = false
            // A stale or unrelated advertisement mustn't starve another phone.
            guard let endpoint = endpoints.min(by: {
                (state.recent.firstIndex(of: $0) ?? -1) < (state.recent.firstIndex(of: $1) ?? -1)
            }) else { return }
            state.recent.removeAll { $0 == endpoint }
            state.recent.append(endpoint)
            if state.recent.count > 16 { state.recent.removeFirst() }
            let name = Self.name(endpoint)
            state.resuming = state.seeking && state.resumes && !NearbyPairing.isPairingService(name)
            if state.resuming {
                // Keep browsing so an iPhone ready to pair can take over.
                state.tried[name, default: 0] += 1
            } else {
                browser.cancel()
                state.browser = nil
            }
            connect(&state, to: endpoint, promptSeconds: endpoints.count > 1 ? 6 : 30)
        }
    }

    private func connect(_ state: inout Session, to endpoint: NWEndpoint, promptSeconds: Int = 30, delay: Int = 0) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 6
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = direct == nil
        parameters.prohibitedInterfaceTypes = [.cellular]
        #if LIPSYNC_LOOPBACK_TEST
        let target = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .init(rawValue: FaceWire.port)!)
        let peer = NWConnection(to: target, using: parameters)
        #else
        let peer = NWConnection(to: endpoint, using: parameters)
        #endif
        state.peer = peer
        state.setupPackets = 0
        state.lingering = false
        if direct != nil && state.directDeadline == nil { state.directDeadline = .now() + 25 }
        let attempt = DispatchTime.now() + .seconds(delay + 6)
        state.deadline = state.quiet ? attempt : min(state.directDeadline ?? .distantFuture, attempt)
        peer.stateUpdateHandler = { [weak self, weak peer] status in
            guard let self, let peer, session.withLock({ $0.peer === peer }) else { return }
            switch status {
            case .ready:
                session.withLock {
                    guard $0.peer === peer else { return }
                    $0.writable = true
                    $0.permissionPending = false
                    // First launch may show a camera permission dialog before
                    // even sending the first request. Trusted phones send a
                    // resume offer immediately, before camera setup.
                    let prompt = $0.seeking ? 12 : self.direct == nil ? promptSeconds : ($0.autoResume ? 5 : 150)
                    $0.deadline = .now() + .seconds($0.resuming ? 8 : prompt)
                }
                if session.withLock({ $0.resuming }) { onResume(true) } else { report(.waitingForConnect) }
                receive(peer)
            case .failed(let error), .waiting(let error):
                if direct != nil && (peer.currentPath?.unsatisfiedReason == .localNetworkDenied ||
                    error == .posix(.EACCES) || error == .posix(.EPERM)) {
                    // The first connection can enter .waiting while the user
                    // is still deciding. Let it resume after permission is granted.
                    session.withLock { state in
                        guard state.peer === peer, let deadline = state.directDeadline else { return }
                        state.permissionPending = true
                        state.deadline = deadline
                    }
                    if case .waiting = status { return }
                }
                disconnected(peer)
            case .cancelled: disconnected(peer)
            default: break
            }
        }
        queue.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self, weak peer] in
            guard let self, let peer, session.withLock({ $0.peer === peer }) else { return }
            if direct != nil { reportDirectSearch() }
            peer.start(queue: queue)
        }
        watch(peer)
    }

    private func fail(_ peer: NWConnection, _ message: String) {
        guard session.withLock({ state in
            guard state.peer === peer else { return false }
            state.pathMonitor?.cancel()
            state = Session()
            return true
        }) else { return }
        peer.forceCancel()
        onState(.error(message))
    }

    private func watch(_ peer: NWConnection) {
        queue.asyncAfter(deadline: .now() + 1) { [weak self, weak peer] in
            guard let self, let peer,
                  let deadline = session.withLock({ $0.peer === peer ? $0.deadline : nil }) else { return }
            if deadline <= .now() { disconnected(peer) } else { watch(peer) }
        }
    }

    private func receive(_ peer: NWConnection, size: Int? = nil) {
        let count = size ?? ReadingWire.headerSize
        peer.receive(minimumIncompleteLength: count, maximumLength: count) {
            [weak self, weak peer] data, _, complete, error in
            guard let self, let peer, session.withLock({ $0.peer === peer }) else { return }
            guard error == nil, !complete, let data, data.count == count else { return disconnected(peer) }
            if size == nil {
                guard let length = try? ReadingWire.payloadSize(data) else { return disconnected(peer) }
                return receive(peer, size: length)
            }
            var pairing = data == ReadingWire.pairingRequestPayload || ReadingWire.isResumeApproval(data)
            guard session.withLock({ state in
                guard state.peer === peer else { return false }
                if state.resuming && state.lastState != .connected {
                    // Only the saved pairing can continue on this connection.
                    if ReadingWire.isResumeOffer(data) { return true }
                    guard ReadingWire.isResumeApproval(data) else { return false }
                    state.deadline = .now() + 100
                    state.setupPackets = 0
                    state.browser?.cancel()
                    state.browser = nil
                    return true
                }
                if state.seeking && !state.resuming {
                    if NearbyPairing.isEnd(data) { return true }
                    if state.lastState != .connected {
                        if NearbyPairing.isApproval(data) {
                            pairing = true
                            state.deadline = .now() + 300
                        } else if NearbyPairing.isOpening(data) {
                            state.deadline = .now() + 220
                        }
                        return true
                    }
                }
                // A first pairing has two more records before tracking.
                // After hello, allow time to approve on iPhone. After the
                // approval, allow 90 s each to confirm on Mac and warm up.
                if state.lastState == .connected {
                    if state.setupPackets > 0 {
                        state.setupPackets -= 1
                        state.deadline = .now() + .seconds(state.setupPackets == 0 ? 190 : 100)
                    } else {
                        state.deadline = .now() + 10
                        state.backoff = 1
                    }
                } else if pairing {
                    // A first-time phone may have spent the entire connection
                    // budget in the camera dialog. Once the pairing request
                    // arrives, allow a full retry window if the setup drops.
                    if direct != nil && !state.autoResume { state.directDeadline = nil }
                    state.deadline = .now() + 100
                    state.setupPackets = ReadingWire.isResumeApproval(data) ? 0 : 2
                } else if !ReadingWire.isResumeOffer(data) {
                    return false
                } else if direct != nil {
                    // The Clip may need to wait for camera permission before
                    // completing resumption. Repeated offers cannot extend it.
                    guard state.setupPackets == 0 else { return false }
                    state.setupPackets = -1
                    // Initial discovery succeeded. A reconnect during the
                    // permission sheet gets a fresh discovery window within
                    // the original invitation's overall expiry.
                    if !state.autoResume { state.directDeadline = nil }
                    state.deadline = .now() + .seconds(state.autoResume ? 100 : 150)
                }
                return true
            }) else { return disconnected(peer) }
            if pairing { report(.connected) }
            onReading(data)
            receive(peer)
        }
    }

    private func reportDirectSearch() {
        let quiet = session.withLock { $0.quiet }
        report(quiet ? .disconnected : .waitingForApp)
    }

    private func disconnected(_ peer: NWConnection) {
        let expired = session.withLock {
            ($0.directDeadline ?? .distantFuture) <= .now() && (!$0.autoResume || $0.permissionPending)
        }
        if expired {
            let denied = session.withLock { $0.permissionPending }
            fail(peer, denied ? Self.localNetworkDenied
                              : "Couldn’t reach your iPhone. Scan the code again.")
            return
        }
        var lingering = false
        var resumed = false
        let reset = session.withLock { state in
            guard state.peer === peer else { return false }
            lingering = state.lingering
            state.peer = nil
            state.writable = false
            if direct != nil {
                // A cached Clip can be closed for hours. Back off when idle,
                // never fall through to searching for a different phone.
                let quiet = state.quiet
                connect(&state, to: peer.endpoint, delay: quiet ? 4 : 1)
            } else if state.resuming {
                // Trying a saved iPhone never slows the search for a new one.
                state.resuming = false
                resumed = true
                state.browser?.cancel()
                browse(&state, after: 0)
            } else {
                browse(&state, after: state.backoff)
                state.backoff = min(state.seeking ? 3 : 8, state.backoff * 2)
            }
            return true
        }
        guard reset else { return }
        close(peer, lingering: lingering)
        if resumed { onResume(false) }
        if direct != nil { reportDirectSearch() } else { report(.waitingForApp) }
    }
}
