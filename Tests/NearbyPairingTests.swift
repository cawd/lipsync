import CryptoKit
import Foundation
import Testing
@testable import LipSyncCore

struct NearbyPairingTests {
    private typealias Failure = NearbyPairing.Failure
    private let identity = MacIdentity(id: Data(repeating: 9, count: 16), name: "Studio Mac")

    private func payload(_ packet: Data) -> Data { Data(packet.dropFirst(ReadingWire.headerSize)) }
    private func mac(fixed: Bool = false, domain: PairingChannel = .release) -> NearbyPairing {
        NearbyPairing(role: .mac, domain: domain, mac: identity,
                      nonce: fixed ? Data(repeating: 1, count: 32) : nil,
                      fixedKey: fixed ? Data(repeating: 2, count: 32) : nil)
    }
    private func phone(fixed: Bool = false, domain: PairingChannel = .release) -> NearbyPairing {
        NearbyPairing(role: .phone, domain: domain,
                      nonce: fixed ? Data(repeating: 3, count: 32) : nil,
                      fixedKey: fixed ? Data(repeating: 4, count: 32) : nil)
    }
    private func flip(_ data: Data, _ index: Int, _ mask: UInt8 = 1) -> Data {
        var copy = Data(data)
        copy[index < 0 ? copy.count + index : index] ^= mask
        return copy
    }
    private let keyStart = "LSPairKey1".utf8.count
    private let openStart = "LSPairOpen1".utf8.count

    /// Runs up to the Mac's key.
    private func revealed(_ m: NearbyPairing, _ p: NearbyPairing) throws -> Data {
        payload(try m.reveal(after: payload(try p.commit(to: payload(try m.greet())))))
    }
    private func compared(fixed: Bool = false) throws -> (NearbyPairing, NearbyPairing) {
        let m = mac(fixed: fixed), p = phone(fixed: fixed)
        try m.accept(opening: payload(try p.open(after: revealed(m, p))))
        return (m, p)
    }

    @Test(arguments: [true, false]) func bothOrdersPairAndNegotiate(macFirst: Bool) throws {
        let (m, p) = try compared()
        let code = try #require(m.code)
        #expect(code.count == 6 && code.allSatisfy(\.isNumber) && code == p.code)
        #expect(p.mac == identity)
        let (first, second) = macFirst ? (m, p) : (p, m)
        try second.acceptApproval(payload(try first.approve()))
        #expect(!m.isComplete && !p.isComplete)
        try first.acceptApproval(payload(try second.approve()))
        #expect(m.isComplete && p.isComplete)
        _ = try p.channel.receive(payload(try m.channel.negotiate()))
        _ = try m.channel.receive(payload(try p.channel.negotiate()))
        #expect(m.channel.agreement != nil && p.channel.agreement != nil)
        #expect(m.channel.approvedCredential != nil && m.channel.approvedCredential == p.channel.approvedCredential)
    }

    @Test func commitmentHidesTheKeyAndBindsIt() throws {
        let m = mac(fixed: true), p = phone(fixed: true)
        let commitment = payload(try p.commit(to: payload(try m.greet())))
        let opening = payload(try p.open(after: payload(try m.reveal(after: commitment))))
        let key = opening.subdata(in: openStart + 3..<openStart + 35)
        #expect(commitment.range(of: key) == nil)
        // Swapping the key or the nonce after seeing the Mac's key fails.
        for index in [openStart + 5, openStart + 40, -1] {
            let m = mac(fixed: true), p = phone(fixed: true)
            let opening = payload(try p.open(after: revealed(m, p)))
            #expect(throws: Failure.commitment) { try m.accept(opening: flip(opening, index)) }
            #expect(throws: Failure.unexpected) { try m.accept(opening: opening) }
        }
    }

    @Test func tamperingWithTheMacKeyChangesTheCode() throws {
        // Fixed inputs make the outcome deterministic.
        for index in [keyStart + 10, keyStart + 40, -1] {
            let m = mac(fixed: true), p = phone(fixed: true)
            let key = try revealed(m, p)
            try m.accept(opening: payload(try p.open(after: flip(key, index))))
            #expect(m.code != p.code)
            let approval = payload(try m.approve())
            #expect(throws: Failure.proof) { try p.acceptApproval(approval) }
        }
    }

    @Test func forgedAndReplayedApprovalsFail() throws {
        let (m, p) = try compared()
        let approval = payload(try m.approve())
        #expect(throws: Failure.proof) { try p.acceptApproval(flip(approval, -1)) }
        let (m2, p2) = try compared()
        #expect(throws: Failure.proof) { try p2.acceptApproval(approval) }
        let (_, p3) = try compared()
        let consent = payload(try p3.approve())
        #expect(throws: Failure.proof) { try m2.acceptApproval(consent) }
        // Reflecting the Mac's own proof back.
        let (m4, _) = try compared()
        let own = payload(try m4.approve()).suffix(32)
        #expect(throws: Failure.proof) { try m4.acceptApproval(Data("LSPairAllow1".utf8) + own + [0]) }
        // A valid proof with damaged consent.
        let (m5, p5) = try compared()
        let good = payload(try p5.approve())
        #expect(throws: (any Error).self) { try m5.acceptApproval(flip(good, -1)) }
        #expect(!m5.isComplete)
    }

    @Test func stepsRunOnceAndInOrder() throws {
        #expect(throws: Failure.unexpected) { try mac().approve() }
        #expect(throws: Failure.unexpected) { try phone().greet() }
        #expect(throws: Failure.unexpected) { try mac().reveal(after: Data()) }
        let (m, p) = try compared()
        let approval = payload(try m.approve())
        try p.acceptApproval(approval)
        #expect(throws: Failure.unexpected) { try p.acceptApproval(approval) }
        #expect(throws: Failure.unexpected) { try m.approve() }
        let m2 = mac(), p2 = phone()
        let key = try revealed(m2, p2)
        // The ID must match the greeting.
        #expect(throws: Failure.malformed) { try p2.open(after: flip(key, keyStart + 70)) }
        let m3 = mac(), p3 = phone()
        let long = try revealed(m3, p3) + Data(repeating: 65, count: 80)
        #expect(throws: Failure.malformed) { try p3.open(after: long) }
    }

    @Test func olderExchangesAreRefused() throws {
        let legacyHello = payload(ReadingChannel(role: .mac, offer: .current).hello())
        #expect(NearbyPairing.greeter(legacyHello) == nil)
        #expect(throws: Failure.unexpected) { try phone().commit(to: legacyHello) }

        let m = mac()
        _ = try m.greet()
        #expect(throws: Failure.unexpected) { try m.reveal(after: ReadingWire.pairingRequestPayload) }
        let m2 = mac()
        _ = try m2.greet()
        let resume = payload(try ReadingChannel(role: .phone).resumeOffer(enrolling: true))
        #expect(throws: Failure.unexpected) { try m2.reveal(after: resume) }

        let p = phone()
        _ = try p.commit(to: payload(try mac().greet()))
        #expect(throws: Failure.unexpected) { try p.open(after: legacyHello) }

        let (_, p2) = try compared()
        let bare = payload(try ReadingChannel(role: .mac, offer: .current).hello())
        #expect(throws: Failure.unexpected) { try p2.acceptApproval(bare) }
    }

    @Test func strippingNegotiationIsRefused() throws {
        let m = mac(), p = phone()
        let key = try revealed(m, p)
        #expect(throws: Failure.downgrade) { try p.open(after: flip(key, keyStart + 34, 0x80)) }

        // An iPhone that commits to a key without the negotiation bit.
        let hello = payload(ReadingChannel(role: .phone).hello()), nonce = Data(repeating: 5, count: 32)
        let commitment = Data(SHA256.hash(data: Data("LipSync nearby pairing v1 release\0commit".utf8) + hello + nonce))
        let m2 = mac()
        _ = try m2.greet()
        _ = try m2.reveal(after: Data("LSPairCommit1".utf8) + commitment)
        #expect(throws: Failure.downgrade) { try m2.accept(opening: Data("LSPairOpen1".utf8) + hello + nonce) }
    }

    @Test func channelsDoNotMix() throws {
        #expect(PairingChannel.resolve(stamped: "lab", bundleID: "a.b") == .lab)
        #expect(PairingChannel.resolve(stamped: "release", bundleID: "a.b") == .release)
        #expect(PairingChannel.resolve(stamped: nil, bundleID: "a.b.lab") == .lab)
        #expect(PairingChannel.resolve(stamped: nil, bundleID: "a.b") == .release)
        #expect(PairingChannel.release.serviceType == "_lipsync._tcp")
        #expect(PairingChannel.lab.serviceType != PairingChannel.release.serviceType)
        let m = mac(domain: .lab), p = phone(domain: .release)
        let opening = payload(try p.open(after: revealed(m, p)))
        #expect(throws: Failure.commitment) { try m.accept(opening: opening) }
    }

    @Test func endingsAreAuthenticatedOnceKeysExist() throws {
        let (m, p) = try compared()
        let end = payload(p.end(.cancelled))
        #expect(m.endReason(end) == .cancelled)
        #expect(p.endReason(end) == nil)
        #expect(m.endReason(flip(end, "LSPairEnd1".utf8.count, 3)) == nil)
        #expect(m.endReason(payload(NearbyPairing.end(.cancelled))) == nil)
        #expect(mac().endReason(payload(NearbyPairing.end(.busy))) == .busy)
        #expect(mac().endReason(Data("LSPairEnd1".utf8)) == nil)
    }

    @Test func attemptsAreLimited() throws {
        let suite = "LipSync.test.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let limiter = PairingLimiter(limit: 3, window: 600, defaults: defaults)
        for i in 0..<3 { #expect(limiter.record(now: start + Double(i))) }
        #expect(!limiter.record(now: start + 10))
        #expect(limiter.wait(now: start + 100) == 500)
        // Relaunching doesn't reset the count.
        let relaunched = PairingLimiter(limit: 3, window: 600, defaults: defaults)
        #expect(relaunched.wait(now: start + 100) == 500)
        #expect(relaunched.wait(now: start + 600) == nil)
        relaunched.reset()
        #expect(PairingLimiter(limit: 3, window: 600, defaults: defaults).wait(now: start) == nil)
        #expect(PairingLimiter.message(wait: 61).contains("2 minutes"))
    }

    @Test func namesAreCleaned() {
        #expect(MacIdentity.clean("  Jason’s\n MacBook\u{202E}  ") == "Jason’s MacBook")
        #expect(MacIdentity.clean("\u{200B}\u{7}") == "Mac")
        #expect(MacIdentity.clean(String(repeating: "é", count: 100)).utf8.count <= MacIdentity.maxNameBytes)
    }

    @Test func installLinks() {
        #expect(InstallLink("https://apps.apple.com/us/app/lipsync/id123")?.store == .appStore)
        #expect(InstallLink("https://testflight.apple.com/join/AbC123")?.store == .testFlight)
        for bad in [nil, "", "http://apps.apple.com/app/id1", "https://example.com/id1", "https://apps.apple.com/",
                    "https://apps.apple.com.evil.io/id1", "https://u@apps.apple.com/id1",
                    "https://testflight.apple.com/other/x"] {
            #expect(InstallLink(bad) == nil)
        }
    }
}
