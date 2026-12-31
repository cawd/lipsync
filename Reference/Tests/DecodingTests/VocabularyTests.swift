import Foundation
import Testing
@testable import LipSyncDecoding

struct VocabularyTests {
    @Test func storageRespectsExplicitChoicesAndMutedCorrections() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PersonalVocabulary(folder: dir)
        let edits = LocalPhrases(url: dir.appendingPathComponent("phrases.json"))
        try await edits.save(original: "my name is jen hill", phrase: "My name is Jane Hill.")
        try await edits.save(original: "meet up in foundry", phrase: "Meet up in Longmont")
        let hints = try store.entries()
        #expect(hints.map(\.text) == ["Jane Hill", "Longmont"])
        try store.remove(hints[0])
        #expect(try store.entries().map(\.text) == ["Longmont"])
        let saved = await edits.apply(to: DecodeResult(text: "My name is Jen Hill.", alternatives: [], mock: false))
        #expect(saved.text == "My name is Jane Hill.")
        try store.add(["Jane Hill", " Jane  Hill "], source: "Manual")
        #expect(try store.entries().map(\.source) == ["Manual", "Correction"])
        #expect(try store.decoderEntries(approved: ["Jane Hill", "Jane Lake"]).map(\.source) ==
                ["Correction", "Keyboard", "Correction"])
        #expect(throws: DecodeError.self) { try store.add(["Unrelated", "bad@example.com"], source: "Manual") }
        #expect(try store.entries().count == 2)
        #expect(throws: DecodeError.self) {
            try store.add((65...89).map { "Example " + String(UnicodeScalar($0)!) }, source: "Manual")
        }
        #expect(try store.entries().count == 2)
    }

    @Test func normalizationRejectsLinksLongOrMultilineSnippets() {
        for value in ["555", "hi\nthere", "one two three four five six seven", "hello.com", "", "-"] {
            #expect(PersonalVocabulary.clean(value) == nil)
        }
        #expect(PersonalVocabulary.clean("  Rose-Marie  O’Brien ") == "Rose-Marie O'Brien")
    }

    @Test func tokenizerUsesBestUnigramPath() {
        let tokens = ["<blank>", "▁MAR", "▁MARK", "K", "▁HILL", "<eos>"]
        let tokenizer = HintTokenizer(tokens: tokens, scores: [0, -1, -10, -1, -2, 0])
        #expect(tokenizer.encode("Mark Hill") == [1, 3, 4])
        #expect(tokenizer.encode("Mark Jones") == [])
    }

    @Test func partialHintIsRefundedEvenOnEndOfSentence() {
        let tokens = ["<blank>", "▁JANE", "▁HILL", "S", "▁NORTH", "<eos>"]
        let bias = VocabularyBias(entries: [VocabularyEntry(text: "Jane Hill", source: "Correction")],
                                  tokenizer: HintTokenizer(tokens: tokens, scores: nil), tokens: tokens)
        func bonus(_ path: [Int]) -> Double {
            var state = 0, total = 0.0
            for id in path {
                var scores = [Float](repeating: 0, count: tokens.count)
                total -= bias.adjust(&scores, base: 0, state: state)
                total += Double(scores[id])
                state = bias.advance(state, by: id)
            }
            return total
        }
        #expect(abs(bonus([1, 5])) < 0.001)
        #expect(abs(bonus([1, 2, 3, 5])) < 0.001)
        #expect(abs(bonus([1, 2, 4, 1, 2, 5]) - 8) < 0.001)
        #expect(bias.formatted("Meet jane hill today") == "Meet Jane Hill today")
        #expect(bias.formatted("Meet jane hills") == "Meet jane hills")
    }

    @Test func aHintCanSurviveInitialPruningButCannotOverrideArbitraryEvidence() {
        let tokens = ["<blank>", "▁JANE", "▁HILL", "▁A", "▁B", "▁C", "▁D", "▁E", "▁F", "▁G", "<eos>"]
        let bias = VocabularyBias(entries: [VocabularyEntry(text: "Jane Hill", source: "Correction")],
                                  tokenizer: HintTokenizer(tokens: tokens, scores: nil), tokens: tokens)
        func run(_ hints: VocabularyBias?, _ gap: Float) -> [String] {
            CTCSearch.attentionSearch(tokens: tokens, maxTokens: 4, bias: hints) { batch in
                batch.flatMap { prefix -> [Float] in
                    var row = [Float](repeating: -.infinity, count: tokens.count)
                    if prefix.count == 1 {
                        for id in 3...9 { row[id] = -Float(id-3) * 0.1 }
                        row[1] = -gap
                    } else if prefix.last == 1 { row[2] = 0 }
                    else { row[10] = 0 }
                    return row
                }
            }
        }
        #expect(run(nil, 4).first == "A")
        #expect(run(bias, 4).first == "Jane Hill")
        #expect(run(bias, 20).first == "A")
        let imported = VocabularyBias(entries: [VocabularyEntry(text: "Jane Hill", source: "Keyboard")],
                                      tokenizer: HintTokenizer(tokens: tokens, scores: nil), tokens: tokens)
        #expect(run(imported, 2).first == "Jane Hill")
        #expect(run(imported, 5).first == "A")
        #expect(run(bias, 5).first == "Jane Hill")
    }
}
