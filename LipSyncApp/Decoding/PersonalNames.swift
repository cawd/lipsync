import Foundation

/// Learn a name from an explicit self-introduction. Keep the surrounding
/// words from this utterance, including greetings, other clauses and punctuation.
enum PersonalNames {
    private static let nonNames: Set<String> = [
        "a", "an", "and", "but", "or", "the", "my", "is", "am", "are", "was", "will", "to", "not",
        "really", "actually", "just", "here", "there", "i", "i'm", "this", "that", "it", "you"
    ]
    private static let intro = try! NSRegularExpression(
        pattern: #"(?i)\bmy\s+name\s+is\s+([a-z]+(?:['’-][a-z]+)*(?:\s+[a-z]+(?:['’-][a-z]+)*){0,2})[.!?]?$"#)

    private static func range(in phrase: String) -> Range<String.Index>? {
        guard let match = intro.firstMatch(in: phrase, range: NSRange(phrase.startIndex..., in: phrase)),
              let range = Range(match.range(at: 1), in: phrase),
              !phrase[range].lowercased().split(whereSeparator: \.isWhitespace)
                  .contains(where: { nonNames.contains(String($0)) }) else { return nil }
        return range
    }

    static func name(in phrase: String) -> String? {
        guard let r = range(in: phrase) else { return nil }
        return phrase[r].split(whereSeparator: \.isWhitespace).map {
            $0.lowercased() == $0 ? $0.capitalized : String($0)
        }.joined(separator: " ")
    }

    static func formatted(_ phrase: String) -> String {
        guard let r = range(in: phrase), let name = name(in: phrase) else { return phrase }
        return phrase.replacingCharacters(in: r, with: name)
    }

    /// A shared sentence can hide a changed addressee. For a whole-message
    /// replacement, require the current reading to support the saved name.
    /// Self-introductions and isolated names have their own evidence rules.
    static func unconfirmedReference(in saved: String, top: String) -> Bool {
        let parts = saved.split { !$0.isLetter && !$0.isNumber }
        guard parts.count >= 3, name(in: saved) == nil else { return false }
        let greeting = ["hi", "hey", "hello", "dear"].contains(parts[0].lowercased())
        var words = Set<String>()
        for (i, part) in parts.enumerated() {
            // An internal capital can also mark a place, company or day.
            // Treat those as information worth preserving too.
            let embedded = i > 0 && part.first?.isUppercase == true
            let greetingWord = i == 1 && greeting
            let address = i < 3 && part.endIndex < saved.endIndex && saved[part.endIndex] == ","
            guard part.count >= 2, embedded || greetingWord || address else { continue }
            let word = part.lowercased()
            if address && !embedded && ["so", "well", "hello", "hi", "hey", "okay", "yes", "thanks"].contains(word) {
                continue
            }
            if !nonNames.contains(word) { words.insert(word) }
        }
        guard !words.isEmpty else { return false }
        let heard = top.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return !words.isSubset(of: Set(heard))
    }

    /// Require a matching surname on at least one complete introduction.
    /// Never resolve conflicting visual evidence by filtering away a rival.
    static func supported(_ visual: [(name: String, score: Float)],
                          by candidates: [String]) -> [(name: String, score: Float)] {
        // As in resolve(), a single given name is not a rival to a full name.
        let confident = Dictionary(grouping: visual.filter { $0.score >= 0.54 }) {
            $0.name.split(separator: " ").count
        }
        let ambiguous = Set(confident.compactMap { count, entries in
            Set(entries.map { $0.name.lowercased() }).count > 1 ? count : nil
        })
        let endings = Set(candidates.prefix(3).compactMap { text -> Substring? in
            guard let guess = name(in: text) else { return nil }
            let parts = guess.lowercased().split(separator: " ")
            return parts.count >= 2 ? parts.last : nil
        })
        return visual.filter { sample in
            let words = sample.name.lowercased().split(separator: " ")
            guard !ambiguous.contains(words.count), let last = words.last else { return false }
            return words.count == 1 || endings.contains(last)
        }
    }

    /// Whole-phrase replay otherwise bypasses the visual introduction guard.
    static func conflictingIntroduction(_ phrase: String, candidates: [String]) -> Bool {
        guard let top = candidates.first, name(in: top) != nil,
              let saved = name(in: phrase), saved.contains(" ") else { return false }
        return supported([(saved, 1)], by: candidates).isEmpty
    }

    /// A saved name can appear with different surrounding words. Never apply a
    /// first-name-only confusion to arbitrary speech (e.g. “mark this done”).
    static func resolve(_ text: String, corrections: [String: String],
                        visual: [(name: String, score: Float)] = []) -> String? {
        var names: [String: String] = [:]
        var aliases: [String: Set<String>] = [:]
        for (source, target) in corrections {
            guard let display = name(in: target) else { continue }
            let key = display.lowercased()
            names[key] = display
            if let alias = name(in: source)?.lowercased() {
                aliases[alias, default: []].insert(key)
            }
        }
        for (name, _) in visual { names[name.lowercased()] = name }
        guard !names.isEmpty else { return nil }

        if let r = range(in: text) {
            let guess = text[r].lowercased()
            let count = guess.split(separator: " ").count
            // "My name is Pat" and "My name is Pat Lee" are distinct.
            let options = names.filter { $0.key.split(separator: " ").count == count }
            var choices = Set<String>()
            if names[guess] != nil { choices.insert(guess) }
            else if let known = aliases[guess] { choices = known }
            else {
                // Combine an introduction with a matching visual example,
                // irrespective of how the rest of the sentence started.
                let supported = visual.filter { $0.score >= 0.54 && options[$0.name.lowercased()] != nil }
                choices = Set(supported.map { $0.name.lowercased() })
            }
            guard choices.count == 1, let choice = choices.first, let display = names[choice] else { return nil }
            return text.replacingCharacters(in: r, with: display)
        }

        // Carry a learned multiword correction across sentences. Only replace
        // complete word spans, never a substring or a global single token.
        var hits: [(Range<String.Index>, String)] = []
        for (key, display) in names where key.contains(" ") {
            var spellings = [key]
            spellings += aliases.compactMap { alias, targets in
                guard targets == [key], alias != key, alias.contains(" "), names[alias] == nil,
                      alias.split(separator: " ").last == key.split(separator: " ").last else { return nil }
                return alias
            }
            for spelling in spellings {
                guard let r = text.range(of: spelling, options: .caseInsensitive),
                      r.lowerBound == text.startIndex || !text[text.index(before: r.lowerBound)].isLetter && !text[text.index(before: r.lowerBound)].isNumber,
                      r.upperBound == text.endIndex || !text[r.upperBound].isLetter && !text[r.upperBound].isNumber else { continue }
                hits.append((r, display))
            }
        }
        guard hits.count == 1, let (r, display) = hits.first else { return nil }
        return text.replacingCharacters(in: r, with: display)
    }
}
