// xcrun swiftc -swift-version 6 Shared/ReadingWire.swift Mac/{ReaderProcess,SelfImprovement}.swift Tools/ReaderLearningCheck.swift -o .build/reader-learning-check
// Drive the real pipe against a scripted worker. No models or saved corrections.
import Foundation

private let fake = #"""
#!/usr/bin/python3
import json, os, sys, time
root = os.path.dirname(os.path.abspath(__file__))
log = open(os.path.join(root, "log"), "a")
log.write(json.dumps({"start": sys.argv[1:], "pid": os.getpid()}) + "\n"); log.flush()
src, out = sys.stdin.buffer, sys.stdout
def reply(**k): out.write(json.dumps(k) + "\n"); out.flush()
entries, n = [], 0
def flag(name): return os.path.exists(os.path.join(root, name))
helper = "--memory-only" in sys.argv
saved = os.path.join(root, "saved.json")
if os.path.exists(saved): entries = json.load(open(saved))
def save():
    if os.path.exists(saved): json.dump(entries, open(saved, "w"))
if flag("slow") and not helper: time.sleep(0.8)
if flag("broken"): sys.exit(1)
reply(ready=True)
while True:
    line = src.readline(513)
    if not line: break
    assert len(line) <= 512 and line.endswith(b"\n")
    h = json.loads(line)
    if helper: assert "memory" in h
    if "frames" in h:
        data = src.read(h["frames"] * 15488)
        log.write(line.decode()); log.flush()
        while flag("hold"): time.sleep(0.01)
        time.sleep(0.02)
        mode = data[0]
        if h.get("timed"):
            assert h["preview"] is False
            times = "soon" if mode == 5 else [2.5, 7]
            if h.get("learn"): reply(text="two words", ms=1, confidence=0.25, low=True, reading="t1", times=times)
            else: reply(text="two words", ms=1, times=times)
            continue
        if not h.get("learn"): reply(text="plain", ms=1); continue
        assert h["preview"] is False
        n += 1
        if mode == 1: reply(text="bare", ms=1)
        elif mode == 2: reply(text="odd", confidence="high", low=True, reading=7)
        elif mode == 3: reply(text="long", confidence=0.2, low=True, reading="x" * 17)
        else: reply(text="heard", ms=1, confidence=1.7 if mode == 4 else 0.25, low=True, reading=f"r{n}")
        continue
    body = src.read(h.get("bytes", 0)).decode()
    log.write(json.dumps({**h, "body": body}) + "\n"); log.flush()
    if "feedback" in h:
        time.sleep(0.1)
        if h["readings"] == ["r2"]: reply(ok=False, learned=0); continue
        if h["feedback"] == "correct":
            entries.insert(0, {"id": str(len(entries)), "heard": "heard", "corrected": body, "count": 1, "extra": 1})
        reply(ok=True, learned=1 if body else 0)
    elif h["memory"] == "list":
        start = h["offset"]; end = start + 40
        page = dict(entries=entries[start:end], total=len(entries))
        if flag("stuck"): page["next"] = start
        elif end < len(entries) and not flag("short"): page["next"] = end
        reply(**page)
    elif h["memory"] == "remove":
        if flag("readonly"): reply(ok=False); continue
        before = len(entries); entries[:] = [e for e in entries if e["id"] != h["id"]]
        save(); reply(ok=len(entries) < before)
    elif h["memory"] == "clear": entries.clear(); save(); reply(ok=True)
"""#

@main struct ReaderLearningCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "lipsync-" + UUID().uuidString)
        let bin = root.appending(path: ".venv/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = "#!/bin/sh\nexec /usr/bin/python3 \"$@\"\n"
        for (name, source) in [(".venv/bin/python", launcher), ("runner.py", fake)] {
            let url = root.appending(path: name)
            try Data(source.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        setenv("LIPSYNC_ENGINE", root.path, 1)
        func log() -> [[String: Any]] {
            let text = (try? String(contentsOf: root.appending(path: "log"), encoding: .utf8)) ?? ""
            return text.split(separator: "\n").map {
                try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
            }
        }
        func clip(_ mode: UInt8 = 0) -> Data { Data(repeating: mode, count: ReadingWire.cropBytes * 10) }
        func starts() -> Int { log().filter { $0["start"] != nil }.count }
        func waitFor(_ count: Int) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while starts() < count {
                precondition(ContinuousClock.now < deadline)
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        let store = root.appending(path: "store.json")
        let reader = ReaderProcess(corrections: store)
        defer { reader.cancel() }
        let early = await reader.learn(.confirm, readings: ["r1"]).value
        precondition(early == nil && starts() == 0)
        try await reader.warmUp()
        precondition(log()[0]["start"] as? [String] == ["--corrections", store.path])

        // Without learning the request keeps its original two fields.
        let plain = try await reader.transcribe(clip())
        precondition(plain == "plain" && Set(log()[1].keys) == ["frames", "preview"])

        let first = try await reader.transcribeLearning(clip())
        precondition(first == ScoredReading(text: "heard", confidence: 0.25, low: true, reading: "r1"))
        precondition(log()[2]["learn"] as? Bool == true)

        // Feedback queued before a reading reaches the worker first.
        let taught = reader.learn(.correct("héllo there"), readings: ["r1"])
        async let next = reader.transcribeLearning(clip())
        async let listed = reader.corrections()
        let (count, second, _) = try await (taught.value, next, listed)
        precondition(count == 1 && second.reading == "r2")
        precondition(log()[3]["feedback"] as? String == "correct" && log()[3]["body"] as? String == "héllo there")
        precondition(log()[3]["bytes"] as? Int == "héllo there".utf8.count)

        // Feedback also waits behind a reading already in flight.
        let mark = log().count
        let hold = root.appending(path: "hold")
        try Data().write(to: hold)
        let inflight = Task { try await reader.transcribe(clip(), preview: true) }
        while log().count == mark { try await Task.sleep(for: .milliseconds(5)) }
        let queued = reader.learn(.confirm, readings: ["r1"])
        try await Task.sleep(for: .milliseconds(5))
        let after = Task { try await reader.transcribe(clip()) }
        let cancelled = Task { try await reader.transcribe(clip()) }
        await Task.yield()
        try await Task.sleep(for: .milliseconds(5))
        cancelled.cancel()
        try FileManager.default.removeItem(at: hold)
        _ = try await (inflight.value, after.value)
        let confirmed = await queued.value
        precondition(confirmed == 0)
        let order = log()[mark...]
        precondition(order.count == 3 && order[mark]["preview"] as? Bool == true)
        precondition(order[mark + 1]["feedback"] as? String == "confirm" && order[mark + 1]["bytes"] as? Int == 0)
        do { _ = try await cancelled.value; preconditionFailure() } catch is CancellationError {}

        // Expired IDs and invalid feedback leave the worker running.
        let expired = await reader.learn(.confirm, readings: ["r2"]).value
        let unknown = await reader.learn(.confirm, readings: ["nope"]).value
        let many = await reader.learn(.confirm, readings: Array(repeating: "r1", count: 9)).value
        let huge = await reader.learn(.correct(String(repeating: "a", count: 4097)), readings: ["r1"]).value
        let blank = await reader.learn(.correct(""), readings: ["r1"]).value
        precondition([expired, unknown, many, huge, blank].allSatisfy { $0 == nil })

        // Missing or malformed scores degrade to an ordinary reading.
        for (mode, text) in [(1, "bare"), (2, "odd"), (3, "long")] {
            let result = try await reader.transcribeLearning(clip(UInt8(mode)))
            precondition(result == ScoredReading(text: text))
        }
        let clamped = try await reader.transcribeLearning(clip(4))
        precondition(clamped.confidence == 1)

        _ = await reader.learn(.correct("again"), readings: ["r1", clamped.reading!]).value
        var page = try await reader.corrections()
        precondition(page.map(\.corrected) == ["again", "héllo there"])
        let readonly = root.appending(path: "readonly")
        try Data().write(to: readonly)
        do { try await reader.removeCorrection("0"); preconditionFailure("Hid a failed removal") }
        catch is LocalizedError {}
        try FileManager.default.removeItem(at: readonly)
        try await reader.removeCorrection("0")
        try await reader.removeCorrection("missing")
        page = try await reader.corrections()
        precondition(page.map(\.id) == ["1"])
        try await reader.clearCorrections()
        page = try await reader.corrections()
        precondition(page.isEmpty && starts() == 1)

        // Ending a session lets accepted feedback land. Old IDs then expire.
        let last = reader.learn(.confirm, readings: ["r1"])
        reader.retire()
        let landed = await last.value
        precondition(landed == 0)
        // Warming up before the drain finishes would adopt the same worker.
        let retired = pid_t(log()[0]["pid"] as! Int)
        let gone = ContinuousClock.now + .seconds(5)
        while kill(retired, 0) == 0 {
            precondition(ContinuousClock.now < gone)
            try await Task.sleep(for: .milliseconds(5))
        }
        try await reader.warmUp()
        let stale = await reader.learn(.confirm, readings: ["r1"]).value
        precondition(stale == nil && starts() == 2)
        reader.cancel()

        // Without a reader, a helper manages the store and every page arrives.
        func flag(_ name: String, _ on: Bool) throws {
            let url = root.appending(path: name)
            if on { try Data().write(to: url) } else { try FileManager.default.removeItem(at: url) }
        }
        func helperStarts() -> Int {
            log().filter { ($0["start"] as? [String])?.contains("--memory-only") == true }.count
        }
        let full = (0..<300).map { CorrectionRecord(id: String($0, radix: 16), heard: "heard \($0)",
                                                    corrected: "fixed \($0)", count: 1, before: "say", after: "now", cutBefore: false, cutAfter: true) }
        let saved = root.appending(path: "saved.json")
        try JSONEncoder().encode(full).write(to: saved)
        page = try await reader.corrections()
        precondition(page == full && starts() == 3 && helperStarts() == 1)
        precondition(log().last?["offset"] as? Int == 280)
        try flag("readonly", true)
        do { try await reader.removeCorrection(full[299].id); preconditionFailure("Hid a failed removal") }
        catch is LocalizedError {}
        try flag("readonly", false)
        try await reader.removeCorrection(full[299].id)
        for broken in ["stuck", "short"] {
            try flag(broken, true)
            do { _ = try await reader.corrections(); preconditionFailure("Accepted a broken listing") }
            catch is LocalizedError {}
            try flag(broken, false)
        }
        try flag("broken", true)
        do { _ = try await reader.corrections(); preconditionFailure() } catch {}
        try flag("broken", false)
        precondition(starts() == helperStarts() + 2)

        // A listing doesn't wait for a loading reader, which then takes over.
        try flag("slow", true)
        let before = starts()
        let startup = Task { try await reader.warmUp() }
        await waitFor(before + 1)
        let began = ContinuousClock.now
        page = try await reader.corrections()
        precondition(page == Array(full.prefix(299)) && began.duration(to: .now) < .milliseconds(700))
        try await startup.value
        try flag("slow", false)
        let helpers = helperStarts()
        try await reader.clearCorrections()
        page = try await reader.corrections()
        precondition(page.isEmpty && starts() == before + 2 && helperStarts() == helpers)

        // Windows of a long reading carry word times and the words kept.
        let window = try await reader.transcribeWindow(clip(), learn: false)
        precondition(window == ScoredReading(text: "two words", times: [2.5, 7]))
        precondition(Set(log().last!.keys) == ["frames", "preview", "timed"])
        let untimed = try await reader.transcribeWindow(clip(5), learn: false)
        precondition(untimed == ScoredReading(text: "two words"))
        let scored = try await reader.transcribeWindow(clip(), learn: true)
        precondition(scored == ScoredReading(text: "two words", confidence: 0.25, low: true, reading: "t1",
                                             times: [2.5, 7]))
        let partial = await reader.learn(.correct("two"), readings: ["t1"], kept: [[0, 1]]).value
        precondition(partial == 1 && log().last!["kept"] as? [[Int]] == [[0, 1]])
        let mismatched = await reader.learn(.confirm, readings: ["t1"], kept: [[0, 1], [0, 1]]).value
        precondition(mismatched == nil)
        _ = await reader.learn(.confirm, readings: ["t1"]).value
        precondition(log().last!["kept"] == nil)
        reader.cancel()

        // A reading that arrives during a cold start waits for the worker.
        try flag("slow", true)
        let cold = Task { try await reader.warmUp() }
        await waitFor(before + 3)
        let waited = try await reader.transcribeWindow(clip(), learn: false)
        try await cold.value
        precondition(waited.text == "two words" && starts() == before + 3)
        try flag("slow", false)
        print("Learning protocol, ordered feedback, limits and correction management passed")
    }
}
