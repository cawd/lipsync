import Foundation
import Testing
@testable import LipSyncDecoding

struct VisualPhraseMatcherTests {
    // Orthogonal motion patterns give a known cosine similarity for exact
    // alignments. Different dwell times exercise the warping path.
    private func signature(_ order: [Int] = Array(0..<8),
                           dwell: [Int] = Array(repeating: 9, count: 8),
                           similarity: Float = 1) throws -> VisualSignature {
        var states: [Float] = []
        for (index, duration) in zip(order, dwell) {
            var row = [Float](repeating: 0, count: 768)
            row[index] = similarity
            row[index + 384] = (1 - similarity * similarity).squareRoot()
            for _ in 0..<duration { states += row }
        }
        return try #require(VisualSignature(states: states))
    }

    @Test func acceptsDifferentPacingEvenWhenDecoderTextIsUnrelated() throws {
        let sample = try signature()
        let query = try signature(dwell: [12, 16, 12, 8, 12, 16, 8, 12])
        let score = VisualPhraseMatcher.similarity(sample, query)
        #expect(score > 0.9)
        #expect(abs(score - VisualPhraseMatcher.similarity(query, sample)) < 0.00001)
        #expect(VisualPhraseMatcher.match(query, examples: [(sample, "On my way!")],
                                        candidates: ["All right"]) == "On my way!")
    }

    @Test func aSingletonCannotOverwriteAnUnrelatedOrPartiallyChangedMessage() throws {
        let example = try signature()
        let unrelated = try signature(Array(8..<16))
        let changed = try signature([0, 1, 2, 3, 4, 5, 6, 9])
        let reversed = try signature(Array((0..<8).reversed()))
        let veryShort = try signature(dwell: Array(repeating: 3, count: 8))
        for query in [unrelated, changed, reversed, veryShort] {
            #expect(VisualPhraseMatcher.match(query, examples: [(example, "See you today")],
                                             candidates: ["See you tomorrow"]) == nil)
        }
        #expect(VisualPhraseMatcher.match(unrelated, examples: [(example, "See you today")],
                                         candidates: ["See you today"]) == nil)
        #expect(VisualPhraseMatcher.match(example, examples: [], candidates: []) == nil)
    }

    @Test func duplicateLabelsDoNotCompeteAndConflictingCorrectionsAbstain() throws {
        let query = try signature()
        let neighbor = try signature(similarity: 0.96)
        let duplicates = [(query, "Send it."), (neighbor, "SEND IT!")]
        #expect(VisualPhraseMatcher.match(query, examples: duplicates, candidates: []) == "Send it.")
        for other in [query, neighbor] {
            let ambiguous = duplicates + [(other, "End it")]
            #expect(VisualPhraseMatcher.match(query, examples: ambiguous, candidates: ["Send it"]) == nil)
            #expect(VisualPhraseMatcher.match(query, examples: ambiguous.reversed(), candidates: []) == nil)
        }
    }

    @Test func onlyExactCandidateSupportCanRelaxTheAbsoluteThreshold() throws {
        let query = try signature()
        let example = try signature(similarity: 0.74)
        let examples = Array(repeating: (example, "Back soon"), count: 10)
        #expect(VisualPhraseMatcher.match(query, examples: examples, candidates: ["Back later"]) == nil)
        #expect(VisualPhraseMatcher.match(query, examples: examples,
                                         candidates: ["Back later", "BACK SOON."]) == "Back soon")
        let weak = try signature(similarity: 0.55)
        #expect(VisualPhraseMatcher.match(query, examples: [(weak, "Back soon")],
                                         candidates: ["Back soon"]) == nil)
    }

    @Test func quantizedStoragePreservesSimilarityAndRejectsInvalidRecords() throws {
        let sample = try signature(dwell: [9, 12, 9, 6, 12, 12, 9, 8], similarity: 0.86)
        let encoded = try JSONEncoder().encode(sample)
        #expect(encoded.count < 26_000)
        let loaded = try JSONDecoder().decode(VisualSignature.self, from: encoded)
        #expect(VisualPhraseMatcher.similarity(loaded, sample) > 0.999)
        for data in [Data(), Data(repeating: 128, count: 768 * 24)] {
            let malformed = try JSONSerialization.data(withJSONObject: [
                "frames": 50, "samplesV1": data.base64EncodedString()
            ])
            #expect(throws: DecodingError.self) {
                _ = try JSONDecoder().decode(VisualSignature.self, from: malformed)
            }
        }
    }

    @Test func rejectsFlatNonfiniteAndIncompleteInputs() {
        for count in [0, 4 * 768, 21 * 768 + 1, 376 * 768, 20 * 768] {
            #expect(VisualSignature(states: Array(repeating: 0.3, count: count)) == nil)
        }
        var invalid = [Float](repeating: 0.5, count: 20 * 768)
        invalid[320] = .nan
        #expect(VisualSignature(states: invalid) == nil)
        invalid[320] = .infinity
        #expect(VisualSignature(states: invalid) == nil)
    }
}

extension VisualPhraseMatcherTests {
    @Test func aNameNeedsItsOwnEvidence() throws {
        let intro = (try signature(Array(8..<16)), "Hello my name is Rowan Miles")
        let a = (try signature(similarity: 0.66), "Rowan Miles")
        let b = (try signature(similarity: 0.58), "Rowan Miles")
        let competing = (try signature(similarity: 0.64), "Ron Smith")
        let query = try signature()
        #expect(VisualPhraseMatcher.repeatedName(query, examples: [intro, a]) == nil)
        #expect(VisualPhraseMatcher.repeatedName(query, examples: [a, b]) == nil)
        #expect(VisualPhraseMatcher.repeatedName(query, examples: [intro, a, b]) == "Rowan Miles")
        #expect(VisualPhraseMatcher.repeatedName(query, examples: [intro, a, b, competing]) == nil)
    }
}

extension VisualPhraseMatcherTests {
    @Test func moderateMatchCanOnlySupplyAnEditingSuggestion() throws {
        let query = try signature()
        let sample = try signature(similarity: 0.66)
        let stored = "Please bring your book to school tomorrow"
        let beams = ["Please put this box at school today"]
        let examples = [(sample,stored)]
        #expect(VisualPhraseMatcher.match(query, examples: examples, candidates: beams) == nil)
        #expect(VisualPhraseMatcher.suggestion(query, examples: examples, candidates: beams) == stored)
        #expect(VisualPhraseMatcher.suggestion(query, examples: examples, candidates: [stored]) == nil)
        #expect(VisualPhraseMatcher.suggestion(query, examples: examples,
            candidates: ["Please bring your book to school today"]) == nil)
        #expect(VisualPhraseMatcher.suggestion(query, examples: examples,
            candidates: ["Please do not bring this to school", stored]) == nil)
        #expect(VisualPhraseMatcher.suggestion(query, examples: examples,
            candidates: ["Please take 30 to school", stored]) == nil)
        #expect(VisualPhraseMatcher.suggestion(query, examples: examples, candidates: ["A different sentence"]) == nil)
        let rival = try signature(similarity: 0.60)
        #expect(VisualPhraseMatcher.suggestion(query, examples: examples + [(rival,"Please walk to school")],
                                              candidates: beams) == nil)
        let short = try signature(dwell: Array(repeating: 4, count: 8))
        #expect(VisualPhraseMatcher.suggestion(short, examples: examples, candidates: beams) == nil)
    }
}

extension VisualPhraseMatcherTests {
    @Test func sharedMotionCannotReverseIntentOrChangeAmounts() throws {
        let query = try signature()
        let cases = [
            ("Please send the package", "Please do not send the package"),
            ("I can meet today", "I can’t meet today"),
            ("Don't call him back", "Call him back"),
            ("We have fifteen minutes", "We have fifty minutes"),
            ("Pay twenty dollars today", "Pay thirty dollars today"),
            ("Meet at 5:30", "Meet at 5:15"),
            ("Send 25 dollars", "Send 250 dollars"),
            ("Bring three boxes", "Bring the boxes")
        ]
        for (saved, current) in cases {
            // Even a perfect visual score and an exact alternative cannot
            // authorize replacing the top reading across a meaning conflict.
            let paths = [current,saved]
            #expect(VisualPhraseMatcher.match(query, examples: [(query,saved)], candidates: paths) == nil)
            #expect(VisualPhraseMatcher.suggestion(query, examples: [(query,saved)], candidates: paths) == nil)
        }
        let saved = "Don't call Jane at five."
        #expect(VisualPhraseMatcher.match(query, examples: [(query,saved)],
                                          candidates: ["Don’t call jane at five"]) == saved)
        #expect(VisualPhraseMatcher.match(query, examples: [(query,saved)],
                                          candidates: ["Don’t call June at five", saved]) == nil)
    }

    @Test func sharedTemplatesCannotSupplyAnUnheardName() throws {
        typealias N = VisualPhraseMatcher.Neighbor
        let examples = [
            ("Okay, Morgan, where should we meet today?", "Okay where should we meet today"),
            ("Hey Casey could we get together after work", "Dad could we get together after work"),
            ("hey casey can you get the door", "hey sam can you get the door"),
            ("so, alex, can you take care of that", "so could you help me with this"),
            ("Ari, can you help me in the kitchen", "Dad can you come into the kitchen"),
            ("Please send the file to Alice", "Please send the file to Tim")
        ]
        for (saved, heard) in examples {
            let match = N(phrase: saved, score: 0.97, ratio: 1)
            #expect(VisualPhraseMatcher.match([match], frames: 84, candidates: [heard, saved]) == nil)
            let decision = VisualPhraseMatcher.recover([match], frames: 84, top: heard,
                                                       evidence: { _,_ in (2.5, 1.0) })
            #expect(decision?.automatic != true)
        }
        let full = N(phrase: "Hey Robin can you help me tomorrow", score: 0.64, ratio: 1)
        #expect(VisualPhraseMatcher.recover([full], frames: 84, top: "robin could we get lunch soon",
                                           evidence: { _,_ in (2.5, 1.0) })?.automatic == true)
        #expect(!PersonalNames.unconfirmedReference(in: "My name is Morgan Davis", top: "This is Martin"))
        #expect(!PersonalNames.unconfirmedReference(in: "Morgan Davis", top: "Martin Smith"))
        #expect(!PersonalNames.unconfirmedReference(in: "Could I have a minute", top: "Hello there"))
    }
}

extension VisualPhraseMatcherTests {
    @Test func recoveryUsesIndependentEvidenceAndProtectsNearMisses() throws {
        typealias N = VisualPhraseMatcher.Neighbor
        let label = "Please meet at the front desk"
        let first = N(phrase: label, score: 0.62, ratio: 0.95)
        let base = "A place made for you"
        let good: VisualPhraseMatcher.Evidence = { _,_ in (3,1) }
        let bad: VisualPhraseMatcher.Evidence = { _,_ in (7,5) }
        func recover(_ rows: [N], top: String = "A place made for you",
                     alternatives: [String] = []) -> Bool? {
            VisualPhraseMatcher.recover(rows, frames: 50, top: top, alternatives: alternatives, evidence: good)?.automatic
        }
        #expect(recover([first]) == true)
        #expect(recover([first], top: "Please meet at the back desk") == nil)
        #expect(recover([first], top: "Please meet at the desk") == nil)
        #expect(recover([first], top: "Please meet at the front reception desk") == nil)
        #expect(recover([first], alternatives: ["Please meet at the back desk"]) == false)
        #expect(recover([first], top: "My name is somebody else") == nil)
        #expect(recover([first], top: "Please do not go") == nil)
        #expect(recover([first], top: "Call me in five minutes") == nil)
        #expect(recover([first], top: "I won’t make it") == nil)
        #expect(recover([N(phrase: "Meet at the desk", score: 0.65, ratio: 0.9)]) == false)
        #expect(VisualPhraseMatcher.recover([first], frames: 23, top: base, evidence: good) == nil)
        #expect(VisualPhraseMatcher.recover([first], frames: 50, top: base, evidence: bad) == nil)
        #expect(VisualPhraseMatcher.recover([first], frames: 50, top: base, evidence: { _,_ in nil }) == nil)
        #expect(recover([first,N(phrase: "rival", score: 0.60, ratio: 1)]) == nil)
        let weak = N(phrase: label, score: 0.54, ratio: 0.75)
        let rivals = (0..<5).map { N(phrase: String($0), score: 0.4, ratio: 1) }
        #expect(recover([weak]) == nil)
        #expect(recover([weak] + rivals.dropLast()) == false)
        #expect(recover([weak] + rivals) == true)
    }

    @Test func weakRelativeMatchNeedsAWordFromThisHold() {
        typealias N = VisualPhraseMatcher.Neighbor
        let winner = N(phrase: "Please meet at the front desk", score: 0.60, ratio: 0.82)
        let other = (0..<5).map { N(phrase: "Other message \($0)", score: 0.46, ratio: 0.9) }
        func result(_ cost: Double, _ top: String, _ alt: [String] = []) -> Bool? {
            VisualPhraseMatcher.recover([winner] + other, frames: 77, top: top,
                alternatives: alt, evidence: { _,_ in (cost, 1.2) })?.automatic
        }
        #expect(result(4.2, "At the store now") == false)
        #expect(result(4.2, "On the waterfront") == false)
        #expect(result(4.2, "The FRONT, near here") == true)
        #expect(result(4.2, "At the store now", ["I left my desk"]) == true)
        #expect(result(4.2, "At the store now", ["Indoor store", "Soon", "At my desk"]) == false)
        #expect(result(4.2, "At the store now", ["Please meet at the back desk"]) == false)
        #expect(result(3.5, "At the store now") == true)
        #expect(result(4.2, "Never visit the front desk") == nil)
        let decisive = N(phrase: winner.phrase, score: 0.65, ratio: winner.ratio)
        #expect(VisualPhraseMatcher.recover([decisive] + other, frames: 77,
                top: "At the store now", evidence: { _, _ in (4.2, 1.2) })?.automatic == true)
    }

    @Test func clearVisualLeadRequiresMultipleRivalsAndIndependentFrameSupport() {
        typealias N = VisualPhraseMatcher.Neighbor
        let phrase = "Please meet by the front entrance"
        let other = "I will let you know"
        let winner = N(phrase: phrase, score: 0.51, ratio: 0.81)
        let rivals = (1...5).map { N(phrase: "Other message \($0)", score: 0.37, ratio: 0.9) }
        func verdict(_ neighbors: [N], cost: Double = 5.3, top: String? = nil,
                     alternative: String = "") -> Bool? {
            VisualPhraseMatcher.recover(neighbors, frames: 78, top: top ?? other,
                                        alternatives: [alternative], evidence: { _, _ in (cost, 4.4) })?.automatic
        }
        let all = [winner] + rivals
        #expect(verdict(all) == false)
        #expect(verdict([N(phrase: phrase, score: 0.57, ratio: 0.81)] + rivals, cost: 4.4) != true)
        #expect(verdict(all, cost: 6.01) != true)
        #expect(verdict([winner] + rivals.dropLast()) != true)
        #expect(verdict([N(phrase: phrase, score: 0.49, ratio: 0.81)] + rivals) != true)
        #expect(verdict(all, top: "I will not let you know") == nil)
        #expect(verdict(all, alternative: "Please meet by the rear entrance") != true)
        #expect(verdict([N(phrase: "See you at lunch", score: 0.51, ratio: 0.81)] + rivals) != true)
    }
}
