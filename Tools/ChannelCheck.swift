// Build with sh Tools/test-channel.sh. The script channel between the
// production phone and Mac transports over loopback.
#if LIPSYNC_LOOPBACK_TEST
import Foundation
import simd
import Synchronization

@MainActor final class ReaderProcess {
    func cancel() {}
    func retire() {}
    func warmUp() async throws {}
    func transcribeLearning(_ clip: Data) async throws -> ScoredReading { fatalError("Self improvement is off") }
    func transcribeWindow(_ clip: Data, learn: Bool) async throws -> ScoredReading {
        ScoredReading(text: try await transcribe(clip, preview: false))
    }
    func learn(_ feedback: ReadingFeedback, readings: [String], kept: [[Int]] = []) -> Task<Int?, Never> { fatalError() }
    func corrections() async throws -> [CorrectionRecord] { fatalError() }
    func removeCorrection(_ id: String) async throws { fatalError() }
    func clearCorrections() async throws { fatalError() }
    func transcribe(_ frames: Data, preview: Bool) async throws -> String { preview ? "Draft" : "Finished" }
}

private final class PhoneSide: Sendable {
    let state = Mutex(StreamState.stopped)
    let inbox = Mutex(ScriptChannel.Reassembler())
    let messages = Mutex([ChannelMessage]())
    let raw = Mutex([(UInt8, Data)]())
    let events = Mutex([PhoneStreamEvent]())
    let sessions = Mutex([ProtocolAgreement?]())
    let captions = Mutex([String]())

    func hooks(_ features: [String]) -> PhoneStreamHooks {
        PhoneStreamHooks(extraFeatures: ["jsChannel"], currentFeatures: { features }, onSession: { agreement, _ in
            self.inbox.withLock { $0 = ScriptChannel.Reassembler() }
            self.sessions.withLock { $0.append(agreement) }
        }, onExtension: { tag, body in
            guard tag == ScriptChannel.tag else { return self.raw.withLock { $0.append((tag, body)) } }
            for payload in self.inbox.withLock({ $0.receiveAll(body) }) {
                if let message = ScriptChannel.decode(payload) { self.messages.withLock { $0.append(message) } }
            }
        }, onEvent: { event in self.events.withLock { $0.append(event) } })
    }
}

/// A slow link in front of the Mac: records cross one at a time in each
/// direction, and the Mac side can be held back.
@MainActor private final class SlowLink: ReadingReceiver {
    var transport: NearbyReceiver!
    weak var session: ReadingSession?
    var delay = Duration.zero
    var held = false
    private var up = [Data](), down = [Data]()
    private(set) var peak = 0
    private var draining = false

    func sendControl(_ packet: Data) -> Bool {
        if delay == .zero && down.isEmpty { return transport.sendControl(packet) }
        down.append(packet)
        drain()
        return true
    }
    func resetConnection() { transport.resetConnection() }
    func arrive(_ record: Data) {
        up.append(record)
        peak = max(peak, up.count)
        drain()
    }
    func resetPeak() { peak = up.count }

    private func drain() {
        guard !draining else { return }
        draining = true
        Task {
            while !up.isEmpty || !down.isEmpty {
                if delay > .zero || held { try? await Task.sleep(for: max(delay, .milliseconds(1))) }
                if !down.isEmpty { _ = transport.sendControl(down.removeFirst()) }
                if !held, !up.isEmpty { session?.receive(up.removeFirst()) }
            }
            draining = false
        }
    }
}

@main enum ChannelCheck {
    @MainActor static func main() async throws {
        let suite = "LipSync.test.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let phoneStore = TestPairingStore(), macStore = TestPairingStore()
        let credential = Data(repeating: 9, count: 32)
        phoneStore.save(credential)
        macStore.save(credential)
        let session = ReadingSession(pairingStore: macStore)
        var heard = [ChannelMessage]()
        var heardRaw = [(UInt8, Data)]()
        session.jsFeatures = ["js.echo", "js.mac-only", "invalid"]
        session.onPhoneMessage = { heard.append(ChannelMessage(topic: $0, data: $1)) }
        session.onPhoneRaw = { heardRaw.append(($0, $1)) }
        let viewer = Viewer(reading: session, defaults: defaults)
        let side = PhoneSide()
        func makePhone() -> PhoneStream {
            PhoneStream(pairingStore: phoneStore, limiter: PairingLimiter()) { status in
                side.state.withLock { $0 = status }
            } onCaption: { text in side.captions.withLock { $0.append(text) } }
        }
        func wait(_ line: Int = #line, seconds: Int = 8, until condition: () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(seconds)
            while !condition() {
                precondition(ContinuousClock.now < end, "Timeout at \(line): \(viewer.link), \(session.phase), \(side.state.withLock { $0 })")
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        func connect(_ phone: PhoneStream) async throws {
            phone.start(nearby: true)
            try await wait { if case .restoring = side.state.withLock({ $0 }) { true } else { false } }
            guard case .restoring(let request) = side.state.withLock({ $0 }) else { fatalError() }
            phone.resume(request)
            try await wait { session.phase == .ready && side.state.withLock { $0 == .reading(sharing: false) } }
        }
        func disconnect(_ phone: PhoneStream) async throws {
            phone.stop()
            try await wait { session.phase == .off && side.state.withLock { $0 == .stopped } }
        }
        let clock = ScriptChannel.now
        func face() -> FaceFrame {
            FaceFrame(timestamp: ScriptChannel.now - clock + 1, isTracked: true, pose: matrix_identity_float4x4,
                      shapes: ["fitGeneration": 1, "jawOpen": 0.5], vertices: [.zero, .zero, .zero], indices: [0, 1, 2])
        }
        func largest(_ topic: String) -> ChannelJSON {
            let overhead = ScriptChannel.encode(topic: topic, data: "")!.count
            let filler = String(repeating: "abcdefghijklmnop", count: ScriptChannel.maxMessageBytes / 16)
            let value = ChannelJSON.string(String(filler.prefix(ScriptChannel.maxMessageBytes - overhead)))
            precondition(ScriptChannel.encode(topic: topic, data: value)!.count == ScriptChannel.maxMessageBytes)
            return value
        }

        precondition(!session.sendToPhone(topic: "early", data: 1))
        viewer.launch()

        // The SwiftUI phone attaches no hooks and is offered no channel.
        let plain = makePhone()
        try await connect(plain)
        precondition(session.agreement?.features == ["continuous", "settings"] && !session.hasScriptChannel)
        precondition(!session.sendToPhone(topic: "t", data: 1) && !session.sendRawToPhone(tag: 201, body: Data()))
        try await disconnect(plain)
        print("A phone without the script interface keeps the earlier feature set")

        let phone = makePhone()
        phone.attach(side.hooks(["js.echo", "js.phone-only"]))
        defer { phone.stop(); viewer.stop() }
        try await connect(phone)
        let expected: Set = ["continuous", "settings", "jsChannel", "js.echo"]
        precondition(session.agreement?.features == expected && session.hasScriptChannel)
        precondition(side.sessions.withLock { $0.last??.features } == expected)

        let up = largest("up"), down = largest("down")
        precondition(phone.sendChannel(ScriptChannel.encode(topic: "up", data: up)!))
        precondition(session.sendToPhone(topic: "down", data: down))
        precondition(!session.sendToPhone(topic: "again", data: down))
        try await wait { heard.count == 1 && side.messages.withLock { $0.count } == 1 }
        precondition(heard[0] == ChannelMessage(topic: "up", data: up))
        precondition(side.messages.withLock { $0[0] } == ChannelMessage(topic: "down", data: down))
        print("A 256 KiB message crossed in both directions")

        try await Task.sleep(for: .milliseconds(1500))
        let value: ChannelJSON = ["list": [1, 2.5, true, nil, "héllo"], "nested": ["ok": false]]
        precondition(session.sendToPhone(topic: "shape", data: value))
        precondition(session.sendRawToPhone(tag: 230, body: Data([4, 5])))
        precondition(!session.sendRawToPhone(tag: 200, body: Data()) && !session.sendRawToPhone(tag: 150, body: Data()))
        precondition(!session.sendToPhone(topic: "", data: 1) && !session.sendToPhone(topic: "nan", data: .number(.nan)))
        // Malformed records are dropped on both ends.
        precondition(phone.sendExtension(tag: ScriptChannel.tag, body: Data([1, 2, 3])))
        precondition(phone.sendChannel(Data("not json".utf8)))
        precondition(phone.sendChannel(Data(#"{"topic":5,"data":1}"#.utf8)))
        precondition(phone.sendChannel(ScriptChannel.encode(topic: "shape", data: value)!))
        precondition(phone.sendExtension(tag: 231, body: Data([6])))
        try await wait { heard.count == 2 && heardRaw.count == 1 && side.raw.withLock { $0.count } == 1 }
        precondition(heard[1].data == value && side.messages.withLock { $0[1].data } == value)
        precondition(heardRaw[0] == (231, Data([6])) && side.raw.withLock { $0[0] } == (230, Data([4, 5])))
        print("JSON shapes, raw records and malformed input passed")

        // A flood of tiny records must not overrun the Mac's inbox.
        var flood = 0
        while flood < 150, phone.sendExtension(tag: 240, body: Data([1])) { flood += 1 }
        precondition(flood == 150)
        usleep(400_000) // Stall the main thread as a busy UI would.
        try await wait(seconds: 12) { heardRaw.count == flood + 1 }
        precondition(session.phase == .ready)

        // A continuous reading under channel load in both directions,
        // with tracking at the camera's 60 Hz.
        let tracking = Task.detached {
            while !Task.isCancelled {
                phone.send(FaceFrame(timestamp: ScriptChannel.now - clock + 1, isTracked: true,
                                     pose: matrix_identity_float4x4, shapes: ["fitGeneration": 1, "jawOpen": 0.5],
                                     vertices: [.zero, .zero, .zero], indices: [0, 1, 2]))
                try? await Task.sleep(for: .microseconds(16_667))
            }
        }
        defer { tracking.cancel() }
        try await wait { phone.send(face()); return session.canStart }
        precondition(session.toggleIndicator())
        try await wait { phone.visualRequest() != nil }
        let token = phone.visualRequest()!
        let crop = Data(repeating: 3, count: ReadingWire.cropBytes)
        let load = ChannelJSON.string(String(repeating: "x", count: 1000))
        let before = heard.count
        let total = 100
        let small = ScriptChannel.encode(topic: "load", data: load)!
        let capture = Task.detached {
            let start = ScriptChannel.now
            var accepted = 0
            for n in 0..<total {
                let pause = start + Double(n) * 0.04 - ScriptChannel.now
                if pause > 0 { try? await Task.sleep(for: .seconds(pause)) }
                phone.sendVisual(token, start - clock + 1 + Double(n) * 0.04, UInt16.max, crop)
                for _ in 0..<2 where phone.sendChannel(small) { accepted += 1 }
                _ = phone.sendExtension(tag: 241, body: Data([1]))
            }
            return accepted
        }
        let began = ScriptChannel.now
        var worstLag = 0
        var stalled = false
        while session.frameCount < total {
            precondition(ScriptChannel.now - began < 10 && session.phase == .recording, "Reading failed under load")
            session.sendToPhone(topic: "load", data: load)
            let elapsed = ScriptChannel.now - began
            if !stalled && elapsed > 1.5 {
                stalled = true
                usleep(800_000) // A busy main thread in the middle of the reading.
                try await Task.sleep(for: .milliseconds(200))
                continue
            }
            worstLag = max(worstLag, min(total, Int(elapsed / 0.04)) - session.frameCount)
            try await Task.sleep(for: .milliseconds(40))
        }
        let accepted = await capture.value
        precondition(session.phase == .recording && worstLag < 15, "Samples lagged by \(worstLag)")
        try await wait { heard.count == before + accepted }
        precondition(session.toggleIndicator())
        try await wait { side.state.withLock { $0 == .reading(sharing: false) } }
        precondition(session.history.first?.text == "Finished")
        let events = side.events.withLock { $0 }
        precondition(events.first == .began(phoneStarted: false, continuous: true))
        precondition(events.contains(.ended) && events.contains(.caption(final: true)))
        let counted = events.compactMap { event -> (Int, Int)? in
            if case let .stats(_, samples, dropped, _) = event { (samples, dropped) } else { nil }
        }
        precondition(counted.last! == (total, 0))
        print("A continuous reading kept every sample under channel load and a main-thread stall")
        tracking.cancel()

        viewer.previewRequested = true
        try await wait { side.events.withLock { $0.contains(.preview(true)) } }
        viewer.previewRequested = false
        try await disconnect(phone)
        precondition(!session.hasScriptChannel && !session.sendToPhone(topic: "late", data: 1))
        precondition(side.sessions.withLock { $0.last! == nil })
        viewer.stop()
        try await checkSlowLink(store: macStore, phoneStore: phoneStore)
        print("Script channel checks passed")
    }

    @MainActor private static func checkSlowLink(store: TestPairingStore, phoneStore: TestPairingStore) async throws {
        let session = ReadingSession(pairingStore: store)
        let link = SlowLink()
        link.session = session
        let (records, sink) = AsyncStream<Data>.makeStream()
        link.transport = NearbyReceiver(onState: { _ in }, onReading: { sink.yield($0) })
        let pump = Task { @MainActor in for await record in records { link.arrive(record) } }
        defer { pump.cancel(); link.transport.stop() }
        session.receiver = link
        session.nearby = true
        var heard = 0
        session.onPhoneRaw = { _, _ in heard += 1 }
        session.onPhoneMessage = { _, _ in heard += 1 }
        let side = PhoneSide()
        let phone = PhoneStream(pairingStore: phoneStore, limiter: PairingLimiter()) { status in
            side.state.withLock { $0 = status }
        } onCaption: { _ in }
        phone.attach(side.hooks([]))
        defer { phone.stop() }
        func wait(_ line: Int = #line, until condition: () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(15)
            while !condition() {
                precondition(ContinuousClock.now < end, "Timeout at \(line): \(session.phase)")
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        phone.start(nearby: true)
        try await wait { side.state.withLock { $0 == .listening } }
        link.transport.start()
        try await wait { if case .restoring = side.state.withLock({ $0 }) { true } else { false } }
        guard case .restoring(let request) = side.state.withLock({ $0 }) else { fatalError() }
        phone.resume(request)
        try await wait { session.phase == .ready && side.state.withLock { $0 == .reading(sharing: false) } }

        // Records pile up in front of the Mac only up to the window.
        link.held = true
        link.resetPeak()
        for _ in 0..<200 { precondition(phone.sendExtension(tag: 220, body: Data(count: 64))) }
        try await Task.sleep(for: .milliseconds(800))
        precondition(link.peak == ScriptChannel.window, "\(link.peak) records waited")
        link.delay = .milliseconds(4)
        link.held = false
        try await wait { heard == 200 }
        precondition(link.peak <= ScriptChannel.window)

        // A reading over the slow link while batched messages flow.
        session.trackGeneration(1)
        session.pressShortcut()
        try await wait { phone.visualRequest() != nil }
        let token = phone.visualRequest()!
        link.delay = .milliseconds(8)
        let small = ScriptChannel.encode(topic: "tick", data: ["v": 1])!
        let start = ScriptChannel.now
        for n in 0..<50 {
            let pause = start + Double(n) * 0.04 - ScriptChannel.now
            if pause > 0 { try await Task.sleep(for: .seconds(pause)) }
            phone.sendVisual(token, 10 + Double(n) * 0.04, 1, Data(count: ReadingWire.cropBytes))
            for _ in 0..<4 { precondition(phone.sendChannel(small)) }
        }
        try await wait { session.frameCount == 50 }
        precondition(session.phase == .recording)
        try await wait { heard == 400 }
        phone.stopReading()
        try await wait { session.history.count == 1 }
        session.disable()
        print("The window held on a slow link and batched messages all arrived")
    }
}
#endif
