import Foundation

/// The few operations needed to revise text LipSync just typed.
/// Offsets are UTF-16 units, as in Accessibility.
@MainActor
protocol EditableField {
    /// Same app, window and field, with no clicks elsewhere since capture.
    func isFocused() -> Bool
    func selection() -> NSRange?
    func length() -> Int?
    /// Nil when the field can't report this span, or only while it is selected.
    func text(in range: NSRange) -> String?
    func selectedText() -> String?
    func select(_ range: NSRange) -> Bool
    /// Wait until writing is possible, for example until modifier keys are up.
    func prepare(_ replacement: String) async -> Bool
    func overwriteSelection(with replacement: String) async -> WriteResult
    func pause() async
}

enum WriteResult { case written, refused, uncertain }

enum Revision: Equatable {
    case revised
    /// Nothing was changed.
    case untouched
    /// A write was attempted and its result could not be confirmed.
    case uncertain
}

/// Lets a pending revision wait longer for modifier keys while the next
/// shortcut hold keeps them down.
@MainActor
final class KeyWait {
    var holdActive = false
    static let grace = 75       // 1.5 s in 20 ms steps
    static let holdLimit = 450  // 9 s, beyond the 7.5 s hold

    /// The grace period starts over whenever a hold ends.
    func released(held: () -> Bool, step: () async -> Void) async -> Bool {
        var idle = 0, holding = 0
        while held() {
            if Task.isCancelled { return false }
            if holdActive && holding < Self.holdLimit {
                holding += 1
                idle = 0
            } else {
                guard idle < Self.grace else { return false }
                idle += 1
            }
            await step()
        }
        return true
    }
}

/// Where a confirmed insertion landed.
struct TypedText: Equatable {
    let start: Int
    let text: String
    let lengthAfter: Int?

    var range: NSRange { NSRange(location: start, length: text.utf16.count) }
    var end: Int { start + range.length }

    /// Only an insertion that moved the caret by exactly its length can be revised.
    init?(text: String, start: Int, caret: Int?, before: Int?, after: Int?) {
        let size = text.utf16.count
        guard size > 0, start >= 0, caret == start + size else { return nil }
        if let before, let after, after - before != size { return nil }
        self.start = start
        self.text = text
        lengthAfter = after
    }

    /// Editors may swap in look-alike characters of the same width.
    static func matches(_ found: String?, _ expected: String) -> Bool {
        guard let found, found.utf16.count == expected.utf16.count else { return false }
        func fold(_ s: String) -> String {
            s.replacingOccurrences(of: "\u{A0}", with: " ")
                .replacingOccurrences(of: "\u{202F}", with: " ")
                .replacingOccurrences(of: "’", with: "'")
                .replacingOccurrences(of: "‘", with: "'")
                .replacingOccurrences(of: "“", with: "\"")
                .replacingOccurrences(of: "”", with: "\"")
        }
        return found == expected || fold(found) == fold(expected)
    }

    @MainActor private func settled(_ field: some EditableField, _ check: () -> Bool) async -> Bool {
        for attempt in 0..<8 {
            if check() { return true }
            if attempt < 7 { await field.pause() }
        }
        return false
    }

    @MainActor private func intact(_ field: some EditableField) -> Bool {
        guard !Task.isCancelled, field.isFocused(),
              field.selection() == NSRange(location: end, length: 0),
              field.length() == lengthAfter else { return false }
        // Without a direct read, the selection is checked before any write.
        guard let found = field.text(in: range) else { return true }
        return Self.matches(found, text)
    }

    /// Replace exactly this text, or remove it when `replacement` is empty.
    @MainActor func revise(_ field: some EditableField, to replacement: String) async -> Revision {
        guard await field.prepare(replacement), intact(field) else { return .untouched }
        if replacement == text { return .revised }
        let caret = NSRange(location: end, length: 0)
        func restore() -> Revision {
            // Put the caret back only if our own selection is still in place.
            if field.isFocused(), field.selection() == range { _ = field.select(caret) }
            return .untouched
        }
        guard field.select(range) else { return restore() }
        guard await settled(field, { field.selection() == range }) else { return restore() }
        guard !Task.isCancelled, field.isFocused(), field.selection() == range,
              field.length() == lengthAfter,
              Self.matches(field.text(in: range) ?? field.selectedText(), text) else { return restore() }
        switch await field.overwriteSelection(with: replacement) {
        case .refused: return restore()
        case .uncertain: return .uncertain
        case .written: break
        }
        let size = replacement.utf16.count
        let expected = lengthAfter.map { $0 - range.length + size }
        let done = await settled(field) {
            guard field.selection() == NSRange(location: start + size, length: 0) else { return false }
            if let expected, let now = field.length(), now != expected {
                // Some web editors keep one placeholder character when emptied.
                guard replacement.isEmpty, expected == 0, now == 1 else { return false }
            }
            guard size > 0 else { return true }
            guard let found = field.text(in: NSRange(location: start, length: size)) else { return expected != nil }
            return Self.matches(found, replacement)
        }
        return done ? .revised : .uncertain
    }
}
