import Foundation
import Testing
@testable import LipSyncDecoding

struct CTCSearchTests {
    @Test func quietCheckRequiresWeakEvidenceForEveryPieceInEveryFrame() {
        let quiet: [Float] = [10, 0, 0, 0, 10]
        let boundary = [Float](repeating: 0, count: 5)
        #expect(CTCSearch.lacksTokenEvidence(quiet + quiet, width: 5))
        #expect(CTCSearch.lacksTokenEvidence([Float](repeating: -1000, count: 6), width: 6))
        #expect(!CTCSearch.lacksTokenEvidence(boundary, width: 5))
        #expect(!CTCSearch.lacksTokenEvidence(quiet + boundary + quiet, width: 5))
        #expect(!CTCSearch.lacksTokenEvidence(quiet + [0, 0, 0, 1, 0], width: 5))
        #expect(!CTCSearch.lacksTokenEvidence([0, 1, 0, 0, 0] + quiet, width: 5))
    }

    @Test func quietCheckNeverVetoesFromInvalidEvidence() {
        #expect(!CTCSearch.lacksTokenEvidence([], width: 5))
        for width in [-1, 0, 1, 2, 4, 6] {
            #expect(!CTCSearch.lacksTokenEvidence([10, 0, 0, 0, 10], width: width))
        }
        for value in [Float.nan, .infinity, -.infinity] {
            #expect(!CTCSearch.lacksTokenEvidence([10, 0, value, 0, 10], width: 5))
        }
    }

    private func decode(_ rows: [[Float]], _ tokens: [String], preview: Bool = false) -> [String] {
        CTCSearch.decode(logits: rows.flatMap { $0 }, frameCount: rows.count, tokens: tokens, preview: preview)
    }

    @Test func repeatedLettersRequireABlankAndPiecesJoinBeforeCasing() {
        let tokens = ["<blank>", "▁HE", "L", "O", "▁WORLD", "'", "S", "<eos>"]
        let rows: [[Float]] = [0, 1, 1, 2, 2, 0, 2, 3, 4, 5, 6, 0].map { winner in
            tokens.indices.map { $0 == winner ? 0 : -.infinity }
        }
        for preview in [true, false] {
            #expect(decode(rows, tokens, preview: preview) == ["Hello world's"])
        }
    }

    @Test func sumsAlignmentsInsteadOfOnlyTakingTheBestPath() {
        // Two 60% blanks beat each 40% label individually. The three
        // alignments of "A" together have 64% of the probability mass.
        let tokens = ["<blank>", "▁A", "<eos>"]
        let rows = Array(repeating: [log(Float(0.6)), log(Float(0.4)), -.infinity], count: 2)
        #expect(decode(rows, tokens, preview: true).isEmpty)
        #expect(decode(rows, tokens) == ["A"])
    }

    @Test func ranksPrefixesByTheirSummedProbability() {
        let tokens = ["<blank>", "▁A", "▁B", "<eos>"]
        let rows: [[Float]] = [[-1, 2, 0.5], [1, -1, 0], [0, 0.75, 1], [-1, 1, 0]]
        // Exhaust all 81 paths using an independent CTC collapse.
        var mass: [String: Double] = [:]
        for code in 0..<81 {
            var digits = code, previous = 0, words: [String] = []
            var probability = 1.0
            for row in rows {
                let id = digits % 3
                digits /= 3
                probability *= exp(Double(row[id]))
                if id != 0 && id != previous { words.append(id == 1 ? "a" : "b") }
                previous = id
            }
            let line = words.joined(separator: " ")
            if !line.isEmpty { mass[line, default: 0] += probability }
        }
        let best = mass.sorted { $0.value > $1.value }.prefix(3).map {
            $0.key.prefix(1).uppercased() + $0.key.dropFirst()
        }
        for offset: Float in [0, 10_000, -10_000] {
            let logits = rows.map { $0.map { $0 + offset } + [-.infinity] }
            #expect(decode(logits, tokens) == best)
        }
    }

    @Test func excludesSpecialSymbolsAndDeduplicatesEquivalentText() {
        let tokens = ["<blank>", "<unk>", "▁MEET", "MEET", "▁BEAT", "▁PETE", "▁FEET", "<eos>"]
        let scores: [[Float]] = [[0, 1000, 9, 8, 7, 6, 5, 999]]
        #expect(decode(scores, tokens, preview: true) == ["Meet"])
        #expect(decode(scores, tokens) == ["Meet", "Beat", "Pete"])
    }

    @Test func rejectsInvalidShapeAndDoesNotInventTextOnSilence() {
        let tokens = ["<blank>", "▁YES", "<eos>"]
        for preview in [true, false] {
            #expect(decode([[100, -20, -20]], tokens, preview: preview).isEmpty)
            #expect(decode([], tokens, preview: preview).isEmpty)
            #expect(decode([[0, 1]], tokens, preview: preview).isEmpty)
            #expect(decode([[0, 1, 2]], [], preview: preview).isEmpty)
            #expect(decode([[-.infinity, -.infinity, -.infinity]], tokens, preview: preview).isEmpty)
            #expect(CTCSearch.decode(logits: [1], frameCount: Int.max, tokens: tokens, preview: preview).isEmpty)
        }
    }

    @Test func handlesRealisticVocabularyAndLongBlankRuns() {
        var tokens = ["<blank>", "<unk>"] + (0..<5046).map { "▁\($0)" } + ["▁YES", "<eos>"]
        tokens[3] = "▁NO"
        var logits = [Float](repeating: -.infinity, count: tokens.count * 200)
        for frame in 0..<200 {
            let winner = frame == 11 ? tokens.count - 2 : frame == 182 ? 3 : 0
            logits[frame * tokens.count + winner] = 0
        }
        for preview in [true, false] {
            let result = CTCSearch.decode(logits: logits, frameCount: 200, tokens: tokens, preview: preview)
            #expect(result == ["Yes no"])
        }
    }
}

extension CTCSearchTests {
    private func row(_ tokens: [String], scores: [Int: Float]) -> [Float] {
        tokens.indices.map { scores[$0] ?? -.infinity }
    }

    @Test func attentionBatchesAlwaysIncludeSixEqualLengthPrefixesAndOneStartToken() {
        let tokens = ["<blank>", "<unk>", "▁I", "▁WANT", "▁IT", "<eos>"]
        let sequence = [2, 3, 4, 4, 5]
        var step = 0
        let results = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 30) { batch in
            let expected = [5] + sequence.prefix(step)
            #expect(batch == Array(repeating: expected, count: 6))
            let target = sequence[step]
            step += 1
            return batch.flatMap { _ in row(tokens, scores: [target: 20]) }
        }
        #expect(results == ["I want it it"])
        #expect(step == sequence.count)
    }

    @Test func widerStudyPreservesSixRowRankerShape() {
        let tokens = ["<blank>"] + (1...10).map { "▁WORD" + String($0) } + ["<eos>"]
        var visited = Set<Int>()
        let result = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, searchWidth: 10) { batch in
            #expect(batch.count == 6)
            return batch.flatMap { history -> [Float] in
                if history.count == 1 {
                    var logits = [Float](repeating: -.infinity, count: tokens.count)
                    for index in 1...10 { logits[index] = -Float(index) }
                    return logits
                }
                visited.insert(history[1])
                return row(tokens, scores: [11: 20])
            }
        }
        #expect(visited == Set(1...10))
        #expect(!result.isEmpty)
    }

    @Test func attentionNormalizesEachRowBeforeComparingPathsAndIgnoresPaddedRows() {
        let tokens = ["<blank>", "▁MEET", "▁BEAT", "▁PETE", "▁FEET", "<eos>"]
        var calls = 0
        let results = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 10) { batch in
            calls += 1
            if calls == 1 {
                return batch.flatMap { _ in row(tokens, scores: [1: 4, 2: 3, 3: 2, 4: 1]) }
            }
            #expect(batch.prefix(4).map { $0.last! } == [1, 2, 3, 4])
            return batch.indices.flatMap { i in
                if i >= 4 { return row(tokens, scores: [1: 99_999]) }
                return row(tokens, scores: [5: Float(i) * 1_000 - 10_000])
            }
        }
        #expect(results == ["Meet", "Beat", "Pete"])
        #expect(calls == 2)
    }

    @Test func attentionPrefersBetterMeanLogProbabilityForDifferentLengths() {
        let tokens = ["<blank>", "▁A", "▁B", "▁C", "<eos>"]
        let results = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 4) { batch in
            batch.flatMap { prefix -> [Float] in
                if prefix.count == 1 { return row(tokens, scores: [1: 0.1, 2: 0]) }
                if prefix.last == 2 { return row(tokens, scores: [3: 0]) }
                return row(tokens, scores: [4: 0])
            }
        }
        #expect(results == ["B c", "A"])
    }

    @Test func attentionStopsAfterWeakCompletionsAndSkipsSpecials() {
        let tokens = ["<blank>", "<unk>", "▁HI", "▁THERE", "<eos>"]
        var calls = 0
        let results = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 64) { batch in
            calls += 1
            let scores: [Int: Float] = calls == 1 ? [0: 22, 1: 23, 2: 0] : [4: 0, 3: -20]
            return batch.flatMap { _ in row(tokens, scores: scores) }
        }
        #expect(results.first == "Hi")
        #expect(calls == 5)
    }

    @Test func attentionHandlesBudgetMalformedLogitsAndPredictionFailure() {
        let tokens = ["<blank>", "▁HI", "<eos>"]
        let result = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2) { batch in
            batch.flatMap { _ in row(tokens, scores: [1: 1]) }
        }
        #expect(result == ["Hi hi"])
        #expect(CTCSearch.attentionSearch(tokens: tokens, maxTokens: 4) { _ in [0, 0, 0] }.isEmpty)
        #expect(CTCSearch.attentionSearch(tokens: tokens, maxTokens: 4) { batch in
            batch.flatMap { _ in row(tokens, scores: [2: 0]) }
        }.isEmpty)
        #expect(throws: CancellationError.self) {
            try CTCSearch.attentionSearch(tokens: tokens, maxTokens: 4) { _ in throw CancellationError() }
        }
    }
}

extension CTCSearchTests {
    @Test func jointWeightIsNineToOneAndLogitsAreShiftInvariant() {
        let tokens = ["<blank>", "▁A", "▁B", "<eos>"]
        // Attention favors A by 0.5 log units. B must win CTC by more than 4.5.
        for offset: Float in [0, 10000, -10000] {
            for advantage: Float in [4, 5] {
                let ctc = row(tokens, scores: [1: offset, 2: offset + advantage])
                let result = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc) { batch in
                    batch.flatMap { prefix in
                        row(tokens, scores: prefix.count == 1 ? [1: offset + 0.5, 2: offset] : [3: 1])
                    }
                }
                #expect(result == (advantage == 4 ? ["A", "B"] : ["B", "A"]))
            }
        }
    }

    @Test func jointSearchRequiresABlankBeforeARepeatedToken() {
        let tokens = ["<blank>", "▁A", "▁B", "<eos>"]
        for path in [[1, 1, 1], [1, 0, 1], [1, 2, 1]] {
            let ctc = path.flatMap { row(tokens, scores: [$0: 0]) }
            let result = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 4, ctcLogits: ctc) { batch in
                batch.flatMap { _ in row(tokens, scores: [1: 0, 2: 0, 3: 0]) }
            }
            let expected = path[1] == 0 ? "A a" : path[1] == 1 ? "A" : "A b a"
            #expect(result == [expected])
        }
    }

    @Test func jointEOSUsesExactLabelProbabilityAcrossAllFrames() {
        let tokens = ["<blank>", "▁A", "▁B", "<eos>"]
        // All valid paths start with A. Only 1% of them end there. An EOS scored
        // as an unconstrained prefix would incorrectly prefer the shorter path.
        let ctc = row(tokens, scores: [1: 0]) + row(tokens, scores: [0: log(0.01), 2: log(0.99)])
        let result = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 3, ctcLogits: ctc) { batch in
            batch.flatMap { prefix -> [Float] in
                switch prefix.count {
                case 1: return row(tokens, scores: [1: 0])
                case 2: return row(tokens, scores: [2: 0, 3: 0.3])
                default: return row(tokens, scores: [3: 0])
                }
            }
        }
        #expect(result == ["A b", "A"])
    }

    @Test func jointScoreSumsAllAlignmentsAndDoesNotDoubleCountPrefixes() {
        let tokens = ["<blank>", "▁A", "▁B", "<eos>"]
        // With identical attention scores for terminating after one label,
        // compare CTC alignment sums against an independent enumeration.
        let rows: [[Float]] = [[0, 1, 2], [2, 0, -1], [-1, 2, 1], [1, 0.75, 0]]
        var masses = [0.0, 0.0, 0.0]
        for code in 0..<81 {
            var digits = code, previous = 0, ids = [Int]()
            var probability = 1.0
            for frame in rows {
                let id = digits % 3
                digits /= 3
                probability *= exp(Double(frame[id]))
                if id != 0 && id != previous { ids.append(id) }
                previous = id
            }
            if ids.count == 1 { masses[ids[0]] += probability }
        }
        let ctc = rows.flatMap { $0 + [-Float.infinity] }
        let result = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc) { batch in
            batch.flatMap { prefix in
                row(tokens, scores: prefix.count == 1 ? [1: 0, 2: 0] : [3: 0])
            }
        }
        #expect(result == (masses[1] > masses[2] ? ["A", "B"] : ["B", "A"]))
    }

    @Test func jointSearchRejectsMalformedCTCBeforePrediction() {
        let tokens = ["<blank>", "▁A", "<eos>"]
        for invalid: [Float] in [[], [0, 1], [0, .nan, 1], [-.infinity, -.infinity, -.infinity]] {
            let lines = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: invalid) { _ in
                Issue.record("Invalid CTC must not launch the decoder")
                return []
            }
            #expect(lines.isEmpty)
        }
    }
}

extension CTCSearchTests {
    @Test func draftsCanFinishWhileReleaseContinuesScoringAlternates() {
        let tokens = ["<blank>", "▁HELLO", "▁THERE", "<eos>"]
        func run(draft: Bool) -> ([String], Int) {
            var calls = 0
            let outputs = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 5, draft: draft) { batch in
                calls += 1
                return batch.flatMap { prefix -> [Float] in
                    switch prefix.count {
                    case 1: return row(tokens, scores: [1: 0])
                    case 2: return row(tokens, scores: [3: 0, 2: -2])
                    default: return row(tokens, scores: [3: 0])
                    }
                }
            }
            return (outputs, calls)
        }
        let live = run(draft: true), final = run(draft: false)
        #expect(live.0 == ["Hello"])
        #expect(live.1 == 2)
        #expect(final.1 > live.1)
        #expect(final.0 == ["Hello", "Hello there"])
    }
}

extension CTCSearchTests {
    @Test func jointSearchStopsOnlyAfterThreeDistinctLinesAreSettled() {
        func run(_ stop: Bool, duplicate: Bool, reward: Double = 0) -> ([String], Int) {
            let tokens = ["<blank>", "▁A", "▁B", duplicate ? "▁a" : "▁C", "▁D", "<eos>"]
            var calls = 0
            let ctc = [Float](repeating: 0, count: tokens.count * 8)
            let result = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 6, ctcLogits: ctc,
                tokenReward: reward, stopWhenSettled: stop) { batch in
                calls += 1
                return batch.flatMap { prefix in
                    if prefix.count == 1 { return row(tokens, scores: [1: 0, 2: -0.1, 3: -0.2]) }
                    if prefix.count == 2 { return row(tokens, scores: [5: 0, 4: -8]) }
                    return row(tokens, scores: [5: 0])
                }
            }
            return (result, calls)
        }
        for duplicate in [false, true] {
            let old = run(false, duplicate: duplicate)
            let new = run(true, duplicate: duplicate)
            #expect(new.0 == old.0)
            #expect(new.0.count == 3)
            #expect(new.1 == (duplicate ? 3 : 2))
            #expect(old.1 == 3)
        }
        #expect(run(true, duplicate: false, reward: 0.1).1 == 3)
    }
}

extension CTCSearchTests {
    @Test func unfinishedPersonalHintCanStillPassThreeCompletedLines() {
        let tokens = ["<blank>", "▁A", "▁B", "▁C", "▁MEET", "▁JANE", "▁HILL", "<eos>"]
        let hints = VocabularyBias(entries: [VocabularyEntry(text: "Jane Hill", source: "Correction")],
                                   tokenizer: HintTokenizer(tokens: tokens, scores: nil), tokens: tokens)
        func run(_ stop: Bool) -> [String] {
            CTCSearch.attentionSearch(tokens: tokens, maxTokens: 6,
                ctcLogits: [Float](repeating: 0, count: tokens.count * 7), bias: hints,
                ctcWeight: 0, stopWhenSettled: stop) { batch in
                batch.flatMap { prefix -> [Float] in
                    if prefix.count == 1 { return row(tokens, scores: [1: 0, 2: -0.1, 3: -0.2, 4: -6]) }
                    if prefix.last == 4 { return row(tokens, scores: [5: 0]) }
                    if prefix.last == 5 { return row(tokens, scores: [6: 0]) }
                    return row(tokens, scores: [7: 0])
                }
            }
        }
        #expect(run(false).first == "Meet Jane Hill")
        #expect(run(false) == run(true))
    }
}

extension CTCSearchTests {
    @Test func weakIntermediateEndingsMustNotDiscardTheWinningContinuation() {
        let tokens = ["<blank>", "▁PLEASE", "▁WAIT", "▁FOR", "▁THE", "▁BUS", "▁HERE", "<eos>"]
        let eos = tokens.count - 1
        func scores(_ best: Int, alt: Int = 0, weight: Float = -24) -> [Float] {
            var row = Array(repeating: Float(-24), count: tokens.count)
            row[alt] = weight
            row[best] = 0
            return row
        }
        let ctc = (0..<75).flatMap { frame in
            frame % 12 == 6 ? scores(1 + frame / 12, weight: -1) : scores(0)
        }
        func decode(_ stop: Bool) -> ([String], Int) {
            var calls = 0
            let result = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 75, ctcLogits: ctc,
                                                  stopWhenSettled: stop) { batch in
                calls += 1
                let index = batch[0].count - 1
                let end: Float = index < 2 ? -24 : index == 2 ? -1 : -17
                let row = index < 6 ? scores(index + 1, alt: eos, weight: end) : scores(eos)
                return batch.flatMap { _ in row }
            }
            return (result, calls)
        }
        let full = decode(false), bounded = decode(true)
        #expect(bounded.0.first == "Please wait for the bus here")
        #expect(bounded.0 == full.0)
        #expect(bounded.1 < full.1)
        #expect(full.1 >= 70)
    }
}

extension CTCSearchTests {
    private func languageLogProbs(_ scores: [Double]) -> [Float] {
        let normalizer = log(scores.reduce(0.0) { $0 + exp($1) })
        return scores.map { Float($0 - normalizer) }
    }

    @Test func languageWeightAppliesOnceToTheTokenAndItsEnding() {
        let tokens = ["<blank>", "▁A", "▁B", "<eos>"]
        let ctc = row(tokens, scores: [1: 0, 2: 1.5])
        // A leads visually by 0.9 * 0.5 - 0.1 * 1.5 = 0.3. B gains 0.75
        // from the first language score and another 0.25 on EOS. The two
        // ending rows are permutations, so their normalizers cancel.
        for weight in [0.299999, 0.300001] {
            var visual = [[[Int]]]()
            var language = [[[Int]]]()
            let result = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc,
                languageWeight: weight, language: { batch in
                    language.append(batch)
                    return batch.flatMap { prefix in
                        if prefix.count == 1 { return languageLogProbs([-2, -0.75, 0, -2]) }
                        return languageLogProbs(prefix.last == 1 ? [0, -2, -2, -0.25] : [-0.25, -2, -2, 0])
                    }
                }) { batch in
                    visual.append(batch)
                    return batch.flatMap { prefix in
                        row(tokens, scores: prefix.count == 1 ? [1: 0.5, 2: 0] : [3: 0])
                    }
                }
            #expect(result == (weight < 0.3 ? ["A", "B"] : ["B", "A"]))
            #expect(language == visual)
            #expect(language == [Array(repeating: [3], count: 6),
                                 [[3, 1], [3, 2]] + Array(repeating: [3, 1], count: 4)])
        }
    }

    @Test func languageCanRescueTheNinthVisualChoiceButCannotIntroduceTheTenth() {
        let tokens = ["<blank>", "<unk>"] + (1...10).map { "▁W\($0)" } + ["<eos>"]
        let ctc = [Float](repeating: 0, count: tokens.count)
        var scores = [Double](repeating: -12, count: tokens.count)
        scores[11] = 0
        scores[10] = -1
        let guidance = languageLogProbs(scores)
        let result = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc,
            languageWeight: 0.3, language: { batch in batch.flatMap { _ in guidance } }) { batch in
                batch.flatMap { prefix -> [Float] in
                    if prefix.count > 1 { return row(tokens, scores: [12: 0]) }
                    // Neither special symbol consumes a visual shortlist slot.
                    return [100, 100] + (1...10).map { -Float($0) / 10 } + [-.infinity]
                }
            }
        #expect(result == ["W9", "W1", "W2"])
    }

    @Test func languageRejectsMalformedRowsAndClampsSmallPositiveRoundoff() {
        let tokens = ["<blank>", "▁A", "▁B", "<eos>"]
        let ctc = [Float](repeating: 0, count: tokens.count)
        let count = tokens.count * 6
        func run(_ guidance: [Float]) -> [String] {
            CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc,
                languageWeight: 0.3, language: { batch in
                    if batch[0].count == 1 { return batch.flatMap { _ in languageLogProbs([0, 0, 0, 0]) } }
                    return guidance
                }) { batch in
                    batch.flatMap { prefix in
                        row(tokens, scores: prefix.count == 1 ? [1: 0.000001, 2: 0] : [3: 0])
                    }
                }
        }
        var values = Array(repeating: languageLogProbs([-100, -100, -100, 0]), count: 6).flatMap { $0 }
        #expect(run([]).isEmpty)
        #expect(run(Array(values.dropLast())).isEmpty)
        #expect(run(values + [0]).isEmpty)
        // Both rows predict EOS with near certainty. Tiny positive roundoff
        // in B's ending must never earn enough credit to pass A.
        values[tokens.count + 3] = 0.00005
        #expect(run(values) == ["A", "B"])
        for bad in [Float(0.00011), 1, .infinity, -.infinity, .nan] {
            for index in [3, count - 1] {
                var invalid = values
                invalid[index] = bad
                #expect(run(invalid).isEmpty)
            }
        }
    }

    @Test func languageErrorsPropagateAndZeroWeightPreservesVisualSearch() throws {
        let tokens = ["<blank>", "▁A", "▁B", "<eos>"]
        let ctc = row(tokens, scores: [1: 0, 2: 1])
        func predict(_ batch: [[Int]]) -> [Float] {
            batch.flatMap { prefix in row(tokens, scores: prefix.count == 1 ? [1: 0, 2: 0] : [3: 0]) }
        }
        let baseline = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc, predict: predict)
        let disabled = try CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc,
            languageWeight: 0, language: { _ in throw CancellationError() }, predict: predict)
        #expect(baseline == ["B", "A"])
        #expect(disabled == baseline)
        #expect(throws: CancellationError.self) {
            try CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc,
                languageWeight: 0.3, language: { histories in
                    if histories[0].count == 2 { throw CancellationError() }
                    return histories.flatMap { _ in languageLogProbs([0, 0, 0, 0]) }
                }, predict: predict)
        }
    }

    @Test func languageRequiresSupportedWeightAndJointReleaseBeforeCallingEitherModel() {
        let tokens = ["<blank>", "▁A", "<eos>"]
        let ctc: [Float] = [0, 1, 0]
        func forbidden(_ inputs: [[Int]]) -> [Float] {
            Issue.record("Invalid language settings must not invoke either model")
            return []
        }
        for weight in [Double.nan, -.infinity, .infinity, -0.01, 1.01] {
            let result = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc,
                languageWeight: weight, language: forbidden, predict: forbidden)
            #expect(result.isEmpty)
        }
        #expect(CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc,
            languageWeight: 0.3, predict: forbidden).isEmpty)
        #expect(CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc, draft: true,
            languageWeight: 0.3, language: forbidden, predict: forbidden).isEmpty)
        #expect(CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc, searchWidth: 7,
            languageWeight: 0.3, language: forbidden, predict: forbidden).isEmpty)
        #expect(CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2,
            languageWeight: 0.3, language: forbidden, predict: forbidden).isEmpty)
    }
}

extension CTCSearchTests {
    @Test func strongEmptyEvidenceIsFinalAndRankerFailureAllowsFallback() {
        let tokens = ["<blank>", "<unk>", "▁YES", "▁NO"] + Array(repeating: "▁OTHER", count: 5044) + ["<eos>"]
        let eos = tokens.count - 1
        var frame = [Float](repeating: -24, count: tokens.count)
        frame[0] = 0
        let ctc = Array(repeating: frame, count: 75).flatMap { $0 }
        var initial = [Float](repeating: -24, count: tokens.count)
        initial[eos] = 0
        initial[2] = -8
        initial[3] = -9
        var calls = 0
        let result = CTCSearch.attentionResult(tokens: tokens, maxTokens: 76, ctcLogits: ctc) { batch in
            calls += 1
            return batch.flatMap { _ in initial }
        }
        #expect(result == .silence)
        #expect(calls == 1)
        #expect((result.accepted ?? ["Fallback"]) == [])
        let failed = CTCSearch.attentionResult(tokens: tokens, maxTokens: 76, ctcLogits: ctc) { _ in [0] }
        #expect(failed == .unavailable)
        #expect(failed.accepted == nil)
        #expect(throws: CancellationError.self) {
            try CTCSearch.attentionResult(tokens: tokens, maxTokens: 76, ctcLogits: ctc) { _ in
                throw CancellationError()
            }
        }
    }

    @Test func greedyBlanksAloneNeverVetoAShortReading() {
        let tokens = ["<blank>", "▁YES", "<eos>"]
        func run(_ label: [Float], first: Float, draft: Bool = false) -> CTCSearch.AttentionResult {
            let ctc = label.flatMap { row(tokens, scores: [0: 0, 1: $0]) }
            #expect(CTCSearch.decode(logits: ctc, frameCount: label.count, tokens: tokens, preview: true).isEmpty)
            return CTCSearch.attentionResult(tokens: tokens, maxTokens: 6, ctcLogits: ctc, draft: draft) { batch in
                batch.flatMap { prefix in row(tokens, scores: prefix.count == 1 ? [1: first, 2: 0] : [2: 0]) }
            }
        }
        let quiet = [Float](repeating: -24, count: 5)
        #expect(run(quiet, first: -8) == .silence)
        #expect(run(quiet, first: -8, draft: true) == .readings(["Yes"]))
        #expect(run(quiet, first: -1) == .readings(["Yes"]))
        #expect(run(quiet, first: 3) == .readings(["Yes"]))
        #expect(run([-24, -24, -2, -24, -24], first: -8) == .readings(["Yes"]))
        // Each frame is over 99.9% blank, but their joint blank probability is lower.
        #expect(run(Array(repeating: -8, count: 5), first: -8) == .readings(["Yes"]))
    }

    private func denseSearch(labels: Int, frames: Int, budget: Int? = nil) -> (CTCSearch.AttentionResult, Int) {
        let tokens = ["<blank>", "▁A", "▁B", "<eos>"]
        let ctc = (0..<frames).flatMap { index -> [Float] in
            var frame = [Float](repeating: -24, count: 4)
            frame[0] = index < labels ? -1 : 0
            if index < labels { frame[1 + index % 2] = 0 }
            return frame
        }
        var calls = 0
        let limit = budget ?? CTCSearch.attentionBudget(frames: frames, draft: false)
        let result = CTCSearch.attentionResult(tokens: tokens, maxTokens: limit, ctcLogits: ctc) { batch in
            let index = batch[0].count - 1
            #expect(index == calls && index < 96)
            calls += 1
            var step = [Float](repeating: -24, count: tokens.count)
            step[3] = index < labels ? -5 : 0
            if index < labels { step[1 + index % 2] = 0 }
            return batch.flatMap { _ in step }
        }
        return (result, calls)
    }

    @Test func releaseLeavesRoomForEOSWhenEveryFrameHasALabel() {
        #expect(CTCSearch.attentionBudget(frames: 5, draft: true) == 5)
        #expect(CTCSearch.attentionBudget(frames: 375, draft: false) == 96)
        for count in [5, 95] {
            let (result, calls) = denseSearch(labels: count, frames: count)
            let expected = "A" + String(repeating: " b a", count: count / 2)
            #expect(result.accepted?.first == expected)
            #expect(calls == count + 1)
        }
    }

    @Test func unresolvedHistoryAtTheLimitCannotInsertAPartialReading() {
        for frames in [96, 375] {
            let (result, calls) = denseSearch(labels: 96, frames: frames, budget: Int.max)
            #expect(calls == 96)
            #expect(result == .incomplete)
            #expect(result.accepted == [])
        }
    }

    @Test func historyLimitAccountsForOnlyTheCreditStillPossible() {
        let tokens = ["<blank>", "▁A", "▁B", "▁C", "▁D", "<eos>"]
        let hints = VocabularyBias(entries: [VocabularyEntry(text: "C D", source: "Correction")],
                                   tokenizer: HintTokenizer(tokens: tokens, scores: nil), tokens: tokens)
        func run(frames: Int, gap: Float, bias: VocabularyBias? = nil, reward: Double = 0) -> CTCSearch.AttentionResult {
            var calls = 0
            let result = CTCSearch.attentionResult(tokens: tokens, maxTokens: 96,
                ctcLogits: [Float](repeating: 0, count: frames * tokens.count), bias: bias,
                ctcWeight: 0, tokenReward: reward, stopWhenSettled: false) { batch in
                    calls += 1
                    let scores: [Int: Float] = calls == 2 ? [5: 0, 2: -gap] : [1 + (calls - 1) % 2: 0]
                    return batch.flatMap { _ in row(tokens, scores: scores) }
                }
            #expect(calls == 96)
            return result
        }
        // Only EOS remains after 96 labels in 96 frames. No new hint is possible.
        #expect(run(frames: 96, gap: 3, bias: hints) == .readings(["A"]))
        #expect(run(frames: 100, gap: 3, bias: hints) == .incomplete)
        #expect(run(frames: 100, gap: 20, bias: hints) == .readings(["A"]))
        // The live path trails by 0.1 but can still earn another 0.4.
        #expect(run(frames: 100, gap: 9.6, reward: 0.1) == .incomplete)
    }
}

extension CTCSearchTests {
    @Test func savedSentenceUsesEveryAlignmentAndTheActualTokenization() throws {
        // Four symbols, including blank and end. At uniform logits the
        // number of paths collapsing to A is 6, AA is 1, and AB is 5.
        let logits = [Float](repeating: 0, count: 12)
        let a = try #require(CTCSearch.evidence(logits: logits, width: 4, saved: [1], top: [1,1]))
        #expect(abs(a.cost + log(6.0)) < 1e-10)
        #expect(abs(a.gap + log(6.0)) < 1e-10)
        let shifted: [Float] = Array(repeating: 40, count: 4) + Array(repeating: -12, count: 8)
        let b = try #require(CTCSearch.evidence(logits: shifted, width: 4, saved: [1,2], top: [1]))
        #expect(abs(b.cost + log(5.0)/2) < 1e-10)
        #expect(abs(b.gap - log(6.0/5)/2) < 1e-10)
        for label in [[],[0],[3],[-1],[4],[1,1,1]] {
            #expect(CTCSearch.evidence(logits: logits, width: 4, saved: label, top: [2]) == nil)
        }
        #expect(CTCSearch.evidence(logits: [0,.nan,0,0], width: 4, saved: [2], top: [1]) == nil)
        #expect(CTCSearch.evidence(logits: logits, width: 0, saved: [1], top: [2]) == nil)
        let tokenizer = HintTokenizer(tokens: ["<blank>","▁I","'M","▁IN","▁A","▁BUS","<eos>"], scores: nil)
        #expect(tokenizer.sentence("I’m in a bus, in a bus!") == [1,2,3,4,5,3,4,5])
        #expect(tokenizer.sentence("I'm in a taxi").isEmpty)
        #expect(tokenizer.sentence("é i").isEmpty)
        #expect(tokenizer.sentence("..").isEmpty)
    }
}
