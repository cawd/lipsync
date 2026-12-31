import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// The model can choose an existing phrase and a sentence ending. It never writes the transcript.
enum LocalCleanup {
    // Formatting runs after ranking so an uppercase I cannot suppress scoring
    // or turn a cosmetic edit into a saved correction.
    static func capitalizingPronouns(_ text: String) -> String {
        let forms: Set<Substring> = ["i", "i'm", "i'll", "i've", "i'd", "i’m", "i’ll", "i’ve", "i’d"]
        return text.split(separator: " ", omittingEmptySubsequences: false).map { token -> String in
            let stem = token.dropLast(token.reversed().prefix { ".,?!".contains($0) }.count)
            guard forms.contains(stem) else { return String(token) }
            return "I" + token.dropFirst()
        }.joined(separator: " ")
    }

    static func present(_ result: DecodeResult, personalized: Bool) -> DecodeResult {
        guard !personalized, !result.mock else { return result }
        return DecodeResult(text: capitalizingPronouns(result.text),
                            alternatives: result.alternatives.map(capitalizingPronouns),
                            mock: false, original: result.original)
    }

    static func separator(after previous: String, before next: String) -> String {
        guard let left = previous.last, let right = next.first,
              !left.isWhitespace, !right.isWhitespace,
              !".,?!:;)]}".contains(right), !"([{".contains(left) else { return "" }
        return " "
    }

    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) { return SystemLanguageModel.default.isAvailable }
        #endif
        return false
    }

    private static let instructions = """
    You are proofreading a text message. Choose the correct word in context. Answer with only the option letter.
    """

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    private final class PreparedSession: @unchecked Sendable {
        static let shared = PreparedSession()
        private let lock = NSLock()
        private var prepared: LanguageModelSession?

        // Prewarm the exact session used at release. Never reuse a session
        // containing a previous message, even if generation was cancelled.
        func prepare() {
            lock.withLock {
                if prepared == nil {
                    let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
                    session.prewarm()
                    prepared = session
                }
            }
        }

        func take() -> LanguageModelSession {
            lock.withLock {
                defer { prepared = nil }
                return prepared ?? LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
            }
        }
    }
    #endif

    static func warmUp() {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *), isAvailable { PreparedSession.shared.prepare() }
        #endif
    }

    static func clean(_ result: DecodeResult, context: String) async -> DecodeResult {
        await choose(result, context: context) { prompt in
            #if canImport(FoundationModels)
            if #available(iOS 26.0, macOS 26.0, *), isAvailable {
                let session = PreparedSession.shared.take()
                try Task.checkCancellation()
                let options = GenerationOptions(temperature: 0, maximumResponseTokens: 1)
                return try await session.respond(to: prompt, options: options).content
            }
            #endif
            return ""
        }
    }

    static func choose(
        _ result: DecodeResult, context: String,
        timeout: Duration = .milliseconds(450),
        generate: @escaping @Sendable (String) async throws -> String
    ) async -> DecodeResult {
        guard !Task.isCancelled, !result.mock, result.original == nil,
              !result.text.isEmpty, result.text.utf8.count <= 1024 else { return result }
        let base = filtered(result.text)
        guard !base.isEmpty else { return result }
        let fallback = replacing(result, with: base)
        guard timeout > .zero, !base.contains(where: \.isNewline) else { return fallback }
        let source = base.split(separator: " ")
        var choices = [base]
        var gap: Range<Int>?
        var options = [String]()
        let alternatives = result.alternatives.prefix(2).filter { $0.utf8.count <= 1024 }.map(filtered)
        for candidate in alternatives {
            guard !choices.contains(candidate),
                  let edit = eligibleEdit(source, candidate.split(separator: " ")),
                  gap == nil || gap == edit.range else { continue }
            // A different reading may disagree somewhere else but corroborate
            // this word. Match from either end to allow an earlier word split.
            let head = source.prefix(edit.range.upperBound)
            let tail = source.suffix(from: edit.range.lowerBound)
            guard !alternatives.contains(where: { other in
                guard other != candidate else { return false }
                let tokens = other.split(separator: " ")
                return tokens.starts(with: head) || tokens.suffix(tail.count).elementsEqual(tail)
            }) else { continue }
            if gap == nil {
                gap = edit.range
                options.append(source[edit.range].joined(separator: " "))
            }
            choices.append(candidate)
            options.append(edit.replacement)
        }
        // Ask only about the differing span. The rest of the sentence is
        // shared context. The model can never invent a word or splice beams.
        guard let gap else { return fallback }
        var sentence = source
        sentence.replaceSubrange(gap, with: ["____"])
        let labels = ["A", "B", "C"]
        var lines = [sentence.joined(separator: " ")]
        if !context.isEmpty, let bytes = try? JSONEncoder().encode(String(context.suffix(240))) {
            lines.insert("Preceding text: " + String(decoding: bytes, as: UTF8.self), at: 0)
        }
        for (label, option) in zip(labels, options) {
            lines.append(label + ": " + (option.isEmpty ? "(omit)" : option))
        }
        let prompt = lines.joined(separator: "\n") + "\nBest:"
        guard prompt.utf8.count <= 4096 else { return fallback }
        guard let reply = await boundedReply(prompt, timeout: timeout, generate: generate),
              !Task.isCancelled else { return Task.isCancelled ? result : fallback }
        let code = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let label = code.first, let slot = labels.firstIndex(of: String(label)),
              choices.indices.contains(slot), ["", ".", "?"].contains(String(code.dropFirst())) else { return fallback }
        var text = choices[slot]
        if code.count == 2, let last = text.last, last.isLetter || last.isNumber {
            text += code.dropFirst()
        }
        return replacing(result, with: text, selected: choices[slot])
    }

    // Task groups wait for a cancelled child even when the provider ignores
    // cancellation. Finish this single-reply channel independently at deadline.
    private static func boundedReply(
        _ prompt: String, timeout: Duration,
        generate: @escaping @Sendable (String) async throws -> String
    ) async -> String? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let (stream, output) = AsyncStream<String>.makeStream()
        let inference = Task {
            defer { output.finish() }
            guard !Task.isCancelled, let reply = try? await generate(prompt),
                  !Task.isCancelled, ContinuousClock.now < deadline else { return }
            output.yield(reply)
        }
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            inference.cancel()
            output.finish()
        }
        defer { timer.cancel(); inference.cancel(); output.finish() }
        return await withTaskCancellationHandler {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        } onCancel: {
            inference.cancel()
            timer.cancel()
            output.finish()
        }
    }

    private static func filtered(_ text: String) -> String {
        collapseLoops(removeStutters(text))
    }

    private static func replacing(_ result: DecodeResult, with text: String, selected: String? = nil) -> DecodeResult {
        guard text != result.text else { return result }
        var alternatives = [result.text]
        if let other = result.alternatives.prefix(2).first(where: {
            $0.utf8.count <= 1024 && $0 != result.text && $0 != text && filtered($0) != (selected ?? text)
        }) {
            alternatives.append(other)
        }
        return DecodeResult(text: text, alternatives: alternatives, mock: false, original: result.text)
    }

    // Preserve expressive repetitions, names, numbers and legitimate doubles like "had had".
    private static let stutters: Set<String> = [
        "a", "an", "the", "to", "of", "in", "at", "on", "for", "from", "with", "and", "or",
        "i", "we", "you", "it", "they", "he", "she", "my", "our", "your", "is", "are", "was", "were"
    ]

    private static func removeStutters(_ text: String) -> String {
        var words: [Substring] = []
        for token in text.split(separator: " ") {
            if let last = words.last, (token == "I" || stutters.contains(String(token))),
               last.lowercased() == token.lowercased() { continue }
            words.append(token)
        }
        return words.joined(separator: " ")
    }

    // Collapse adjacent duplicate phrases locally. Only a small
    // vocabulary can be deleted, so a repeated name, amount, date or negation survives.
    private static let loopWords = stutters.union([
        "I", "can", "could", "will", "would", "should", "have", "be", "been", "am",
        "need", "want", "think", "going", "go", "get", "let", "me", "know", "see",
        "about", "there", "here", "this", "what", "when", "where", "how", "do", "just"
    ])

    private static func collapseLoops(_ text: String) -> String {
        var kept: [Substring] = []
        for word in text.split(separator: " ") {
            kept.append(word)
            for span in 2...5 where kept.count >= 2 * span {
                let tail = kept.suffix(span)
                let prior = kept.dropLast(span).suffix(span)
                if tail.allSatisfy({ loopWords.contains(String($0)) }),
                   tail.elementsEqual(prior, by: { $0.lowercased() == $1.lowercased() }) {
                    kept.removeLast(span)
                    break
                }
            }
        }
        return kept.joined(separator: " ")
    }

    // Short homophones and viseme pairs for which spelling distance is unreliable.
    private static let confusions: [Set<String>] = [
        ["back", "pack"], ["buy", "by", "bye"], ["pin", "bin"],
        ["park", "bark"], ["pay", "bay"], ["big", "pig"], ["ball", "mall"],
        ["need", "neat"], ["meet", "meat"], ["here", "hear"], ["there", "their", "they're"],
        ["your", "you're"], ["its", "it's"], ["see", "sea"], ["too", "to"]
    ]

    private static func eligibleEdit(_ source: [Substring], _ target: [Substring])
        -> (range: Range<Int>, replacement: String)? {
        let lower = " " + source.joined(separator: " ").lowercased() + " "
        if [" name is ", " named ", " call me ", " this is ", " i'm ", " i’m ", " i am "]
            .contains(where: lower.contains) { return nil }
        let start = zip(source, target).prefix(while: ==).count
        let suffix = zip(source.dropFirst(start).reversed(), target.dropFirst(start).reversed())
            .prefix(while: ==).count
        let range = start..<(source.count - suffix)
        let a = source[range], b = target[start..<(target.count - suffix)]
        guard (1...2).contains(a.count), b.count <= 2,
              CleanupMeaning.allowsEdit(from: a, to: b) else { return nil }
        let replacement = b.joined(separator: " ")
        // A lone final preposition may be intentional ("who is it for").
        if start >= 2, b.isEmpty, suffix == 0,
           let last = a.last, ["the", "a", "an", "um", "uh"].contains(last),
           a.count == 1 || ["to", "for", "of", "in", "at", "with"].contains(source[start]) {
            return (range, replacement)
        }
        guard start > 0, start + suffix >= 2, !b.isEmpty,
              !["ask", "call", "tell", "text", "meet", "email", "message", "dear", "hello", "hi",
                "hey", "mr", "mrs", "dr", "named", "visit", "contact", "invite"].contains(source[start - 1].lowercased())
        else { return nil }
        let original = a.joined(separator: " ")
        if confusions.contains(where: { $0.contains(original) && $0.contains(replacement) }) {
            return (range, replacement)
        }
        // Beyond known pairs, require stronger context and a local spelling
        // resemblance. Arbitrary insertions, dates, names, negations, digits,
        // punctuation and changes in two separate locations stay out.
        guard start + suffix >= 3, a.count == 1 || b.count == 1,
              !["to", "from", "with"].contains(source[start - 1]),
              (a + b).allSatisfy({ token in token.utf8.allSatisfy { (97...122).contains($0) } }) else { return nil }
        let lhs = a.joined(), rhs = b.joined()
        // Splitting or joining words is already a substantive edit. Require
        // identical letters across a boundary change, e.g. desk top → desktop.
        if a.count != b.count { return lhs == rhs ? (range, replacement) : nil }
        guard min(lhs.count, rhs.count) >= 3, max(lhs.count, rhs.count) <= 24 else { return nil }
        let limit = max(lhs.count, rhs.count) >= 5 ? 2 : 1
        guard abs(lhs.count - rhs.count) <= limit, spellingDistance(lhs, rhs) <= limit else { return nil }
        return (range, replacement)
    }

    private static func spellingDistance(_ lhs: String, _ rhs: String) -> Int {
        var row = Array(0...rhs.utf8.count)
        for (i, x) in lhs.utf8.enumerated() {
            let previous = row
            row = [i + 1]
            for (j, y) in rhs.utf8.enumerated() {
                row.append(min(previous[j] + (x == y ? 0 : 1), previous[j + 1] + 1, row[j] + 1))
            }
        }
        return row.last ?? 0
    }
}
