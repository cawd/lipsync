import Foundation

/// A request never outlives its keyboard appearance. Within one appearance,
/// pin it to the original field and the text on either side of the caret.
struct Cursor: Equatable {
    let document: UUID
    let before: String
    let after: String

    init?(document: UUID, before: String?, after: String?, hasText: Bool,
          secure: Bool, hasSelection: Bool) {
        guard !secure, !hasSelection else { return nil }
        guard !hasText || before != nil || after != nil else { return nil }
        self.document = document
        self.before = String((before ?? "").suffix(240))
        self.after = String((after ?? "").prefix(80))
    }
}

/// Tracks one reversible edit, including any separator we inserted. UIKit's
/// proxy can return a short window. Never delete text we can't verify.
struct KeyboardEdit {
    let origin: Cursor
    let text: String
    let alternatives: [String]

    init?(at origin: Cursor, phrase: String, alternatives: [String]) {
        // Keep model output on one line. In some hosts a return submits a message.
        func singleLine(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let phrase = singleLine(phrase)
        guard !phrase.isEmpty, phrase.count <= 1_000 else { return nil }
        self.origin = origin
        self.text = phrase
        var choices: [String] = []
        for choice in alternatives {
            let choice = singleLine(choice)
            guard !choice.isEmpty, choice.count <= 1_000, choice != phrase,
                  !choices.contains(choice) else { continue }
            choices.append(choice)
            if choices.count == 2 { break }
        }
        self.alternatives = choices
    }

    var insertion: String {
        if let last = origin.before.last, !last.isWhitespace, !"([{“‘/-".contains(last),
           let first = text.first, !".,!?:;)]}’'".contains(first) {
            return " " + text
        }
        return text
    }

    func canRevert(at current: Cursor?) -> Bool {
        guard let current, current.document == origin.document, current.after == origin.after,
              current.before.hasSuffix(insertion) else { return false }
        let prefix = current.before.dropLast(insertion.count)
        // A short look-behind avoids undoing an earlier, identical phrase
        // when a host reports a truncated context window.
        return prefix.count >= min(8, origin.before.count) && origin.before.hasSuffix(prefix)
    }

    func choosing(_ index: Int) -> Self? {
        guard alternatives.indices.contains(index) else { return nil }
        return Self(at: origin, phrase: alternatives[index], alternatives: [text] + alternatives)
    }
}

/// A preview is transient. Commit only the changes the user made, so a
/// concurrent add or removal in the containing app isn't overwritten.
struct VocabularySelection {
    private(set) var rows: [String]
    private let original: Set<String>
    private(set) var checked: Set<String>

    init(saved: [String]) {
        rows = saved
        original = Set(saved.map { $0.lowercased() })
        checked = original
    }

    var changed: Bool { checked != original }

    mutating func preview(_ suggestions: [String]) {
        var seen = original
        rows.append(contentsOf: suggestions.filter { seen.insert($0.lowercased()).inserted }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
    }

    mutating func toggle(_ index: Int, limit: Int) -> Bool {
        let key = rows[index].lowercased()
        if checked.remove(key) != nil { return true }
        guard checked.count < limit else { return false }
        checked.insert(key)
        return true
    }

    mutating func clear() { checked.removeAll() }

    func apply(to words: inout [String]) {
        let removed = original.subtracting(checked)
        let added = checked.subtracting(original)
        words.removeAll { removed.contains($0.lowercased()) }
        words.append(contentsOf: rows.filter { added.contains($0.lowercased()) })
    }
}
