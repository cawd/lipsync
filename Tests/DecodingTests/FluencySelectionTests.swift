#if os(macOS)
import Foundation
import Testing
@testable import LipSyncDecoding

struct FluencySelectionTests {
    let current = "Would you put the dishes in the zinc"
    let better = "Would you put the dishes in the sink"

    @Test func strictMarginAndOriginalRetained() {
        guard FluencyGuard.accepts(current, better) else { return }
        let input = DecodeResult(text: current, alternatives: [better, "Another option"], mock: false)
        let changed = FluencySelection.refine(input) { texts in
            #expect(texts == [current, better])
            return [-17, -8]
        }
        #expect(changed.text == better)
        #expect(changed.original == current)
        #expect(changed.alternatives == [current, "Another option"])
        for scores in [[-100.0], [-16, -8], [-19, Double.nan], [-17, -18]] {
            #expect(FluencySelection.refine(input) { _ in scores }.text == current)
        }
        #expect(FluencySelection.refine(input) { _ in throw DecodeError.invalidFrames }.text == current)
    }

    @Test func skipsCorrectionsAndProtectedCandidates() {
        for input in [
            DecodeResult(text: current, alternatives: [better], mock: true),
            DecodeResult(text: current, alternatives: [better], mock: false, original: "Personal"),
            DecodeResult(text: "My name is parker smith", alternatives: ["My name is martin smith"], mock: false),
            DecodeResult(text: "The train goes north today", alternatives: ["The train goes south today"], mock: false),
            DecodeResult(text: "The price will decrease tomorrow", alternatives: ["The price will increase tomorrow"], mock: false),
            DecodeResult(text: "We have made the payment", alternatives: ["We havent made the payment"], mock: false)
        ] {
            let result = FluencySelection.refine(input) { _ in
                Issue.record("A protected result reached the scorer")
                return []
            }
            #expect(result.text == input.text)
        }
    }
}
#endif
