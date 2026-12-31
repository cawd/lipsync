import Foundation

/// Screens complete decoder alternatives before language scoring. No user
/// vocabulary, contacts, spellchecker history or sentence text is cached.
enum FluencyGuard {
    private static let identity = words("""
        i me he him she her we they them us my you your our their his
        baker carter hunter jones mason miller parker porter smith taylor
        """)
    private static let address = words("""
        name named called call ask tell message text email invite hello dear hi hey meet thanks
        mr mrs ms professor dr doctor miss sir contact welcome send visit
        friend colleague coach wife husband sister brother
        """)
    private static func words(_ text: String) -> Set<String> {
        Set(text.split(whereSeparator: { $0.isWhitespace }).map(String.init))
    }

    // Both immutable lists are loaded once. Fail closed on unsupported systems
    // and when the OS dictionaries are missing or unreadable.
    private static let dictionaries: (lexicon: Set<String>, names: Set<String>)? = {
        #if os(macOS)
        guard let lexicon = try? Data(contentsOf: URL(fileURLWithPath: "/usr/share/dict/web2"), options: .mappedIfSafe),
              let names = try? String(contentsOfFile: "/usr/share/dict/propernames", encoding: .utf8),
              !lexicon.isEmpty, !names.isEmpty else { return nil }
        var entries = Set<String>(minimumCapacity: lexicon.count / 10)
        for line in lexicon.split(separator: 10) {
            entries.insert(String(decoding: line, as: UTF8.self))
        }
        return (entries, words(names.lowercased()))
        #else
        return nil
        #endif
    }()

    static func warmUp() {
        DispatchQueue.global(qos: .utility).async { _ = dictionaries }
    }

    private static func editable(_ word: String) -> Bool {
        guard word.utf8.allSatisfy({ (97...122).contains($0) }), !identity.contains(word),
              let dictionaries, !dictionaries.names.contains(word) else { return false }
        if dictionaries.lexicon.contains(word) { return true }
        let singular = String(word.dropLast())
        return word.hasSuffix("s") && !identity.contains(singular) &&
            !dictionaries.names.contains(singular) && dictionaries.lexicon.contains(singular)
    }

    private static func nearName(_ sentence: [String], at index: Int) -> Bool {
        guard index > 0 else { return true }
        let prior = sentence[..<index].suffix(4).map {
            $0.lowercased().trimmingCharacters(in: .punctuationCharacters)
        }
        if prior.suffix(2).contains(where: { address.contains($0) }) { return true }
        if let last = prior.last, ["a", "an", "the"].contains(last) { return false }
        let context = " " + prior.joined(separator: " ") + " "
        return [" i am ", " i'm ", " i’m ", " this is "].contains(where: context.contains)
    }

    /// Partition around the longest exact contiguous match in each region.
    /// Ties prefer the earliest source start, then the earliest target start,
    /// matching the study's SequenceMatcher with autojunk disabled.
    private static func changes(_ a: [String], _ b: [String]) -> [(Range<Int>, Range<Int>)] {
        var changes = [(Range<Int>, Range<Int>)]()
        func split(_ left: Range<Int>, _ right: Range<Int>) {
            if (left.isEmpty && right.isEmpty) || changes.count > 3 { return }
            var ends = [Int](repeating: 0, count: b.count + 1)
            var startA = 0, startB = 0, length = 0
            for i in left {
                var previous = 0
                for j in right {
                    let next = a[i] == b[j] ? previous + 1 : 0
                    previous = ends[j + 1]
                    ends[j + 1] = next
                    if next > length {
                        length = next
                        startA = i + 1 - next
                        startB = j + 1 - next
                    }
                }
            }
            if length == 0 {
                changes.append((left, right))
                return
            }
            split(left.lowerBound..<startA, right.lowerBound..<startB)
            split(startA + length..<left.upperBound, startB + length..<right.upperBound)
        }
        split(a.indices, b.indices)
        return changes
    }

    static func accepts(_ primary: String, _ alternative: String) -> Bool {
        guard primary != alternative,
              [primary, alternative].allSatisfy({ text in
                  text.utf8.count <= 1024 && !text.contains(where: { $0.isNewline || "\"@#“”".contains($0) })
              }) else { return false }
        let a = primary.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let b = alternative.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard min(a.count, b.count) >= 5, max(a.count, b.count) <= 128,
              abs(a.count - b.count) <= 1 else { return false }
        for sentence in [a, b] {
            let line = " " + sentence.joined(separator: " ").lowercased() + " "
            if line.contains(" name is ") || line.contains(" call me ") { return false }
        }
        let edits = changes(a, b)
        guard let first = edits.first, edits.count <= 3 else { return false }
        var replaced = 0
        for (left, right) in edits {
            let source = a[left], target = b[right]
            guard !source.isEmpty, !target.isEmpty, max(source.count, target.count) <= 3,
                  target.elementsEqual(b[first.1]),
                  CleanupMeaning.allowsEdit(from: source, to: target),
                  !nearName(a, at: left.lowerBound), !nearName(b, at: right.lowerBound),
                  source.allSatisfy(editable), target.allSatisfy(editable) else { return false }
            if source.count != target.count {
                func stem(_ word: String) -> String {
                    var word = word
                    while word.last == "s" { word.removeLast() }
                    return word
                }
                let stems = Set(source.map(stem))
                let shared = source.contains { x in x.count >= 4 && target.contains { stem(x) == stem($0) } }
                guard shared || stems.count < source.count else { return false }
            }
            replaced += max(source.count, target.count)
        }
        return replaced * 4 <= max(a.count, b.count)
    }
}
