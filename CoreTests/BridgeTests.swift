import Foundation
import Testing
@testable import LipSyncPhoneCore

struct BridgeGateTests {
    @Test func refusesWithoutTouch() {
        var gate = BridgeGate()
        #expect(!gate.recent(at: 10))
        do { let v = gate.authorizeStart(hold: false, at: 10); #expect(v == false) }
        do { let v = gate.authorizeStart(hold: true, at: 10); #expect(v == false) }
    }

    @Test func oneTouchStartsOneReading() {
        var gate = BridgeGate()
        gate.began(1, at: 10)
        do { let v = gate.authorizeStart(hold: true, at: 10.1); #expect(v == true) }
        do { let v = gate.authorizeStart(hold: true, at: 10.2); #expect(v == false) }
        gate.ended(1, at: 10.3)
        do { let v = gate.authorizeStart(hold: false, at: 10.4); #expect(v == false) }
        #expect(gate.recent(at: 10.4))
    }

    @Test func holdNeedsFingerDown() {
        var gate = BridgeGate()
        gate.began(1, at: 10)
        gate.ended(1, at: 10.1)
        do { let v = gate.authorizeStart(hold: true, at: 10.5); #expect(v == false) }
        do { let v = gate.authorizeStart(hold: false, at: 10.5); #expect(v == true) }
    }

    @Test func touchExpires() {
        var gate = BridgeGate()
        gate.began(1, at: 10)
        gate.ended(1, at: 10)
        #expect(gate.recent(at: 10.9))
        #expect(!gate.recent(at: 11.1))
        do { let v = gate.authorizeStart(hold: false, at: 11.1); #expect(v == false) }
    }

    @Test func assistiveAndReset() {
        var gate = BridgeGate()
        #expect(gate.recent(at: 0, assistive: true))
        do { let v = gate.authorizeStart(hold: false, at: 0, assistive: true); #expect(v == true) }
        do { let v = gate.authorizeStart(hold: true, at: 0, assistive: true); #expect(v == false) }
        gate.began(1, at: 0)
        gate.reset()
        #expect(!gate.recent(at: 0))
    }
}

struct BridgeEgressTests {
    let egress = BridgeEgress(updateFeed: URL(string: "https://github.com/cawd/lipsync-releases/releases/download/ota-release/manifest-1.multipart"))
    func ok(_ s: String, _ m: String = "GET") -> Bool { egress.allows(URL(string: s), method: m) }

    @Test func allowlist() {
        #expect(ok("https://cawd.dev/x"))
        #expect(ok("https://WWW.cawd.dev/x", "POST"))
        #expect(ok("file:///tmp/a"))
        #expect(!ok("http://cawd.dev/x"))
        #expect(!ok("https://cawd.dev.evil.com/"))
        #expect(!ok("https://evil.com/?cawd.dev"))
        #expect(!ok("https://cawd.dev@evil.com/"))
        #expect(!ok("https://cawd.dev:8443/"))
        #expect(!ok("ftp://cawd.dev/"))
        #expect(egress.allowsWebSocket(URL(string: "wss://cawd.dev/s")))
        #expect(!egress.allowsWebSocket(URL(string: "wss://evil.com/s")))
    }

    @Test func links() {
        #expect(BridgeEgress.isLink(URL(string: "https://example.com")!))
        #expect(!BridgeEgress.isLink(URL(string: "tel:123")!))
        #expect(!BridgeEgress.isLink(URL(string: "http://example.com")!))
    }

    @Test func updatesOnly() {
        let base = "https://github.com/cawd/lipsync-releases/releases/download/ota-release/"
        #expect(ok(base + "a.hbc"))
        #expect(!ok(base + "a.hbc", "POST"))
        #expect(!ok(base + "a.hbc?leak=1"))
        #expect(!ok("https://github.com/evil/repo/releases/download/ota-release/a"))
        #expect(!ok(base + "../../../../../evil/x"))
        #expect(ok("https://release-assets.githubusercontent.com/github-production-release-asset/1/2?sig=x"))
        #expect(!BridgeEgress().allows(URL(string: base + "a")))
    }
}

struct BridgeSnapshotTests {
    @Test func encodesNulls() {
        let object = BridgeJSON.object(BridgeSnapshot())
        #expect(object["session"] is NSNull)
        let link = object["link"] as? [String: Any]
        #expect(link?["failure"] is NSNull)
        #expect((object["capture"] as? [String: Any])?["state"] as? String == "idle")
    }

    @Test func tracksReadings() {
        var t = BridgeReadingTracker()
        #expect(t.update(link: .ready, input: .idle, continuousByDefault: true, now: 0).canStart)
        var r = t.update(link: .starting, input: .holding, continuousByDefault: true, now: 5)
        #expect(r.id == 1 && r.origin == "phone" && r.mode == "hold" && r.startedAt == 5)
        r = t.update(link: .active, input: .locked, continuousByDefault: true, now: 6)
        #expect(r.id == 1 && r.mode == "handsFree")
        r = t.update(link: .finishing, input: .disabled, continuousByDefault: true, now: 7)
        #expect(r.phase == "finishing" && r.mode == nil)
        r = t.update(link: .ready, input: .idle, continuousByDefault: true, now: 8)
        #expect(r.id == nil && t.latestID == 1)
        t.began(phoneStarted: false, continuous: false)
        r = t.update(link: .active, input: .locked, continuousByDefault: true, now: 9)
        #expect(r.id == 2 && r.origin == "mac" && !r.continuous)
    }

    @Test func policy() {
        let defaults = UserDefaults(suiteName: "bridge-test-\(UUID())")!
        #expect(BridgePolicy(defaults: defaults) == BridgePolicy())
        let p = BridgePolicy(autoDiscover: false, autoReconnect: true)
        p.save(to: defaults)
        #expect(BridgePolicy(defaults: defaults) == p)
        #expect(!p.allowsAutomatic(remembersMac: false, inProgress: false))
        #expect(p.allowsAutomatic(remembersMac: false, inProgress: true))
        #expect(p.allowsAutomatic(remembersMac: true, inProgress: false))
    }
}
