#if os(macOS)
import Foundation

/// An optional, read-only pass over the visual candidates. Never generate
/// text, rescore personal corrections or undo edits made by the first pass.
enum FluencySelection {
    static func warmUp() {
        guard MaskedFluency.shared != nil else { return }
        FluencyGuard.warmUp()
    }

    static func refine(_ result: DecodeResult, using score: ([String]) throws -> [Double]) -> DecodeResult {
        guard !result.mock, result.original == nil, !result.text.isEmpty, !Task.isCancelled else { return result }
        let choices = [result.text] + result.alternatives.prefix(2).filter {
            FluencyGuard.accepts(result.text, $0)
        }
        guard choices.count > 1, let values = try? score(choices), values.count == choices.count,
              values.allSatisfy(\.isFinite), !Task.isCancelled else { return result }
        // Same word-count adjustment and strict margin as the CPU study.
        let adjusted = zip(choices, values).map { text, value in
            value + 4 * Double(text.split(whereSeparator: \.isWhitespace).count)
        }
        guard let index = adjusted.indices.max(by: { adjusted[$0] < adjusted[$1] }),
              adjusted[index] - adjusted[0] > 8 else { return result }
        let selected = choices[index]
        var alternatives = [result.text]
        if let other = result.alternatives.prefix(2).first(where: { $0 != selected && $0 != result.text }) {
            alternatives.append(other)
        }
        return DecodeResult(text: selected, alternatives: alternatives, mock: false, original: result.text)
    }
}
#endif
