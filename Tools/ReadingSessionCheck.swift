// Run both sides with sh Tools/test-phone-loopback.sh or just the Mac check with
// xcrun swiftc -swift-version 6 Shared/{FaceFrame,ReadingWire,PairingStore,NearbyPairing}.swift Mac/{ReadingSession,WindowJoiner,SelfImprovement}.swift Tools/{TestPairingStore,ReadingSessionCheck}.swift -o /tmp/reading-check
// /tmp/reading-check
//
// Exercise the production recording state machine and codec without an iPhone,
// a real reader process, or a camera. USB and the reader are test doubles.
import Foundation
import simd

@MainActor final class ReaderProcess {
    static var calls = 0
    static var cancellations = 0
    static var previews = [Int]()
    static var windows = [(start: UInt8, count: Int)]()
    static var delay = false
    static var empty = false
    static var busy = false
    static var unavailable = false
    static var failNext = false
    static var failures = 0
    static var holdFinals = false
    static var emptyDrafts = false
    static var filler = ""
    static var timed = 0
    static var script = [ScoredReading]()
    static var anyFrames = false
    func warmUp() async throws {
        if Self.unavailable { throw CocoaError(.fileNoSuchFile) }
    }
    func cancel() { Self.cancellations += 1 }
    func retire() { cancel() }
    func transcribeLearning(_ clip: Data) async throws -> ScoredReading { fatalError("Self improvement is off") }
    func learn(_ feedback: ReadingFeedback, readings: [String], kept: [[Int]] = []) -> Task<Int?, Never> { fatalError() }
    func transcribeWindow(_ clip: Data, learn: Bool) async throws -> ScoredReading {
        precondition(!learn)
        Self.timed += 1
        let text = try await transcribe(clip)
        if !Self.script.isEmpty { return Self.script.removeFirst() }
        // Place the label where no neighboring window can claim it.
        let count = clip.count / ReadingWire.cropBytes
        let at = Double(count == WindowJoiner.windowFrames ? WindowJoiner.windowFrames / 2 : count)
        let words = text.split(whereSeparator: \.isWhitespace).count
        return ScoredReading(text: text, times: Array(repeating: at, count: words))
    }
    func corrections() async throws -> [CorrectionRecord] { fatalError() }
    func removeCorrection(_ id: String) async throws { fatalError() }
    func clearCorrections() async throws { fatalError() }
    func transcribe(_ clip: Data, preview: Bool = false) async throws -> String {
        let stride = ReadingWire.cropBytes
        let count = clip.count / stride
        precondition((10...WindowJoiner.limitFrames).contains(count) && clip.count == stride * count && !Self.busy)
        Self.busy = true
        defer { Self.busy = false }
        if !preview && Self.failures > 0 {
            Self.failures -= 1
            throw CocoaError(.fileReadUnknown)
        }
        if Self.failNext {
            Self.failNext = false
            throw CocoaError(.fileReadUnknown)
        }
        let size = stride / 2
        let start = clip[0]
        for index in 0..<(Self.anyFrames ? 0 : count) {
            precondition(clip[index * stride] == start &+ UInt8(truncatingIfNeeded: index))
            precondition(clip[index * stride + size] == start &+ UInt8(truncatingIfNeeded: index + 1))
        }
        if preview {
            Self.previews.append(count)
            while Self.delay { await Task.yield() }
            if Self.emptyDrafts { return "" }
            // A draft after a window begins inside it. Only its last word is new.
            if start != 0 && count > WindowJoiner.overlapFrames { return "old old old old old Draft" }
            return "Draft \(count)"
        }
        Self.calls += 1
        Self.windows.append((start, count))
        while Self.holdFinals { await Task.yield() }
        return Self.empty ? "" : " Final \(count)\(Self.filler) "
    }
}

@MainActor final class USBReceiver: ReadingReceiver {
    var sent = [Data]()
    var resets = 0
    var broken = false
    func sendControl(_ bytes: Data) -> Bool {
        if broken { return false }
        sent.append(Data(bytes.dropFirst(ReadingWire.headerSize)))
        return true
    }

    func resetConnection() { resets += 1 }
    func take() -> Data { sent.removeFirst() }
}

// Layout of a long reading, so these checks follow the chosen window size.
private let W = WindowJoiner.windowFrames
private let S = W - WindowJoiner.overlapFrames
private let due = W + WindowJoiner.lookaheadFrames
private func tail(_ total: Int) -> Int {
    var joiner = WindowJoiner()
    return joiner.remaining(Data(count: total * ReadingWire.cropBytes)).last!.count
}
private func layout(_ total: Int) -> [Int] {
    var joiner = WindowJoiner()
    return joiner.remaining(Data(count: total * ReadingWire.cropBytes)).map(\.count)
}
private func labels(_ total: Int) -> String { layout(total).map { "Final \($0)" }.joined(separator: " ") }
private let F = "Final \(W)"

@main struct ReadingSessionCheck {
    @MainActor static func main() async throws {
        let receiver = USBReceiver()
        var session = ReadingSession()
        session.receiver = receiver
        let face = FaceFrame(timestamp: 0.1, isTracked: true, pose: matrix_identity_float4x4,
                             shapes: ["fitGeneration": Float(2) / 65535], vertices: [], indices: [])
        session.track(face)
        var phone = ReadingChannel(role: .phone)
        func waitUntil(line: Int = #line, _ condition: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition() {
                precondition(ContinuousClock.now < deadline, "Timed out at test line \(line)")
                await Task.yield()
            }
        }
        func send(_ message: ReadingMessage) throws {
            session.receive(Data(try phone.packet(message).dropFirst(ReadingWire.headerSize)))
        }
        do {
            let store = TestPairingStore()
            let original = ReadingSession(pairingStore: store)
            original.receiver = receiver
            original.enable()
            await waitUntil { original.phase == .connecting }
            let initial = ReadingChannel(role: .phone)
            _ = try initial.receive(receiver.take())
            original.receive(Data(initial.hello().dropFirst(8)))
            precondition(store.load() == nil)
            try initial.confirmPairing()
            original.receive(Data(try initial.packet(.allowCaptions).dropFirst(8)))
            guard let credential = initial.approvedCredential else { fatalError() }
            precondition(original.remembersPhone && store.load() == credential)
            original.disconnected()
            let reopened = ReadingSession(pairingStore: store)
            reopened.receiver = receiver
            reopened.onPairing = { fatalError("Automatic reconnect must not present a code") }
            for nearby in [false, true] {
                reopened.nearby = nearby
                let peer = ReadingChannel(role: .phone)
                reopened.receive(Data(try peer.resumeOffer().dropFirst(8)))
                let reply = receiver.take()
                precondition(reopened.phase == .off)
                if nearby {
                    // The camera permission prompt can stay open longer than
                    // the old three-second deadline. No capture is authorized yet.
                    try await Task.sleep(for: .milliseconds(3200))
                    reopened.pressShortcut()
                    precondition(reopened.reconnecting && receiver.sent.isEmpty && !reopened.canStart)
                }
                reopened.receive(Data(try peer.resumeApproval(for: reply, using: credential).dropFirst(8)))
                await waitUntil { reopened.phase == .ready }
                let acknowledgement = try peer.receive(receiver.take())
                precondition(acknowledgement == .ready && receiver.sent.isEmpty && !reopened.canStart)
                reopened.disconnected()
            }
            let stale = ReadingChannel(role: .phone)
            reopened.receive(Data(try stale.resumeOffer().dropFirst(8)))
            let approval = try stale.resumeApproval(for: receiver.take(), using: credential)
            reopened.disconnected()
            reopened.receive(Data(approval.dropFirst(8)))
            precondition(!reopened.reconnecting && reopened.phase == .off)
            precondition(receiver.take() == ReadingWire.pairingUnavailablePayload && receiver.sent.isEmpty)
            reopened.forgetPhone()
            let peer = ReadingChannel(role: .phone)
            reopened.receive(Data(try peer.resumeOffer().dropFirst(8)))
            precondition(!reopened.remembersPhone && store.load() == nil && reopened.phase == .off)
            precondition(receiver.take() == ReadingWire.pairingUnavailablePayload && receiver.sent.isEmpty)
            print("Mac relaunch, reconnect without prompts and forgetting the pairing passed")
        }
        func pair(fromPhone: Bool = false, captions: Bool = false) async throws {
            let request = Data(ReadingWire.pairingRequest().dropFirst(ReadingWire.headerSize))
            if fromPhone {
                session.receive(request)
                precondition(session.phase == .preparing)
            } else {
                session.enable()
            }
            await waitUntil { session.phase != .preparing }
            // A simultaneous pairing request should not open another channel.
            if fromPhone { session.receive(request) }
            guard case .hello(let study) = try phone.receive(receiver.take()) else { fatalError() }
            precondition(!study && !phone.dual)
            session.receive(Data(phone.hello().dropFirst(ReadingWire.headerSize)))
            guard case .pairing(let code) = session.phase, code == phone.fingerprint else { fatalError() }
            session.pressShortcut()
            precondition(!session.toggleIndicator())
            precondition(receiver.sent.isEmpty)
            try phone.confirmPairing()
            try send(captions ? .allowCaptions : .allow)
        }
        func begin(fromPhone: Bool = false) throws -> UInt64 {
            if fromPhone { try send(.requestStart) } else { session.pressShortcut() }
            session.pressShortcut()
            guard case .begin(let id, let study) = try phone.receive(receiver.take()) else { fatalError() }
            precondition(receiver.sent.isEmpty && !study)
            precondition(session.phase == .recording && session.phoneStarted == fromPhone)
            precondition(session.toggleIndicator() && !session.indicatorStarted)
            precondition(session.phase == .recording && receiver.sent.isEmpty)
            return id
        }
        func expectReady(ack: Bool = true, line: Int = #line) async throws {
            await waitUntil(line: line) { session.phase != .decoding }
            if ack {
                guard case .ready = try phone.receive(receiver.take()) else { fatalError() }
            }
            precondition(session.phase == .ready && receiver.sent.isEmpty)
            precondition(!session.phoneStarted && !session.indicatorStarted && !session.shortcutStarted)
        }
        func expectStop(_ id: UInt64) throws {
            guard case .stop(let key) = try phone.receive(receiver.take()), key == id else { fatalError() }
            precondition(receiver.sent.isEmpty)
        }
        func sample(_ id: UInt64, _ n: UInt64, dt: Double = 0.04) throws {
            let size = ReadingWire.cropBytes / 2
            let byte = UInt8(truncatingIfNeeded: n)
            let pair = Data(repeating: byte, count: size) + Data(repeating: byte &+ 1, count: size)
            try send(.sample(holdID: id, sequence: n, timestamp: dt * Double(n), fitGeneration: 2, cropPair: pair))
        }
        func expectCaption(_ id: UInt64, _ text: String, final: Bool = false, line: Int = #line) async throws {
            await waitUntil(line: line) { !receiver.sent.isEmpty }
            let next = try phone.receive(receiver.take())
            precondition(next == .caption(holdID: id, text: text, final: final),
                         "Unexpected caption at line \(line): \(next)")
        }

        do {
            let link = USBReceiver()
            let mac = ReadingSession()
            mac.receiver = link
            mac.nearby = true
            mac.timing.renewal = .milliseconds(20)
            var settings = PhoneSettings(notice: "Welcome")
            settings[.leaseSeconds] = 10
            mac.phoneSettings = settings
            func deliver(_ packet: Data) { mac.receive(Data(packet.dropFirst(ReadingWire.headerSize))) }
            func connect(_ offer: ProtocolOffer?) async throws -> ReadingChannel {
                link.sent = []
                let peer = ReadingChannel(role: .phone, offer: offer)
                mac.startPairingSearch()
                deliver(ReadingWire.pairingRequest())
                _ = try peer.receive(link.take())
                deliver(peer.hello())
                try peer.confirmPairing()
                mac.approveNearby(code: peer.fingerprint!)
                deliver(try peer.packet(.allowCaptions))
                await waitUntil { !link.sent.isEmpty || mac.phase == .off }
                return peer
            }

            let peer = try await connect(ProtocolOffer(appVersion: "1.0 (1)"))
            let offered = try peer.receive(link.take())
            var expected = mac.protocolOffer
            expected.macName = mac.macIdentity.name
            precondition(offered == .negotiate(expected) && mac.phase == .preparing)
            deliver(try peer.negotiate())
            let sent = try peer.receive(link.take()), ready = try peer.receive(link.take())
            precondition(sent == .settings(settings) && ready == .ready && mac.phase == .ready)
            precondition(mac.agreement?.peerAppVersion == "1.0 (1)")
            deliver(try peer.packet(.unknown(tag: 250, body: Data())))
            mac.phoneSettings.notice = nil
            let changed = try peer.receive(link.take())
            precondition(changed == .settings(mac.phoneSettings))

            mac.trackGeneration(2)
            mac.pressShortcut()
            guard case .begin(let id, _) = try peer.receive(link.take()) else { fatalError() }
            precondition(!ReadingWire.offersContinuous(id) && peer.isContinuous(id))
            mac.trackGeneration(nil)
            await waitUntil { !link.sent.isEmpty }
            let renewal = try peer.receive(link.take())
            precondition(renewal == .renew(id) && mac.phase == .recording)
            mac.disconnected()
            precondition(mac.agreement == nil)

            let old = try await connect(ProtocolOffer(version: 99, minimumVersion: 99))
            _ = try old.receive(link.take())
            deliver(try old.negotiate())
            precondition(mac.phase == .off && mac.updateRequired?.device == .mac)
            precondition(mac.message == "Update LipSync on your Mac." && mac.insertionIssue == mac.message)

            mac.protocolOffer.minimumVersion = 2
            _ = try await connect(nil)
            precondition(mac.phase == .off && mac.updateRequired?.device == .phone)
            precondition(mac.message == "Update LipSync on your iPhone.")
            mac.protocolOffer = .current
            let legacy = try await connect(nil)
            let plain = try legacy.receive(link.take())
            precondition(plain == .ready && mac.updateRequired == nil && mac.insertionIssue == nil)
            mac.shutDown()
            print("Negotiation, phone settings and update requirements passed")
        }

        precondition(!session.toggleIndicator() && receiver.sent.isEmpty)
        var pairingPrompts = 0
        session.onPairing = { pairingPrompts += 1 }
        ReaderProcess.unavailable = true
        session.receive(ReadingWire.pairingRequestPayload)
        precondition(pairingPrompts == 1)
        session.onPairing = {}
        await waitUntil { session.phase != .preparing }
        precondition(session.phase == .off && receiver.resets == 0)
        precondition(receiver.take() == ReadingWire.pairingUnavailablePayload && receiver.sent.isEmpty)
        ReaderProcess.unavailable = false
        try await pair()
        precondition(session.canStart)
        session.authorizeReading = { false }
        session.pressShortcut()
        precondition(session.toggleIndicator() && receiver.sent.isEmpty)
        try send(.requestStart)
        try await expectReady()
        precondition(session.frameCount == 0 && ReaderProcess.calls == 0)
        session.authorizeReading = { true }
        print("Missing typing access blocked the phone, shortcut and indicator")
        let id = try begin()
        for n in 0..<10 { try sample(id, UInt64(n)) }
        session.release()
        session.release()
        try expectStop(id)
        precondition(session.phase == .finishing && ReaderProcess.calls == 0)
        try sample(id, 10)
        try send(.end(id))
        try await expectReady()
        precondition(session.transcript == "Final 11" && ReaderProcess.calls == 1)
        session.disconnected()
        precondition(session.transcript.isEmpty && session.phase == .off && receiver.resets == 0)
        precondition(session.history.map(\.text) == ["Final 11"])

        phone = ReadingChannel(role: .phone)
        session.track(face)
        try await pair(fromPhone: true)
        let short = try begin()
        try sample(short, 0)
        session.release()
        try expectStop(short)
        try send(.end(short))
        try await expectReady()
        precondition(session.canStart && ReaderProcess.calls == 1)
        let skipped = try begin()
        try sample(skipped, 0)
        try sample(skipped, 1, dt: 0.12)
        try expectStop(skipped)
        session.pressShortcut()
        precondition(session.frameCount == 0 && !session.canStart && receiver.sent.isEmpty)
        try sample(skipped, 2)
        try send(.end(skipped))
        try await expectReady()
        let fresh = try begin()
        try sample(fresh, 0)
        precondition(session.frameCount == 1)
        session.track(.absent(at: 0.3))
        try expectStop(fresh)
        precondition(!session.canStart && session.frameCount == 0 && ReaderProcess.calls == 1)
        try send(.end(fresh))
        try await expectReady()
        precondition(!session.toggleIndicator() && receiver.sent.isEmpty)
        // If the phone still sees a face, refuse its start without losing pairing.
        try send(.requestStart)
        try await expectReady()
        precondition(!session.canStart)

        session.track(face)
        let aborted = try begin()
        for n in 0..<11 { try sample(aborted, UInt64(n)) }
        session.release()
        try expectStop(aborted)
        session.cancelHold()
        try send(.end(aborted))
        try await expectReady()
        precondition(session.canStart && ReaderProcess.calls == 1 && session.transcript.isEmpty)

        // New samples continue arriving during a slow decode. Only the latest
        // prefix may be scheduled next, and the final waits for the end marker.
        let live = try begin(fromPhone: true)
        ReaderProcess.delay = true
        for n in 0..<16 { try sample(live, UInt64(n)) }
        await waitUntil { ReaderProcess.busy }
        for n in 16..<48 { try sample(live, UInt64(n)) }
        precondition(session.frameCount == 48 && ReaderProcess.previews == [16])
        ReaderProcess.delay = false
        await waitUntil { session.transcript == "Draft 48" }
        precondition(session.phase == .recording && ReaderProcess.previews == [16, 48])
        precondition(session.history.map(\.text) == ["Final 11"])
        ReaderProcess.delay = true
        for n in 48..<60 { try sample(live, UInt64(n)) }
        await waitUntil { ReaderProcess.busy }
        try sample(live, 60)
        // A phone tap ends capture without waiting for a Mac stop command.
        try send(.end(live))
        precondition(session.phase == .decoding && ReaderProcess.calls == 1 && receiver.sent.isEmpty)
        ReaderProcess.delay = false
        try await expectReady()
        precondition(session.canStart && ReaderProcess.calls == 2 && session.transcript == "Final 61")

        // An old draft must not leak into another hold or block its final.
        let cancelled = try begin()
        ReaderProcess.delay = true
        for n in 0..<16 { try sample(cancelled, UInt64(n)) }
        await waitUntil { ReaderProcess.busy }
        session.cancelHold()
        try expectStop(cancelled)
        try send(.end(cancelled))
        try await expectReady()
        let retry = try begin(fromPhone: true)
        for n in 0..<10 { try sample(retry, UInt64(n)) }
        ReaderProcess.delay = false
        await waitUntil { !ReaderProcess.busy }
        precondition(session.transcript.isEmpty)
        session.release()
        try expectStop(retry)
        try send(.end(retry))
        try await expectReady()
        precondition(session.transcript == "Final 10")

        let quiet = try begin()
        for n in 0..<16 { try sample(quiet, UInt64(n)) }
        await waitUntil { !session.transcript.isEmpty }
        ReaderProcess.empty = true
        session.release()
        try expectStop(quiet)
        try send(.end(quiet))
        try await expectReady()
        precondition(session.transcript.isEmpty && session.canStart)
        let interrupted = try begin()
        for n in 0..<16 { try sample(interrupted, UInt64(n)) }
        await waitUntil { !session.transcript.isEmpty }
        try send(.reject(interrupted))
        try await expectReady()
        precondition(session.transcript.isEmpty && session.canStart)

        // Both devices start at once. The Mac's command is already in flight.
        session.pressShortcut()
        try send(.requestStart)
        guard case .begin(let simultaneous, false) = try phone.receive(receiver.take()) else { fatalError() }
        precondition(session.phase == .recording && !session.phoneStarted && receiver.sent.isEmpty)
        for n in 0..<10 { try sample(simultaneous, UInt64(n)) }
        try send(.end(simultaneous))
        session.release() // late key-up after the phone stopped
        try await expectReady()

        ReaderProcess.empty = false
        // Fail a final without losing the pairing, then recover on a shortcut.
        let failed = try begin()
        for i in 0..<10 { try sample(failed, UInt64(i)) }
        ReaderProcess.failNext = true
        session.release()
        try expectStop(failed)
        try send(.end(failed))
        try await expectReady()
        precondition(session.message != nil && receiver.resets == 0 && session.canStart)
        // Rejections, empty reads, cancelled holds and failed finals leave no drafts behind.
        precondition(session.history.map(\.text) == ["Final 10", "Final 61", "Final 11"])
        var inserted = [String]()
        session.expand = { "expanded " + $0 }
        session.captureInsertion = { { inserted.append($0); return nil } }
        session.pressShortcut()
        guard case .begin(let global, false) = try phone.receive(receiver.take()) else { fatalError() }
        precondition(session.toggleIndicator() && session.shortcutStarted && receiver.sent.isEmpty)
        for i in 0..<16 { try sample(global, UInt64(i)) }
        await waitUntil { session.transcript == "Draft 16" }
        precondition(inserted.isEmpty && session.shortcutStarted)
        session.clearHistory()
        precondition(session.history.isEmpty && session.transcript == "Draft 16")
        session.release()
        try expectStop(global)
        try send(.end(global))
        try await expectReady()
        precondition(inserted == ["expanded Final 16"] && session.transcript == inserted.first)
        precondition(session.history.map(\.text) == inserted)
        precondition(session.insertedCount == 1 && !session.shortcutStarted)
        // A shortcut with no eligible text field still produces a final transcript.
        session.captureInsertion = { nil }
        let noTarget = try begin()
        ReaderProcess.failNext = true
        for i in 0..<16 { try sample(noTarget, UInt64(i)) }
        await waitUntil { !ReaderProcess.failNext }
        session.release()
        try expectStop(noTarget)
        try send(.end(noTarget))
        try await expectReady()
        precondition(inserted.count == 1 && session.transcript == "expanded Final 16")
        // Equal phrases are separate entries. Deleting the older one leaves the footer intact.
        precondition(session.history.count == 2)
        let latest = session.history[0].id
        session.removeHistory(session.history[1])
        precondition(session.history.map(\.id) == [latest] && session.transcript == "expanded Final 16")
        // The destination is decided once, at the start. Never redirect a
        // pending result to the next field or insert a cancelled draft.
        var captures = 0
        session.captureInsertion = {
            captures += 1
            return { _ in "Focus changed" }
        }
        let moved = try begin(fromPhone: true)
        for i in 0..<10 { try sample(moved, UInt64(i)) }
        session.captureInsertion = { { inserted.append($0); return nil } }
        try send(.end(moved))
        try await expectReady()
        precondition(captures == 1 && session.insertionIssue == "Focus changed")
        precondition(session.transcript == "expanded Final 10" && inserted.count == 1)
        precondition(session.history.first?.text == session.transcript)
        session.removeHistory(session.history[0])
        precondition(session.transcript.isEmpty && session.insertionIssue == nil && session.history.count == 1)
        session.pressShortcut()
        guard case .begin(let abandon, false) = try phone.receive(receiver.take()) else { fatalError() }
        for i in 0..<10 { try sample(abandon, UInt64(i)) }
        session.cancelHold()
        try expectStop(abandon)
        try send(.end(abandon))
        try await expectReady()
        precondition(session.insertionIssue == nil && inserted.count == 1 && session.insertedCount == 1)
        // A phone tap can start and finish a phrase without any Mac key.
        // Acknowledge it after the editor's asynchronous result, exactly once.
        var waitingForConfirmation = false
        var confirm = false
        session.captureInsertion = {
            { text in
                inserted.append(text)
                waitingForConfirmation = true
                while !confirm { await Task.yield() }
                return nil
            }
        }
        let fromButton = try begin(fromPhone: true)
        for i in 0..<12 { try sample(fromButton, UInt64(i)) }
        try send(.end(fromButton))
        await waitUntil { waitingForConfirmation }
        precondition(receiver.sent.isEmpty && session.phase == .decoding)
        precondition(session.history.count == 1 && !session.canDiscard)
        confirm = true
        try await expectReady()
        precondition(inserted == ["expanded Final 16", "expanded Final 12"])
        precondition(session.insertionIssue == nil && session.insertedCount == 2)
        // Two clicks must deliver exactly one final to the original field.
        // Ignore a held shortcut or late clicks until decoding is complete.
        let previousCaptures = captures
        session.captureInsertion = {
            captures += 1
            return { inserted.append($0); return nil }
        }
        precondition(session.toggleIndicator() && session.indicatorStarted)
        try send(.requestStart)
        guard case .begin(let pill, false) = try phone.receive(receiver.take()) else { fatalError() }
        session.captureInsertion = { preconditionFailure("Destination was not pinned") }
        session.pressShortcut()
        precondition(!session.phoneStarted && !session.shortcutStarted && receiver.sent.isEmpty)
        for i in 0..<16 { try sample(pill, UInt64(i)) }
        await waitUntil { session.transcript == "Draft 16" }
        precondition(session.indicatorStarted && captures == previousCaptures + 1 && inserted.count == 2)
        precondition(session.toggleIndicator() && session.phase == .finishing)
        try expectStop(pill)
        precondition(session.toggleIndicator() && receiver.sent.isEmpty)
        try send(.end(pill))
        precondition(session.phase == .decoding && session.toggleIndicator() && receiver.sent.isEmpty)
        try await expectReady()
        precondition(inserted.last == "expanded Final 16" && inserted.count == 3 && session.insertedCount == 3)
        session.captureInsertion = { { inserted.append($0); return nil } }
        precondition(session.toggleIndicator())
        guard case .begin(let interruptedPill, false) = try phone.receive(receiver.take()) else { fatalError() }
        for i in 0..<10 { try sample(interruptedPill, UInt64(i)) }
        session.cancelHold()
        try expectStop(interruptedPill)
        try send(.end(interruptedPill))
        try await expectReady()
        precondition(inserted.count == 3)
        precondition(session.history.map(\.text) == Array(inserted.reversed()))
        print("Indicator setup, exclusive click-to-start/stop, pinned insertion and cancellation passed")
        let lost = try begin(fromPhone: true)
        try sample(lost, 0)
        session.disconnected()
        precondition(session.phase == .off && !session.phoneStarted && session.frameCount == 0)
        phone = ReadingChannel(role: .phone)
        session.track(face)
        try await pair()
        session.receive(Data([0]))
        precondition(session.phase == .off && receiver.resets == 1)

        // On a green-mesh phone there must be no wire traffic between
        // End/Reject and the next Begin. Reuse one pairing past the history limit.
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let file = directory.appending(path: "History.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        session = ReadingSession(legacyMeshPhone: true, historyURL: file)
        precondition(session.historyError == nil && session.history.isEmpty)
        session.receiver = receiver
        session.track(face)
        phone = ReadingChannel(role: .phone)
        try await pair()
        let brief = try begin()
        session.release()
        try expectStop(brief)
        try send(.end(brief))
        try await expectReady(ack: false)
        let rejected = try begin()
        try send(.reject(rejected))
        try await expectReady(ack: false)
        let before = ReaderProcess.calls
        var oldest: UUID?
        for n in 1...51 {
            let key = try begin()
            for i in 0..<10 { try sample(key, UInt64(i)) }
            session.release()
            try expectStop(key)
            try send(.end(key))
            try await expectReady(ack: false)
            precondition(session.transcript == "Final 10" && ReaderProcess.calls == before + n)
            precondition(session.canStart && receiver.resets == 1)
            if n == 1 { oldest = session.history[0].id }
            if n == 50 { precondition(session.history.last?.id == oldest) }
        }
        precondition(session.history.count == 50 && !session.history.contains { $0.id == oldest })
        let reopened = ReadingSession(historyURL: file)
        precondition(reopened.history == session.history && reopened.transcript.isEmpty)
        reopened.removeHistory(reopened.history[0])
        precondition(ReadingSession(historyURL: file).history == Array(session.history.dropFirst()))
        session.clearHistory()
        precondition(session.history.isEmpty && session.transcript.isEmpty && session.canStart)
        precondition(ReadingSession(historyURL: file).history.isEmpty)
        try Data("bad data".utf8).write(to: file)
        let invalid = ReadingSession(historyURL: file)
        precondition(invalid.historyError != nil)
        invalid.clearHistory()
        precondition(ReadingSession(historyURL: file).historyError == nil)
        print("Persistent history reload, date and ID preservation, draft exclusion, removal, clearing and eviction passed")

        // A phone with its own controls requires Ready, even in this build.
        session.disconnected()
        session.track(face)
        phone = ReadingChannel(role: .phone)
        try await pair(fromPhone: true)
        let newer = try begin()
        session.release()
        try expectStop(newer)
        try send(.end(newer))
        try await expectReady()
        session.disconnected()
        session.track(face)
        phone = ReadingChannel(role: .phone)
        try await pair()
        let older = try begin()
        try send(.reject(older))
        try await expectReady(ack: false)
        let local = try begin(fromPhone: true)
        try send(.end(local))
        try await expectReady()
        print("Green-mesh protocol: 51 consecutive phrases, short hold, reject and phone controls passed")

        session.disconnected()
        session = ReadingSession()
        session.receiver = receiver
        session.track(face)
        phone = ReadingChannel(role: .phone)
        try await pair(captions: true)
        session.expand = { "private expansion of " + $0 }
        inserted.removeAll()
        session.captureInsertion = { { inserted.append($0); return nil } }
        let remote = try begin()
        for n in 0..<16 { try sample(remote, UInt64(n)) }
        try await expectCaption(remote, "Draft 16")
        try send(.reject(remote))
        try await expectCaption(remote, "", final: true)
        try await expectReady()
        precondition(session.history.isEmpty && inserted.isEmpty)

        // A reading that fits in one window never asks for word times.
        precondition(ReaderProcess.timed == 0)
        // Two full windows and the shortest valid tail. Neighboring windows
        // overlap. Only the Mac gets the saved replacement, and it inserts
        // the complete phrase once.
        ReaderProcess.windows = []
        let long = try begin(fromPhone: true)
        for n in 0..<due { try sample(long, UInt64(n)) }
        try await expectCaption(long, "Draft 16")
        try await expectCaption(long, F)
        precondition(session.history.isEmpty && inserted.isEmpty)
        for n in due..<(W + 25) { try sample(long, UInt64(n)) }
        await waitUntil { !receiver.sent.isEmpty }
        guard case .caption(_, let drafted, false) = try phone.receive(receiver.take()) else { fatalError() }
        precondition(drafted.hasPrefix(F + " ") && drafted.hasSuffix(" Draft") && ReaderProcess.previews.last == 75)
        let total = due + S
        for n in (W + 25)..<total { try sample(long, UInt64(n)) }
        try send(.end(long))
        let result = "\(F) \(F) Final \(tail(total))"
        try await expectCaption(long, result, final: true)
        try await expectReady()
        precondition(ReaderProcess.windows.map(\.start) == [0, S, total - tail(total)].map { UInt8(truncatingIfNeeded: $0) })
        precondition(ReaderProcess.windows.map(\.count) == [W, W, tail(total)] && ReaderProcess.timed == 3)
        precondition(inserted == ["private expansion of " + result] && session.history.map(\.text) == inserted)

        let failedFinal = try begin()
        for n in 0..<16 { try sample(failedFinal, UInt64(n)) }
        try await expectCaption(failedFinal, "Draft 16")
        ReaderProcess.failNext = true
        session.release()
        try expectStop(failedFinal)
        try send(.end(failedFinal))
        try await expectCaption(failedFinal, "", final: true)
        try await expectReady()

        // A stalled preview cannot create an unbounded queue. Capture stops
        // and the buffered video is kept in History without typing.
        let overrun = try begin(fromPhone: true)
        ReaderProcess.delay = true
        for n in 0..<16 { try sample(overrun, UInt64(n)) }
        await waitUntil { ReaderProcess.busy }
        for n in 16..<351 { try sample(overrun, UInt64(n)) }
        try expectStop(overrun)
        try send(.end(overrun))
        ReaderProcess.delay = false
        try await expectCaption(overrun, labels(350), final: true)
        try await expectReady()
        precondition(inserted.count == 1 && session.history.count == 2 && session.stoppedEarly)
        precondition(session.insertionIssue?.hasPrefix("The reader fell behind.") == true)
        print("Live captions, uninterrupted multi-window capture, final correction and bounded backlog passed")

        // A reading released before a disconnect is still decoded for History.
        // Resume the same trusted phone with no draft, hold or stale face.
        session.disconnected()
        let store = TestPairingStore()
        let credential = Data(repeating: 7, count: 32)
        store.save(credential)
        session = ReadingSession(pairingStore: store)
        session.nearby = true
        session.receiver = receiver
        inserted.removeAll()
        session.captureInsertion = { { inserted.append($0); return nil } }
        session.onPairing = { fatalError("Should restore without a pairing prompt") }
        func reconnect() async throws {
            phone = ReadingChannel(role: .phone)
            session.receive(Data(try phone.resumeOffer().dropFirst(8)))
            let approval = try phone.resumeApproval(for: receiver.take(), using: credential)
            session.receive(Data(approval.dropFirst(8)))
            await waitUntil { session.phase == .ready }
            try await expectReady()
            precondition(!session.canStart && session.transcript.isEmpty && !session.reconnecting)
            session.track(face)
        }
        try await reconnect()
        let pending = try begin(fromPhone: true)
        ReaderProcess.delay = true
        for n in 0..<16 { try sample(pending, UInt64(n)) }
        await waitUntil { ReaderProcess.busy }
        try send(.end(pending))
        precondition(session.phase == .decoding)
        session.disconnected()
        ReaderProcess.delay = false
        await waitUntil { !ReaderProcess.busy }
        await waitUntil { session.history.map(\.text) == ["Final 16"] }
        precondition(receiver.sent.isEmpty && inserted.isEmpty)
        session.clearHistory()
        try await reconnect()
        let idleCancels = ReaderProcess.cancellations
        let lostHold = try begin()
        try sample(lostHold, 0)
        session.disconnected()
        precondition(ReaderProcess.cancellations == idleCancels && session.frameCount == 0)
        try await reconnect()
        let recovered = try begin(fromPhone: true)
        for n in 0..<16 { try sample(recovered, UInt64(n)) }
        try await expectCaption(recovered, "Draft 16")
        try send(.end(recovered))
        try await expectCaption(recovered, "Final 16", final: true)
        try await expectReady()
        precondition(inserted == ["Final 16"] && session.history.map(\.text) == inserted)
        print("Wireless camera delay, stale approval rejection, idle reuse and interrupted decode recovery passed")
        session.disconnected()
        try await checkContinuous()
        print("Phone and Mac controls, live draft, final, cancellation and stream checks passed")
    }

    @MainActor static func checkContinuous() async throws {
        let receiver = USBReceiver()
        let store = TestPairingStore()
        let credential = Data(repeating: 9, count: 32)
        store.save(credential)
        let session = ReadingSession(pairingStore: store)
        session.nearby = true
        session.receiver = receiver
        var inserted = [String]()
        session.captureInsertion = { { inserted.append($0); return nil } }
        var phone = ReadingChannel(role: .phone)
        var id: UInt64 = 0
        var sequence: UInt64 = 0
        var time = 0.0
        var fit: UInt16 = 2
        var renewals = 0
        var stops = 0
        var finals = [String]()

        func wait(_ line: Int = #line, _ condition: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition() {
                precondition(ContinuousClock.now < deadline, "Timed out at test line \(line): \(session.phase)")
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        func send(_ message: ReadingMessage) throws {
            session.receive(Data(try phone.packet(message).dropFirst(ReadingWire.headerSize)))
        }
        func drain() {
            while !receiver.sent.isEmpty {
                switch try! phone.receive(receiver.take()) {
                case .begin(let next, _): id = next
                case .renew: renewals += 1
                case .stop: stops += 1
                case .caption(_, let text, true): finals.append(text)
                default: break
                }
            }
        }
        func connect() async throws {
            receiver.sent = []
            phone = ReadingChannel(role: .phone)
            session.receive(Data(try phone.resumeOffer().dropFirst(8)))
            session.receive(Data(try phone.resumeApproval(for: receiver.take(), using: credential).dropFirst(8)))
            await wait { session.phase == .ready }
            drain()
            session.trackGeneration(2)
        }
        func start(_ how: String) throws {
            (sequence, time, fit, renewals, stops) = (0, 0, 2, 0, 0)
            ReaderProcess.windows = []
            ReaderProcess.previews = []
            switch how {
            case "phone": try send(.requestStart)
            case "pill": precondition(session.toggleIndicator())
            default: session.pressShortcut()
            }
            drain()
            precondition(session.phase == .recording && session.canDiscard)
            try send(.acceptContinuous(id))
        }
        func feed(_ count: Int) throws {
            let size = ReadingWire.cropBytes / 2
            for _ in 0..<count {
                let byte = UInt8(truncatingIfNeeded: sequence)
                let pair = Data(repeating: byte, count: size) + Data(repeating: byte &+ 1, count: size)
                try send(.sample(holdID: id, sequence: sequence, timestamp: time, fitGeneration: fit, cropPair: pair))
                sequence += 1
                time += 0.04
            }
        }
        func commit() async throws {
            let before = ReaderProcess.windows.count
            try feed(due)
            await wait { ReaderProcess.windows.count > before && !ReaderProcess.busy }
            try await Task.sleep(for: .milliseconds(5))
            drain()
        }
        func finish() async throws {
            drain()
            try send(.end(id))
            await wait { session.phase == .ready }
            drain()
            precondition(!session.canDiscard)
        }

        try await connect()
        // Every way of starting continues past the old limit and types once.
        for how in ["phone", "shortcut", "pill"] {
            try start(how)
            try await commit()
            try feed(90)
            try await finish()
            precondition(inserted.last == "\(F) Final \(tail(due + 90))" && session.insertionIssue == nil)
        }
        precondition(inserted.count == 3)

        // More than 64 KiB of text no longer ends the reading.
        ReaderProcess.filler = String(repeating: "a", count: 70_000)
        try start("shortcut")
        try await commit()
        precondition(session.phase == .recording && stops == 0)
        ReaderProcess.filler = ""
        try await finish()
        precondition(inserted.last!.utf8.count > 70_000)

        // Words read twice in the shared frames are typed once. A run that
        // follows a gap is never joined with the one before.
        let second = W + 60
        let shared = Double(second - tail(second)), middle = (shared + Double(W)) / 2
        func overlapping() -> [ScoredReading] {
            [ScoredReading(text: "see you at noon", times: [20, 60, middle - 15, middle + 15]),
             ScoredReading(text: "at noon tomorrow", times: [middle - 14 - shared, middle + 16 - shared,
                                                             Double(W + 30) - shared])]
        }
        try start("shortcut")
        ReaderProcess.script = overlapping()
        try await commit()
        precondition(session.transcript == "see you at noon")
        try feed(second - due)
        try await finish()
        precondition(inserted.last == "see you at noon tomorrow")
        inserted.removeLast()
        try start("shortcut")
        ReaderProcess.script = overlapping() + [ScoredReading(text: "at noon", times: [5, 30])]
        try feed(second)
        time += 1
        try feed(due)
        try await finish()
        precondition(inserted.last == "see you at noon tomorrow at noon Final \(tail(due))", inserted.last!)
        inserted.removeLast()
        session.removeHistory(session.history[0])
        session.removeHistory(session.history[0])

        // A lost face, a new track and a hiccup each close the current run.
        try start("shortcut")
        try feed(40)
        session.trackGeneration(nil)
        precondition(session.phase == .recording)
        time += 3
        fit = 3
        session.trackGeneration(3)
        try feed(30)
        time += 0.2
        try feed(5)
        fit = 4
        try feed(20)
        time += 1
        try feed(3)
        try await finish()
        precondition(ReaderProcess.windows.map(\.count) == [40, 30, 20])
        precondition(inserted.last == "Final 40 Final 30 Final 20")
        print("Continuous shortcut, pill and phone readings, long text and gap recovery passed")

        // Faults keep finished text and the valid tail, and never type.
        let typed = inserted.count
        try start("shortcut")
        try await commit()
        try send(.reject(id))
        await wait { session.phase == .ready }
        drain()
        precondition(finals.last == labels(due) && session.history.first?.text == finals.last)
        precondition(session.insertionIssue?.contains("saved in History") == true && inserted.count == typed)

        // One failed window is retried. A second failure keeps earlier text.
        try start("shortcut")
        ReaderProcess.failures = 1
        try await commit()
        precondition(session.phase == .recording)
        ReaderProcess.failures = 1
        try feed(S)
        await wait { session.phase == .finishing }
        try await finish()
        precondition(finals.last == F && inserted.count == typed)
        precondition(session.insertionIssue?.hasPrefix("The reader stopped working.") == true)

        try start("pill")
        try await commit()
        session.interruptReading("Asleep.")
        try await finish()
        precondition(session.insertionIssue == "Asleep. Your text is saved in History." && inserted.count == typed)

        // A short fault with nothing finished still leaves no history.
        var saved = session.history.count
        try start("shortcut")
        try feed(20)
        try send(.reject(id))
        await wait { session.phase == .ready }
        drain()
        precondition(session.history.count == saved && finals.last == "")

        // A longer fault before the first window is finished keeps the text.
        try start("shortcut")
        try feed(200)
        try send(.reject(id))
        await wait { session.phase == .ready }
        drain()
        precondition(finals.last == "Final 200" && session.history.count == saved + 1 && inserted.count == typed)
        saved += 1

        // So does a disconnect, although the channel is already gone.
        try start("shortcut")
        try feed(200)
        session.disconnected()
        try await connect()
        await wait { session.history.count == saved + 1 }
        precondition(session.history.first?.text == "Final 200" && inserted.count == typed)
        saved += 1

        // Discarding drops everything, while recording and while decoding.
        try start("pill")
        try await commit()
        session.discardReading()
        try await finish()
        precondition(session.history.count == saved && finals.last == "" && session.transcript.isEmpty)
        try start("phone")
        try await commit()
        ReaderProcess.holdFinals = true
        try send(.end(id))
        await wait { ReaderProcess.busy }
        session.discardReading()
        drain()
        ReaderProcess.holdFinals = false
        await wait { !ReaderProcess.busy }
        try await Task.sleep(for: .milliseconds(10))
        precondition(session.phase == .ready && session.history.count == saved && inserted.count == typed)

        // Disconnecting saves finished text at once, then adds the tail.
        try start("shortcut")
        try await commit()
        session.disconnected()
        saved += 1
        precondition(session.history.count == saved && session.history.first?.text == F)
        precondition(session.message == ReadingSession.connectionEnded && inserted.count == typed)
        try await connect()
        await wait { session.history.first?.text == labels(due) }
        precondition(session.history.count == saved)
        precondition(session.stoppedEarly && session.insertionIssue?.hasPrefix("The connection ended.") == true)
        // The window in flight and the backlog survive a disconnect too.
        try start("shortcut")
        ReaderProcess.holdFinals = true
        let backlog = W + S + 50
        try feed(backlog)
        await wait { ReaderProcess.windows.count == 1 }
        time += 1
        try feed(20)
        session.disconnected()
        ReaderProcess.holdFinals = false
        try await connect()
        saved += 1
        await wait { session.history.first?.text == labels(backlog) + " Final 20" }
        precondition(session.history.count == saved && inserted.count == typed)
        precondition(session.insertionIssue?.hasPrefix("The connection ended.") == true)
        // Leftover video is joined like a live reading, both with text saved
        // before the disconnect and with the window that was in flight.
        for inFlight in [false, true] {
            try start("shortcut")
            ReaderProcess.script = overlapping()
            if inFlight {
                ReaderProcess.holdFinals = true
                try feed(second)
                await wait { ReaderProcess.windows.count == 1 }
            } else {
                try await commit()
                try feed(second - due)
            }
            session.disconnected()
            if !inFlight { precondition(session.history.first?.text == "see you at noon") }
            ReaderProcess.holdFinals = false
            try await connect()
            await wait { session.history.first?.text == "see you at noon tomorrow" }
            precondition(ReaderProcess.windows.count == 2 && session.history.count == saved + 1)
            session.removeHistory(session.history[0])
        }
        // So does a final pass that was still running.
        try start("phone")
        ReaderProcess.holdFinals = true
        try feed(30)
        try send(.end(id))
        await wait { ReaderProcess.windows.count == 1 }
        session.disconnected()
        ReaderProcess.holdFinals = false
        try await connect()
        saved += 1
        await wait { session.history.first?.text == "Final 30" }
        precondition(session.history.count == saved)
        precondition(ReaderProcess.windows.count == 1 && inserted.count == typed)

        // Reconnecting does not wait for a backlog. A new reading goes first,
        // and each interrupted reading keeps its own entry in order.
        try start("shortcut")
        ReaderProcess.holdFinals = true
        try feed(backlog)
        await wait { ReaderProcess.windows.count == 1 }
        session.disconnected()
        try await connect()
        try start("phone")
        try feed(20)
        ReaderProcess.holdFinals = false
        await wait { session.history.first?.text == F }
        try await Task.sleep(for: .milliseconds(10))
        precondition(ReaderProcess.windows.isEmpty)
        try await finish()
        await wait { session.history[1].text == labels(backlog) }
        precondition(session.history[0].text == "Final 20" && inserted.last == "Final 20")
        // Its notice does not attach to the newer reading, even when the
        // leftover text is first saved after that reading finished.
        precondition(session.insertionIssue == nil && !session.stoppedEarly)
        try start("shortcut")
        ReaderProcess.holdFinals = true
        ReaderProcess.script = [ScoredReading(text: "")]
        try feed(backlog)
        await wait { ReaderProcess.windows.count == 1 }
        session.disconnected()
        try await connect()
        try start("phone")
        try feed(20)
        ReaderProcess.holdFinals = false
        await wait { ReaderProcess.script.isEmpty && !ReaderProcess.busy }
        try await finish()
        let late = String(labels(backlog).dropFirst(F.count + 1))
        await wait { session.history[1].text == late }
        precondition(session.history[0].text == "Final 20" && session.insertionIssue == nil && !session.stoppedEarly)
        inserted.removeLast()
        try start("shortcut")
        ReaderProcess.holdFinals = true
        try feed(backlog)
        await wait { ReaderProcess.windows.count == 1 }
        session.disconnected()
        try await connect()
        try start("phone")
        try feed(30)
        try send(.end(id))
        session.disconnected()
        try await connect()
        ReaderProcess.holdFinals = false
        await wait { session.history.prefix(2).map(\.text) == ["Final 30", labels(backlog)] }
        // Clearing History also drops what is still waiting.
        try start("shortcut")
        ReaderProcess.holdFinals = true
        try feed(backlog)
        await wait { ReaderProcess.windows.count == 1 }
        session.disconnected()
        try await connect()
        session.clearHistory()
        ReaderProcess.holdFinals = false
        try await Task.sleep(for: .milliseconds(20))
        precondition(session.history.isEmpty && ReaderProcess.windows.count == 1)
        saved = 0
        let typedNow = inserted.count
        print("Faults, reader retry, discard and disconnect handling passed")

        // Losing the phone while typing neither drops nor cuts off the text.
        var typingNow = false, finishTyping = false
        session.captureInsertion = {
            { text in
                typingNow = true
                while !finishTyping { await Task.yield() }
                precondition(!Task.isCancelled)
                inserted.append(text)
                return nil
            }
        }
        try start("phone")
        try feed(12)
        try send(.end(id))
        await wait { typingNow }
        precondition(session.history.count == saved && session.transcript == "Final 12")
        session.disconnected()
        precondition(session.history.first?.text == "Final 12" && session.history.count == saved + 1)
        receiver.sent = []
        try await connect()
        let insertedBefore = session.insertedCount
        finishTyping = true
        await wait { session.insertedCount == insertedBefore + 1 }
        precondition(inserted.last == "Final 12" && session.history.count == saved + 1)
        precondition(session.phase == .ready && receiver.sent.isEmpty)
        // The same holds when the final caption itself cannot be sent.
        try start("phone")
        try feed(13)
        receiver.broken = true
        try send(.end(id))
        await wait { inserted.last == "Final 13" }
        precondition(session.phase == .off && session.history.first?.text == "Final 13")
        receiver.broken = false
        session.captureInsertion = { { inserted.append($0); return nil } }
        try await connect()
        print("Typing and History survived a disconnect during insertion")

        // A full buffer stops capture and decodes all of it without drafts.
        session.timing.backlogFrames = 600
        try start("shortcut")
        ReaderProcess.holdFinals = true
        try feed(due)
        await wait { ReaderProcess.busy }
        try feed(601)
        drain()
        precondition(stops == 1 && session.frameCount == W + 600)
        try send(.end(id))
        ReaderProcess.holdFinals = false
        await wait { session.phase == .ready }
        drain()
        precondition(ReaderProcess.windows.map(\.count) == layout(W + 600) && inserted.count == typedNow + 2)
        // Falling behind pauses drafts until the reader catches up.
        try start("shortcut")
        ReaderProcess.holdFinals = true
        try feed(due)
        await wait { ReaderProcess.busy }
        try feed(90)
        ReaderProcess.previews = []
        ReaderProcess.holdFinals = false
        try await Task.sleep(for: .milliseconds(20))
        try feed(20)
        try await Task.sleep(for: .milliseconds(20))
        precondition(ReaderProcess.previews.isEmpty)
        try feed(S - 105)
        await wait { ReaderProcess.windows.count == 2 }
        try await Task.sleep(for: .milliseconds(10))
        try feed(10)
        await wait { !ReaderProcess.previews.isEmpty }
        try await finish()
        print("Backlog buffering and draft suppression passed")

        // Held readings renew through silence. Hands-free ones time out.
        session.timing.renewal = .milliseconds(20)
        session.timing.unattended = .milliseconds(150)
        ReaderProcess.empty = true
        ReaderProcess.emptyDrafts = true
        for how in ["shortcut", "phone"] {
            try start(how)
            try await commit()
            await wait { drain(); return renewals >= 15 }
            precondition(session.phase == .recording && stops == 0)
            if how == "phone" {
                try send(.lock(id))
                await wait { session.phase == .finishing }
            }
            try await finish()
        }
        ReaderProcess.empty = false
        // Words without sustained mouth movement do not keep it alive.
        try start("pill")
        try await commit()
        await wait { session.phase == .finishing }
        try await finish()
        precondition(session.insertionIssue?.hasPrefix("Stopped after no words") == true)

        // Speech in finished windows keeps a hands-free reading alive.
        // Words seen only in the shared frames do not.
        ReaderProcess.anyFrames = true
        func moving(_ count: Int) throws {
            let side = ReadingWire.cropWidth
            for _ in 0..<count {
                var pair = Data(repeating: 100, count: ReadingWire.cropBytes)
                if (sequence / 4) % 2 == 1 {
                    for row in 28..<60 {
                        let at = side * side + row * side
                        pair.replaceSubrange((at + 16)..<(at + 72), with: repeatElement(UInt8(160), count: 56))
                    }
                }
                try send(.sample(holdID: id, sequence: sequence, timestamp: time, fitGeneration: fit, cropPair: pair))
                sequence += 1
                time += 0.04
            }
        }
        func window(_ text: String, at: Double) async throws {
            let before = ReaderProcess.windows.count
            ReaderProcess.script = [ScoredReading(text: text, times: Array(repeating: at, count: 4))]
            try moving(before == 0 ? due : S)
            await wait { ReaderProcess.windows.count > before && !ReaderProcess.busy }
            try await Task.sleep(for: .milliseconds(10))
        }
        session.timing.unattended = .milliseconds(400)
        try start("pill")
        for text in ["see you at noon", "bring the blue folder", "call me after lunch", "we leave on friday"] {
            try await window(text, at: Double(W / 2))
            try await Task.sleep(for: .milliseconds(150))
            precondition(session.phase == .recording)
        }
        try await window("only in shared frames", at: 2)
        await wait { session.phase == .finishing }
        try await finish()
        precondition(session.insertionIssue?.hasPrefix("Stopped after no words") == true)
        ReaderProcess.anyFrames = false
        ReaderProcess.emptyDrafts = false
        session.disconnected()

        func clip(moving: Int) -> Data {
            let side = ReadingWire.cropWidth
            var data = Data(count: 175 * ReadingWire.cropBytes)
            data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                bytes.initializeMemory(as: UInt8.self, repeating: 100)
                for index in 0..<moving where (index / 4) % 2 == 1 {
                    for row in 28..<60 {
                        for column in 16..<72 {
                            bytes[index * ReadingWire.cropBytes + side * side + row * side + column] = 160
                        }
                    }
                }
            }
            return data
        }
        let talking = clip(moving: 60)
        precondition(SpeechActivity.isSpeech("see you at noon", frames: talking))
        precondition(!SpeechActivity.isSpeech("thank you", frames: talking))
        precondition(!SpeechActivity.isSpeech("you you you you", frames: talking))
        precondition(!SpeechActivity.isSpeech("see you at noon", frames: clip(moving: 6)))
        precondition(!SpeechActivity.isSpeech("see you at noon", frames: clip(moving: 0)))

        // Text being typed is on disk before History shows it.
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "History.json")
        let durable = ReadingSession(historyURL: file, pairingStore: store)
        durable.nearby = true
        durable.receiver = receiver
        phone = ReadingChannel(role: .phone)
        durable.receive(Data(try phone.resumeOffer().dropFirst(8)))
        durable.receive(Data(try phone.resumeApproval(for: receiver.take(), using: credential).dropFirst(8)))
        await wait { durable.phase == .ready }
        drain()
        durable.trackGeneration(2)
        (typingNow, finishTyping) = (false, false)
        durable.captureInsertion = {
            { _ in
                typingNow = true
                while !finishTyping { await Task.yield() }
                return nil
            }
        }
        durable.pressShortcut()
        drain()
        for n in 0..<12 {
            let size = ReadingWire.cropBytes / 2
            let pair = Data(repeating: UInt8(n), count: size) + Data(repeating: UInt8(n + 1), count: size)
            let packet = try phone.packet(.sample(holdID: id, sequence: UInt64(n), timestamp: Double(n) * 0.04,
                                                  fitGeneration: 2, cropPair: pair))
            durable.receive(Data(packet.dropFirst(8)))
        }
        durable.receive(Data(try phone.packet(.end(id)).dropFirst(8)))
        await wait { typingNow }
        precondition(durable.history.isEmpty && ReadingSession(historyURL: file).history.map(\.text) == ["Final 12"])
        finishTyping = true
        await wait { durable.phase == .ready }
        precondition(durable.history == ReadingSession(historyURL: file).history && durable.history.count == 1)
        durable.shutDown()
        print("Lease renewal and the hands-free unattended timeout passed")
    }
}
