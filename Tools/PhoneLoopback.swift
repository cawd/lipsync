// Run with sh Tools/test-phone-loopback.sh. A synthetic peer exercises the
// real phone stream over 127.0.0.1, including its encrypted reading channel.
import Darwin
import Foundation
import Synchronization

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private final class Viewer {
    private let fd = socket(AF_INET, SOCK_STREAM, 0)
    let channel: ReadingChannel

    init(offer: ProtocolOffer? = nil) throws {
        channel = ReadingChannel(role: .mac, offer: offer)
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        guard fd >= 0, setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                                  socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw Failure("Cannot prepare the loopback socket.")
        }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = FaceWire.port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { raw in
            raw.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw Failure("Cannot connect to loopback.") }
    }

    deinit { close(fd) }
    func hangUp() { shutdown(fd, SHUT_RDWR) }

    func read(_ length: Int) throws -> Data {
        var data = Data(count: length)
        let n = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress, length, MSG_WAITALL) }
        guard n == length else { throw Failure("Expected \(length) bytes, received \(n).") }
        return data
    }

    func write(_ data: Data) throws {
        let n = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, data.count, 0) }
        guard n == data.count else { throw Failure("Could not send control message.") }
    }

    func send(_ message: ReadingMessage) throws {
        try write(channel.packet(message))
    }

    func readable() -> Bool {
        var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&entry, 1, 0) > 0
    }

    func readControl() throws -> Data {
        let size = try ReadingWire.payloadSize(read(ReadingWire.headerSize))
        return try read(size)
    }

    func expect(_ expected: ReadingMessage, line: Int = #line) throws {
        guard try channel.receive(readControl()) == expected else {
            throw Failure("Unexpected message at test line \(line).")
        }
    }
}

@main
private enum PhoneLoopback {
    private static let state = Mutex(StreamState.stopped)
    private static let captions = Mutex([String]())
    private static let pair = Data((0..<ReadingWire.cropBytes).map { UInt8(truncatingIfNeeded: $0) })

    static func main() {
        do {
            let phone = PhoneStream { update in
                state.withLock { $0 = update }
            } onCaption: { text in
                captions.withLock { $0.append(text) }
            }
            phone.start()
            try wait(for: .listening)
            try rejectUnsupported(phone, study: false)
            try rejectUnsupported(phone, study: true)
            let previous = try run(phone, staleRequest: UUID(), pairFromPhone: false, stopTracking: false)
            _ = try run(phone, staleRequest: previous, pairFromPhone: true, stopTracking: true)
            try checkContinuous(phone)
            try checkRememberedMac()
            try checkNegotiation()
            try checkScriptChannel()
            print("Phone stream passed mesh, pairing, early release, long hold, caption and revocation checks.")
        } catch {
            print("Phone loopback failed. \(error)")
            exit(1)
        }
    }

    private static func checkContinuous(_ phone: PhoneStream) throws {
        phone.start()
        try wait(for: .listening)
        let mac = try Viewer()
        try wait(for: .connected)
        try mac.write(mac.channel.hello())
        try mac.expect(.hello(studyMode: false))
        guard case .confirm(_, let request) = state.withLock({ $0 }) else { throw Failure("Missing approval") }
        try mac.channel.confirmPairing()
        phone.allowReading(request)
        try mac.expect(.allowCaptions)
        try wait(for: .reading(sharing: false))

        let ids = [UInt64(0)] + (1...6).map { _ in ReadingWire.continuousHoldID() }
        func begin(_ n: Int) throws -> UInt64 {
            try mac.send(.begin(ids[n], studyMode: false))
            try mac.expect(.acceptContinuous(ids[n]))
            try wait(for: .reading(sharing: true))
            guard let token = phone.visualRequest() else { throw Failure("Missing active hold.") }
            return token
        }
        func sample(_ token: UInt64, _ n: Int, _ sequence: UInt64, _ time: Double, fit: UInt16 = 2) throws {
            phone.sendVisual(token, time, fit, pair)
            try mac.expect(.sample(holdID: ids[n], sequence: sequence, timestamp: time,
                                   fitGeneration: fit, cropPair: pair))
        }
        func finish(_ expected: ReadingMessage, line: Int = #line) throws {
            try mac.expect(expected, line: line)
            try wait(for: .finishing)
            try mac.send(.ready)
            try wait(for: .reading(sharing: false))
        }

        // A Mac-started reading renews, even across a pause in video.
        let remote = try begin(1)
        for i in UInt64(0)..<150 { try sample(remote, 1, i, 1 + Double(i) * 0.04) }
        precondition(phone.lostFace())
        phone.sendVisual(remote, 7, 0, Data())
        usleep(300_000)
        try mac.send(.renew(ids[1]))
        usleep(20_000)
        for i in UInt64(0)..<150 { try sample(remote, 1, 150 + i, 10 + Double(i) * 0.04, fit: 3) }
        try sample(remote, 1, 300, 16.5, fit: 3)
        try sample(remote, 1, 301, 16.54, fit: 4)
        // Releasing while the face is away still ends normally.
        usleep(250_000)
        try mac.send(.stop(ids[1]))
        try mac.expect(.end(ids[1]))
        try wait(for: .finishing)
        captions.withLock { $0 = [] }
        try mac.send(.caption(holdID: ids[1], text: "Progress", final: false))
        try mac.send(.caption(holdID: ids[1], text: "Done", final: true))
        try mac.send(.ready)
        try wait(for: .reading(sharing: false))
        guard captions.withLock({ $0 == ["Done"] }) else { throw Failure("Progress leaked into captions.") }

        // A burst of samples is queued in order.
        let burst = try begin(2)
        for i in 0..<30 { phone.sendVisual(burst, 20 + Double(i) * 0.04, 2, pair) }
        for i in 0..<30 {
            try mac.expect(.sample(holdID: ids[2], sequence: UInt64(i), timestamp: 20 + Double(i) * 0.04,
                                   fitGeneration: 2, cropPair: pair))
        }
        phone.stopReading()
        try finish(.end(ids[2]))

        // Locking is reported once, before or after the Mac's reply.
        phone.startReading()
        phone.lockReading()
        precondition(phone.lostFace())
        try mac.expect(.requestStart)
        let early = try begin(3)
        try mac.expect(.lock(ids[3]))
        phone.lockReading()
        try sample(early, 3, 0, 30)
        phone.stopReading()
        try finish(.end(ids[3]))
        phone.startReading()
        try mac.expect(.requestStart)
        let late = try begin(4)
        try sample(late, 4, 0, 31)
        phone.lockReading()
        phone.lockReading()
        try mac.expect(.lock(ids[4]))
        phone.stopReading()
        try finish(.end(ids[4]))

        // Sustained slow capture is caught while the reading is running.
        let slow = try begin(5)
        for i in UInt64(0)..<200 { try sample(slow, 5, i, 40 + Double(i) * 0.04) }
        var time = 40 + 199 * 0.04
        var rejected = false
        for _ in 0..<120 {
            time += 0.06
            phone.sendVisual(slow, time, 2, pair)
            if try mac.channel.receive(mac.readControl()) == .reject(ids[5]) { rejected = true; break }
        }
        guard rejected else { throw Failure("Slow capture went unnoticed.") }
        try wait(for: .finishing)
        try mac.send(.ready)
        try wait(for: .reading(sharing: false))

        let backwards = try begin(6)
        try sample(backwards, 6, 0, 60)
        phone.sendVisual(backwards, 59, 2, pair)
        try finish(.reject(ids[6]))
        phone.stop()
        try wait(for: .stopped)
        print("Negotiated continuous holds, gaps, bursts, locking and rolling cadence passed")
    }

    private static func checkNegotiation() throws {
        let notices = Mutex([String?]())
        let phone = PhoneStream(onNotice: { text in notices.withLock { $0.append(text) } }) { update in
            state.withLock { $0 = update }
        } onCaption: { _ in }
        func connect(_ offer: ProtocolOffer) throws -> Viewer {
            phone.start()
            try wait(for: .listening)
            let mac = try Viewer(offer: offer)
            try wait(for: .connected)
            try mac.write(mac.channel.hello())
            try mac.expect(.hello(studyMode: false))
            guard case .confirm(_, let request) = state.withLock({ $0 }) else { throw Failure("Missing approval") }
            try mac.channel.confirmPairing()
            phone.allowReading(request)
            try mac.expect(.allowCaptions)
            try wait(for: .restoring(request))
            try mac.write(mac.channel.negotiate())
            try mac.expect(.negotiate(plainOffer))
            return mac
        }

        let mac = try connect(.current)
        precondition(mac.channel.agreement?.supports(.continuous) == true)
        var settings = PhoneSettings(notice: "Hello from the Mac")
        settings[.minimumFramesPerSecond] = 15
        try mac.send(.settings(settings))
        try mac.send(.unknown(tag: 250, body: Data("later".utf8)))
        try mac.send(.ready)
        try wait(for: .reading(sharing: false))
        precondition(notices.withLock { $0 == ["Hello from the Mac"] })

        // An unmarked ID is continuous, and the lowered cadence floor applies.
        try mac.send(.begin(77, studyMode: false))
        try wait(for: .reading(sharing: true))
        guard let token = phone.visualRequest() else { throw Failure("Missing active hold.") }
        precondition(phone.lostFace())
        for i in UInt64(0)..<150 {
            let time = 1 + Double(i) * 0.06
            phone.sendVisual(token, time, 2, pair)
            try mac.expect(.sample(holdID: 77, sequence: i, timestamp: time, fitGeneration: 2, cropPair: pair))
        }
        try mac.send(.settings(PhoneSettings()))
        try mac.send(.stop(77))
        try mac.expect(.end(77))
        precondition(notices.withLock { $0 == ["Hello from the Mac", nil] })
        phone.stop()
        try wait(for: .stopped)

        let link = "https://apps.apple.com/app/id1"
        let newer = try connect(ProtocolOffer(version: 99, minimumVersion: 99, updateURL: link))
        let refusal = UpdateRequirement(device: .phone, appStore: URL(string: link))
        precondition(newer.channel.outcome == .updateRequired(refusal))
        newer.hangUp()
        try wait(for: .updateRequired(refusal))
        print("Negotiation, settings, unknown messages and the update requirement passed")
    }

    /// Without a script interface the phone offers what earlier builds did.
    private static let plainOffer = ProtocolOffer(features: ["continuous", "settings"])

    private final class Observed: Sendable {
        let sessions = Mutex([(ProtocolAgreement?, Bool)]())
        let settings = Mutex([PhoneSettings]())
        let records = Mutex([(UInt8, Data)]())
        let events = Mutex([PhoneStreamEvent]())

        var hooks: PhoneStreamHooks {
            PhoneStreamHooks(
                extraFeatures: ["jsChannel", "js.demo", "continuous", "bogus"],
                onSession: { agreement, legacy in self.sessions.withLock { $0.append((agreement, legacy)) } },
                onSettings: { value in self.settings.withLock { $0.append(value) } },
                onExtension: { tag, body in self.records.withLock { $0.append((tag, body)) } },
                onEvent: { event in self.events.withLock { $0.append(event) } })
        }
        func take() -> [PhoneStreamEvent] { events.withLock { defer { $0 = [] }; return $0 } }
    }

    private static func checkScriptChannel() throws {
        let seen = Observed()
        let phone = PhoneStream { update in
            state.withLock { $0 = update }
        } onCaption: { _ in }
        phone.attach(seen.hooks)
        let offered = ProtocolOffer.current.adding(scriptFeatures: ["js.demo"])
        func connect(_ offer: ProtocolOffer?) throws -> Viewer {
            phone.start()
            try wait(for: .listening)
            let mac = try Viewer(offer: offer)
            try wait(for: .connected)
            try mac.write(mac.channel.hello())
            try mac.expect(.hello(studyMode: false))
            guard case .confirm(_, let request) = state.withLock({ $0 }) else { throw Failure("Missing approval") }
            try mac.channel.confirmPairing()
            precondition(!phone.sendExtension(tag: 201, body: Data()))
            phone.allowReading(request)
            try mac.expect(.allowCaptions)
            if offer != nil {
                try wait(for: .restoring(request))
                try mac.write(mac.channel.negotiate())
                try mac.expect(.negotiate(offered))
                precondition(!phone.sendExtension(tag: 201, body: Data()))
            }
            return mac
        }
        func stop() throws {
            phone.stop()
            try wait(for: .stopped)
            let last = seen.sessions.withLock { $0.last }
            precondition(last != nil && last!.0 == nil && !last!.1)
            precondition(!phone.sendExtension(tag: 201, body: Data()))
        }
        func until(_ line: Int = #line, _ condition: () -> Bool) throws {
            for _ in 0..<600 {
                if condition() { return }
                usleep(5_000)
            }
            throw Failure("Timed out at test line \(line).")
        }

        // A Mac from before negotiation.
        _ = try connect(nil)
        try wait(for: .reading(sharing: false))
        precondition(seen.sessions.withLock { $0.count == 1 && $0[0].0 == nil && $0[0].1 })
        precondition(!phone.sendExtension(tag: 201, body: Data()))
        try stop()

        // A negotiating Mac without the channel.
        let older = try connect(plainOffer)
        try older.send(.ready)
        try wait(for: .reading(sharing: false))
        precondition(older.channel.agreement?.features == ["continuous", "settings"])
        precondition(!phone.sendExtension(tag: 201, body: Data()) && !phone.sendChannel(Data("{}".utf8)))
        try older.send(.unknown(tag: 200, body: ScriptChannel.chunk(id: 0, index: 0, count: 1, Data("{}".utf8))))
        try older.send(.unknown(tag: 220, body: Data([1])))
        try older.send(.begin(5, studyMode: false))
        try wait(for: .reading(sharing: true))
        precondition(seen.records.withLock { $0.isEmpty })
        try stop()
        precondition(seen.take() == [.began(phoneStarted: false, continuous: true), .ended])

        let mac = try connect(ProtocolOffer.current.adding(scriptFeatures: ["js.demo", "js.other"]))
        let settings = PhoneSettings(values: ["later": 3])
        try mac.send(.settings(settings))
        try mac.send(.ready)
        try wait(for: .reading(sharing: false))
        precondition(mac.channel.agreement?.features == ["continuous", "settings", "jsChannel", "js.demo"])
        precondition(seen.sessions.withLock { $0.last?.0?.features == mac.channel.agreement?.features })
        precondition(seen.settings.withLock { $0 == [settings] })

        // Invalid requests are refused and leave the session alone.
        for tag: UInt8 in [0, 3, 17, 128, 129, 199] { precondition(!phone.sendExtension(tag: tag, body: Data())) }
        precondition(!phone.sendExtension(tag: 201, body: Data(count: ReadingWire.maxExtensionBytes + 1)))
        precondition(!phone.sendChannel(Data()) && !phone.sendChannel(Data(count: ScriptChannel.maxMessageBytes + 1)))

        // The largest message crosses in both directions.
        let overhead = ScriptChannel.encode(topic: "big", data: "")!.count
        let text = String(repeating: "0123456789abcdef", count: ScriptChannel.maxMessageBytes / 16)
        let value = ChannelJSON.string(String(text.prefix(ScriptChannel.maxMessageBytes - overhead)))
        let payload = ScriptChannel.encode(topic: "big", data: value)!
        precondition(payload.count == ScriptChannel.maxMessageBytes)
        precondition(phone.sendChannel(payload))
        precondition(!phone.sendChannel(payload), "The burst allowance is spent")
        var inbox = ScriptChannel.Reassembler()
        var arrived: Data?
        var read: UInt16 = 0
        func confirm() throws {
            read += 1
            if Int(read) % ScriptChannel.receiptInterval == 0 {
                try mac.send(.unknown(tag: ScriptChannel.tag, body: ScriptChannel.receipt(read)))
            }
        }
        // Without receipts the phone stops at the window.
        for _ in 0..<ScriptChannel.window {
            guard case .unknown(ScriptChannel.tag, let body) = try mac.channel.receive(mac.readControl()) else {
                throw Failure("Expected a channel record.")
            }
            arrived = inbox.receive(body)
            read += 1
        }
        usleep(200_000)
        precondition(!mac.readable(), "The phone exceeded its window")
        try mac.send(.unknown(tag: ScriptChannel.tag, body: ScriptChannel.receipt(read + 50)))
        usleep(100_000)
        precondition(!mac.readable(), "A forged receipt opened the window")
        try mac.send(.unknown(tag: ScriptChannel.tag, body: ScriptChannel.receipt(read)))
        while arrived == nil {
            guard case .unknown(ScriptChannel.tag, let body) = try mac.channel.receive(mac.readControl()) else {
                throw Failure("Expected a channel record.")
            }
            try confirm()
            arrived = inbox.receive(body)
        }
        precondition(arrived == payload && ScriptChannel.decode(arrived!) == ChannelMessage(topic: "big", data: value))

        try mac.send(.unknown(tag: 150, body: Data([9])))
        let parts = ScriptChannel.chunks(payload, id: 7)!
        for part in parts { try mac.send(.unknown(tag: ScriptChannel.tag, body: part)) }
        try mac.send(.unknown(tag: 255, body: Data([1, 2, 3])))
        try until { seen.records.withLock { $0.count } >= parts.count + 1 }
        let records = seen.records.withLock { $0 }
        precondition(records.count == parts.count + 1 && records.last! == (255, Data([1, 2, 3])))
        var back: Data?
        for (tag, body) in records.dropLast() {
            precondition(tag == ScriptChannel.tag)
            back = inbox.receive(body)
        }
        precondition(back == payload)

        // Samples keep their order and cadence while channel records flow.
        precondition(phone.visualRequest() == nil, "Face data would be shared before a reading")
        try mac.send(.begin(31, studyMode: false))
        try wait(for: .reading(sharing: true))
        guard let token = phone.visualRequest() else { throw Failure("Missing active hold.") }
        usleep(300_000)
        var expected: UInt64 = 0, queued = 0, delivered = 0
        let start = ScriptChannel.now
        var worst = 0.0
        let total = 60
        for i in 0..<total {
            let due = start + Double(i) * 0.04
            while ScriptChannel.now < due { usleep(1_000) }
            let sent = ScriptChannel.now
            phone.sendVisual(token, 100 + Double(i) * 0.04, 2, pair)
            for _ in 0..<4 where phone.sendExtension(tag: 210, body: Data(count: 512)) { queued += 1 }
            try mac.send(.unknown(tag: 211, body: Data(count: 512)))
            while expected == UInt64(i) {
                switch try mac.channel.receive(mac.readControl()) {
                case .unknown(210, _): delivered += 1; try confirm()
                case let .sample(31, sequence, time, _, _):
                    precondition(sequence == expected && time == 100 + Double(i) * 0.04)
                    expected += 1
                default: throw Failure("Unexpected record during a loaded reading.")
                }
            }
            worst = max(worst, ScriptChannel.now - sent)
        }
        precondition(delivered > 0 && worst < 0.5, "Sample delayed \(worst) s")
        try mac.send(.stop(31))
        while true {
            let next = try mac.channel.receive(mac.readControl())
            if next == .end(31) { break }
            guard case .unknown(210, _) = next else { throw Failure("Loaded reading was rejected.") }
            delivered += 1
            try confirm()
        }
        precondition(phone.visualRequest() == nil, "Face data would be shared after a reading")
        try mac.send(.caption(holdID: 31, text: "Done", final: true))
        try mac.send(.ready)
        try wait(for: .reading(sharing: false))
        let events = seen.take()
        precondition(events.first == .began(phoneStarted: false, continuous: true))
        precondition(Array(events.suffix(2)) == [.ended, .caption(final: true)])
        guard case let .stats(fps, samples, dropped, _) = events[events.count - 3] else { throw Failure("No stats") }
        precondition(samples == total && dropped == 0 && abs(fps - 25) < 0.01)

        // Observers attached late still learn about the session.
        let late = Observed()
        phone.attach(late.hooks)
        try until { late.settings.withLock { $0 == [settings] } }
        precondition(late.sessions.withLock { $0.count == 1 && $0[0].0 != nil })
        phone.stop()
        try wait(for: .stopped)
        print("Script channel, 256 KiB round trip, refusals and cadence under load passed (\(queued) records)")
    }

    private static func checkRememberedMac() throws {
        let store = TestPairingStore()
        func launch() throws -> PhoneStream {
            let phone = PhoneStream(pairingStore: store) { update in
                state.withLock { $0 = update }
            } onCaption: { _ in }
            phone.start()
            try wait(for: .listening)
            return phone
        }
        let first = try launch()
        let mac = try Viewer()
        try wait(for: .connected)
        first.requestPairing()
        guard try mac.readControl() == ReadingWire.pairingRequestPayload else { throw Failure("Missing request") }
        #if APPCLIP
        first.send(.absent(at: 15))
        #endif
        try mac.write(mac.channel.hello())
        try mac.expect(.hello(studyMode: false))
        guard case .confirm(_, let request) = state.withLock({ $0 }) else { throw Failure("Missing approval") }
        precondition(store.load() == nil)
        #if APPCLIP
        first.send(.absent(at: 16))
        #endif
        try mac.channel.confirmPairing()
        first.allowReading(request)
        try mac.expect(.allowCaptions)
        try wait(for: .reading(sharing: false))
        #if APPCLIP
        first.send(.absent(at: 17))
        let size = try FaceWire.payloadSize(mac.read(FaceWire.headerSize))
        var topology = [UInt16]()
        guard try FaceWire.decode(mac.read(size), topology: &topology).timestamp == 17 else {
            throw Failure("Clip sent a frame from before approval.")
        }
        print("App Clip waited for approval before sending geometry")
        #endif
        guard let credential = mac.channel.approvedCredential, credential == store.load() else {
            throw Failure("Pairing wasn't saved after approval")
        }
        first.stop()
        try wait(for: .stopped)

        let reopened = try launch()
        for _ in 0..<2 {
            let peer = try Viewer()
            let offer = try peer.readControl()
            try wait(for: .reconnecting)
            reopened.send(.absent(at: 1))
            try peer.write(peer.channel.resumeReply(to: offer, using: credential))
            for _ in 0..<400 {
                if case .restoring = state.withLock({ $0 }) { break }
                usleep(5_000)
            }
            guard case .restoring(let id) = state.withLock({ $0 }) else { throw Failure("Failed to restore") }
            reopened.resume(UUID())
            precondition(!reopened.startReading() && reopened.visualRequest() == nil)
            reopened.resume(id)
            try peer.channel.acceptResume(peer.readControl(), using: credential)
            try peer.send(.ready)
            try wait(for: .reading(sharing: false))
            precondition(store.load() == credential && reopened.visualRequest() == nil)
            reopened.endReading()
            try wait(for: .listening)
        }
        let other = try Viewer()
        let offer = try other.readControl()
        try other.write(other.channel.resumeReply(to: offer, using: Data(repeating: 42, count: 32)))
        try wait(for: .connected)
        precondition(!reopened.startReading() && reopened.visualRequest() == nil && store.load() == credential)
        reopened.requestPairing()
        guard try other.readControl() == ReadingWire.pairingRequestPayload else { throw Failure("No manual fallback") }
        reopened.stop()
        try wait(for: .stopped)
        print("Phone relaunch, repeat reconnect, paused sharing, unknown Mac and manual fallback passed")
    }

    private static func wait(for expected: StreamState) throws {
        for _ in 0..<400 {
            if state.withLock({ $0 == expected }) { return }
            usleep(5_000)
        }
        throw Failure("Expected \(expected), found \(state.withLock { $0 }).")
    }

    private static func rejectUnsupported(_ phone: PhoneStream, study: Bool) throws {
        let mac = try Viewer()
        try wait(for: .connected)
        try mac.write(mac.channel.hello(studyMode: study, dual: !study))
        try wait(for: .listening)
        guard phone.visualRequest() == nil else { throw Failure("Unexpected crops in unsupported mode.") }
    }

    private static func run(_ phone: PhoneStream, staleRequest: UUID,
                            pairFromPhone: Bool, stopTracking: Bool) throws -> UUID {
        let mac = try Viewer()
        try wait(for: .connected)
        guard phone.visualRequest() == nil else { throw Failure("Crops enabled before consent.") }
        phone.send(.absent(at: 42))
        let size = try FaceWire.payloadSize(mac.read(FaceWire.headerSize))
        var topology = [UInt16]()
        guard try FaceWire.decode(mac.read(size), topology: &topology).timestamp == 42 else {
            throw Failure("Legacy mesh failed.")
        }

        if pairFromPhone {
            func requestPairing() throws {
                phone.requestPairing()
                phone.requestPairing()
                try wait(for: .pairing)
                guard try mac.readControl() == ReadingWire.pairingRequestPayload else {
                    throw Failure("Missing pairing request.")
                }
            }
            try requestPairing()
            try mac.write(ReadingWire.pairingUnavailable())
            try wait(for: .connected)
            try requestPairing()
        }
        try mac.write(mac.channel.hello())
        try mac.expect(.hello(studyMode: false))
        guard case .confirm(let code, let request) = state.withLock({ $0 }),
              code == mac.channel.fingerprint, !mac.channel.dual else { throw Failure("Wrong pairing display.") }
        try mac.channel.confirmPairing()
        phone.allowReading(staleRequest)
        phone.startReading()
        usleep(20_000)
        try wait(for: .confirm(code: code, request: request))
        guard phone.visualRequest() == nil else { throw Failure("Sharing despite stale consent.") }
        phone.allowReading(request)
        try mac.expect(.allowCaptions)
        try wait(for: .reading(sharing: false))

        func requestStart() throws {
            phone.startReading()
            phone.startReading()
            try mac.expect(.requestStart)
            try wait(for: .starting)
            guard phone.visualRequest() == nil else { throw Failure("Sharing before the Mac accepted.") }
        }

        func begin(_ id: UInt64) throws -> UInt64 {
            try mac.send(.begin(id, studyMode: false))
            try wait(for: .reading(sharing: true))
            guard let token = phone.visualRequest() else { throw Failure("Missing active hold.") }
            return token
        }

        func sample(_ token: UInt64, id: UInt64, sequence: UInt64, at timestamp: Double) throws {
            phone.sendVisual(token, timestamp, 2, pair)
            try mac.expect(.sample(holdID: id, sequence: sequence, timestamp: timestamp,
                                   fitGeneration: 2, cropPair: pair))
        }

        func finish(_ expected: ReadingMessage, lateStop: Data? = nil, line: Int = #line) throws {
            try mac.expect(expected, line: line)
            try wait(for: .finishing)
            guard phone.visualRequest() == nil else { throw Failure("Crops still enabled after release.") }
            phone.startReading() // blocked until the Mac finishes decoding
            if let lateStop { try mac.write(lateStop) }
            try mac.send(.ready)
            try wait(for: .reading(sharing: false))
        }

        // A denied start (for example, tracking was lost) must allow a retry.
        try requestStart()
        try mac.send(.ready)
        try wait(for: .reading(sharing: false))

        // A quick release may occur before the start has even left the phone.
        phone.startReading()
        phone.stopReading()
        try mac.expect(.requestStart)
        try mac.send(.begin(90, studyMode: false))
        try finish(.end(90))

        // Roll through the original 200-frame cutoff without a break in
        // sampling. Only an active phone gesture can renew its window.
        try requestStart()
        let extended = try begin(91)
        for i in UInt64(0)..<212 {
            if i == 178 { try mac.send(.renew(91)) }
            try sample(extended, id: 91, sequence: i, at: 1 + Double(i) * 0.04)
        }
        captions.withLock { $0 = [] }
        try mac.send(.caption(holdID: 91, text: "Live", final: false))
        for _ in 0..<200 {
            if captions.withLock({ !$0.isEmpty }) { break }
            usleep(1_000)
        }
        let lateDraft = try mac.channel.packet(.caption(holdID: 91, text: "Late", final: false))
        phone.stopReading()
        guard phone.visualRequest() == nil else { throw Failure("Release did not stop sampling.") }
        try mac.expect(.end(91))
        try mac.write(lateDraft)
        try mac.send(.caption(holdID: 91, text: "Live text.", final: true))
        try mac.send(.ready)
        try wait(for: .reading(sharing: false))
        guard captions.withLock({ $0 == ["Live", "Live text."] }) else {
            throw Failure("Expected a draft and the corrected final.")
        }
        try requestStart()
        let interrupted = try begin(92)
        try sample(interrupted, id: 92, sequence: 0, at: 1)
        phone.stopReading(discard: true)
        try finish(.reject(92))
        // An older Mac still ends the reading when the face is lost.
        try requestStart()
        precondition(phone.lostFace())
        try mac.send(.begin(93, studyMode: false))
        try finish(.reject(93))
        _ = try begin(94)
        precondition(!phone.lostFace())
        try finish(.reject(94))

        try requestStart()
        let local = try begin(10)
        for i in UInt64(0)..<12 {
            try sample(local, id: 10, sequence: i, at: 1 + Double(i) * 0.04)
        }
        phone.stopReading()
        phone.stopReading()
        try finish(.end(10))

        // The phone can also stop a Mac hold while a key-up is in flight.
        let remote = try begin(11)
        try sample(remote, id: 11, sequence: 0, at: 1.6)
        let keyUp = try mac.channel.packet(.stop(11))
        phone.stopReading()
        try finish(.end(11), lateStop: keyUp)

        let token = try begin(1)
        for i in UInt64(0)..<12 {
            try sample(token, id: 1, sequence: i, at: 2 + Double(i) * 0.04)
        }
        try mac.send(.stop(1))
        try finish(.end(1))

        let failed = try begin(2)
        let release = try mac.channel.packet(.stop(2))
        phone.sendVisual(token, 5, 2, pair) // stale callback from the first hold
        phone.sendVisual(failed, 5, 0, Data())
        try finish(.reject(2), lateStop: release)

        let gap = try begin(3)
        try sample(gap, id: 3, sequence: 0, at: 6)
        phone.sendVisual(gap, 6.12, 2, pair)
        try finish(.reject(3))

        let changed = try begin(4)
        try sample(changed, id: 4, sequence: 0, at: 7)
        phone.sendVisual(changed, 7.04, 3, pair)
        try finish(.reject(4))

        let slow = try begin(5)
        for i in UInt64(0)..<12 {
            try sample(slow, id: 5, sequence: i, at: 8 + Double(i) * 0.06)
        }
        try mac.send(.stop(5))
        try finish(.reject(5))

        let stale = try begin(6)
        try sample(stale, id: 6, sequence: 0, at: 9)
        usleep(250_000)
        try mac.send(.stop(6))
        try finish(.reject(6))

        let wrongSize = try begin(7)
        phone.sendVisual(wrongSize, 10, 2, pair + pair + Data([1]))
        try finish(.reject(7))

        if pairFromPhone { try requestStart() }
        _ = try begin(8)
        if stopTracking { phone.stop() } else { phone.endReading() }
        try wait(for: stopTracking ? .stopped : .listening)
        guard phone.visualRequest() == nil else { throw Failure("Crops still enabled after disconnect.") }
        return request
    }
}
