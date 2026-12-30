import Foundation

// Independent Mac-only replay of the existing visual top three. Read candidate
// strings from a pipe and return slot numbers and latency, never text. No app,
// camera, installation, network or access to stored user dictionaries.
@main struct CheckCleanupAgreement {
    struct Outcome: Encodable {
        var possible = false
        var picked = 0
        var agreed = 0
        var alternate = 0
        var milliseconds = 0.0
        var verifyMilliseconds = 0.0
        var margin: Double?
    }

    static func ms(_ start: ContinuousClock.Instant) -> Double {
        let t = start.duration(to: .now).components
        return Double(t.seconds) * 1000 + Double(t.attoseconds) / 1e15
    }

    static func slot(_ text: String, _ beams: [String]) -> Int? {
        guard let first = beams.first else { return nil }
        let n = first.split(separator: " ").count
        return beams.firstIndex { choice in
            choice.split(separator: " ").count == n &&
                [choice, choice + ".", choice + "?"].contains(text)
        }
    }

    static func probe(_ beams: [String], model: MaskedFluency) async throws -> Outcome {
        var out = Outcome()
        guard (2...3).contains(beams.count), beams.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 })
        else { return out }
        let input = DecodeResult(text: beams[0], alternatives: Array(beams.dropFirst()), mock: false)
        // Eligibility is computed before running either language model. Other
        // inputs cannot be affected by this proposed equal-length safeguard.
        for answer in ["B", "C"] {
            let result = await LocalCleanup.choose(input, context: "") { _ in answer }
            if let index = slot(result.text, beams), index > 0 {
                out.possible = true
                break
            }
        }
        guard out.possible else { return out }
        LocalCleanup.warmUp()
        let started = ContinuousClock.now
        let result = await LocalCleanup.clean(input, context: "")
        out.milliseconds = ms(started)
        guard let index = slot(result.text, beams), index > 0 else { return out }
        out.picked = index
        let verify = ContinuousClock.now
        let values = try model.scores([input.text, beams[index]])
        out.verifyMilliseconds = ms(verify)
        let margin = values[1] - values[0]
        guard margin.isFinite else { throw DecodeError.invalidResponse }
        out.margin = margin
        out.agreed = margin > 0 ? index : 0
        out.alternate = margin > 0 && ms(started) < 450 ? index : 0
        return out
    }

    static func main() async throws {
        guard CommandLine.arguments.count == 2, LocalCleanup.isAvailable else {
            throw DecodeError.modelUnavailable
        }
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        guard let model = MaskedFluency(modelURL: folder.appendingPathComponent("LipMasked.mlmodelc"),
                                       vocabularyURL: folder.appendingPathComponent("LipMasked.txt"))
        else { throw DecodeError.modelUnavailable }
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        while let line = readLine() {
            let rows = try decoder.decode([[String]].self, from: Data(line.utf8))
            guard rows.count <= 256 else { throw DecodeError.invalidResponse }
            var outputs = [Outcome]()
            for beams in rows { outputs.append(try await probe(beams, model: model)) }
            print(String(decoding: try encoder.encode(outputs), as: UTF8.self))
            fflush(stdout)
        }
    }
}
