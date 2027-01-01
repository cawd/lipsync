import Foundation

@main
struct GuardCheck {
    static func expect(_ ok: Bool, _ what: String, line: Int = #line) {
        if !ok { print("FAIL line \(line): \(what)"); exit(1) }
    }

    static func restart(_ g: LaunchGuard) -> LaunchGuard {
        let data = try! JSONEncoder().encode(g.record)
        return LaunchGuard(record: try! JSONDecoder().decode(LaunchGuard.Record.self, from: data))
    }

    static func trial(_ id: String = "a") -> LaunchGuard {
        var g = LaunchGuard()
        g.launch(id: id, embedded: false, foreground: true)
        return g
    }

    static func main() {
        var g = trial()
        expect(g.record.trial?.id == "a", "trial recorded")
        expect(g.tick(9.5) == .none, "before deadline")
        expect(g.tick(0.5) == .quarantine("a"), "deadline")
        expect(g.record.quarantined == ["a"] && g.record.trial == nil, "quarantine recorded")
        expect(g.fail() == .none, "fails once")
        g.launch(id: "e", embedded: true, foreground: true)
        expect(g.rolledBackFrom == "a", "reports rollback")
        var next = restart(g)
        next.launch(id: "e", embedded: true, foreground: true)
        expect(next.rolledBackFrom == nil, "reported once")

        g = trial()
        g.markHealthy()
        expect(g.tick(4) == .none && g.record.trial != nil, "still on trial")
        expect(g.tick(1) == .none && g.record.trial == nil, "passed")
        expect(g.tick(60) == .none, "no deadline after passing")
        expect(g.fail() == .quarantine("a"), "late fatal error")

        g = trial()
        g.markHealthy()
        g.enteredBackground()
        expect(g.record.trial == nil, "clean background passes")

        g = trial()
        g.enteredBackground()
        g = restart(g)
        expect(g.recoverFromPreviousProcess() == nil && g.record.trial?.deaths == 0, "background kill is no death")

        g = restart(trial())
        expect(g.recoverFromPreviousProcess() == nil, "one death forgiven")
        g.launch(id: "a", embedded: false, foreground: true)
        g = restart(g)
        expect(g.recoverFromPreviousProcess() == "a", "two deaths quarantine")
        expect(g.record.quarantined == ["a"], "remembered")

        g = restart(trial())
        _ = g.recoverFromPreviousProcess()
        g.launch(id: "b", embedded: false, foreground: true)
        expect(g.record.trial?.deaths == 0, "deaths are per update")

        g = LaunchGuard()
        expect(g.fail() == .none, "nothing launched")
        g.launch(id: "e", embedded: true, foreground: true)
        expect(g.record.trial == nil && g.tick(60) == .none, "embedded is not trialed")
        expect(g.fail() == .fallback && g.record.quarantined.isEmpty, "embedded fallback")

        g = LaunchGuard()
        for i in 0..<60 { g.launch(id: "\(i)", embedded: false, foreground: true); _ = g.fail() }
        expect(g.record.quarantined.count == LaunchGuard.remembered && g.record.quarantined.last == "59", "bounded")

        let t = Date(timeIntervalSince1970: 1_000_000)
        var s = UpdateSchedule()
        expect(s.shouldCheck(now: t), "first check")
        s.lastCheck = t
        expect(!s.shouldCheck(now: t + 899) && s.shouldCheck(now: t + 900), "15 minutes")
        expect(s.shouldCheck(now: t - 10), "clock moved back")
        expect(!s.returned(now: t), "never left")
        s.backgrounded = t
        expect(!s.returned(now: t + 29), "short absence")
        s.backgrounded = t
        expect(s.returned(now: t + 30) && s.backgrounded == nil, "long absence")
        print("Launch guard checks passed")
    }
}
