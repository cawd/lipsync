// xcrun swiftc -swift-version 6 Shared/{FaceFrame,ReadingWire,PairingStore,NearbyPairing}.swift Mac/{ReadingSession,WindowJoiner,SelfImprovement,TypedText}.swift Tools/SelfImprovementCheck.swift -o .build/self-improvement-check
// Type, review, revise and discard low-confidence phrases with test doubles.
import Foundation
import simd

@MainActor final class ReaderProcess {
    static var plain = 0
    static var learned = 0
    static var script = [ScoredReading]()
    static var feedback = [(ReadingFeedback, [String])]()
    static var accepts = true
    static var stored = [CorrectionRecord]()
    static var broken = false
    static var failures = 0
    static var hold = false
    static var timed = 0
    static var kept = [[Int]]()

    func warmUp() async throws {}
    func cancel() {}
    func retire() {}
    func transcribe(_ clip: Data, preview: Bool = false) async throws -> String {
        if preview { return "draft" }
        Self.plain += 1
        return "plain words"
    }
    func transcribeLearning(_ clip: Data) async throws -> ScoredReading {
        Self.learned += 1
        while Self.hold { await Task.yield() }
        if Self.failures > 0 {
            Self.failures -= 1
            throw CocoaError(.fileReadUnknown)
        }
        if !Self.script.isEmpty { return Self.script.removeFirst() }
        return ScoredReading(text: " call jon now ", confidence: 0.3, low: true, reading: "r\(Self.learned)")
    }
    func transcribeWindow(_ clip: Data, learn: Bool) async throws -> ScoredReading {
        Self.timed += 1
        var reading = learn ? try await transcribeLearning(clip) : ScoredReading(text: try await transcribe(clip))
        // Unless scripted, place the words where no neighboring window claims them.
        let count = clip.count / ReadingWire.cropBytes
        let at = Double(count == WindowJoiner.windowFrames ? count / 2 : count)
        if reading.times == nil {
            reading.times = Array(repeating: at, count: reading.text.split(whereSeparator: \.isWhitespace).count)
        }
        return reading
    }
    func learn(_ feedback: ReadingFeedback, readings: [String], kept: [[Int]] = []) -> Task<Int?, Never> {
        Self.kept = kept
        Self.feedback.append((feedback, readings))
        let ok = Self.accepts
        return Task { ok ? 1 : nil }
    }
    func corrections() async throws -> [CorrectionRecord] {
        await Task.yield()
        if Self.broken { throw CocoaError(.fileReadUnknown) }
        return Self.stored
    }
    func removeCorrection(_ id: String) async throws { Self.stored.removeAll { $0.id == id } }
    func clearCorrections() async throws {
        if Self.broken { throw CocoaError(.fileWriteUnknown) }
        Self.stored = []
    }
}

@MainActor final class USBReceiver: ReadingReceiver {
    var sent = [Data]()
    func sendControl(_ bytes: Data) -> Bool {
        sent.append(Data(bytes.dropFirst(ReadingWire.headerSize)))
        return true
    }
    func resetConnection() {}
    func take() -> Data { sent.removeFirst() }
}

@MainActor func waitUntil(line: Int = #line, _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition() {
        precondition(ContinuousClock.now < deadline, "Timed out at test line \(line)")
        await Task.yield()
    }
}

// Frames that fill `count` full windows and leave a short tail.
private func windows(_ count: Int) -> Int {
    WindowJoiner.windowFrames + (count - 1) * (WindowJoiner.windowFrames - WindowJoiner.overlapFrames) + 20
}

@main struct SelfImprovementCheck {
    @MainActor static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "History.json")
        let receiver = USBReceiver()
        let session = ReadingSession(historyURL: file)
        session.receiver = receiver
        var phone = ReadingChannel(role: .phone)
        func send(_ message: ReadingMessage) throws {
            session.receive(Data(try phone.packet(message).dropFirst(ReadingWire.headerSize)))
        }
        func drain() throws -> [ReadingMessage] {
            defer { receiver.sent = [] }
            return try receiver.sent.map { try phone.receive($0) }
        }
        func pair() async throws {
            phone = ReadingChannel(role: .phone)
            receiver.sent = []
            session.track(FaceFrame(timestamp: 0.1, isTracked: true, pose: matrix_identity_float4x4,
                                    shapes: ["fitGeneration": Float(2) / 65535], vertices: [], indices: []))
            session.enable()
            await waitUntil { session.phase == .connecting }
            _ = try phone.receive(receiver.take())
            session.receive(Data(phone.hello().dropFirst(ReadingWire.headerSize)))
            try phone.confirmPairing()
            try send(.allowCaptions)
        }
        func begin(fromPhone: Bool = false) throws -> UInt64 {
            if fromPhone { try send(.requestStart) } else { session.pressShortcut() }
            guard case .begin(let id, false) = try phone.receive(receiver.take()) else { fatalError() }
            return id
        }
        func finish(_ id: UInt64, frames: Int = 12) async throws -> [ReadingMessage] {
            let size = ReadingWire.cropBytes
            var seen = [ReadingMessage]()
            for n in 0..<frames {
                try send(.sample(holdID: id, sequence: UInt64(n), timestamp: 0.04 * Double(n),
                                 fitGeneration: 2, cropPair: Data(count: size)))
                if n % 100 == 99 {
                    for _ in 0..<20 { await Task.yield() }
                    seen += try drain()
                }
            }
            try send(.end(id))
            await waitUntil { session.phase == .ready }
            return seen + (try drain())
        }
        func read() async throws -> PhraseReview {
            _ = try await finish(try begin())
            guard let review = session.review else { fatalError("Expected a review") }
            return review
        }

        // A stand-in editor holding everything typed so far.
        var editor = ""
        var captures = [String]()
        var refusal: String?
        var outcome = Delivery.Outcome.revised
        var gate = false
        var typingGate = false
        var revisions = 0
        var keysHeld = false
        var holdSignals = [Bool]()
        var keySteps = 0
        session.captureInsertion = {
            captures.append(editor)
            return { text in editor += text; return nil }
        }
        session.captureRevisable = {
            captures.append(editor)
            return { text in
                if let refusal { return Delivery(issue: refusal) }
                while typingGate { await Task.yield() }
                precondition(!Task.isCancelled)
                editor += text
                let keys = KeyWait()
                return Delivery(mayHaveTyped: true, revise: { replacement in
                    revisions += 1
                    // Like a web editor, wait for modifier keys to come up.
                    let free = await keys.released(held: { keysHeld }, step: { keySteps += 1; await Task.yield() })
                    if !free { return .untouched }
                    while gate { await Task.yield() }
                    if outcome == .revised { editor = String(editor.dropLast(text.count)) + replacement }
                    return outcome
                }, holdWaiting: { keys.holdActive = $0; holdSignals.append($0) })
            }
        }
        var shown = [PhraseReview]()
        var closed = 0
        var reports = [String?]()
        session.onReview = { shown.append($0) }
        session.onReviewEnded = { closed += 1 }
        session.onRevised = { _, issue in reports.append(issue) }
        session.expand = { $0 == "call john now" ? "EXPANDED" : $0 }
        try await pair()

        // Off by default.
        precondition(!session.selfImprovement)
        _ = try await finish(try begin())
        precondition(ReaderProcess.plain == 1 && ReaderProcess.learned == 0 && editor == "plain words")
        editor = ""
        session.clearHistory()
        session.selfImprovement = true

        // Confident and unscored readings open no prompt.
        ReaderProcess.script = [ScoredReading(text: "sure thing", confidence: 0.9, low: false, reading: "a"),
                                ScoredReading(text: "unscored")]
        _ = try await finish(try begin())
        _ = try await finish(try begin())
        precondition(editor == "sure thingunscored" && shown.isEmpty)
        editor = ""

        // A low reading is typed before the prompt opens.
        let id = try begin()
        let seen = try await finish(id)
        precondition(seen.contains(.caption(holdID: id, text: "call jon now", final: true)) && seen.last == .ready)
        var review = session.review!
        precondition(review.phrase == "call jon now" && review.confidence == 0.3 && review.readings == ["r3"])
        precondition(editor == "call jon now" && session.canStart && session.history[0].text == "call jon now")
        let date = session.history[0].date

        // A correction is cleaned, learned verbatim, expanded and swapped in once.
        session.answer(review.id, .corrected("  call john\nnow "))
        precondition(ReaderProcess.feedback.count == 1 && ReaderProcess.feedback[0].0 == .correct("call john now"))
        precondition(ReaderProcess.feedback[0].1 == ["r3"] && closed == 1 && session.review == nil)
        session.answer(review.id, .discarded)
        await waitUntil { reports.count == 1 && session.feedbackCount == 1 }
        precondition(editor == "EXPANDED" && reports == [nil] && revisions == 1)
        precondition(session.transcript == "EXPANDED" && session.history[0].id == review.id)
        precondition(session.history[0].date == date && ReaderProcess.feedback.count == 1)
        precondition(ReadingSession(historyURL: file).history[0].text == "EXPANDED")

        // Confirming, dismissing, timing out and turning the setting off leave the text alone.
        review = try await read()
        session.answer(review.id, .confirmed)
        review = try await read()
        session.answer(review.id, .corrected("call  jon now"))
        precondition(ReaderProcess.feedback.suffix(2).allSatisfy { $0.0 == .confirm })
        review = try await read()
        session.answer(review.id, .dismissed)
        review = try await read()
        session.answer(review.id, .corrected(" \n "))
        session.reviewTimeout = .milliseconds(30)
        session.editingTimeout = .milliseconds(150)
        _ = try await read()
        await waitUntil { session.review == nil }
        review = try await read()
        session.extendReview()
        try await Task.sleep(for: .milliseconds(60))
        precondition(session.review == review)
        await waitUntil { session.review == nil }
        session.reviewTimeout = .seconds(60)
        _ = try await read()
        session.selfImprovement = false
        precondition(session.review == nil && revisions == 1 && ReaderProcess.feedback.count == 3)
        precondition(editor == "EXPANDED" + String(repeating: "call jon now", count: 7))
        session.selfImprovement = true

        // When the text can't be verified, History keeps the correction and the user is told.
        outcome = .untouched
        review = try await read()
        ReaderProcess.accepts = false
        session.answer(review.id, .corrected("call jane now"))
        await waitUntil { session.insertionIssue == Delivery.keptInHistory && session.message != nil }
        precondition(session.history[0].text == "call jane now" && reports.last == Delivery.keptInHistory)
        ReaderProcess.accepts = true
        outcome = .uncertain
        review = try await read()
        session.answer(review.id, .corrected("call june now"))
        await waitUntil { session.insertionIssue == Delivery.unconfirmed }
        outcome = .revised

        // Discarding removes the phrase everywhere and teaches nothing.
        editor = "before "
        let taught = ReaderProcess.feedback.count
        let kept = session.history.count
        review = try await read()
        session.answer(review.id, .discarded)
        await waitUntil { session.history.count == kept }
        precondition(editor == "before " && session.transcript.isEmpty && ReaderProcess.feedback.count == taught)
        precondition(ReadingSession(historyURL: file).history.count == kept)
        outcome = .untouched
        review = try await read()
        session.answer(review.id, .discarded)
        await waitUntil { session.insertionIssue == Delivery.notRemoved }
        precondition(session.history[0].id == review.id)
        outcome = .revised

        // A phrase that was never typed is only changed in History.
        refusal = "no field"
        let untouched = revisions
        review = try await read()
        session.answer(review.id, .corrected("only here"))
        precondition(session.history[0].text == "only here" && session.insertionIssue == "no field")
        review = try await read()
        session.answer(review.id, .discarded)
        precondition(session.history[0].text == "only here" && session.insertionIssue == nil && revisions == untouched)
        refusal = nil

        // Starting another phrase keeps the typed one and closes the prompt.
        let sure = ScoredReading(text: "next", confidence: 0.9, low: false, reading: "n")
        for fromPhone in [false, true] {
            editor = ""
            review = try await read()
            let next = try begin(fromPhone: fromPhone)
            precondition(session.review == nil && captures.last == "call jon now")
            session.answer(review.id, .discarded)
            ReaderProcess.script = [sure]
            _ = try await finish(next)
            precondition(editor == "call jon nownext" && revisions == untouched)
        }

        // The next target waits for an edit in progress.
        editor = ""
        review = try await read()
        gate = true
        session.answer(review.id, .discarded)
        let pinned = captures.count
        var quick = try begin()
        for _ in 0..<10 { await Task.yield() }
        precondition(captures.count == pinned)
        ReaderProcess.script = [sure]
        Task { try? await Task.sleep(for: .milliseconds(40)); gate = false }
        _ = try await finish(quick)
        precondition(captures.last == "" && editor == "next")

        // Discarding by chord and holding the shortcut without letting go of
        // the modifiers removes the old phrase once the keys come up.
        editor = ""
        review = try await read()
        holdSignals = []
        keysHeld = true
        session.answer(review.id, .discarded)
        quick = try begin()
        await waitUntil { keySteps > KeyWait.grace * 2 }
        precondition(editor == "call jon now" && holdSignals == [true])
        ReaderProcess.script = [sure]
        session.release()
        keysHeld = false
        _ = try await finish(quick)
        precondition(editor == "next" && session.insertionIssue == nil && holdSignals == [true])
        // Cancelling that hold hands the revision back to the normal wait.
        review = try await read()
        holdSignals = []
        keysHeld = true
        session.answer(review.id, .discarded)
        quick = try begin()
        session.cancelHold()
        try send(.end(quick))
        _ = try drain()
        precondition(holdSignals == [true, false])
        keysHeld = false
        await waitUntil { editor == "next" }

        // A failure that lands during the next hold is shown after it.
        outcome = .untouched
        review = try await read()
        gate = true
        session.answer(review.id, .corrected("changed"))
        let waiting = captures.count
        quick = try begin()
        gate = false
        await waitUntil { captures.count == waiting + 1 }
        precondition(session.insertionIssue == nil)
        session.cancelHold()
        try send(.end(quick))
        _ = try drain()
        precondition(session.phase == .ready && session.insertionIssue == Delivery.earlier)
        outcome = .revised
        ReaderProcess.script = [sure]
        _ = try await finish(try begin())
        precondition(session.insertionIssue == nil)

        precondition(ReaderProcess.timed == 0)
        // Several windows travel together, in order, without silent ones.
        ReaderProcess.script = [
            ScoredReading(text: "one two", confidence: 0.8, low: false, reading: "w1"),
            ScoredReading(text: "", confidence: 0, low: false, reading: "w2"),
            ScoredReading(text: "three", confidence: 0.2, low: true, reading: "w3"),
            ScoredReading(text: "four", confidence: 0.7, low: false, reading: "w4"),
        ]
        _ = try await finish(try begin(fromPhone: true), frames: windows(3))
        review = session.review!
        precondition(review.phrase == "one two three four" && review.confidence == 0.2)
        precondition(review.readings == ["w1", "w3", "w4"])
        session.answer(review.id, .corrected("one two tree four"))
        precondition(ReaderProcess.feedback.last!.1 == ["w1", "w3", "w4"] && ReaderProcess.kept.isEmpty)
        await waitUntil { editor.hasSuffix("one two tree four") }

        // Beyond the protocol limits no prompt opens.
        _ = try await finish(try begin(fromPhone: true), frames: windows(8))
        precondition(session.review == nil && editor.hasSuffix("call jon now call jon now"))
        ReaderProcess.script = [ScoredReading(text: "early"),
                                ScoredReading(text: "late", confidence: 0.1, low: true, reading: "z")]
        _ = try await finish(try begin(fromPhone: true), frames: windows(1))
        precondition(session.review == nil && editor.hasSuffix("early late"))

        // Continuous readings: every window uses saved corrections, and a
        // long wait in silence before speaking still allows a review.
        func continuous() throws -> UInt64 {
            let id = try begin()
            try send(.acceptContinuous(id))
            return id
        }
        func feed(_ id: UInt64, _ range: Range<Int>, after gap: Double = 0) async throws {
            for n in range {
                try send(.sample(holdID: id, sequence: UInt64(n), timestamp: 0.04 * Double(n) + gap,
                                 fitGeneration: 2, cropPair: Data(count: ReadingWire.cropBytes)))
                if n % 100 == 99 { for _ in 0..<20 { await Task.yield() } }
            }
        }
        func end(_ id: UInt64) async throws {
            try send(.end(id))
            await waitUntil { session.phase == .ready }
            _ = try drain()
        }
        let learnedBefore = ReaderProcess.learned
        _ = try await finish(try continuous(), frames: windows(20))
        precondition(ReaderProcess.learned == learnedBefore + 21 && session.review == nil)
        precondition(editor.hasSuffix(Array(repeating: "call jon now", count: 21).joined(separator: " ")))
        ReaderProcess.script = Array(repeating: ScoredReading(text: "", confidence: 0, low: false, reading: "s"), count: 17)
        _ = try await finish(try continuous(), frames: windows(17))
        precondition(session.review?.phrase == "call jon now" && session.review?.id == session.history[0].id)

        // Feedback names the words each overlapping window contributed.
        let full = Double(WindowJoiner.windowFrames)
        let start = full - Double(WindowJoiner.overlapFrames), middle = (start + full) / 2
        ReaderProcess.script = [
            ScoredReading(text: "call jon at moon", confidence: 0.3, low: true, reading: "o1",
                          times: [20, 60, middle - 10, middle + 10]),
            ScoredReading(text: "at moon today", confidence: 0.6, low: false, reading: "o2",
                          times: [middle - 10 - start, middle + 10 - start, full + 50 - start]),
            ScoredReading(text: "today", confidence: 0.9, low: false, reading: "o3", times: [1]),
        ]
        _ = try await finish(try continuous(), frames: windows(2) + 40)
        review = session.review!
        precondition(review.phrase == "call jon at moon today", review.phrase)
        precondition(review.readings == ["o1", "o2"])
        session.answer(review.id, .corrected("call john at noon today"))
        precondition(ReaderProcess.feedback.last!.1 == ["o1", "o2"] && ReaderProcess.kept == [[0, 3], [1, 3]])
        await waitUntil { editor.hasSuffix("call john at noon today") }

        // Runs split by a lost face are reviewed together, even with no tail.
        var long = try continuous()
        try await feed(long, 0..<20)
        try await feed(long, 20..<40, after: 2)
        try await feed(long, 40..<43, after: 4)
        try await end(long)
        review = session.review!
        precondition(review.readings.count == 2 && review.phrase == "call jon now call jon now")

        // A retried window stays on the learning path. Earlier windows are
        // unknown to the restarted reader, so no prompt opens.
        ReaderProcess.failures = 1
        _ = try await finish(try continuous(), frames: windows(1))
        precondition(session.review?.readings.count == 2)
        long = try continuous()
        let plainBefore = ReaderProcess.plain
        try await feed(long, 0..<windows(1))
        await waitUntil { session.transcript == "call jon now" }
        ReaderProcess.failures = 1
        try await feed(long, windows(1)..<windows(2))
        try await end(long)
        precondition(session.review == nil && ReaderProcess.plain == plainBefore)
        precondition(session.history[0].text == "call jon now call jon now call jon now")

        // An early stop types nothing and opens no prompt.
        let typedBefore = editor
        long = try continuous()
        try await feed(long, 0..<windows(1))
        await waitUntil { session.transcript == "call jon now" }
        session.interruptReading("Asleep.")
        try await end(long)
        precondition(editor == typedBefore && session.review == nil && session.stoppedEarly)
        precondition(session.history[0].text == "call jon now call jon now")

        // Recovery after a disconnect keeps using saved corrections.
        long = try continuous()
        ReaderProcess.hold = true
        let lostAt = ReaderProcess.learned
        try await feed(long, 0..<windows(2))
        await waitUntil { ReaderProcess.learned == lostAt + 1 }
        session.disconnected()
        try await pair()
        ReaderProcess.hold = false
        await waitUntil { session.history[0].text == "call jon now call jon now call jon now" }
        precondition(ReaderProcess.learned == lostAt + 3 && ReaderProcess.plain == plainBefore)
        precondition(editor == typedBefore && session.review == nil)

        // Losing the phone while typing keeps the text and finishes typing.
        editor = ""
        session.clearHistory()
        let entries = session.history.count
        typingGate = true
        long = try continuous()
        try await feed(long, 0..<12)
        try send(.end(long))
        await waitUntil { session.transcript == "call jon now" }
        precondition(ReadingSession(historyURL: file).history.count == entries + 1)
        session.disconnected()
        typingGate = false
        await waitUntil { editor == "call jon now" }
        precondition(session.history.count == entries + 1 && session.review == nil)
        try await pair()

        // Turning the setting on mid-hold applies from the next hold.
        session.selfImprovement = false
        let midway = try begin()
        session.selfImprovement = true
        _ = try await finish(midway)
        precondition(editor.hasSuffix("plain words"))

        // Deleting the entry or losing the connection closes the prompt.
        review = try await read()
        session.removeHistory(session.history[0])
        precondition(session.review == nil)
        _ = try await read()
        session.clearHistory()
        precondition(session.review == nil && session.history.isEmpty)
        review = try await read()
        session.disconnected()
        session.answer(review.id, .discarded)
        precondition(session.review == nil && session.history.map(\.text) == ["call jon now"])
        precondition(closed == shown.count)

        // A prompt that answers while opening still works.
        try await pair()
        session.onReview = { session.answer($0.id, .discarded) }
        editor = ""
        _ = try await finish(try begin())
        await waitUntil { editor.isEmpty && session.history.count == 1 }

        // Corrections list.
        let json = #"[{"id":"a1","heard":"parka","corrected":"parker","count":3,"before":"call","after":"now","cut_before":true,"cut_after":false}]"#
        let record = try JSONDecoder().decode([CorrectionRecord].self, from: Data(json.utf8))[0]
        precondition(record.title == "parker" && record.origin == "Misread as “parka”" && record.taught == "Taught 3×")
        precondition(record.sentence == .init(lead: "…call ", span: "parker", trail: " now"))
        let lengthy = CorrectionRecord(id: "d", heard: "x", corrected: "y", count: 1, before: "a b c d e f g h i")
        precondition(lengthy.sentence?.text == "…d e f g h i y")
        let old = try JSONDecoder().decode(CorrectionRecord.self, from: Data(#"{"id":"b","heard":"","corrected":"please","count":1}"#.utf8))
        precondition(old.sentence == nil && old.origin == "Missed earlier" && old.taught == nil)
        let extra = CorrectionRecord(id: "c", heard: "um", corrected: "", count: 1, before: "so", after: "yes")
        precondition(extra.title == "Extra “um”" && extra.sentence?.text == "so yes")
        precondition(extra.spokenDescription == "Extra um, which you removed. From so yes")
        precondition(CorrectionRecord.summary(1) == "1 example" && CorrectionRecord.summary(300) == "300 examples")
        let library = session.corrections
        ReaderProcess.stored = ["1", "2", "3"].map { CorrectionRecord(id: $0, heard: "a", corrected: "b", count: 1) }
        await library.refresh().value
        precondition(library.loaded && library.entries.count == 3 && !library.loading)
        library.remove("1")
        precondition(library.entries.map(\.id) == ["2", "3"])
        await library.remove("2").value
        precondition(library.entries.map(\.id) == ["3"] && library.error == nil)
        ReaderProcess.broken = true
        await library.clear().value
        precondition(library.error != nil && !library.loading)
        ReaderProcess.broken = false
        await library.refresh().value
        precondition(library.error == nil && library.entries.count == 1)
        await library.clear().value
        precondition(library.entries.isEmpty)

        // The pill hears about problems once, and nothing about success or a discard.
        session.selfImprovement = false
        var notices = [(String, Bool)]()
        session.onNotice = { notices.append(($0, $1)) }
        _ = try await finish(try begin())
        var dropped = try begin()
        session.discardReading()
        try send(.end(dropped))
        _ = try drain()
        precondition(session.phase == .ready && notices.isEmpty)
        _ = try await finish(try begin(), frames: 3)
        precondition(notices.count == 1 && notices[0] == ("Try a slightly longer phrase.", false))
        session.captureInsertion = { { _ in "Click a text field." } }
        _ = try await finish(try begin())
        precondition(notices.count == 2 && notices[1] == ("Click a text field.", true))
        dropped = try begin()
        try send(.reject(dropped))
        _ = try drain()
        precondition(notices.count == 3 && notices[2] == ("Tracking lost. Try again.", false))
        _ = try begin()
        session.quietDisconnect = true
        session.disconnected()
        session.quietDisconnect = false
        precondition(notices.count == 3)
        try await pair()
        _ = try drain()
        _ = try begin()
        session.disconnected()
        precondition(notices.count == 4 && !notices[3].1)
        try await pair()
        _ = try drain()
        session.disconnected()
        precondition(notices.count == 4)

        // Only a clean first phrase is celebrated, and only briefly.
        try await pair()
        _ = try drain()
        session.clearHistory()
        session.captureInsertion = { nil }
        session.celebrationTime = .seconds(60)
        _ = try await finish(try begin(), frames: 3)
        precondition(session.celebration == nil && session.history.isEmpty)
        dropped = try begin()
        session.discardReading()
        try send(.end(dropped))
        _ = try drain()
        precondition(session.celebration == nil && session.history.isEmpty)
        session.selfImprovement = true
        session.captureRevisable = nil
        ReaderProcess.script = [ScoredReading(text: "")]
        _ = try await finish(try begin())
        precondition(session.celebration == nil && session.history.isEmpty)
        ReaderProcess.failures = 1
        _ = try await finish(try begin())
        precondition(session.celebration == nil && session.history.isEmpty)
        session.selfImprovement = false
        _ = try await finish(try begin())
        precondition(session.celebration != nil && session.celebration == session.history.first)
        dropped = try begin()
        precondition(session.celebration == nil)
        _ = try await finish(dropped)
        precondition(session.celebration == nil && session.history.count == 2)
        session.clearHistory()
        _ = try await finish(try begin())
        session.removeHistory(session.history[0])
        precondition(session.celebration == nil)
        // Trying that phrase inside LipSync is no problem. Other issues, and
        // the same one on later phrases, still show.
        notices = []
        session.captureInsertion = { { _ in Delivery.inFront } }
        _ = try await finish(try begin())
        precondition(session.celebration != nil && session.insertionIssue == nil && notices.isEmpty)
        session.endCelebration()
        precondition(session.insertionIssue == nil)
        _ = try await finish(try begin())
        precondition(session.insertionIssue == Delivery.inFront && notices.count == 1)
        session.clearHistory()
        session.captureInsertion = { { _ in "Click a text field." } }
        _ = try await finish(try begin())
        precondition(session.celebration != nil && session.insertionIssue == "Click a text field.")
        precondition(notices.count == 2 && notices[1] == ("Click a text field.", true))
        session.clearHistory()
        session.selfImprovement = true
        session.captureRevisable = { { _ in Delivery(issue: Delivery.inFront) } }
        ReaderProcess.script = [ScoredReading(text: "sure thing", confidence: 0.9, low: false, reading: "a")]
        _ = try await finish(try begin())
        precondition(session.celebration != nil && session.insertionIssue == nil && notices.count == 2)
        session.selfImprovement = false
        session.captureRevisable = nil
        session.captureInsertion = { nil }
        session.clearHistory()
        session.celebrationTime = .milliseconds(20)
        _ = try await finish(try begin())
        await waitUntil { session.celebration == nil }
        precondition(session.history.count == 1)
        session.clearHistory()
        session.celebrationTime = .seconds(60)
        _ = try await finish(try begin())
        session.disconnected()
        precondition(session.celebration == nil && session.history.count == 1)

        var evidence = ReviewEvidence()
        evidence.add(ScoredReading(text: "a", confidence: 0.1, low: true, reading: "a"))
        precondition(evidence.reviewable("a") && !evidence.reviewable(String(repeating: "a", count: 4097)))
        for _ in 0..<16 { evidence.add(ScoredReading(text: ""), silent: true) }
        precondition(!evidence.reviewable("a"))

        precondition(ReviewLimits.clean("a\u{1b}b\u{F700}c\u{2028}d") == "a bc d")
        print("Self improvement review, revision, discard, interruption, multi-window and list checks passed")
    }
}
