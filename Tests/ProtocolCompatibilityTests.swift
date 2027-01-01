import Foundation
import Testing
@testable import LipSyncCore

struct ProtocolCompatibilityTests {
    private typealias Record = FrozenSessions.Record

    private func payload(_ packet: Data) -> Data { Data(packet.dropFirst(ReadingWire.headerSize)) }
    private func bytes(_ text: String) -> Data { Data(base64Encoded: text)! }

    private func channel(_ role: ReadingRole, _ offer: ProtocolOffer?) -> ReadingChannel {
        ReadingChannel(role: role, offer: offer,
                       fixedKey: role == .mac ? FrozenSessions.macKey : FrozenSessions.phoneKey)
    }

    private func peers(mac: ProtocolOffer? = .current, phone: ProtocolOffer? = .current,
                       negotiate: Bool = true) throws -> (ReadingChannel, ReadingChannel) {
        let m = ReadingChannel(role: .mac, offer: mac), p = ReadingChannel(role: .phone, offer: phone)
        _ = try p.receive(payload(m.hello()))
        _ = try m.receive(payload(p.hello()))
        try m.confirmPairing()
        try p.confirmPairing()
        _ = try m.receive(payload(p.packet(.allowCaptions)))
        if negotiate && m.negotiates {
            _ = try p.receive(payload(m.negotiate()))
            _ = try m.receive(payload(p.negotiate()))
        }
        return (m, p)
    }

    private func raw(_ tag: UInt8, _ json: String) -> Data { Data([tag]) + Data(json.utf8) }

    private func sample(_ id: UInt64, _ n: UInt64, _ time: Double, _ fit: UInt16) -> ReadingMessage {
        .sample(holdID: id, sequence: n, timestamp: time, fitGeneration: fit, cropPair: FrozenSessions.pixels)
    }

    private func reading(_ id: UInt64, accepts: Bool) -> [ReadingMessage] {
        var steps: [ReadingMessage] = [
            .ready,
            .tracking(timestamp: 100, generation: 3, activity: 0, opening: 0, lateral: 0),
            .requestStart,
            .begin(id, studyMode: false),
        ]
        if accepts { steps.append(.acceptContinuous(id)) }
        steps += [
            .lock(id),
            sample(id, 0, 100.5, 3),
            .tracking(timestamp: 100.5, generation: 3, activity: 0.5, opening: 0.25, lateral: -0.5),
            .tracking(timestamp: 101, generation: nil, activity: 0, opening: 0, lateral: 0),
            sample(id, 1, 102, 4),
            .renew(id),
            .caption(holdID: id, text: "hello", final: false),
            .preview(true),
            .mesh(FaceWire.encode(.absent(at: 102), includeTopology: false)),
            .preview(false),
            .stop(id),
            .end(id),
            .caption(holdID: id, text: "hello", final: false),
            .caption(holdID: id, text: "Hello there.", final: true),
            .ready,
            .begin(id + 1, studyMode: false),
            .reject(id + 1),
            .caption(holdID: id + 1, text: "", final: true),
            .ready,
        ]
        return steps
    }

    /// Replays a recording. Every recorded byte must still decode, and
    /// binary messages must still encode to the same bytes.
    private func replay(_ records: [Record], mac: ReadingChannel, phone: ReadingChannel,
                        steps: [ReadingMessage], frozenJSON: [Data] = []) throws {
        let credential = FrozenSessions.credential
        func recorded(_ index: Int) -> Data {
            switch records[index] {
            case .mac(let text), .phone(let text): bytes(text)
            case .sample: Data()
            }
        }
        #expect(try phone.resumeOffer() == recorded(0))
        #expect(try mac.resumeReply(to: payload(recorded(0)), using: credential) == recorded(1))
        #expect(try phone.resumeApproval(for: payload(recorded(1)), using: credential) == recorded(2))
        try mac.acceptResume(payload(recorded(2)), using: credential)
        #expect(records.count == 3 + frozenJSON.count + steps.count)

        for (index, json) in frozenJSON.enumerated() {
            let (sender, receiver) = index == 1 ? (phone, mac) : (mac, phone)
            let packet = json.first == 17 ? try sender.negotiate(recorded: json)
                : try sender.packet(.settings(JSONDecoder().decode(PhoneSettings.self, from: json.dropFirst())),
                                    recorded: json)
            #expect(packet == recorded(3 + index))
            _ = try receiver.receive(payload(recorded(3 + index)))
        }
        for (record, step) in zip(records.dropFirst(3 + frozenJSON.count), steps) {
            switch record {
            case .mac(let text):
                #expect(try mac.packet(step) == bytes(text))
                #expect(try phone.receive(payload(bytes(text))) == step)
            case .phone(let text):
                #expect(try phone.packet(step) == bytes(text))
                #expect(try mac.receive(payload(bytes(text))) == step)
            case .sample(let head, let tag):
                let packet = try phone.packet(step)
                #expect(packet.prefix(43) == bytes(head) && packet.suffix(16) == bytes(tag))
                #expect(try mac.receive(payload(packet)) == step)
            }
            if case .lock(let id) = step { #expect(mac.isContinuous(id) && phone.isContinuous(id)) }
        }
    }

    // MARK: Frozen releases

    @Test func replaysVersion1() throws {
        try replay(FrozenSessions.v1, mac: channel(.mac, nil), phone: channel(.phone, nil),
                   steps: reading(0x4C53_4331_0000_002A, accepts: true))
    }

    @Test func replaysVersion1Pairing() throws {
        let records = FrozenSessions.v1Pairing.compactMap { record -> Data? in
            switch record {
            case .mac(let text), .phone(let text): bytes(text)
            case .sample: nil
            }
        }
        let mac = channel(.mac, nil), phone = channel(.phone, nil)
        #expect(mac.hello() == records[0])
        _ = try phone.receive(payload(records[0]))
        #expect(phone.hello() == records[1])
        _ = try mac.receive(payload(records[1]))
        #expect(mac.fingerprint == FrozenSessions.v1Code)
        try mac.confirmPairing()
        #expect(try mac.receive(payload(records[2])) == .allowCaptions)
        #expect(mac.approvedCredential == bytes(FrozenSessions.v1Credential))
    }

    private static let v2Mac = #"{"appVersion":"1.0.0 (1)","captureFormats":[1],"features":["continuous","settings"],"minimumVersion":1,"version":2}"#
    private static let v2Phone = #"{"appVersion":"1.0 (1)","captureFormats":[1],"features":["continuous","settings"],"minimumVersion":1,"version":2}"#

    private func offer(_ json: String) throws -> ProtocolOffer {
        try JSONDecoder().decode(ProtocolOffer.self, from: Data(json.utf8))
    }

    @Test func replaysVersion2() throws {
        let mac = channel(.mac, try offer(Self.v2Mac)), phone = channel(.phone, try offer(Self.v2Phone))
        let settings = #"{"notice":"A new reader is available.","values":{"leaseSeconds":10,"queuedSamples":40}}"#
        try replay(FrozenSessions.v2, mac: mac, phone: phone, steps: reading(42, accepts: false),
                   frozenJSON: [raw(17, Self.v2Mac), raw(17, Self.v2Phone), raw(128, settings)])
        let agreed = try #require(mac.agreement)
        #expect(agreed.version == 2 && agreed.capture == .v1 && agreed.peerAppVersion == "1.0 (1)")
        #expect(agreed.features == ["continuous", "settings"])
    }

    @Test func replaysVersion2Refusal() throws {
        let future = #"{"appVersion":"3.0.0 (90)","captureFormats":[2],"features":["future"],"minimumVersion":3,"updateURL":"https://apps.apple.com/app/id0000000000","version":3}"#
        let records = FrozenSessions.v2Refused.compactMap { record -> Data? in
            switch record {
            case .mac(let text), .phone(let text): bytes(text)
            case .sample: nil
            }
        }
        let mac = channel(.mac, try offer(future)), phone = channel(.phone, try offer(Self.v2Phone))
        #expect(mac.hello() == records[0])
        _ = try phone.receive(payload(records[0]))
        #expect(phone.hello() == records[1])
        _ = try mac.receive(payload(records[1]))
        try mac.confirmPairing()
        try phone.confirmPairing()
        #expect(try phone.packet(.allowCaptions) == records[2])
        _ = try mac.receive(payload(records[2]))
        #expect(try mac.negotiate(recorded: raw(17, future)) == records[3])
        _ = try phone.receive(payload(records[3]))
        #expect(try phone.negotiate(recorded: raw(17, Self.v2Phone)) == records[4])
        _ = try mac.receive(payload(records[4]))
        let expected = ProtocolOutcome.updateRequired(UpdateRequirement(
            device: .phone, appStore: URL(string: "https://apps.apple.com/app/id0000000000")))
        #expect(mac.outcome == expected && phone.outcome == expected)
        #expect(throws: (any Error).self) { _ = try mac.packet(.ready) }
    }

    /// The Mac keeps working with every released iPhone app.
    @Test func currentMacAcceptsEveryReleasedPhone() throws {
        for released in [ProtocolOffer.legacy, try offer(Self.v2Phone)] {
            guard case .agreed(let agreed) = ProtocolOutcome.negotiate(mac: .current, phone: released) else {
                Issue.record("The Mac dropped iPhone protocol \(released.version)")
                continue
            }
            #expect(agreed.capture == .v1)
            if released.version == 2 { #expect(agreed.supports(.continuous) && agreed.supports(.settings)) }
        }
    }

    @Test func captureFormat1NeverChanges() {
        #expect(CaptureFormat.v1 == CaptureFormat(id: 1, side: 88, views: 2, framesPerSecond: 25,
            minimumFramesPerSecond: 23, maxGap: 0.09, faceScale: 1.6, faceFrame: 96, lipEyeDistance: 54.3))
        #expect(CaptureFormat.v1.sampleBytes == 15488)
    }

    // MARK: Negotiation

    @Test func usesOnlySharedFeatures() throws {
        let (mac, phone) = try peers(mac: ProtocolOffer(version: 5, features: ["continuous", "settings", "later"]),
                                     phone: ProtocolOffer(features: ["continuous", "other"], appVersion: "1.2"))
        let agreed = try #require(mac.agreement)
        #expect(agreed.version == 2 && agreed.features == ["continuous"] && agreed.peerAppVersion == "1.2")
        #expect(phone.agreement?.features == agreed.features)
        #expect(throws: (any Error).self) { _ = try mac.packet(.settings(PhoneSettings())) }
    }

    @Test func continuousHoldsNeedNoMarker() throws {
        let (mac, phone) = try peers()
        _ = try phone.receive(payload(mac.packet(.begin(7, studyMode: false))))
        #expect(mac.isContinuous(7) && phone.isContinuous(7))
        #expect(throws: (any Error).self) { _ = try phone.packet(.acceptContinuous(7)) }
        #expect(try mac.receive(payload(phone.packet(.lock(7)))) == .lock(7))
        _ = try mac.receive(payload(phone.packet(.end(7))))
        let progress = ReadingMessage.caption(holdID: 7, text: "a", final: false)
        #expect(try phone.receive(payload(mac.packet(progress))) == progress)

        let (plain, _) = try peers(phone: ProtocolOffer(features: []))
        let marked = ReadingWire.continuousHoldID()
        _ = try plain.packet(.begin(marked, studyMode: false))
        #expect(!plain.isContinuous(marked))
    }

    @Test func negotiationComesFirstAndOnce() throws {
        let (mac, phone) = try peers(negotiate: false)
        #expect(throws: (any Error).self) { _ = try mac.packet(.ready) }
        #expect(throws: (any Error).self) { _ = try phone.negotiate() }
        #expect(throws: (any Error).self) { _ = try phone.packet(.requestStart) }
        _ = try phone.receive(payload(mac.negotiate()))
        _ = try mac.receive(payload(phone.negotiate()))
        #expect(throws: (any Error).self) { _ = try mac.negotiate() }
        #expect(throws: (any Error).self) { _ = try phone.receive(payload(mac.seal(raw(17, Self.v2Mac)))) }
    }

    @Test func olderPeersKeepTheOriginalProtocol() throws {
        for (m, p) in [(ProtocolOffer.current, nil), (nil, ProtocolOffer.current)] as [(ProtocolOffer?, ProtocolOffer?)] {
            let (mac, phone) = try peers(mac: m, phone: p)
            #expect(!mac.negotiates && !phone.negotiates && mac.fingerprint == phone.fingerprint)
            #expect(try phone.receive(payload(mac.packet(.ready))) == .ready)
            #expect(throws: (any Error).self) { _ = try mac.packet(.unknown(tag: 200, body: Data())) }
            #expect(throws: (any Error).self) { _ = try phone.receive(payload(mac.seal(Data([200])))) }
        }
    }

    @Test func strippingTheMarkerBreaksTheSession() throws {
        let mac = ReadingChannel(role: .mac, offer: .current), phone = ReadingChannel(role: .phone, offer: .current)
        var hello = payload(mac.hello())
        hello[34] &= 0x7F
        _ = try phone.receive(hello)
        _ = try mac.receive(payload(phone.hello()))
        try mac.confirmPairing()
        try phone.confirmPairing()
        #expect(!phone.negotiates)
        #expect(throws: (any Error).self) { _ = try mac.receive(payload(phone.packet(.allowCaptions))) }
    }

    // MARK: Update required

    @Test func namesTheDeviceToUpdate() {
        func device(_ mac: ProtocolOffer, _ phone: ProtocolOffer) -> ReadingRole? {
            if case .updateRequired(let refusal) = ProtocolOutcome.negotiate(mac: mac, phone: phone) {
                return refusal.device
            }
            return nil
        }
        let newer = ProtocolOffer(version: 3, minimumVersion: 3)
        #expect(device(newer, .current) == .phone)
        #expect(device(.current, newer) == .mac)
        #expect(device(newer, .legacy) == .phone && device(.legacy, newer) == .mac)
        #expect(device(ProtocolOffer(captureFormats: [9]), .current) == .phone)
        #expect(device(.current, ProtocolOffer(captureFormats: [9])) == .mac)
        #expect(device(ProtocolOffer(version: 3), .current) == nil)
        #expect(UpdateRequirement(device: .phone, appStore: nil).message == "Update LipSync on your iPhone.")
    }

    @Test func opensOnlyAppStoreLinks() {
        #expect(UpdateRequirement.appStoreLink("https://apps.apple.com/app/id1") != nil)
        for bad in ["http://apps.apple.com/app/id1", "https://example.com", "file:///etc/hosts",
                    "https://apps.apple.com.example.com/"] {
            #expect(UpdateRequirement.appStoreLink(bad) == nil)
        }
    }

    @Test func readsVersionsFromAReshapedOffer() throws {
        let future = try offer(#"{"version":9,"minimumVersion":8,"features":{"a":1},"captureFormats":"x","new":true}"#)
        #expect(ProtocolOutcome.negotiate(mac: future, phone: .current)
                == .updateRequired(UpdateRequirement(device: .phone, appStore: nil)))
        #expect(throws: (any Error).self) { _ = try offer(#"{"version":2,"minimumVersion":3}"#) }
    }

    // MARK: Tolerance

    @Test func skipsUnknownOptionalMessages() throws {
        let (mac, phone) = try peers()
        let extra = ReadingMessage.unknown(tag: 200, body: Data("{}".utf8))
        #expect(try phone.receive(payload(mac.packet(extra))) == extra)
        #expect(try mac.receive(payload(phone.packet(extra))) == extra)
        #expect(try phone.receive(payload(mac.packet(.ready))) == .ready)
        #expect(throws: (any Error).self) { _ = try phone.receive(payload(mac.seal(Data([100])))) }

        let (other, receiver) = try peers()
        let large = Data([200]) + Data(count: ReadingWire.maxExtensionBytes + 1)
        #expect(throws: (any Error).self) { _ = try receiver.receive(payload(other.seal(large))) }
    }

    @Test func skipsUnknownFields() throws {
        let (mac, phone) = try peers()
        let settings = raw(128, #"{"values":{"leaseSeconds":12,"later":"text"},"notice":" Hi ","theme":[1]}"#)
        guard case .settings(let decoded) = try phone.receive(payload(mac.seal(settings))) else {
            Issue.record("Settings were dropped")
            return
        }
        #expect(decoded[.leaseSeconds] == 12 && decoded.shownNotice == "Hi")
        #expect(try phone.receive(payload(mac.seal(Data([8, 1, 2, 3])))) == .ready)
        let long = Data([8]) + Data(count: ReadingWire.maxExtraFieldBytes + 1)
        #expect(throws: (any Error).self) { _ = try phone.receive(payload(mac.seal(long))) }
    }

    @Test func clampsTunables() {
        var settings = PhoneSettings()
        #expect(settings[.leaseSeconds] == 8 && settings[.queuedSamples] == 50 && settings.shownNotice == nil)
        settings[.leaseSeconds] = 1000
        settings[.queuedSamples] = -1
        settings.notice = String(repeating: "a", count: 500)
        #expect(settings[.leaseSeconds] == 30 && settings[.queuedSamples] == 10)
        #expect(settings.shownNotice?.count == PhoneSettings.maxNoticeLength)
    }
}
