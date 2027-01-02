// Build with sh Tools/test-pairing.sh. Real Mac and iPhone pairing code
// over loopback, with a simulated camera and reader.
#if LIPSYNC_LOOPBACK_TEST
import Foundation
import Network
import Synchronization

@MainActor final class ReaderProcess {
    static var loads = 0
    static var waitForWarmUp = true
    static var failsWarmUp = false
    private var loaded = false
    func cancel() { loaded = false }
    func retire() { cancel() }
    func transcribeLearning(_ clip: Data) async throws -> ScoredReading { fatalError("Self improvement is off") }
    func transcribeWindow(_ clip: Data, learn: Bool) async throws -> ScoredReading {
        ScoredReading(text: try await transcribe(clip, preview: false))
    }
    func learn(_ feedback: ReadingFeedback, readings: [String], kept: [[Int]] = []) -> Task<Int?, Never> { fatalError() }
    func corrections() async throws -> [CorrectionRecord] { fatalError() }
    func removeCorrection(_ id: String) async throws { fatalError() }
    func clearCorrections() async throws { fatalError() }
    func warmUp() async throws {
        while Self.waitForWarmUp { try await Task.sleep(for: .milliseconds(10)) }
        if Self.failsWarmUp { throw CocoaError(.fileNoSuchFile) }
        if !loaded { Self.loads += 1 }
        loaded = true
    }
    func transcribe(_ frames: Data, preview: Bool) async throws -> String {
        precondition(loaded && frames.count >= 10 * ReadingWire.cropBytes)
        return preview ? "Draft" : "Finished"
    }
}

@MainActor final class UIApplication {
    enum State { case active, inactive }
    static let shared = UIApplication()
    var applicationState = State.active
    var isIdleTimerDisabled = false
}

enum AVCaptureDevice {
    enum Media { case video }
    enum Authorization { case authorized }
    static func authorizationStatus(for: Media) -> Authorization { .authorized }
}

enum ReadingLight {
    enum Phase: Equatable { case idle, holding(at: CGPoint, progress: CGFloat), locked }
}

enum CaptureState: Equatable { case idle, requesting, running, denied, interrupted }

@MainActor final class FaceCapture {
    static weak var current: FaceCapture?
    static var granted = false
    static var prompts = 0
    private let frame: @Sendable (FaceFrame) -> Void
    private let state: @MainActor (CaptureState) -> Void
    private var pending = false
    private var stopped = false

    init(onFrame: @escaping @Sendable (FaceFrame) -> Void,
         visualRequest: @escaping @Sendable () -> UInt64?,
         onVisualFrame: @escaping @Sendable (UInt64, Double, UInt16, Data) -> Void,
         onState: @escaping @MainActor (CaptureState) -> Void) {
        frame = onFrame
        state = onState
        Self.current = self
    }

    func start() {
        if Self.granted { state(.running); return }
        Self.prompts += 1
        state(.requesting)
    }

    func authorize(_ granted: Bool) {
        guard !stopped else { return }
        guard granted else { state(.denied); return }
        Self.granted = true
        pending = true
        resumeAfterPermission()
    }

    func resumeAfterPermission() {
        guard !stopped, pending, UIApplication.shared.applicationState == .active else { return }
        pending = false
        state(.running)
    }

    // FaceCapture.stop delivers .idle synchronously, including inside a
    // scene deactivation or ARKit interruption. The socket remains open.
    func stop() { stopped = true; state(.idle) }
    func interrupt() { state(.interrupted) }
    func updateOrientation() {}
    func firstFrame() { frame(.absent(at: 1)) }
}


/// A raw connection to the iPhone, standing in for a second or hostile Mac.
final class ProbeReceiver: ReadingReceiver {
    func sendControl(_ packet: Data) -> Bool { true }
    func resetConnection() {}
}

final class RawMac: Sendable {
    private let connection = NWConnection(host: "127.0.0.1", port: .init(rawValue: FaceWire.port)!, using: .tcp)
    let inbox = Mutex<[Data]>([])
    let closed = Mutex(false)

    init() {
        connection.start(queue: .global())
        read(nil)
    }

    private func read(_ size: Int?) {
        let count = size ?? ReadingWire.headerSize
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [self] data, _, _, _ in
            guard let data, data.count == count else { closed.withLock { $0 = true }; return }
            if size == nil { return read(try? ReadingWire.payloadSize(data)) }
            inbox.withLock { $0.append(data) }
            read(nil)
        }
    }

    func send(_ packet: Data) { connection.send(content: packet, completion: .idempotent) }
    func close() { connection.cancel() }
}

@main @MainActor enum PairingCheck {
    static func main() async throws {
        let suite = "LipSync.test.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let phoneStore = TestPairingStore(), macStore = TestPairingStore()
        let macLimit = PairingLimiter(limit: 50), phoneLimit = PairingLimiter(limit: 50)
        let session = ReadingSession(pairingStore: macStore)
        session.pairingLimiter = macLimit
        let viewer = Viewer(reading: session, defaults: defaults, findsNearby: true)
        session.macIdentity = MacIdentity(name: "Studio Mac")
        let camera = Camera(pairingStore: phoneStore, limiter: phoneLimit)
        defer { camera.stop(); viewer.stop() }
        func wait(_ line: Int = #line, _ ready: () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(10)
            while !ready() {
                precondition(ContinuousClock.now < end,
                             "Timeout at \(line): \(viewer.link), \(session.phase), \(session.message ?? "-"), \(camera.link)")
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        func payload(_ packet: Data) -> Data { Data(packet.dropFirst(ReadingWire.headerSize)) }
        func next(_ raw: RawMac, _ line: Int = #line) async throws -> Data {
            try await wait(line) { raw.inbox.withLock { !$0.isEmpty } }
            return raw.inbox.withLock { $0.removeFirst() }
        }
        func meet(_ line: Int = #line) async throws -> PairingPrompt {
            viewer.presentSetup()
            viewer.connect()
            camera.discoverMac()
            try await wait(line) { camera.prompt != nil }
            let prompt = camera.prompt!
            try await wait(line) { session.phase == .pairing(prompt.code) }
            return prompt
        }
        func allow(_ request: UUID, on camera: Camera) {
            camera.allowPairing(request)
            if camera.state == .requesting { FaceCapture.current!.authorize(true) }
            FaceCapture.current!.firstFrame()
        }
        func allow(_ prompt: PairingPrompt) { allow(prompt.request, on: camera) }

        let ready = NWEndpoint.service(name: NearbyPairing.pairingServiceName(), type: "_lipsync._tcp", domain: "local.", interface: nil)
        let paired = NWEndpoint.service(name: UUID().uuidString, type: "_lipsync._tcp", domain: "local.", interface: nil)
        precondition(!NearbyReceiver.accepts(ready, seeking: false) && NearbyReceiver.accepts(paired, seeking: false))
        precondition(NearbyReceiver.accepts(ready, seeking: true))
        guard case .service(let readyName, _, _, _) = ready else { fatalError() }
        precondition(!NearbyReceiver.accepts(ready, seeking: true, skipped: [readyName]))
        guard case .service(let pairedName, _, _, _) = paired else { fatalError() }
        precondition(NearbyReceiver.resumable(paired, tried: [:]) && !NearbyReceiver.resumable(ready, tried: [:]))
        precondition(!NearbyReceiver.resumable(paired, tried: [pairedName: 2]))
        func advertisesSaved() { NearbyReceiver.testService.withLock { $0 = UUID().uuidString } }
        func advertisesPairing() { NearbyReceiver.testService.withLock { $0 = nil } }

        // Both sides start on their own.
        viewer.launch()
        precondition(viewer.wantsSearch)
        viewer.connect()
        precondition(!session.pairingAllowed && !session.hasUnfinishedReading)
        camera.listen()
        precondition(camera.discovering)
        try await wait { camera.prompt != nil }
        var prompt = camera.prompt!
        try await wait { session.phase == .pairing(prompt.code) }
        precondition(prompt.macName == "Studio Mac" && prompt.code.count == 6)
        precondition(FaceCapture.prompts == 0 && camera.state == .idle)
        print("Both devices found each other and showed the same code with the camera off")

        let second = RawMac()
        let busy = try await next(second)
        precondition(busy == payload(NearbyPairing.end(.busy)))
        second.close()
        print("A second Mac was told the iPhone is busy")

        camera.disconnect()
        try await wait { session.message == ReadingSession.cancelledOnPhone }
        camera.listen()
        precondition(!camera.discovering && camera.paused)
        _ = try await meet()
        viewer.cancelSetup(dismiss: true)
        try await wait { camera.link == .failed(StreamState.cancelledOnMac) }
        camera.listen()
        precondition(!camera.discovering)
        print("Cancel reached the other device in both directions")
        precondition(viewer.idleConnection == .unpaired)

        prompt = try await meet()
        camera.declineMac(prompt.request)
        try await wait { camera.link == .listening }
        // Another Mac gets through while the declined one stays away.
        let other = RawMac()
        let exchange = NearbyPairing(role: .mac, mac: MacIdentity(name: "Other Mac"))
        other.send(try exchange.greet())
        other.send(try exchange.reveal(after: try await next(other)))
        try exchange.accept(opening: try await next(other))
        try await wait { camera.prompt?.macName == "Other Mac" && camera.prompt?.code == exchange.code }
        other.close()
        try await wait { camera.link == .listening }
        let again = RawMac()
        again.send(try NearbyPairing(role: .mac, mac: session.macIdentity).greet())
        let refused = try await next(again)
        precondition(refused == payload(NearbyPairing.end(.declined)))
        again.close()
        try await wait { session.message == ReadingSession.declinedOnPhone }
        _ = try await meet()
        session.skipPhone()
        try await wait { camera.link == .listening }
        try await wait { session.message == "No other iPhone is ready to pair." }
        print("Declining a device moved on to the next")

        // Downgrade attempts from either side.
        let old = RawMac()
        old.send(ReadingChannel(role: .mac, offer: .current).hello())
        try await wait { old.closed.withLock { $0 } }
        precondition(old.inbox.withLock { $0.isEmpty } && camera.prompt == nil)
        camera.disconnect()
        try await Task.sleep(for: .milliseconds(500))
        let local = NWParameters.tcp
        local.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .init(rawValue: FaceWire.port)!)
        let hostile = try NWListener(using: local)
        hostile.newConnectionHandler = { peer in
            peer.start(queue: .global())
            peer.send(content: ReadingWire.pairingRequest(), completion: .contentProcessed { _ in
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { peer.cancel() }
            })
        }
        hostile.start(queue: .global())
        viewer.connect()
        try await wait { session.message == "Couldn’t verify that iPhone. Try again." }
        precondition(session.phase == .off && macStore.load() == nil)
        precondition(viewer.idleConnection == .failed("Couldn’t verify that iPhone. Try again."))
        hostile.cancel()
        try await Task.sleep(for: .milliseconds(300))
        print("The older exchange was refused in both directions")

        prompt = try await meet()
        camera.allowPairing(prompt.request)
        precondition(camera.state == .requesting)
        FaceCapture.current!.authorize(false)
        try await wait { session.message?.contains("camera access") == true }
        precondition(camera.state == .denied && macStore.load() == nil)
        camera.stop()
        print("Camera access was asked for after consent, and denial reached the Mac")

        session.approvalTime = .milliseconds(300)
        _ = try await meet()
        try await wait { camera.link == .failed(StreamState.pairingTimedOut) }
        session.approvalTime = .seconds(90)
        print("An unanswered code timed out on both devices")

        // Without the setup page on screen the Mac accepts nothing.
        prompt = try await meet()
        viewer.setupOnScreen = { false }
        allow(prompt)
        try await wait { session.phase == .off && !session.seeksPhone && camera.prompt == nil }
        precondition(macStore.load() == nil && phoneStore.load() == nil)
        viewer.setupOnScreen = { true }
        camera.stop()
        print("The Mac refused approval while setup was hidden")

        prompt = try await meet()
        session.approveNearby(code: prompt.code)
        precondition(!session.approvedOnMac && camera.prompt?.approved == false)
        allow(prompt)
        try await wait { session.phase == .preparing }
        precondition(session.hasUnfinishedReading)
        camera.stop()
        try await wait { session.phase == .off && session.message != nil }
        precondition(macStore.load() == nil && phoneStore.load() == nil)
        print("An interruption while preparing saved nothing")

        ReaderProcess.waitForWarmUp = false
        prompt = try await meet()
        precondition(session.phase == .pairing(prompt.code) && macStore.load() == nil)
        allow(prompt)
        try await wait { camera.paired && session.phase == .ready }
        precondition(macStore.load() != nil && macStore.load() == phoneStore.load())
        precondition(session.agreement != nil && !viewer.showingSetup && !camera.discovering)
        precondition(!session.hasUnfinishedReading)
        precondition(viewer.idleConnection == nil)
        print("One tap on the iPhone paired and negotiated")

        viewer.presentSetup()
        precondition(!viewer.wantsSearch)
        viewer.cancelSetup(dismiss: true)
        camera.stop()
        try await wait { session.phase == .off }
        // Probing an iPhone that never proves itself keeps the same wait.
        let awaySince = viewer.awaySince
        precondition(viewer.joinedSince == nil)
        let route = session.receiver, probe = ProbeReceiver()
        session.receiver = probe
        for _ in 0..<3 {
            session.receive(payload(try ReadingChannel(role: .phone).resumeOffer()))
            precondition(viewer.idleConnection == .reconnecting && viewer.awaySince == awaySince)
            session.disconnected()
            precondition(viewer.idleConnection == .waiting && viewer.awaySince == awaySince && viewer.joinedSince == nil)
        }
        session.receiver = route
        camera.listen()
        precondition(!camera.discovering)
        try await wait { camera.paired && session.phase == .ready }
        precondition(viewer.joinedSince != nil)
        print("The saved pairing reconnected by itself")

        // Pair Again while the saved iPhone is away, then the iPhone returns.
        let saved = macStore.load()
        camera.stop()
        try await wait { session.phase == .off }
        precondition(viewer.awaySince > awaySince && viewer.joinedSince == nil)
        viewer.presentSetup()
        precondition(viewer.wantsSearch)
        advertisesSaved()
        viewer.connect()
        camera.listen()
        precondition(!camera.discovering)
        try await wait { camera.paired && session.phase == .ready }
        precondition(!viewer.showingSetup && !viewer.searching && !session.seeksPhone && macStore.load() == saved)
        advertisesPairing()
        print("Pair Again reconnected the saved iPhone")

        // Choosing another iPhone while connected leaves the saved one alone.
        viewer.presentSetup()
        advertisesSaved()
        viewer.connect()
        try await wait { camera.link == .listening }
        try await Task.sleep(for: .milliseconds(500))
        precondition(session.phase == .off && session.seeksPhone && !session.reconnecting)
        advertisesPairing()
        viewer.cancelSetup(dismiss: true)
        try await wait { camera.paired && session.phase == .ready }

        // An iPhone paired elsewhere is turned away and the search goes on.
        camera.stop()
        try await wait { session.phase == .off }
        let strangerStore = TestPairingStore()
        strangerStore.save(Data(repeating: 3, count: 32))
        let stranger = Camera(pairingStore: strangerStore, limiter: phoneLimit)
        stranger.listen()
        try await wait { stranger.link == .listening }
        advertisesSaved()
        viewer.presentSetup()
        viewer.connect()
        try await Task.sleep(for: .milliseconds(800))
        precondition(session.phase == .off && session.seeksPhone && !session.reconnecting && session.message == nil)
        precondition(viewer.searching && !stranger.paired)
        stranger.stop()
        try await Task.sleep(for: .milliseconds(300))
        advertisesPairing()
        viewer.cancelSetup(dismiss: true)
        viewer.presentSetup()
        viewer.connect()
        camera.discoverMac()
        try await wait { camera.prompt != nil }
        viewer.cancelSetup(dismiss: true)
        try await wait { camera.link == .failed(StreamState.cancelledOnMac) }
        camera.start()
        try await wait { camera.paired && session.phase == .ready }
        print("Only the saved iPhone could resume during a search")

        // The iPhone forgot this Mac, which is left waiting for it.
        let earlier = macStore.load()
        camera.forgetMac()
        try await wait { session.phase == .off }
        precondition(viewer.idleConnection == .waiting)
        viewer.presentSetup()
        precondition(viewer.wantsSearch)
        prompt = try await meet()
        allow(prompt)
        try await wait { camera.paired && session.phase == .ready }
        precondition(macStore.load() != earlier && macStore.load() == phoneStore.load())
        print("Paired again after the iPhone forgot this Mac")

        viewer.disconnectPhone()
        precondition(viewer.idleConnection == .paused)
        ReaderProcess.failsWarmUp = true
        viewer.reconnectPhone()
        // The failure stays known after the link drops.
        try await wait { session.readerFailed && viewer.link != .connected }
        // Try Again works while an automatic retry is loading.
        ReaderProcess.waitForWarmUp = true
        try await wait { session.phase == .preparing }
        viewer.retryReader()
        precondition(!session.readerFailed && !viewer.showingSetup && viewer.idleConnection == .waiting)
        ReaderProcess.failsWarmUp = false
        ReaderProcess.waitForWarmUp = false
        try await wait { camera.paired && session.phase == .ready }
        precondition(viewer.idleConnection == nil && !session.readerFailed)
        precondition(IdleConnection.state(link: .waitingForConnect, nearby: true, remembers: true, paused: false,
                                          reconnecting: true, message: nil) == .reconnecting)
        precondition(IdleConnection.state(link: .error(NearbyReceiver.localNetworkDenied), nearby: true, remembers: true,
                                          paused: false, reconnecting: false, message: nil)
                     == .failed(NearbyReceiver.localNetworkDenied))
        print("The workspace followed each disconnected state")

        // A pairing made by an earlier build.
        camera.stop()
        viewer.stop()
        let oldMac = TestPairingStore(), oldPhone = TestPairingStore()
        oldMac.save(Data(repeating: 7, count: 32))
        oldPhone.save(Data(repeating: 7, count: 32))
        let returning = Viewer(reading: ReadingSession(pairingStore: oldMac), defaults: defaults, findsNearby: true)
        let returningPhone = Camera(pairingStore: oldPhone, limiter: phoneLimit)
        try await Task.sleep(for: .milliseconds(300))
        returning.launch()
        returningPhone.listen()
        try await wait { returningPhone.paired && returning.reading.phase == .ready }
        returning.stop()
        returningPhone.stop()
        print("A pairing from an earlier build reconnected")

        // Several saved Macs, starting from that earlier pairing.
        let list = SavedMacs(storage: SavedMacsMemory(), earlier: oldPhone)
        let several = Camera(pairingStore: list, limiter: phoneLimit)
        defer { several.stop() }
        precondition(several.savedMacs.map(\.name) == ["Mac"] && oldPhone.load() == nil)
        let first = several.savedMacs[0].id
        try await Task.sleep(for: .milliseconds(300))
        let nextStore = TestPairingStore()
        let nextSession = ReadingSession(pairingStore: nextStore)
        nextSession.pairingLimiter = macLimit
        let nextMac = Viewer(reading: nextSession, defaults: defaults, findsNearby: true)
        defer { nextMac.stop() }
        nextMac.launch()
        nextMac.presentSetup()
        nextMac.connect()
        nextSession.macIdentity = MacIdentity(name: "Desk Mac")
        several.discoverMac()
        try await wait { several.prompt != nil }
        precondition(!several.replaces("Desk Mac"))
        allow(several.prompt!.request, on: several)
        try await wait { several.paired && nextSession.phase == .ready }
        precondition(several.savedMacs.map(\.name) == ["Desk Mac", "Mac"])
        let desk = several.savedMacs[0].id
        precondition((try? list.load()) == nextStore.load())

        nextMac.stop()
        try await wait { !several.paired }
        try await Task.sleep(for: .milliseconds(300))
        returning.launch()
        returning.reading.macIdentity = MacIdentity(name: "  Old\nMac ")
        precondition(several.connect(to: first))
        try await wait { several.paired && returning.reading.phase == .ready }
        precondition(several.savedMacs.first?.id == first && several.savedMacs.first?.name == "Old Mac")
        several.forgetMac(desk)
        precondition(several.paired && several.savedMacs.map(\.id) == [first])
        try list.save(Data(repeating: 9, count: 32), name: "Spare")
        try list.save(Data(repeating: 8, count: 32), name: "Spare")
        precondition((try? list.all().count) == 2)
        _ = several.connect(to: try list.all()[1].id)
        several.forgetMac()
        precondition(several.canResumeSavedMac && several.savedMacs.map(\.id) == [first])
        several.forgetMac()
        precondition(!several.remembersMac && several.savedMacs.isEmpty)
        returning.stop()
        print("Several saved Macs were kept, switched and forgotten one at a time")

        let tight = PairingLimiter(limit: 1)
        let limited = ReadingSession(pairingStore: TestPairingStore())
        limited.pairingLimiter = tight
        let strict = Viewer(reading: limited, defaults: defaults, findsNearby: true)
        let fresh = Camera(pairingStore: TestPairingStore(), limiter: PairingLimiter(limit: 2))
        try await Task.sleep(for: .milliseconds(300))
        strict.launch()
        strict.connect()
        fresh.listen()
        try await wait { fresh.prompt != nil && limited.phase != .off }
        fresh.disconnect()
        try await wait { limited.message == ReadingSession.cancelledOnPhone }
        strict.connect()
        fresh.discoverMac()
        try await wait { limited.message?.hasPrefix("Too many pairing attempts") == true }
        precondition(fresh.prompt == nil)
        strict.stop()
        fresh.stop()
        let spent = PairingLimiter(limit: 1)
        precondition(spent.record())
        let blocked = Camera(pairingStore: TestPairingStore(), limiter: spent)
        blocked.listen()
        try await wait { if case .failed(let text) = blocked.link { text.hasPrefix("Too many") } else { false } }
        print("Both devices stopped after too many attempts")
    }
}
#endif
