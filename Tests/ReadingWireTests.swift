import Foundation
import simd
import Testing
@testable import LipSyncCore

struct ReadingWireTests {
    private func payload(_ packet: Data) throws -> Data {
        let size = try ReadingWire.payloadSize(packet.prefix(ReadingWire.headerSize))
        #expect(packet.count == ReadingWire.headerSize + size)
        return packet.suffix(size)
    }

    @Test func framesAndRejectsInvalidHeaders() throws {
        let packet = try ReadingWire.header(forPayloadSize: 35) + Data(repeating: 0, count: 35)
        #expect(ReadingWire.isReading(packet.prefix(8)))
        #expect(try ReadingWire.payloadSize(packet.prefix(8)) == 35)
        #expect(!ReadingWire.isReading(Data("LSF1".utf8) + [35, 0, 0, 0]))
        for bad in [Data(), Data("LSF1".utf8) + [35, 0, 0, 0],
                    Data("LSR1".utf8) + [0, 0, 0, 0],
                    Data("LSR1".utf8) + [255, 255, 255, 255]] {
            #expect(throws: (any Error).self) { try ReadingWire.payloadSize(bad) }
        }
    }

    @Test func continuousReadingsNeedAnOfferAndAcceptance() throws {
        let mac = ReadingChannel(role: .mac)
        let phone = ReadingChannel(role: .phone)
        _ = try phone.receive(payload(mac.hello()))
        _ = try mac.receive(payload(phone.hello()))
        try mac.confirmPairing()
        try phone.confirmPairing()
        _ = try mac.receive(payload(phone.packet(.allowCaptions)))

        // A plain ID from an older Mac cannot be accepted.
        _ = try phone.receive(payload(mac.packet(.begin(7, studyMode: false))))
        #expect(throws: (any Error).self) { _ = try phone.packet(.acceptContinuous(7)) }
        #expect(throws: (any Error).self) { _ = try phone.packet(.lock(7)) }
        _ = try mac.receive(payload(phone.packet(.end(7))))
        #expect(throws: (any Error).self) { _ = try mac.packet(.caption(holdID: 7, text: "a", final: false)) }

        let id = ReadingWire.continuousHoldID()
        #expect(ReadingWire.offersContinuous(id) && !ReadingWire.offersContinuous(7))
        _ = try phone.receive(payload(mac.packet(.begin(id, studyMode: false))))
        #expect(!mac.isContinuous(id))
        #expect(throws: (any Error).self) { _ = try phone.packet(.lock(id)) }
        #expect(try mac.receive(payload(phone.packet(.acceptContinuous(id)))) == .acceptContinuous(id))
        #expect(mac.isContinuous(id) && phone.isContinuous(id))
        #expect(throws: (any Error).self) { _ = try phone.packet(.acceptContinuous(id)) }
        #expect(try mac.receive(payload(phone.packet(.lock(id)))) == .lock(id))
        _ = try mac.receive(payload(phone.packet(.end(id))))
        let progress = ReadingMessage.caption(holdID: id, text: "a", final: false)
        #expect(try phone.receive(payload(mac.packet(progress))) == progress)

        // Acceptance cannot arrive after sampling began.
        let next = ReadingWire.continuousHoldID()
        _ = try phone.receive(payload(mac.packet(.begin(next, studyMode: false))))
        #expect(!mac.isContinuous(id) && !mac.isContinuous(next))
        _ = try mac.receive(payload(phone.packet(.sample(holdID: next, sequence: 0, timestamp: 1,
            fitGeneration: 1, cropPair: Data(count: ReadingWire.cropBytes)))))
        #expect(throws: (any Error).self) { _ = try phone.packet(.acceptContinuous(next)) }
    }

    @Test func pairingRequestsCannotConfirmOrStartReading() throws {
        let mac = ReadingChannel(role: .mac)
        let phone = ReadingChannel(role: .phone)
        let request = try payload(ReadingWire.pairingRequest())
        let unavailable = try payload(ReadingWire.pairingUnavailable())
        #expect(request == ReadingWire.pairingRequestPayload)
        #expect(unavailable == ReadingWire.pairingUnavailablePayload)
        #expect(throws: (any Error).self) { _ = try mac.receive(request) }
        #expect(throws: (any Error).self) { _ = try phone.receive(unavailable) }
        #expect(throws: (any Error).self) { try phone.confirmPairing() }
        #expect(throws: (any Error).self) { _ = try phone.packet(.requestStart) }
    }

    @Test func scanCredentialIsSinglePurposeAndReplacedByAPairing() throws {
        let key = try #require(SetupKey.decode(String(repeating: "ab", count: 32)))
        #expect(SetupKey.decode(String(repeating: "ab", count: 31)) == nil)
        #expect(SetupKey.decode(String(repeating: "zz", count: 32)) == nil)
        let phone = ReadingChannel(role: .phone)
        let mac = ReadingChannel(role: .mac)
        let offer = try payload(phone.resumeOffer(enrolling: true))
        let reply = try payload(mac.resumeReply(to: offer, using: key, enrolling: true))
        let approval = try payload(phone.resumeApproval(for: reply, using: key))
        #expect(mac.approvedCredential == nil)
        try mac.acceptResume(approval, using: key)
        #expect(try phone.receive(payload(mac.packet(.ready))) == .ready)
        let stored = try #require(mac.approvedCredential)
        #expect(phone.approvedCredential == stored && stored != key)

        let wrongMode = ReadingChannel(role: .phone)
        let otherMac = ReadingChannel(role: .mac)
        let otherOffer = try payload(wrongMode.resumeOffer(enrolling: true))
        let otherReply = try payload(otherMac.resumeReply(to: otherOffer, using: key))
        #expect(throws: (any Error).self) { _ = try wrongMode.resumeApproval(for: otherReply, using: key) }
        #expect(wrongMode.approvedCredential == nil)
    }

    @Test func savedPairingSurvivesFreshSessionsWithoutResumingAHold() throws {
        let firstMac = ReadingChannel(role: .mac)
        let firstPhone = ReadingChannel(role: .phone)
        _ = try firstPhone.receive(payload(firstMac.hello()))
        _ = try firstMac.receive(payload(firstPhone.hello()))
        try firstMac.confirmPairing()
        #expect(firstMac.approvedCredential == nil)
        #expect(firstPhone.approvedCredential == nil)
        try firstPhone.confirmPairing()
        _ = try firstMac.receive(payload(firstPhone.packet(.allowCaptions)))
        let saved = try #require(firstMac.approvedCredential)
        #expect(firstPhone.approvedCredential == saved)
        _ = try firstPhone.receive(payload(firstMac.packet(.begin(5, studyMode: false))))

        for _ in 0..<2 {
            let mac = ReadingChannel(role: .mac)
            let phone = ReadingChannel(role: .phone)
            let offer = try payload(phone.resumeOffer())
            let reply = try payload(mac.resumeReply(to: offer, using: saved))
            #expect(throws: (any Error).self) { _ = try mac.packet(.ready) }
            let approval = try payload(phone.resumeApproval(for: reply, using: saved))
            try mac.acceptResume(approval, using: saved)
            #expect(mac.captions && phone.captions)
            #expect(mac.approvedCredential == nil && phone.approvedCredential == nil)
            #expect(try phone.receive(payload(mac.packet(.ready))) == .ready)
            let presence = ReadingMessage.tracking(timestamp: 1, generation: 0, activity: 0, opening: 0, lateral: 0)
            #expect(try mac.receive(payload(phone.packet(presence))) == presence)
            #expect(try mac.receive(payload(phone.packet(.requestStart))) == .requestStart)
        }
    }

    private func livePeers() throws -> (ReadingChannel, ReadingChannel) {
        let mac = ReadingChannel(role: .mac)
        let phone = ReadingChannel(role: .phone)
        _ = try phone.receive(payload(mac.hello()))
        _ = try mac.receive(payload(phone.hello()))
        try mac.confirmPairing()
        try phone.confirmPairing()
        return (mac, phone)
    }

    @Test func motionRequiresPermissionAndSharesTheReadingSequence() throws {
        let (mac, phone) = try livePeers()
        let tracked = ReadingMessage.tracking(timestamp: 35.125, generation: .max,
                                               activity: 1, opening: 0.625, lateral: -1)
        let absent = ReadingMessage.tracking(timestamp: 35.25, generation: nil,
                                              activity: 0, opening: 0, lateral: 0)
        #expect(throws: (any Error).self) { _ = try phone.packet(tracked) }
        #expect(throws: (any Error).self) { _ = try mac.packet(.preview(true)) }
        _ = try mac.receive(payload(phone.packet(.allowCaptions)))
        #expect(throws: (any Error).self) { _ = try mac.packet(tracked) }
        #expect(throws: (any Error).self) { _ = try phone.packet(.preview(true)) }
        _ = try phone.receive(payload(mac.packet(.begin(123, studyMode: false))))
        let first = try phone.packet(tracked)
        #expect(first.count < 64)
        #expect(try mac.receive(payload(first)) == tracked)
        let sample = ReadingMessage.sample(holdID: 123, sequence: 0, timestamp: 35.125,
                                           fitGeneration: .max, cropPair: Data(count: ReadingWire.cropBytes))
        #expect(try mac.receive(payload(phone.packet(sample))) == sample)
        let lost = try phone.packet(absent)
        #expect(lost.count < first.count)
        #expect(try mac.receive(payload(lost)) == absent)
        #expect(try mac.receive(payload(phone.packet(.reject(123)))) == .reject(123))
    }

    @Test func rejectsInvalidMotionBeforeTransmission() throws {
        let (mac, phone) = try livePeers()
        _ = try mac.receive(payload(phone.packet(.allowCaptions)))
        let invalid: [ReadingMessage] = [
            .tracking(timestamp: .nan, generation: 0, activity: 0, opening: 0, lateral: 0),
            .tracking(timestamp: -1, generation: 0, activity: 0, opening: 0, lateral: 0),
            .tracking(timestamp: 1, generation: nil, activity: 1, opening: 0, lateral: 0),
            .tracking(timestamp: 1, generation: 0, activity: .infinity, opening: 0, lateral: 0),
            .tracking(timestamp: 1, generation: 0, activity: 0, opening: .nan, lateral: 0),
            .tracking(timestamp: 1, generation: 0, activity: 0, opening: 0, lateral: -1.01),
            .tracking(timestamp: 1, generation: 0, activity: 0, opening: 1.01, lateral: 0)
        ]
        for message in invalid {
            #expect(throws: (any Error).self) { _ = try phone.packet(message) }
        }
        #expect(try mac.receive(payload(phone.packet(.requestStart))) == .requestStart)
    }

    @Test func previewStartsOptedOutAndAllowsAnInFlightFrameOnClose() throws {
        let (mac, phone) = try livePeers()
        _ = try mac.receive(payload(phone.packet(.allowCaptions)))
        let face = FaceFrame(timestamp: 1.25, isTracked: true, pose: matrix_identity_float4x4,
                             shapes: ["jawOpen": 0.3, "fitGeneration": 0.1],
                             vertices: (0..<1220).map { SIMD3<Float>(Float($0) / 10000, 0.02, -0.03) },
                             indices: (0..<6912).map { UInt16($0 % 1220) })
        let frame = FaceWire.encode(face, includeTopology: true)
        #expect(throws: (any Error).self) { _ = try phone.packet(.mesh(frame)) }
        #expect(try phone.receive(payload(mac.packet(.preview(true)))) == .preview(true))
        #expect(throws: (any Error).self) { _ = try phone.packet(.mesh(Data())) }
        #expect(throws: (any Error).self) { _ = try phone.packet(.mesh(Data(count: 65536))) }
        #expect(throws: (any Error).self) { _ = try mac.packet(.mesh(frame)) }
        let inFlight = try phone.packet(.mesh(frame))
        #expect(ReadingWire.isReading(inFlight.prefix(ReadingWire.headerSize)))
        #expect(inFlight.range(of: frame) == nil)
        #expect(try phone.receive(payload(mac.packet(.preview(false)))) == .preview(false))
        #expect(throws: (any Error).self) { _ = try phone.packet(.mesh(frame)) }
        #expect(try mac.receive(payload(inFlight)) == .mesh(frame))
        #expect(try phone.receive(payload(mac.packet(.preview(true)))) == .preview(true))
        #expect(try mac.receive(payload(phone.packet(.mesh(frame)))) == .mesh(frame))
    }

    @Test func reconnectRequiresMatchingStoredPairAndCurrentConnection() throws {
        let saved = Data(repeating: 13, count: 32)
        let other = Data(repeating: 9, count: 32)
        let mac = ReadingChannel(role: .mac)
        let phone = ReadingChannel(role: .phone)
        let offer = try payload(phone.resumeOffer())
        let reply = try payload(mac.resumeReply(to: offer, using: saved))
        let approval = try payload(phone.resumeApproval(for: reply, using: saved))
        #expect(throws: (any Error).self) { try mac.acceptResume(approval, using: other) }

        let nextMac = ReadingChannel(role: .mac)
        let nextPhone = ReadingChannel(role: .phone)
        let nextOffer = try payload(nextPhone.resumeOffer())
        _ = try nextMac.resumeReply(to: nextOffer, using: saved)
        #expect(throws: (any Error).self) { _ = try nextPhone.resumeApproval(for: reply, using: saved) }
        #expect(throws: (any Error).self) { try nextMac.acceptResume(approval, using: saved) }
        #expect(throws: (any Error).self) { _ = try nextMac.packet(.ready) }
    }

    @Test func eitherDeviceCanStartAndStopTheSameHold() throws {
        let mac = ReadingChannel(role: .mac)
        let phone = ReadingChannel(role: .phone)
        _ = try phone.receive(payload(mac.hello()))
        _ = try mac.receive(payload(phone.hello()))
        try mac.confirmPairing()
        #expect(throws: (any Error).self) { _ = try phone.packet(.requestStart) }
        try phone.confirmPairing()
        _ = try mac.receive(payload(phone.packet(.allow)))
        #expect(throws: (any Error).self) { _ = try mac.packet(.requestStart) }
        #expect(throws: (any Error).self) { _ = try phone.packet(.ready) }

        // A phone tap and a desktop press may cross on the wire.
        let start = try payload(phone.packet(.requestStart))
        let begin = try payload(mac.packet(.begin(42, studyMode: false)))
        #expect(try mac.receive(start) == .requestStart)
        #expect(try phone.receive(begin) == .begin(42, studyMode: false))
        #expect(throws: (any Error).self) { _ = try phone.packet(.requestStart) }
        #expect(throws: (any Error).self) { _ = try mac.packet(.ready) }
        #expect(throws: (any Error).self) { _ = try mac.packet(.renew(42)) }
        #expect(throws: (any Error).self) {
            _ = try mac.packet(.caption(holdID: 42, text: "No opt-in", final: false))
        }

        // Stop locally first. A late stop from the Mac remains harmless.
        let stop = try payload(mac.packet(.stop(42)))
        #expect(try mac.receive(payload(phone.packet(.end(42)))) == .end(42))
        #expect(try phone.receive(stop) == .stop(42))
        #expect(try phone.receive(payload(mac.packet(.ready))) == .ready)
        #expect(try mac.receive(payload(phone.packet(.requestStart))) == .requestStart)
        #expect(try phone.receive(payload(mac.packet(.ready))) == .ready)
    }

    @Test func captionsAreOptInAndBoundToOneHold() throws {
        let mac = ReadingChannel(role: .mac)
        let phone = ReadingChannel(role: .phone)
        _ = try phone.receive(payload(mac.hello()))
        _ = try mac.receive(payload(phone.hello()))
        try mac.confirmPairing()
        try phone.confirmPairing()
        #expect(throws: (any Error).self) { _ = try mac.packet(.allowCaptions) }
        #expect(try mac.receive(payload(phone.packet(.allowCaptions))) == .allowCaptions)
        #expect(phone.captions && mac.captions)
        let draft = ReadingMessage.caption(holdID: 3, text: "déjà vu… 👋", final: false)
        let final = ReadingMessage.caption(holdID: 3, text: "Déjà vu.", final: true)
        #expect(throws: (any Error).self) { _ = try mac.packet(draft) }
        _ = try phone.receive(payload(mac.packet(.begin(3, studyMode: false))))
        #expect(throws: (any Error).self) { _ = try phone.packet(draft) }
        #expect(throws: (any Error).self) { _ = try mac.packet(final) }
        #expect(throws: (any Error).self) { _ = try mac.packet(.renew(4)) }
        #expect(throws: (any Error).self) {
            let oversized = String(repeating: "é", count: ReadingWire.maxCaptionBytes / 2 + 1)
            _ = try mac.packet(.caption(holdID: 3, text: oversized, final: false))
        }
        #expect(try phone.receive(payload(mac.packet(draft))) == draft)
        // Release crosses a late lease renewal and draft. The Mac may still
        // deliver exactly one final before Ready, including an empty result.
        let renew = try payload(mac.packet(.renew(3)))
        let lateDraft = try payload(mac.packet(draft))
        _ = try mac.receive(payload(phone.packet(.end(3))))
        #expect(try phone.receive(renew) == .renew(3))
        #expect(try phone.receive(lateDraft) == draft)
        #expect(throws: (any Error).self) { _ = try mac.packet(draft) }
        #expect(throws: (any Error).self) { _ = try mac.packet(.renew(3)) }
        #expect(try phone.receive(payload(mac.packet(final))) == final)
        #expect(throws: (any Error).self) { _ = try mac.packet(final) }
        _ = try phone.receive(payload(mac.packet(.ready)))
        _ = try phone.receive(payload(mac.packet(.begin(4, studyMode: false))))
        #expect(throws: (any Error).self) { _ = try mac.packet(draft) }
        _ = try mac.receive(payload(phone.packet(.reject(4))))
        #expect(throws: (any Error).self) { _ = try mac.packet(final) }
        let clear = ReadingMessage.caption(holdID: 4, text: "", final: true)
        #expect(try phone.receive(payload(mac.packet(clear))) == clear)
    }

    @Test func agreesOnFingerprintAndEncryptsOrderedCropPairs() throws {
        let mac = ReadingChannel(role: .mac)
        let phone = ReadingChannel(role: .phone)
        let macHello = mac.hello(studyMode: true)
        #expect(try phone.receive(payload(macHello)) == .hello(studyMode: true))
        let phoneHello = phone.hello(studyMode: true)
        #expect(try mac.receive(payload(phoneHello)) == .hello(studyMode: true))
        #expect(mac.fingerprint == phone.fingerprint)
        #expect(mac.fingerprint?.count == 8)

        try mac.confirmPairing()
        try phone.confirmPairing()
        #expect(throws: (any Error).self) { _ = try phone.packet(.allowCaptions) }
        #expect(try mac.receive(payload(phone.packet(.allow))) == .allow)
        #expect(throws: (any Error).self) { _ = try phone.packet(.requestStart) }
        #expect(throws: (any Error).self) { _ = try mac.packet(.ready) }
        #expect(try phone.receive(payload(mac.packet(.begin(44, studyMode: true)))) == .begin(44, studyMode: true))

        let pair = Data((0..<ReadingWire.sampleBytes(study: true)).map { UInt8($0 % 251) })
        let first = ReadingMessage.sample(holdID: 44, sequence: 0, timestamp: 12.5,
                                          fitGeneration: 9, cropPair: pair)
        #expect(try mac.receive(payload(phone.packet(first))) == first)
        #expect(throws: (any Error).self) {
            _ = try phone.packet(.sample(holdID: 44, sequence: 2, timestamp: 12.6,
                                         fitGeneration: 9, cropPair: pair))
        }
        let second = ReadingMessage.sample(holdID: 44, sequence: 1, timestamp: 12.54,
                                           fitGeneration: 9, cropPair: pair)
        #expect(try mac.receive(payload(phone.packet(second))) == second)
        #expect(try phone.receive(payload(mac.packet(.stop(44)))) == .stop(44))
        #expect(try mac.receive(payload(phone.packet(.end(44)))) == .end(44))
        #expect(try phone.receive(payload(mac.packet(.stop(44)))) == .stop(44))
    }

    @Test func rejectsTamperingAndInconsistentStudyMode() throws {
        let mac = ReadingChannel(role: .mac)
        let phone = ReadingChannel(role: .phone)
        _ = try phone.receive(payload(mac.hello(studyMode: true)))
        let phoneHello = phone.hello(studyMode: false)
        #expect(phoneHello.isEmpty)
        #expect(throws: (any Error).self) { try phone.confirmPairing() }

        let mac2 = ReadingChannel(role: .mac)
        let phone2 = ReadingChannel(role: .phone)
        _ = try phone2.receive(payload(mac2.hello()))
        _ = try mac2.receive(payload(phone2.hello()))
        try mac2.confirmPairing(); try phone2.confirmPairing()
        var packet = try phone2.packet(.allow)
        packet[packet.count - 1] ^= 0x80
        #expect(throws: (any Error).self) { _ = try mac2.receive(payload(packet)) }
    }

    @Test func liveSingleAcceptsOnlyOnePair() throws {
        let mac = ReadingChannel(role: .mac)
        let phone = ReadingChannel(role: .phone)
        _ = try phone.receive(payload(mac.hello()))
        _ = try mac.receive(payload(phone.hello()))
        #expect(!phone.dual && !mac.dual)
        try mac.confirmPairing()
        try phone.confirmPairing()
        _ = try mac.receive(payload(phone.packet(.allow)))
        _ = try phone.receive(payload(mac.packet(.begin(1, studyMode: false))))
        #expect(throws: (any Error).self) {
            _ = try phone.packet(.sample(holdID: 1, sequence: 0, timestamp: 1, fitGeneration: 0,
                                         cropPair: Data(count: ReadingWire.sampleBytes(study: true))))
        }
        let sample = ReadingMessage.sample(holdID: 1, sequence: 0, timestamp: 1, fitGeneration: 0,
                                           cropPair: Data(count: ReadingWire.cropBytes))
        #expect(try mac.receive(payload(phone.packet(sample))) == sample)
    }

    @Test func liveDualUsesTwoPairsWithoutStudyAuthorization() throws {
        let mac = ReadingChannel(role: .mac)
        let phone = ReadingChannel(role: .phone)
        let request = try payload(mac.hello(dual: true))
        #expect(request.dropFirst(2).first == 2)
        #expect(try phone.receive(request) == .hello(studyMode: false))
        #expect(phone.dual)
        let reply = try payload(phone.hello(dual: phone.dual))
        #expect(try mac.receive(reply) == .hello(studyMode: false))
        #expect(mac.dual)
        #expect(mac.fingerprint == phone.fingerprint)
        try mac.confirmPairing()
        try phone.confirmPairing()
        #expect(try mac.receive(payload(phone.packet(.allow))) == .allow)
        #expect(throws: (any Error).self) { _ = try mac.packet(.begin(1, studyMode: true)) }
        let begin = ReadingMessage.begin(1, studyMode: false)
        #expect(try phone.receive(payload(mac.packet(begin))) == begin)
        func sample(_ bytes: Int) -> ReadingMessage {
            .sample(holdID: 1, sequence: 0, timestamp: 4, fitGeneration: 1, cropPair: Data(count: bytes))
        }
        #expect(throws: (any Error).self) { _ = try phone.packet(sample(ReadingWire.cropBytes)) }
        let dual = sample(ReadingWire.sampleBytes(study: false, dual: true))
        #expect(try mac.receive(payload(phone.packet(dual))) == dual)
    }

    @Test func rejectsUnnegotiatedModes() throws {
        for study in [false, true] {
            let mac = ReadingChannel(role: .mac)
            _ = mac.hello(dual: true)
            let other = try payload(ReadingChannel(role: .phone).hello(studyMode: study))
            #expect(throws: (any Error).self) { _ = try mac.receive(other) }
            #expect(throws: (any Error).self) { try mac.confirmPairing() }
        }
        var unknown = Data(try payload(ReadingChannel(role: .mac).hello()))
        unknown[2] = 3
        let phone = ReadingChannel(role: .phone)
        #expect(throws: (any Error).self) { _ = try phone.receive(unknown) }
    }
}
