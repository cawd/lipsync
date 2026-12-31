// Run from the checkout, without starting the app or reading user data:
// xcrun swiftc -O -parse-as-library LipSyncApp/Decoding/{LipDecoder,LocalCleanup}.swift scripts/check-cleaner.swift -o /tmp/lipsync-cleaner-check
// /tmp/lipsync-cleaner-check
import Foundation

/// Synthetic holdout. Present each pair both ways so a positional preference
/// cannot masquerade as a useful correction. No camera, clips or saved phrases.
@main struct CleanupCheck {
    static func main() async {
        guard LocalCleanup.isAvailable else {
            print("On-device language model unavailable. No benchmark run.")
            exit(2)
        }
        let pairs = [
            ("Please put the dishes in the zinc", "Please put the dishes in the sink"),
            ("I can smell freshly baked thread", "I can smell freshly baked bread"),
            ("She tied her shoes in a bowl", "She tied her shoes in a bow"),
            ("He climbed the latter to the roof", "He climbed the ladder to the roof"),
            ("We watched the sunset from the peach", "We watched the sunset from the beach"),
            ("The museum is closed for pear work", "The museum is closed for repair work"),
            ("I need a new pare of glasses", "I need a new pair of glasses"),
            ("Please enter your pass word to sign in", "Please enter your password to sign in"),
            ("They are waiting in the hotel hobby", "They are waiting in the hotel lobby"),
            ("Could you water the pants on the balcony", "Could you water the plants on the balcony"),
            ("The dentist checked my tea for cavities", "The dentist checked my teeth for cavities"),
            ("The cat curled up on the coach", "The cat curled up on the couch")
        ]
        var fixed = 0, damaged = 0, latencies = [Double]()
        for keep in [false, true] {
            for (bad, good) in pairs {
                LocalCleanup.warmUp()
                try? await Task.sleep(for: .milliseconds(250))
                let input = DecodeResult(text: keep ? good : bad, alternatives: [keep ? bad : good], mock: false)
                let start = ContinuousClock.now
                let result = await LocalCleanup.clean(input, context: "")
                let duration = start.duration(to: .now).components
                latencies.append(Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15)
                let correct = result.text.trimmingCharacters(in: .punctuationCharacters) == good
                if keep && !correct { damaged += 1 }
                if !keep && correct { fixed += 1 }
            }
        }
        latencies.sort()
        print("Corrected \(fixed)/\(pairs.count) mistakes, changed \(damaged)/\(pairs.count) correct readings incorrectly.")
        print("Median \(Int(latencies[latencies.count / 2])) ms, p95 \(Int(latencies[latencies.count * 95 / 100])) ms.")
    }
}
