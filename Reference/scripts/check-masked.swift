import Foundation

/// stdin/stdout JSON lines. Accepts only the existing transcript and alternatives.
@main struct CheckMasked {
    static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        guard let model = MaskedFluency(modelURL: directory.appendingPathComponent("LipMasked.mlmodelc"),
                                       vocabularyURL: directory.appendingPathComponent("LipMasked.txt"))
        else { throw DecodeError.modelUnavailable }
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        while let line = readLine() {
            let inputs = try decoder.decode([DecodeResult].self, from: Data(line.utf8))
            let outputs = try inputs.map { input in
                var elapsed: Double = 0
                var failed = false
                let result = FluencySelection.refine(input) { choices in
                    let start = ContinuousClock.now
                    do {
                        let scores = try model.scores(choices)
                        let time = start.duration(to: .now).components
                        elapsed = Double(time.seconds) * 1000 + Double(time.attoseconds) / 1e15
                        return scores
                    } catch {
                        failed = true
                        throw error
                    }
                }
                if failed { throw DecodeError.invalidResponse }
                return Reading(text: result.text, ms: elapsed)
            }
            print(String(decoding: try encoder.encode(outputs), as: UTF8.self))
            fflush(stdout)
        }
    }
    struct Reading: Encodable { let text: String; let ms: Double }
}
