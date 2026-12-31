// xcrun swiftc -swift-version 6 Mac/TypedText.swift Tools/TypedTextCheck.swift -o .build/typed-text-check
// Revising typed text against a simulated editor.
import Foundation

@MainActor final class FakeField: EditableField {
    var content: NSMutableString
    var range: NSRange
    var focused = true
    var ready = true
    var readable = true
    var selectable = true
    var reportsLength = true
    var lag = false
    var pending: NSRange?
    var result = WriteResult.written
    var ignoreWrite = false
    var writes = 0
    var reads = [NSRange]()
    var onSelect: () -> Void = {}

    init(_ text: String, caret: Int? = nil) {
        content = NSMutableString(string: text)
        range = NSRange(location: caret ?? content.length, length: 0)
    }
    var value: String { content as String }
    func isFocused() -> Bool { focused }
    func selection() -> NSRange? { range }
    func length() -> Int? { reportsLength ? content.length : nil }
    func text(in span: NSRange) -> String? {
        reads.append(span)
        guard readable, NSMaxRange(span) <= content.length else { return nil }
        return content.substring(with: span)
    }
    func selectedText() -> String? { content.substring(with: range) }
    func select(_ span: NSRange) -> Bool {
        guard selectable else { return false }
        if lag { pending = span } else { range = span }
        if span.length > 0 { onSelect() }
        return true
    }
    func prepare(_ replacement: String) async -> Bool { ready }
    func overwriteSelection(with replacement: String) async -> WriteResult {
        writes += 1
        if result == .written && !ignoreWrite {
            content.replaceCharacters(in: range, with: replacement)
            range = NSRange(location: range.location + replacement.utf16.count, length: 0)
        }
        return result
    }
    func pause() async {
        if let pending { range = pending; self.pending = nil }
    }
}

@main struct TypedTextCheck {
    @MainActor static func main() async {
        let typed = TypedText(text: "call jon", start: 4, caret: 12, before: 6, after: 14)!
        let original = "Hi, call jon!!"
        func field() -> FakeField { FakeField(original, caret: 12) }

        precondition(TypedText(text: "abc", start: 0, caret: 2, before: 0, after: 3) == nil)
        precondition(TypedText(text: "abc", start: 0, caret: 3, before: 0, after: 4) == nil)
        precondition(TypedText(text: "abc", start: 0, caret: nil, before: nil, after: nil) == nil)
        precondition(TypedText(text: "", start: 0, caret: 0, before: 0, after: 0) == nil)

        var f = field()
        var r = await typed.revise(f, to: "call john")
        precondition(r == .revised && f.value == "Hi, call john!!" && f.range == NSRange(location: 13, length: 0))
        precondition(f.reads.allSatisfy { $0.location == 4 && $0.length <= 9 })

        f = field()
        f.lag = true
        r = await typed.revise(f, to: "")
        precondition(r == .revised && f.value == "Hi, !!" && f.range == NSRange(location: 4, length: 0))

        // Any sign the user moved on leaves the editor alone.
        let disturbances: [(FakeField) -> Void] = [
            { $0.focused = false },
            { $0.ready = false },
            { $0.selectable = false },
            { $0.range = NSRange(location: 11, length: 0) },
            { $0.range = NSRange(location: 4, length: 8) },
            { $0.content.append("?") },
            { $0.content.replaceCharacters(in: NSRange(location: 9, length: 3), with: "bob") },
            { $0.content.setString("") ; $0.range = NSRange(location: 0, length: 0) },
        ]
        for disturb in disturbances {
            f = field()
            disturb(f)
            let before = (f.value, f.range)
            r = await typed.revise(f, to: "call john")
            precondition(r == .untouched && f.writes == 0 && f.value == before.0 && f.range == before.1)
        }

        // Fields that expose only selected text are verified after selecting.
        f = field()
        f.readable = false
        r = await typed.revise(f, to: "ring")
        precondition(r == .revised && f.value == "Hi, ring!!")
        f = field()
        f.readable = false
        f.content.replaceCharacters(in: NSRange(location: 9, length: 3), with: "bob")
        r = await typed.revise(f, to: "")
        precondition(r == .untouched && f.writes == 0 && f.range == NSRange(location: 12, length: 0))

        // A change between selecting and writing backs out.
        f = field()
        f.onSelect = { [unowned f] in f.content.append("x") }
        r = await typed.revise(f, to: "ring")
        precondition(r == .untouched && f.writes == 0 && f.range == NSRange(location: 12, length: 0))
        f = field()
        f.result = .refused
        r = await typed.revise(f, to: "ring")
        precondition(r == .untouched && f.value == original && f.range == NSRange(location: 12, length: 0))

        // Ambiguous writes are reported and never retried.
        f = field()
        f.result = .uncertain
        r = await typed.revise(f, to: "ring")
        precondition(r == .uncertain && f.writes == 1)
        f = field()
        f.ignoreWrite = true
        r = await typed.revise(f, to: "ring")
        precondition(r == .uncertain && f.writes == 1)

        // Look-alike substitutions pass. Other edits don't.
        precondition(TypedText.matches("it’s\u{A0}“ok”", "it's \"ok\""))
        precondition(!TypedText.matches("Its", "its") && !TypedText.matches(nil, "a"))
        let emoji = TypedText(text: "👋 hi", start: 0, caret: 5, before: nil, after: nil)!
        f = FakeField("👋 hi")
        f.reportsLength = false
        r = await emoji.revise(f, to: "👋 hello")
        precondition(r == .revised && f.value == "👋 hello")
        // Keys held for the next hold extend the wait, within a bound.
        func wait(hold: Int, held: Int, cancelled: Bool = false) async -> (Bool, Int) {
            let keys = KeyWait()
            var steps = 0
            keys.holdActive = hold > 0
            let task = Task { @MainActor in
                await keys.released(held: { steps < held }, step: {
                    steps += 1
                    if steps >= hold { keys.holdActive = false }
                })
            }
            if cancelled { task.cancel() }
            return (await task.value, steps)
        }
        var w = await wait(hold: 0, held: 0)
        precondition(w == (true, 0))
        w = await wait(hold: 0, held: 200)
        precondition(w == (false, KeyWait.grace))
        w = await wait(hold: 200, held: 200)
        precondition(w == (true, 200))
        w = await wait(hold: 200, held: 250)
        precondition(w == (true, 250))
        w = await wait(hold: 10_000, held: 10_000)
        precondition(w == (true, 10_000))
        w = await wait(hold: 10_000, held: 20_000)
        precondition(w == (false, 10_000 + KeyWait.grace))
        w = await wait(hold: 200, held: 200, cancelled: true)
        precondition(w == (false, 0))
        print("Verified replacement and removal of typed text passed")
    }
}
