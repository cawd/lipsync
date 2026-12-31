import Foundation
import Network
import Synchronization

enum StreamState: Equatable, Sendable {
    case stopped, listening, connected, failed(String)
    case pairing, reconnecting, restoring(UUID), starting, finishing
    case confirm(code: String, request: UUID)
    case reading(sharing: Bool)

    var hasPeer: Bool {
        switch self {
        case .connected, .pairing, .reconnecting, .restoring, .confirm, .reading, .starting, .finishing: true
        default: false
        }
    }
}

/// The Mac reaches this phone-local TCP endpoint through usbmuxd.
final class PhoneStream: Sendable {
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

        var usableCadence: Bool {
            guard sequence > 0, let firstTimestamp, let timestamp else { return false }
            // Allow one dropped 25 Hz slot plus small jitter, but never pass
            // a sustained slow capture to the reader as normal-speed motion.
            return timestamp - firstTimestamp <= Double(sequence - 1) / 23 + 0.04
        }
    }

    private struct Session {
        var listener: NWListener?
        var peer: NWConnection?
        var ready = false
        var needsTopology = true
        var sending = false
        var pending: FaceFrame?
        var channel: ReadingChannel?
        var autoConnect = true
        var resumeApproval: Data?
        var request: UUID?
        var startToken: UInt64?
        var released = false
        var hold: Hold?
        var phase = StreamState.stopped
        var deadline: DispatchTime?
    }

    private let session = Mutex(Session())
    private let queue = DispatchQueue(label: "LipSync.PhoneStream", qos: .userInitiated)
    private let onState: @Sendable (StreamState) -> Void
    private let onCaption: @Sendable (String) -> Void
    private let pairingStore: (any PairingStore)?
    private let onStorageError: @Sendable () -> Void

    init(pairingStore: (any PairingStore)? = nil, onStorageError: @escaping @Sendable () -> Void = {},
         onState: @escaping @Sendable (StreamState) -> Void,
         onCaption: @escaping @Sendable (String) -> Void) {
        self.pairingStore = pairingStore
        self.onStorageError = onStorageError
        self.onState = onState
        self.onCaption = onCaption
    }

    deinit { close() }

    // All transitions run on the stream queue. The UI can lag the socket,
    // so validate commands against this state before sending anything.
    private func publish(_ phase: StreamState, timeout: Int? = nil) {
        let deadline = timeout.map { DispatchTime.now() + .seconds($0) }
        session.withLock { state in
            state.phase = phase
            state.deadline = deadline
            if phase != .starting { state.startToken = nil }
        }
        onState(phase)
        if let deadline {
            queue.asyncAfter(deadline: deadline) { [weak self] in
                guard let self, let peer = self.session.withLock({
                    $0.deadline == deadline ? $0.peer : nil
                }) else { return }
                self.disconnect(peer)
            }
        }
    }

    func start(autoConnect: Bool = true) {
        queue.async { [self] in
            session.withLock { $0.autoConnect = autoConnect }
            guard session.withLock({ $0.listener == nil }) else { return }
            listen()
        }
    }

    private func listen(retrying: Bool = false) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback),
                                                     port: .init(rawValue: FaceWire.port)!)
        do {
            let listener = try NWListener(using: parameters)
            session.withLock { $0.listener = listener }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.session.withLock({ $0.listener === listener }) else { return }
                switch state {
                case .ready: self.publish(.listening)
                case .failed(.posix(.EADDRINUSE)) where !retrying:
                    // Cancellation releases the port asynchronously on a quick stop/start.
                    self.queue.asyncAfter(deadline: .now() + 0.5) { [weak self, weak listener] in
                        guard let self, let listener, self.session.withLock({ $0.listener === listener }) else { return }
                        self.close()
                        self.listen(retrying: true)
                    }
                case .waiting(let error), .failed(let error):
                    self.close()
                    self.publish(.failed(error.localizedDescription))
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] peer in
                guard let self, let listener, self.session.withLock({ $0.listener === listener && $0.peer == nil }) else {
                    peer.cancel()
                    return
                }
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
        let (listener, peer) = session.withLock { state in
            let old = (state.listener, state.peer)
            state = Session()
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
                // Never send a mesh to a new peer on the strength of a
                // previous socket. Wait for Connect or verified resumption.
                if self.session.withLock({ $0.autoConnect }), self.beginResume(peer) {
                    self.receive(peer)
                    return
                }
                self.session.withLock { $0.ready = self.pairingStore == nil }
                self.publish(.connected)
                self.receive(peer)
            case .failed, .waiting, .cancelled: self.disconnect(peer)
            default: break
            }
        }
        peer.start(queue: queue)
    }

    private func disconnect(_ peer: NWConnection) {
        guard session.withLock({ $0.peer === peer }) else { return }
        session.withLock { $0 = Session(listener: $0.listener, autoConnect: $0.autoConnect) }
        peer.forceCancel()
        publish(.listening)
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
        if phase == .reconnecting {
            guard let credential = try? pairingStore?.load(),
                  let response = try? session.withLock({ try $0.channel?.resumeApproval(for: payload, using: credential) })
            else {
                return resumeUnavailable()
            }
            session.withLock { $0.resumeApproval = response }
            publish(.restoring(UUID()), timeout: 95)
            return
        }
        if case .restoring = phase, payload == ReadingWire.pairingUnavailablePayload {
            return resumeUnavailable()
        }
        if session.withLock({ $0.channel == nil }) {
            if payload == ReadingWire.pairingUnavailablePayload,
               session.withLock({ $0.phase == .pairing }) {
                publish(.connected)
                return
            }
            let request = UUID()
            guard let (reply, confirmation) = try session.withLock({ state -> (Data, StreamState)? in
                let channel = ReadingChannel(role: .phone)
                guard case .hello(false) = try channel.receive(payload), !channel.dual,
                      let code = channel.fingerprint else { return nil }
                state.channel = channel
                state.request = request
                return (channel.hello(), .confirm(code: code, request: request))
            }) else { disconnect(peer); return }
            publish(confirmation)
            sendBytes(reply, to: peer)
            return
        }
        guard session.withLock({ $0.request == nil }) else { disconnect(peer); return }
        switch try session.withLock({ try $0.channel?.receive(payload) }) {
        case .ready:
            guard session.withLock({ state in
                if case .restoring = state.phase { return state.resumeApproval == nil }
                return state.phase == .starting || state.phase == .finishing
            }) else {
                disconnect(peer)
                return
            }
            publish(.reading(sharing: false))
        case .begin(let id, false):
            guard session.withLock({ $0.phase == .reading(sharing: false) || $0.phase == .starting }) else {
                disconnect(peer)
                return
            }
            let hold = session.withLock { state -> Hold? in
                // A release can beat the round trip. Never make even a
                // single sample available to the AR queue in that case.
                if state.startToken != nil && state.released { return nil }
                let hold = Hold(id: id, token: state.startToken ?? UInt64.random(in: 1 ... .max),
                                phoneStarted: state.startToken != nil)
                state.released = false
                state.hold = hold
                return hold
            }
            guard let hold else {
                publish(.finishing, timeout: 185)
                sendMessage(.end(id), to: peer)
                return
            }
            publish(.reading(sharing: true))
            watch(hold)
        case .renew(let id):
            // A phone gesture can span several bounded decoder windows.
            // Never prolong a desktop hold, a stalled link or a released touch.
            session.withLock { state in
                guard var hold = state.hold, hold.id == id, hold.phoneStarted, !state.released,
                      DispatchTime.now() < min(hold.deadline, hold.nextPairBy) else { return }
                hold.deadline = DispatchTime.now() + .seconds(8)
                hold.sampleLimit = hold.sequence + 200
                state.hold = hold
            }
        case .caption(_, let text, let final):
            // ReadingChannel binds each caption to its phrase. A draft
            // already in flight at release mustn't revise the waiting text.
            if session.withLock({ final ? $0.phase == .finishing : $0.hold != nil && !$0.released }) {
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

    private func beginResume(_ peer: NWConnection) -> Bool {
        guard (try? pairingStore?.load()) != nil else { return false }
        guard let offer = try? session.withLock({ state -> Data in
            let channel = ReadingChannel(role: .phone)
            let offer = try channel.resumeOffer()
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
            self.resumeUnavailable()
        }
        return true
    }

    private func resumeUnavailable() {
        session.withLock {
            $0.channel = nil
            $0.resumeApproval = nil
        }
        publish(.connected)
    }

    // The camera owner must still be in the foreground and ready. A
    // delayed callback cannot approve another connection.
    func resume(_ request: UUID) {
        queue.async { [self] in
            guard let (peer, approval) = session.withLock({ state -> (NWConnection, Data)? in
                guard state.phase == .restoring(request), let peer = state.peer,
                      let approval = state.resumeApproval else { return nil }
                state.resumeApproval = nil
                state.ready = true
                return (peer, approval)
            }) else { return }
            sendBytes(approval, to: peer)
        }
    }

    func requestPairing(tryRemembered: Bool = false) {
        queue.async { [self] in
            guard let peer = session.withLock({ $0.phase == .connected ? $0.peer : nil }) else { return }
            if tryRemembered, beginResume(peer) { return }
            session.withLock { $0.ready = true }
            // The Mac reader can take up to 90 seconds to load.
            publish(.pairing, timeout: 95)
            sendBytes(ReadingWire.pairingRequest(), to: peer)
        }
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
                if let pairingStore, let credential = session.withLock({ $0.channel?.approvedCredential }) {
                    do { try pairingStore.save(credential) }
                    catch { onStorageError() }
                }
                sendBytes(data, to: peer)
                if session.withLock({ $0.peer === peer }) {
                    publish(.reading(sharing: false))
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
        // Never coalesce visual samples. Bound the queue before dispatch and
        // reject a slow connection instead of transcribing a partial phrase.
        let arrival = DispatchTime.now()
        let pending = session.withLock { state -> Int in
            guard var hold = state.hold, !state.released, hold.token == token, hold.inFlight <= 4 else { return 0 }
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
            guard pending <= 4, arrival <= hold.nextPairBy, DispatchTime.now() < hold.deadline,
                  hold.sequence < hold.sampleLimit, pair.count == ReadingWire.cropBytes,
                  timestamp.isFinite, timestamp >= 0,
                  hold.fit == nil || hold.fit == fit,
                  hold.timestamp.map({ timestamp > $0 && timestamp - $0 <= 0.09 }) ?? true else {
                finish(token, reject: true)
                return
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
        }
    }

    private func finish(_ token: UInt64, reject: Bool) {
        guard let (hold, peer) = session.withLock({ state -> (Hold, NWConnection)? in
            guard let hold = state.hold, hold.token == token, let peer = state.peer else { return nil }
            state.hold = nil
            return (hold, peer)
        }) else { return }
        // Allow one in-flight read, a possible queued window and the final
        // tail, each with the reader's 90s timeout.
        publish(.finishing, timeout: hold.phoneStarted ? 275 : 185)
        let now = DispatchTime.now()
        let invalid = reject || !hold.usableCadence || now > hold.nextPairBy || now >= hold.deadline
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
            guard state.ready else { return nil }
            state.pending = frame
            guard !state.sending else { return nil }
            state.sending = true
            return state.peer
        }
        if let peer { queue.async { [self] in flush(peer) } }
    }

    private func flush(_ peer: NWConnection) {
        let next = session.withLock { state -> (FaceFrame, Bool)? in
            guard state.peer === peer else { return nil }
            guard let frame = state.pending else {
                state.sending = false
                return nil
            }
            state.pending = nil
            let includeTopology = state.needsTopology && frame.isTracked
            if includeTopology { state.needsTopology = false }
            return (frame, includeTopology)
        }
        guard let (frame, includeTopology) = next else { return }
        let data = FaceWire.encode(frame, includeTopology: includeTopology)
        guard !data.isEmpty else { disconnect(peer); return }
        peer.send(content: data, completion: .contentProcessed { [weak self, weak peer] error in
            guard let self, let peer else { return }
            if error == nil { self.flush(peer) } else { self.disconnect(peer) }
        })
    }
}
