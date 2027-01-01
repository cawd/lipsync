import Foundation
import Testing
@testable import LipSyncCore

struct ScriptChannelTests {
    private func payload(_ packet: Data) -> Data { Data(packet.dropFirst(ReadingWire.headerSize)) }

    private func peers(mac: ProtocolOffer = .current, phone: ProtocolOffer = .current,
                       fixed: Bool = false) throws -> (ReadingChannel, ReadingChannel) {
        let m = ReadingChannel(role: .mac, offer: mac, fixedKey: fixed ? FrozenSessions.macKey : nil)
        let p = ReadingChannel(role: .phone, offer: phone, fixedKey: fixed ? FrozenSessions.phoneKey : nil)
        _ = try p.receive(payload(m.hello()))
        _ = try m.receive(payload(p.hello()))
        try m.confirmPairing()
        try p.confirmPairing()
        _ = try m.receive(payload(p.packet(.allowCaptions)))
        _ = try p.receive(payload(m.negotiate()))
        _ = try m.receive(payload(p.negotiate()))
        return (m, p)
    }

    private func message(_ size: Int) -> Data {
        let overhead = ScriptChannel.encode(topic: "t", data: "")!.count
        return ScriptChannel.encode(topic: "t", data: .string(String(repeating: "a", count: size - overhead)))!
    }

    // MARK: Negotiation

    @Test func olderPeersNeverAgreeToTheChannel() throws {
        let older = ProtocolOffer(features: ["continuous", "settings"])
        for (m, p) in [(ProtocolOffer.current, older), (older, .current.adding(scriptFeatures: ["js.a"]))] {
            let (mac, phone) = try peers(mac: m, phone: p)
            #expect(mac.agreement?.features == ["continuous", "settings"])
            #expect(phone.agreement?.supports(.jsChannel) == false)
        }
        let (mac, _) = try peers()
        #expect(mac.agreement?.supports(.jsChannel) == true && mac.agreement?.supports(.continuous) == true)
    }

    @Test func acceptsOnlyScriptFeatureNames() {
        for good in ["js.a", "js.theme-2.dark", "js." + String(repeating: "a", count: 40)] {
            #expect(ScriptChannel.isFeature(good))
        }
        for bad in ["", "js.", "js.A", "continuous", "jsChannel", "xjs.a", "js.a b", "js.a\n", "js.é",
                    "js." + String(repeating: "a", count: 41)] {
            #expect(!ScriptChannel.isFeature(bad))
        }
        let many = (0..<40).map { "js.f\($0)" }
        #expect(ScriptChannel.features(["js.f0"] + many).count == 32)
        let offer = ProtocolOffer.current.adding(scriptFeatures: ["js.a", "bad", "js.a"])
        #expect(offer.features == ProtocolOffer.current.features + ["js.a"])
        #expect(ProtocolOffer.current.adding(scriptFeatures: []) == .current)
    }

    @Test func theLargestOfferFits() throws {
        let names = (10..<42).map { "js.\($0)" + String(repeating: "z", count: 38) }
        let offer = ProtocolOffer.current.adding(scriptFeatures: names)
        let (mac, _) = try peers(mac: offer, phone: offer)
        #expect(mac.agreement?.features.count == ProtocolOffer.current.features.count + 32)
    }

    // MARK: Encoding

    @Test func roundTripsEveryJSONShape() throws {
        let value: ChannelJSON = ["n": nil, "t": true, "f": false, "one": 1, "zero": 0, "x": -1.25,
                                  "big": 1e300, "small": 1e-9, "s": "q\"\\\n\t\u{1}/é😀", "a": [[], [:], [3]]]
        let bytes = try #require(ScriptChannel.encode(topic: "topic", data: value))
        #expect(ScriptChannel.decode(bytes) == ChannelMessage(topic: "topic", data: value))
        for scalar: ChannelJSON in [nil, true, 7, "text"] {
            let text = try #require(ScriptChannel.text(scalar))
            let wrapped = try #require(ScriptChannel.encode(topic: "s", json: text))
            #expect(ScriptChannel.decode(wrapped)?.data == scalar)
        }
        #expect(String(decoding: ScriptChannel.encode(topic: "a", data: ["k": 2])!, as: UTF8.self)
                == #"{"topic":"a","data":{"k":2}}"#)
    }

    @Test func refusesInvalidMessages() {
        #expect(ScriptChannel.encode(topic: "", data: 1) == nil)
        #expect(ScriptChannel.encode(topic: String(repeating: "t", count: 257), data: 1) == nil)
        #expect(ScriptChannel.encode(topic: "t", data: .number(.infinity)) == nil)
        #expect(ScriptChannel.encode(topic: "t", data: .string(String(repeating: "a", count: 262_144))) == nil)
        var deep: ChannelJSON = 1
        for _ in 0...ChannelJSON.maxDepth + 1 { deep = [deep] }
        #expect(ScriptChannel.encode(topic: "t", data: deep) == nil)
        for bad in ["", "[]", "{}", #"{"topic":"t"}"#, #"{"data":1}"#, #"{"topic":1,"data":1}"#, "{nope"] {
            #expect(ScriptChannel.decode(Data(bad.utf8)) == nil)
        }
        #expect(ScriptChannel.decode(#"{"topic":"t","data":1}"#.data(using: .utf16)!) == nil)
        #expect(ScriptChannel.decode(Data(#"{"topic":"t","data":1,"later":2}"#.utf8)) != nil)
    }

    // MARK: Framing

    @Test func chunkHeaderIsLittleEndian() {
        let record = ScriptChannel.chunk(id: 0x0102, index: 0x0304, count: 0x0506, Data([9]))
        #expect([UInt8](record) == [1, 0, 2, 1, 4, 3, 6, 5, 9])
    }

    @Test func reassemblesTheLargestMessage() throws {
        let whole = message(ScriptChannel.maxMessageBytes)
        #expect(whole.count == ScriptChannel.maxMessageBytes)
        let parts = try #require(ScriptChannel.chunks(whole, id: 65535))
        #expect(parts.allSatisfy { $0.count <= ReadingWire.maxExtensionBytes })
        let (mac, phone) = try peers()
        var inbox = ScriptChannel.Reassembler()
        var result: Data?
        for part in parts {
            #expect(result == nil)
            guard case let .unknown(tag, body) = try mac.receive(payload(phone.packet(.unknown(tag: 200, body: part))))
            else { Issue.record("Wrong record"); return }
            #expect(tag == ScriptChannel.tag)
            result = inbox.receive(body, now: 0)
        }
        #expect(result == whole && inbox.pending == 0)
        #expect(ScriptChannel.chunks(whole + Data([32]), id: 0) == nil)
    }

    @Test func dropsMalformedChunks() {
        var inbox = ScriptChannel.Reassembler()
        let byte = Data([1])
        var future = ScriptChannel.chunk(id: 1, index: 0, count: 1, byte); future[0] = 2
        var flagged = ScriptChannel.chunk(id: 1, index: 0, count: 1, byte); flagged[1] = 1
        for bad in [Data(), Data([1, 0]), future, flagged,
                    ScriptChannel.chunk(id: 1, index: 0, count: 0, byte),
                    ScriptChannel.chunk(id: 1, index: 1, count: 1, byte),
                    ScriptChannel.chunk(id: 1, index: 1, count: 2, byte),
                    ScriptChannel.chunk(id: 1, index: 0, count: 1, Data()),
                    ScriptChannel.chunk(id: 1, index: 0, count: 2000, byte)] {
            #expect(now(inbox.receive(bad, now: 0)) == nil)
        }
        #expect(inbox.pending == 0)
        // Out of order drops the whole message.
        _ = inbox.receive(ScriptChannel.chunk(id: 2, index: 0, count: 3, byte), now: 0)
        _ = inbox.receive(ScriptChannel.chunk(id: 2, index: 2, count: 3, byte), now: 0)
        #expect(inbox.pending == 0)
        // Too many bytes in total.
        let parts = (0..<40).map { ScriptChannel.chunk(id: 3, index: UInt16($0), count: 40,
                                                       Data(count: ScriptChannel.maxChunkBytes)) }
        for part in parts { #expect(now(inbox.receive(part, now: 0)) == nil) }
        #expect(inbox.pending == 0)
    }

    @Test func boundsPartialMessages() throws {
        var inbox = ScriptChannel.Reassembler()
        let sets = try (0..<5).map { try #require(ScriptChannel.chunks(message(100), id: UInt16($0), size: 60)) }
        for set in sets.prefix(4) { _ = inbox.receive(set[0], now: 0) }
        #expect(inbox.pending == 4)
        _ = inbox.receive(sets[4][0], now: 1)
        #expect(inbox.pending == 4)
        #expect(now(inbox.receive(sets[0][1], now: 1)) == nil)
        #expect(now(inbox.receive(sets[1][1], now: 2)) == message(100))
        #expect(now(inbox.receive(sets[2][1], now: 10.5)) == nil)
        #expect(now(inbox.receive(sets[4][1], now: 10.5)) == message(100))
    }

    // MARK: Sending

    @Test func limitsTheOutgoingRate() {
        var outbox = ScriptChannel.Outbox()
        let whole = message(ScriptChannel.maxMessageBytes)
        #expect(now(outbox.enqueue(message: whole, now: 0)))
        while outbox.next() != nil {}
        let part = message(32 * 1024)
        #expect(!now(outbox.enqueue(message: part, now: 0.25)))
        #expect(outbox.isEmpty)
        #expect(now(outbox.enqueue(message: part, now: 0.5)))
        #expect(!now(outbox.enqueue(message: part, now: 0.5)))
        #expect(now(outbox.enqueue(message: whole, now: 100)))
    }

    @Test func limitsTagsAndQueueLength() {
        var outbox = ScriptChannel.Outbox()
        #expect(!now(outbox.enqueue(tag: 199, body: Data(), now: 0)))
        #expect(!now(outbox.enqueue(tag: 201, body: Data(count: 8193), now: 0)))
        for _ in 0..<ScriptChannel.Outbox.maxQueued { #expect(now(outbox.enqueue(tag: 255, body: Data(), now: 0))) }
        #expect(!now(outbox.enqueue(tag: 255, body: Data(), now: 0)))
        #expect(now(outbox.next()) == .init(tag: 255, body: Data()))
        #expect(now(outbox.enqueue(tag: 201, body: Data([1]), now: 0)))
        var last: ScriptChannel.Outbox.Record?
        while let next = outbox.next() { last = next }
        #expect(last?.tag == 201)
    }

    // MARK: Frozen

    @Test func replaysTheFirstChannelSession() throws {
        func offer(_ json: String) throws -> ProtocolOffer {
            try JSONDecoder().decode(ProtocolOffer.self, from: Data(json.utf8))
        }
        let macOffer = FrozenSessions.channelMacOffer, phoneOffer = FrozenSessions.channelPhoneOffer
        let mac = ReadingChannel(role: .mac, offer: try offer(macOffer), fixedKey: FrozenSessions.macKey)
        let phone = ReadingChannel(role: .phone, offer: try offer(phoneOffer), fixedKey: FrozenSessions.phoneKey)
        let records = FrozenSessions.channel.compactMap { record -> Data? in
            switch record {
            case .mac(let text), .phone(let text): Data(base64Encoded: text)
            case .sample: nil
            }
        }
        let credential = FrozenSessions.credential
        #expect(try phone.resumeOffer() == records[0])
        #expect(try mac.resumeReply(to: payload(records[0]), using: credential) == records[1])
        #expect(try phone.resumeApproval(for: payload(records[1]), using: credential) == records[2])
        try mac.acceptResume(payload(records[2]), using: credential)
        #expect(try mac.negotiate(recorded: Data([17]) + Data(macOffer.utf8)) == records[3])
        _ = try phone.receive(payload(records[3]))
        #expect(try phone.negotiate(recorded: Data([17]) + Data(phoneOffer.utf8)) == records[4])
        _ = try mac.receive(payload(records[4]))
        #expect(mac.agreement?.features == ["continuous", "settings", "jsChannel", "js.example"])

        let steps = try Self.frozenSteps()
        #expect(records.count == 5 + steps.count)
        var inbox = ScriptChannel.Reassembler()
        var received = [ChannelMessage]()
        for (index, (fromMac, step)) in steps.enumerated() {
            let (sender, receiver) = fromMac ? (mac, phone) : (phone, mac)
            #expect(try sender.packet(step) == records[5 + index])
            let got = try receiver.receive(payload(records[5 + index]))
            #expect(got == step)
            if case let .unknown(200, body) = got, let whole = inbox.receive(body, now: 0),
               let decoded = ScriptChannel.decode(whole) { received.append(decoded) }
        }
        #expect(received.map(\.topic) == ["example.hello", "example.reply"])
    }

    static func frozenSteps() throws -> [(Bool, ReadingMessage)] {
        let hello = try #require(ScriptChannel.encode(topic: "example.hello", data: ["on": true, "level": 0.5]))
        let reply = try #require(ScriptChannel.encode(topic: "example.reply", data: ["ok", nil]))
        var steps: [(Bool, ReadingMessage)] = [(true, .ready)]
        steps += try #require(ScriptChannel.chunks(hello, id: 0, size: 32)).map { (true, .unknown(tag: 200, body: $0)) }
        steps.append((true, .begin(42, studyMode: false)))
        steps += try #require(ScriptChannel.chunks(reply, id: 0)).map { (false, .unknown(tag: 200, body: $0)) }
        steps.append((false, .unknown(tag: 201, body: Data([1, 2, 3]))))
        steps.append((true, .unknown(tag: 255, body: Data([4]))))
        steps.append((false, .end(42)))
        return steps
    }
}

/// Evaluates a mutating call before `#expect` inspects it.
private func now<T>(_ value: T) -> T { value }
