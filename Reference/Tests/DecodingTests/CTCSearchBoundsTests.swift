import Foundation
import Testing
@testable import LipSyncDecoding

extension CTCSearchTests {
    @Test func realisticJointRejectsBadNormalizers() {
        let tokens = ["<blank>", "▁A"] + Array(repeating: "▁B", count: 5046) + ["<eos>"]
        var row = [Float](repeating: -.infinity, count: tokens.count)
        row[0] = 1
        row[1] = 2
        for value in [Float.nan, Float.infinity] {
            for idx in [0, 1, 119, 4096, 5048] {
                var bad = row
                bad[idx] = value
                let output = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 1, ctcLogits: bad) { _ in
                    Issue.record("Invalid CTC values should abort")
                    return []
                }
                #expect(output.isEmpty)
            }
        }
    }

    @Test func seventhAttentionChoiceCanRecoverAfterBeamFills() {
        let tokens = ["<blank>", "▁A", "▁B", "▁C", "▁D", "▁E", "▁F", "▁G", "▁H", "▁I", "<eos>"]
        var ctc = [Float](repeating: -100, count: tokens.count)
        ctc[7] = 0
        let result = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc) { batch in
            batch.flatMap { prefix -> [Float] in
                var row = [Float](repeating: -.infinity, count: tokens.count)
                if prefix.count == 1 {
                    for id in 1...9 { row[id] = -Float(id) * 0.2 }
                } else {
                    row[tokens.count - 1] = 0
                }
                return row
            }
        }
        #expect(result == ["G", "A", "B"])
    }

    @Test func manyTiedAttentionScoresRetainTokenOrder() {
        let tokens = ["<blank>", "▁A", "▁B", "▁C", "▁D", "▁E", "▁F", "▁G", "▁H", "▁I", "▁J", "<eos>"]
        let ctc = [Float](repeating: 0, count: tokens.count)
        let output = CTCSearch.attentionSearch(tokens: tokens, maxTokens: 2, ctcLogits: ctc) { batch in
            batch.flatMap { prefix -> [Float] in
                var row = [Float](repeating: prefix.count == 1 ? 0 : -.infinity, count: tokens.count)
                row[tokens.count - 1] = prefix.count == 1 ? -.infinity : 0
                return row
            }
        }
        #expect(output == ["A", "B", "C"])
    }
}
