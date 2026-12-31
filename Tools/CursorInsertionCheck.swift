import Foundation

@main struct CursorInsertionCheck {
    @MainActor static func main() {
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
    }
}
