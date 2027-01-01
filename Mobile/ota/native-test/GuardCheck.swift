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

    static let t0 = Date(timeIntervalSince1970: 2_000_000_000)
    static let day: TimeInterval = 24 * 3600

    static func trial(_ id: String = "a") -> LaunchGuard {
        var g = LaunchGuard()
        g.launch(id: id, embedded: false, foreground: true, now: t0)
        return g
    }

    static func proven(_ id: String = "a") -> LaunchGuard {
        var g = trial(id)
        g.markHealthy()
        _ = g.tick(5, now: t0)
        g = restart(g)
        g.launch(id: id, embedded: false, foreground: true, now: t0)
        return g
    }

    static func main() {
        var g = trial()
        expect(g.record.trial?.id == "a", "trial recorded")
        expect(g.tick(19.5, now: t0) == .none, "before deadline")
        expect(g.tick(0.5, now: t0) == .retry, "first missed deadline retries")
        g.launch(id: "a", embedded: false, foreground: true, now: t0)
        expect(g.tick(20, now: t0) == .quarantine("a"), "second missed deadline")
        expect(g.record.quarantined == ["a"] && g.record.trial == nil, "quarantine recorded")
        expect(g.fail(now: t0) == .none, "fails once")
        g.launch(id: "e", embedded: true, foreground: true, now: t0)
        expect(g.rolledBackFrom == "a", "reports rollback")
        var next = restart(g)
        next.launch(id: "e", embedded: true, foreground: true, now: t0)
        expect(next.rolledBackFrom == nil, "reported once")

        g = trial()
        expect(g.fail(now: t0) == .quarantine("a"), "new update fails at once")

        g = trial()
        g.markHealthy()
        expect(g.tick(4, now: t0) == .none && g.record.trial != nil, "still on trial")
        expect(g.tick(1, now: t0) == .none && g.record.trial == nil, "passed")
        expect(g.record.proven == ["a"], "proven remembered")
        expect(g.tick(60, now: t0) == .none, "no deadline after passing")

        g = proven()
        expect(g.fail(now: t0) == .retry, "proven update survives one error")
        g = restart(g)
        expect(g.recoverFromPreviousProcess(now: t0) == nil, "a handled error is no death")
        g.launch(id: "a", embedded: false, foreground: true, now: t0)
        expect(g.tick(20, now: t0 + 60) == .retry, "proven update survives a slow start")
        g.launch(id: "a", embedded: false, foreground: true, now: t0)
        expect(g.fail(now: t0 + 120) == .quarantine("a"), "three failures in a day")
        expect(g.record.proven.isEmpty && g.record.failures.isEmpty, "forgotten")

        g = proven()
        for i in 0..<5 {
            g.launch(id: "a", embedded: false, foreground: true, now: t0)
            expect(g.fail(now: t0 + Double(i) * day * 0.6) == .retry, "rare errors are forgiven")
        }

        g = proven()
        for i in 0..<5 {
            g = restart(g)
            expect(g.recoverFromPreviousProcess(now: t0 + Double(i)) == nil, "proven update survives deaths \(i)")
            g.launch(id: "a", embedded: false, foreground: true, now: t0 + Double(i))
        }
        g = restart(g)
        expect(g.recoverFromPreviousProcess(now: t0 + 10) == "a", "six deaths in a row")

        g = trial()
        g.markHealthy()
        g.enteredBackground()
        expect(g.record.trial == nil && g.record.proven == ["a"], "clean background passes")

        g = trial()
        g.enteredBackground()
        g = restart(g)
        expect(g.recoverFromPreviousProcess(now: t0) == nil && g.record.trial?.strikes == 0, "background kill is no death")

        g = restart(trial())
        expect(g.recoverFromPreviousProcess(now: t0) == nil, "one death forgiven")
        g.launch(id: "a", embedded: false, foreground: true, now: t0)
        g = restart(g)
        var later = g
        expect(g.recoverFromPreviousProcess(now: t0 + 60) == "a", "two deaths quarantine")
        expect(g.record.quarantined == ["a"], "remembered")
        expect(later.recoverFromPreviousProcess(now: t0 + 2 * day) == nil, "old deaths expire")

        g = restart(trial())
        _ = g.recoverFromPreviousProcess(now: t0)
        g.launch(id: "b", embedded: false, foreground: true, now: t0)
        expect(g.record.trial?.strikes == 0, "deaths are per update")

        g = LaunchGuard()
        expect(g.fail(now: t0) == .none, "nothing launched")
        g.launch(id: "e", embedded: true, foreground: true, now: t0)
        expect(g.record.trial == nil && g.tick(60, now: t0) == .none, "embedded is not trialed")
        expect(g.fail(now: t0) == .fallback && g.record.quarantined.isEmpty, "embedded fallback")
        for expected in [LaunchGuard.Action.retry, .retry, .fallback] {
            g.launch(id: "e", embedded: true, foreground: true, now: t0)
            g.markHealthy()
            expect(g.fail(now: t0) == expected, "late embedded errors retry first")
        }

        g = LaunchGuard()
        for i in 0..<60 { g.launch(id: "\(i)", embedded: false, foreground: true, now: t0); _ = g.fail(now: t0) }
        expect(g.record.quarantined.count == LaunchGuard.remembered && g.record.quarantined.last == "59", "bounded")

        let old = Data(#"{"trial":{"id":"a","deaths":1,"foreground":true},"quarantined":["x"],"future":1}"#.utf8)
        let decoded = try? JSONDecoder().decode(LaunchGuard.Record.self, from: old)
        expect(decoded?.quarantined == ["x"] && decoded?.trial == nil, "tolerant decoding")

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
