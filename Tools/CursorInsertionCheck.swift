// xcrun swiftc -swift-version 6 Mac/TypedText.swift Mac/SelfImprovement.swift Mac/CursorInsertion.swift Tools/CursorInsertionCheck.swift -o .build/insertion-check
import Foundation

@main struct CursorInsertionCheck {
    @MainActor static func main() async {
        let initial = CursorInsertion.editorClicks(left: 17, right: 2, other: 0)
        CursorInsertion.indicatorMouseDown()
        precondition(initial == CursorInsertion.editorClicks(left: 18, right: 2, other: 0))
        precondition(initial != CursorInsertion.editorClicks(left: 19, right: 2, other: 0))
        precondition(initial != CursorInsertion.editorClicks(left: 18, right: 3, other: 0))
        precondition(initial != CursorInsertion.editorClicks(left: 18, right: 2, other: 1))
        CursorInsertion.promptMouseDown(secondary: false)
        CursorInsertion.promptMouseDown(secondary: true)
        precondition(initial == CursorInsertion.editorClicks(left: 19, right: 3, other: 0))
        precondition(initial != CursorInsertion.editorClicks(left: 20, right: 3, other: 0))
        typealias Menu = CursorInsertion.MenuClicks
        let left: SIMD3<UInt32> = [1, 0, 0], right: SIMD3<UInt32> = [0, 1, 0]
        precondition(Menu.opener(pressed: 1, sinceLeft: 3, sinceRight: 9, inMenuBar: false) == left)
        precondition(Menu.opener(pressed: 2, sinceLeft: 0, sinceRight: 0, inMenuBar: true) == right)
        precondition(Menu.opener(pressed: 0, sinceLeft: 0.1, sinceRight: 9, inMenuBar: true) == left)
        precondition(Menu.opener(pressed: 0, sinceLeft: 9, sinceRight: 0.1, inMenuBar: true) == right)
        // Opened from the keyboard or VoiceOver.
        precondition(Menu.opener(pressed: 0, sinceLeft: 4, sinceRight: 9, inMenuBar: true) == .zero)
        precondition(Menu.opener(pressed: 0, sinceLeft: 0.1, sinceRight: 9, inMenuBar: false) == .zero)
        var menu = Menu(opened: [10, 5, 0], opener: left)
        precondition(menu.spent(now: [10, 5, 0]) == left) // press, drag, release
        precondition(menu.spent(now: [11, 5, 0]) == [2, 0, 0]) // click to open, click to choose
        precondition(menu.spent(now: [11, 6, 0]) == [2, 1, 0])
        precondition(menu.spent(now: [13, 5, 0]) == nil)
        precondition(menu.spent(now: [10, 5, 1]) == nil)
        precondition(menu.spent(now: [9, 5, 0]) == nil)
        menu.closed = [11, 5, 0]
        precondition(menu.spent(now: [12, 5, 0]) == [2, 0, 0]) // a later click still counts
        precondition(CursorInsertion.isWebEditor(bundleID: "com.openai.codex", electron: false))
        precondition(CursorInsertion.isWebEditor(bundleID: "com.google.Chrome", electron: false))
        precondition(!CursorInsertion.isWebEditor(bundleID: "com.apple.TextEdit", electron: false))
        precondition(!CursorInsertion.advanced(by: 4, from: 1, to: 1, before: 4, after: 4))
        precondition(!CursorInsertion.advanced(by: 4, from: 1, to: 3, before: nil, after: nil))
        precondition(CursorInsertion.advanced(by: 4, from: 1, to: 5, before: nil, after: nil))
        precondition(CursorInsertion.advanced(by: 4, from: 1, to: nil, before: 4, after: 8))
        let texts = [
            "A short phrase",
            String(repeating: "x", count: 19) + "👩🏾‍💻",
            "Combining e\u{301}, café, 世界 and multiple words.",
            "prioritize organizational minimalism, without comments, and make the diff short with every line being important."
        ]
        for text in texts {
            let typed = CursorInsertion.chunks(text, single: true)!
            precondition(typed.count == text.count)
            precondition(typed.map { String(decoding: $0, as: UTF16.self) }.joined() == text)
            let chunks = CursorInsertion.chunks(text)!
            precondition(chunks.allSatisfy { !$0.isEmpty && $0.count <= 20 })
            precondition(chunks.map { String(decoding: $0, as: UTF16.self) }.joined() == text)
        }
        for text in ["", "a\rb", "a\nb", "a\tb", "\u{1b}", "\u{F700}", String(repeating: "a", count: 4097)] {
            precondition(CursorInsertion.chunks(text) == nil)
        }
        print("Unicode typing boundaries and control-key suppression passed")

        let prose = (0..<20_000).map { "word\($0) café 👩🏾‍💻" }.joined(separator: " ")
        for (text, limit) in [(prose, CursorInsertion.typedPiece),
                              (String(repeating: "👩🏾‍💻", count: 900), 1024), (String(repeating: " ", count: 3000), 1024),
                              ("a" + String(repeating: " ", count: 2500) + "b", 1024), ("short", 1024)] {
            let pieces = CursorInsertion.pieces(text, limit: limit)
            precondition(pieces.joined() == text && pieces.allSatisfy { !$0.isEmpty && $0.utf16.count <= limit })
            precondition(pieces.allSatisfy { CursorInsertion.chunks($0, single: true) != nil })
        }
        precondition(CursorInsertion.pieces(prose, limit: 1024).dropLast().allSatisfy { !$0.last!.isWhitespace })
        precondition(CursorInsertion.typable(prose))
        for bad in ["\n", "\t", "\u{1b}", "\u{F700}", "e" + String(repeating: "\u{301}", count: 30)] {
            precondition(!CursorInsertion.typable(prose + bad))
        }

        let pieces = CursorInsertion.pieces(String(prose.prefix(12_000)), limit: 1024)
        let origin = CursorInsertion.Position(caret: 7, length: 20)
        func run(_ editor: FakeEditor) async -> String? {
            await CursorInsertion.deliver(pieces, from: origin, to: editor.target)
        }
        let prompt = FakeEditor()
        var outcome = await run(prompt)
        precondition(outcome == nil && prompt.written == pieces)

        // Slow editors get as long as they keep making progress.
        let slow = FakeEditor()
        slow.rate = 8
        outcome = await run(slow)
        precondition(outcome == nil && slow.written == pieces)

        let flaky = FakeEditor()
        flaky.missEvery = 3
        outcome = await run(flaky)
        precondition(outcome == nil && flaky.written == pieces)

        let lengthOnly = FakeEditor()
        lengthOnly.frozenCaret = true
        outcome = await run(lengthOnly)
        precondition(outcome == nil)

        // Each failure stops after the affected piece without resending it.
        let failures: [(FakeEditor) -> Void] = [
            { $0.dropAfter = 2 }, { $0.truncateAfter = 2 }, { $0.unsafeAfter = 3 },
            { $0.unfocusAfter = 3 }, { $0.selectAfter = 3 }, { $0.failAt = 2 }
        ]
        for (index, configure) in failures.enumerated() {
            let editor = FakeEditor()
            configure(editor)
            outcome = await run(editor)
            precondition(outcome == CursorInsertion.unconfirmed && editor.written == Array(pieces.prefix(3)), "case \(index)")
        }
        let moved = FakeEditor()
        moved.first = .changed
        outcome = await run(moved)
        precondition(outcome == CursorInsertion.changed)

        // Text that used to fit in one insertion still goes in whole, even
        // when the editor never reports exact movement.
        for web in [false, true] {
            for size in [1, 1024, 1025, 2500, 4096] {
                let text = String(String(repeating: "some words ", count: 400).prefix(size))
                let editor = FakeEditor()
                editor.dropAfter = 0
                var sent = [[UInt16]]()
                let plan = CursorInsertion.plan(text, single: web)!
                outcome = await CursorInsertion.run(plan, from: origin, pieces: editor.target) { chunks in
                    sent += chunks
                    return CursorInsertion.unconfirmed
                }
                precondition(outcome == CursorInsertion.unconfirmed && editor.written.isEmpty)
                precondition(sent == CursorInsertion.chunks(text, single: web)!)
                precondition(String(decoding: sent.joined(), as: UTF16.self) == text)
            }
            let text = String(prose.prefix(4097))
            precondition(text.utf16.count > 4096)
            let editor = FakeEditor()
            outcome = await CursorInsertion.run(CursorInsertion.plan(text, single: web)!, from: origin,
                                                pieces: editor.target) { _ in preconditionFailure() }
            precondition(outcome == nil && editor.written.count > 1 && editor.written.joined() == text)
            precondition(CursorInsertion.plan(text + "\n", single: web) == nil)
            precondition(CursorInsertion.plan("a\nb", single: web) == nil)
        }
        print("Long insertion pieces, confirmation and interruption passed")
    }
}

@MainActor private final class FakeEditor {
    var written = [String]()
    var caret = 7, length = 20, pending = 0, queries = 0
    var rate = Int.max
    var missEvery = 0
    var frozenCaret = false
    var dropAfter = Int.max, truncateAfter = Int.max, unsafeAfter = Int.max
    var unfocusAfter = Int.max, selectAfter = Int.max, failAt = Int.max
    var first: CursorInsertion.PieceDelivery?

    var target: CursorInsertion.PieceTarget {
        .init(safe: { self.written.count < self.unsafeAfter },
              focused: {
                  self.queries += 1
                  if self.missEvery > 0 && self.queries.isMultiple(of: self.missEvery) { return false }
                  return self.written.count < self.unfocusAfter
              },
              read: {
                  .init(caret: self.written.count < self.selectAfter ? (self.frozenCaret ? 7 : self.caret) : nil,
                        length: self.length)
              },
              write: { piece, isFirst in
                  if isFirst, let first = self.first { return first }
                  precondition(self.pending == 0, "Wrote before the previous piece landed")
                  let index = self.written.count
                  self.written.append(piece)
                  if index == self.failAt { return .failed }
                  let size = piece.utf16.count
                  self.pending = index >= self.dropAfter ? 0 : index >= self.truncateAfter ? size / 2 : size
                  return .sent
              },
              pause: { _ in
                  let step = min(self.pending, self.rate)
                  self.pending -= step
                  self.caret += step
                  self.length += step
              })
    }
}
