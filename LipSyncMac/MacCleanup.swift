import Foundation

/// Only runs at release. Drafts stay on the visual reader. An absent optional
/// model, cancellation or a slow CPU leaves the first cleanup intact.
enum MacCleanup {
    static func warmUp() {
        LocalCleanup.warmUp()
        FluencySelection.warmUp()
    }

    static func clean(_ input: DecodeResult, context: String) async -> DecodeResult {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(450))
        let current = await LocalCleanup.clean(input, context: context)
        guard !Task.isCancelled, current.original == nil, !current.mock,
              !current.alternatives.isEmpty, current.text.split(whereSeparator: \.isWhitespace).count >= 5,
              ContinuousClock.now < deadline else { return current }
        let cutoff = min(deadline, ContinuousClock.now.advanced(by: .milliseconds(120)))
        let (stream, output) = AsyncStream<DecodeResult>.makeStream()
        let scorer = Task.detached(priority: .userInitiated) {
            defer { output.finish() }
            guard let model = MaskedFluency.shared, !Task.isCancelled else { return }
            let result = FluencySelection.refine(current, using: model.scores)
            if ContinuousClock.now < cutoff { output.yield(result) }
        }
        // Core ML predictions cannot be synchronously interrupted once they
        // start. Don't let a late result block insertion or reach another hold.
        let timer = Task {
            try await Task.sleep(until: cutoff, clock: .continuous)
            output.finish()
        }
        defer { timer.cancel(); scorer.cancel(); output.finish() }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next() ?? current
    }
}
