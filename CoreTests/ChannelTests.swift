import Foundation
import Testing
@testable import LipSyncPhoneCore

struct ChannelTests {
    @Test func inboxHoldsUntilListened() {
        var inbox = ChannelInbox<Int>()
        for n in 0..<70 { #expect(now(inbox.receive(n, bytes: 10)) == nil) }
        inbox.listening = true
        #expect(now(inbox.receive(70, bytes: 10)) == 70)
        #expect(now(inbox.drain()) == Array(6..<70))
        #expect(now(inbox.drain()).isEmpty)
    }

    @Test func inboxBoundsBytes() {
        var inbox = ChannelInbox<Int>()
        for n in 0..<20 { _ = inbox.receive(n, bytes: 256 * 1024) }
        #expect(inbox.count == 8)
        inbox.clear()
        #expect(inbox.count == 0)
    }

    @Test func featuresPersist() {
        let suite = "LipSync.test.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ChannelFeatures(defaults: defaults)
        #expect(store.load().isEmpty)
        #expect(store.save(["js.a", "js.b-1.x", "js.a"]) == ["js.a", "js.b-1.x"])
        #expect(store.save(["js.c", "continuous"]) == nil)
        #expect(store.save(["js."]) == nil && store.save(["js.A"]) == nil && store.save(["js.a\n"]) == nil)
        #expect(store.save((0..<33).map { "js.\($0)" }) == nil)
        #expect(ChannelFeatures(defaults: defaults).load() == ["js.a", "js.b-1.x"])
        defaults.set(["js.ok", "future:thing"], forKey: ChannelFeatures.key)
        #expect(store.load() == ["js.ok"])
        #expect(store.save([]) == [] && store.load().isEmpty)
    }

    @Test func rawMessagesAreChecked() {
        #expect(ChannelRaw.decode(tag: 201, base64: "AQI=")?.body == Data([1, 2]))
        #expect(ChannelRaw.decode(tag: 255, base64: "")?.tag == 255)
        for tag in [200, 256, 201.5, -1, .nan, .infinity] { #expect(ChannelRaw.decode(tag: tag, base64: "") == nil) }
        #expect(ChannelRaw.decode(tag: 201, base64: "!!") == nil)
        #expect(ChannelRaw.decode(tag: 201, base64: Data(count: 8192).base64EncodedString()) != nil)
        #expect(ChannelRaw.decode(tag: 201, base64: Data(count: 8193).base64EncodedString()) == nil)
    }

    @Test func sendGateIsBounded() {
        var gate = ChannelSendGate()
        for _ in 0..<ChannelSendGate.maxCalls { #expect(now(gate.enter(10))) }
        #expect(!now(gate.enter(10)))
        gate.leave(10)
        #expect(now(gate.enter(10)))
        var heavy = ChannelSendGate()
        for _ in 0..<4 { #expect(now(heavy.enter(256 * 1024))) }
        #expect(!now(heavy.enter(1)))
        #expect(!ChannelRaw.plausible(tag: 201, base64: String(repeating: "A", count: 20_000)))
    }

    @Test func latestValueWins() {
        var latest = ChannelLatest<Int>()
        #expect(now(latest.put(1)))
        #expect(!now(latest.put(2)))
        #expect(now(latest.take()) == 2)
        #expect(now(latest.put(3)))
        latest.reset()
        #expect(now(latest.take()) == nil)
    }

    @Test func motionOptions() throws {
        let plain = try #require(ChannelMotionOptions())
        #expect(plain.rate == 15 && !plain.needsFasterFrames && plain.select(["jawOpen": 1]) == nil)
        #expect(ChannelMotionOptions(rate: 100)?.rate == 30 && ChannelMotionOptions(rate: 0)?.rate == 1)
        #expect(ChannelMotionOptions(rate: .nan) == nil)
        let shapes: [String: Float] = ["jawOpen": 0.5, "eyeBlink_L": 1, "bad": .nan]
        #expect(ChannelMotionOptions(signals: .all)?.select(shapes) == ["jawOpen": 0.5, "eyeBlinkLeft": 1])
        #expect(ChannelMotionOptions(signals: .named(["eyeBlinkLeft", "none"]))?.select(shapes) == ["eyeBlinkLeft": 1])
        #expect(ChannelSignals.standard.count == 52 && Set(ChannelSignals.standard).count == 52)
    }

    @Test func pacerKeepsTheRate() {
        func count(source: Double, rate: Double) -> Int {
            var pacer = ChannelMotionPacer(rate: rate)
            return (0..<Int(source * 10)).filter { pacer.admits(Double($0) / source, tracked: true) }.count
        }
        #expect(abs(count(source: 15, rate: 15) - 150) <= 1)
        #expect(abs(count(source: 14.5, rate: 15) - 145) <= 1)
        #expect(abs(count(source: 15, rate: 5) - 50) <= 1)
        #expect(abs(count(source: 60, rate: 30) - 300) <= 1)
        var pacer = ChannelMotionPacer(rate: 1)
        #expect(now(pacer.admits(0, tracked: true)))
        #expect(!now(pacer.admits(0.1, tracked: true)))
        #expect(now(pacer.admits(0.2, tracked: false)))
    }

    @Test func swarmLook() {
        let plain = ChannelSwarmLook()
        #expect(plain.gain == 1 && plain.speed == 1 && plain.hue == 0 && plain.intensity == 1 && plain.fps == 30)
        let wild = ChannelSwarmLook(gain: 99, speed: -1, hue: 450, intensity: .nan, fps: 500)
        #expect(wild.gain == 3 && wild.speed == 0 && wild.hue == 90 && wild.intensity == 1 && wild.fps == 60)
        let drive = ChannelSwarmLook.drive(activity: 2, opening: nil, lateral: -5)
        #expect(drive.activity == 1 && drive.opening == 0 && drive.lateral == -1)
        #expect(ChannelThermal.name(.serious) == "serious")
    }
}

/// Evaluates a mutating call before `#expect` inspects it.
private func now<T>(_ value: T) -> T { value }

@Test func motionReachesScriptOnlyWhileReading() {
    var gate = ChannelMotionGate()
    let seen = [false, true, true, false, false, true].map { gate.decide(reading: $0) }
    #expect(seen == [.skip, .share, .share, .clear, .skip, .share])
}
