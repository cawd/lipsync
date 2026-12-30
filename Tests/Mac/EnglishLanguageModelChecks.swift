import Foundation

/// Companion to prime/export_lm_test.py. stdin supplies synthetic histories.
/// stdout returns full rows of native float32 log probabilities for comparison.
@main struct EnglishLanguageModelChecks {
    static func main() throws {
        let model = try EnglishLanguageModel(url: URL(fileURLWithPath: CommandLine.arguments[1]))
        let batches = try JSONDecoder().decode([[[Int]]].self, from: FileHandle.standardInput.readDataToEndOfFile())
        let root = Array(repeating: [5048], count: 6)
        precondition(batches.first == root)
        func reject(_ input: [[Int]]) {
            do {
                _ = try model.scores(input)
                fatalError("Invalid history accepted")
            } catch {}
        }
        reject(Array(root.dropLast()))
        reject(Array(repeating: [5048, 21], count: 6))
        reject(Array(repeating: [5047], count: 6))
        reject(Array(repeating: [5048] + Array(repeating: 2, count: 96), count: 6))

        var first = [Float]()
        for (step, rows) in batches.enumerated() {
            if step == 1 {
                reject(Array(repeating: [5048, 5049], count: 6))
                reject([[5048, 2]] + Array(root.dropFirst()))
            }
            if step == 2 {
                reject(Array(repeating: [5048, 4999, 2], count: 6))
            }
            let values = try model.scores(rows)
            precondition(values.count == 6 * 5049 && values.allSatisfy(\.isFinite))
            if step == 0 { first = values }
            values.withUnsafeBytes { FileHandle.standardOutput.write(Data($0)) }
        }
        model.reset()
        reject(batches.last!)
        let restarted = try model.scores(root)
        precondition(restarted == first)
    }
}
