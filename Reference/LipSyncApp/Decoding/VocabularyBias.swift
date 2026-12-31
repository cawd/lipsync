import Foundation

/// The same best-path unigram tokenization as the English training labels.
/// A dictionary lookup alone misses mixed segmentations such as PARK + ER.
struct HintTokenizer {
    private var lexicon = [String: (id: Int, score: Double)]()
    private var maxLength = 0

    init(tokens: [String], scores: [Double]?) {
        for (id, piece) in tokens.enumerated() where !piece.isEmpty && !piece.hasPrefix("<") {
            let score = scores?.count == tokens.count ? scores![id] : -1
            guard score.isFinite else { continue }
            lexicon[piece] = (id, score)
            maxLength = max(maxLength, piece.count)
        }
    }

    func encode(_ text: String) -> [Int] {
        guard let value = PersonalVocabulary.clean(text), maxLength > 0 else { return [] }
        let words = value.uppercased().split { $0 == " " || $0 == "-" }
        return pieces(words)
    }

    // Sentence labels are longer than vocabulary hints. Stay within the
    // trained alphabet, failing closed rather than dropping unknown words.
    func sentence(_ text: String) -> [Int] {
        guard !text.isEmpty, text.count <= 240, maxLength > 0 else { return [] }
        let value = text.replacingOccurrences(of: "’", with: "'")
        guard value.allSatisfy({ $0.isASCII || $0.isPunctuation || $0.isWhitespace }) else { return [] }
        let words = value.uppercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }
        guard !words.isEmpty else { return [] }
        return pieces(words)
    }

    private func pieces(_ words: [Substring]) -> [Int] {
        let chars = Array("▁" + words.joined(separator: "▁"))
        var best = [Double](repeating: -.infinity, count: chars.count+1)
        var links = [(Int, Int)](repeating: (0, 0), count: best.count)
        best[0] = 0
        for start in chars.indices where best[start].isFinite {
            var piece = ""
            for end in start..<min(chars.count, start + maxLength) {
                piece.append(chars[end])
                if let item = lexicon[piece], best[start] + item.score > best[end+1] {
                    best[end+1] = best[start] + item.score
                    links[end+1] = (start, item.id)
                }
            }
        }
        guard best[chars.count].isFinite else { return [] }
        var ids = [Int](), index = chars.count
        while index > 0 {
            ids.append(links[index].1)
            index = links[index].0
        }
        return ids.reversed()
    }
}

/// A path borrows score while spelling a hint and pays it back on any
/// mismatch, including EOS. A completed whole phrase earns one bonus per hold.
struct VocabularyBias {
    private struct Node {
        var edges = [Int: Int]()
        var credit = 0.0
        var complete = 0.0
    }
    private var nodes = [Node()]
    private var boundaries: Set<Int> = []
    private var display = [(words: [String], text: String)]()
    private var maximumBonus = 0.0

    init(entries: [VocabularyEntry], tokenizer: HintTokenizer, tokens: [String]) {
        boundaries = Set(tokens.indices.filter { tokens[$0].hasPrefix("▁") })
        boundaries.insert(tokens.count - 1)
        for entry in entries {
            let ids = tokenizer.encode(entry.text)
            guard !ids.isEmpty, ids.count <= 24, let first = ids.first, boundaries.contains(first) else { continue }
            let words = entry.text.lowercased().split { $0 == " " || $0 == "-" }.map(String.init)
            let multi = words.count > 1
            // One-piece common words get far less weight than multiword names.
            // A selected spelling alone is weaker evidence than a prior
            // transcript correction. In particular, avoid forcing a similar
            // contact name onto a different person's introduction.
            let phraseBudget = entry.source == "Correction" ? 8.0 : 5.5
            let budget = multi ? phraseBudget : ids.count == 1 ? 1.25 : 3.5
            maximumBonus = max(maximumBonus, budget)
            var node = 0
            for (offset, id) in ids.enumerated() {
                if nodes[node].edges[id] == nil {
                    nodes[node].edges[id] = nodes.count
                    nodes.append(Node())
                }
                node = nodes[node].edges[id]!
                var fraction = ids.count == 1 ? 1 : 0.65 + 0.35 * Double(offset) / Double(ids.count-1)
                if offset == 0 && tokens[id] == "▁" { fraction = 0 }
                nodes[node].credit = max(nodes[node].credit, budget * fraction)
            }
            nodes[node].complete = max(nodes[node].complete, budget)
            display.append((words, entry.text))
        }
        display.sort { $0.words.count > $1.words.count }
    }

    // Mutate only the shortlist scores. The caller normalizes against the
    // original unboosted logits. -1 marks an already rewarded path.
    func adjust(_ logits: inout [Float], base: Int, state: Int) -> Double {
        guard state >= 0 else { return 0 }
        let node = nodes[state]
        if node.complete > 0 {
            for id in boundaries where node.edges[id] == nil {
                logits[base + id] += Float(node.complete)
            }
        } else if state != 0 {
            for (id, child) in nodes[0].edges where node.edges[id] == nil {
                logits[base + id] += Float(nodes[child].credit)
            }
        }
        for (id, child) in node.edges {
            logits[base + id] += Float(nodes[child].credit)
        }
        return node.credit
    }

    func advance(_ state: Int, by id: Int) -> Int {
        guard state >= 0 else { return -1 }
        if let next = nodes[state].edges[id] { return next }
        if nodes[state].complete > 0 && boundaries.contains(id) { return -1 }
        return nodes[0].edges[id] ?? 0
    }

    func unfinishedCredit(_ state: Int) -> Double {
        state >= 0 ? nodes[state].credit - nodes[state].complete : 0
    }

    // Each transition repays the previous credit, so any future gain
    // is bounded by a single completed hint minus the amount on loan.
    func remainingBonus(_ state: Int) -> Double {
        state < 0 ? 0 : maximumBonus - nodes[state].credit
    }

    func formatted(_ text: String) -> String {
        let words = text.split(separator: " ").map(String.init)
        let lower = words.map { $0.lowercased() }
        var rendered = [String](), index = 0
        while index < words.count {
            if let item = display.first(where: { lower[index...].starts(with: $0.words) }) {
                var value = item.text
                if index == 0 && value.lowercased() == value {
                    value = value.prefix(1).uppercased() + value.dropFirst()
                }
                rendered.append(value)
                index += item.words.count
            } else {
                rendered.append(words[index])
                index += 1
            }
        }
        return rendered.joined(separator: " ")
    }
}
