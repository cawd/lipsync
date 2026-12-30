#if os(macOS) && canImport(MLX)
import Foundation
import MLX

/// Optional public English LM for the six-path research decoder. The decoder
/// serializes access and calls reset between holds. No visual scores or beam
/// weights are applied here.
final class EnglishLanguageModel {
    private enum Failure: Error { case weights, history, scores }
    private static let depth = 16
    private static let limit = 96
    private let forward: ([MLXArray]) -> [MLXArray]
    private var cache = [MLXArray]()
    private var histories = [[Int]]()

    init(url: URL) throws {
        guard url.isFileURL else { throw Failure.weights }
        let (arrays, metadata) = try loadArraysAndMetadata(url: url)
        guard metadata["format"] == "lipsync-english-v1",
              metadata["weights_sha256"] == "c75aa39020dec98f432c8689b145d3f4cc407d4daa90a0c64202386c34f83c18",
              metadata["units_sha256"] == "29001d967ad290e28f6f1d7d47e07e314354bf67d3b1f494e936fa2fed9a9122",
              arrays.count == 5 + 12 * Self.depth else { throw Failure.weights }
        let weights = Weights(arrays: arrays)
        let table = try weights.tensor("embedding", [5049, 512])
        let blocks = try (0..<Self.depth).map { try weights.layer($0) }
        let norm = try weights.norm("norm")
        let decoder = try weights.linear("decoder", [5049, 512])

        // One graph for every step. Only the valid suffix of the fixed-width
        // cache participates in attention. The LM has no positional signal.
        forward = compile(inputs: []) { (inputs: [MLXArray]) -> [MLXArray] in
            var x = table.take(inputs[0], axis: 0)
            var updated = [MLXArray]()
            for (i, block) in blocks.enumerated() {
                let (next, state) = block(x, inputs[3 + i], inputs[1], inputs[2])
                x = next
                updated.append(state)
            }
            let logits = decoder(norm(x)).asType(.float32)
            return [logits - logits.logSumExp(axis: -1, keepDims: true)] + updated
        }
    }

    func reset() {
        histories.removeAll()
        cache.removeAll()
    }

    /// Six full prefixes including SOS. Distinct children may share a parent
    /// and padded rows can repeat. Equal histories have identical cached states.
    func scores(_ prefixes: [[Int]]) throws -> [Float] {
        try Task.checkCancellation()
        guard prefixes.count == 6, let length = prefixes.first?.count, (1...Self.limit).contains(length),
              prefixes.allSatisfy({ $0.count == length && $0.first == 5048 }) else { throw Failure.history }
        var parents = [Int]()
        var tokens = [Int]()
        for prefix in prefixes {
            guard let token = prefix.last, (0..<5049).contains(token) else { throw Failure.history }
            tokens.append(token)
            if length == 1 {
                parents.append(0)
            } else if let row = histories.firstIndex(where: { $0.elementsEqual(prefix.dropLast()) }) {
                parents.append(row)
            } else {
                throw Failure.history
            }
        }
        return try withError { error in
            let mask = (0..<Self.limit).map { $0 < Self.limit - length ? -Float16.infinity : 0 }
            var inputs = [MLXArray(tokens), MLXArray(parents), MLXArray(mask, [1, 1, 1, Self.limit])]
            if length == 1 {
                let empty = MLXArray.zeros([2, 6, 8, Self.limit, 64], dtype: .float16)
                inputs.append(contentsOf: repeatElement(empty, count: Self.depth))
            } else {
                inputs.append(contentsOf: cache)
            }
            let outputs = forward(inputs)
            try error.check()
            guard outputs.count == Self.depth + 1, outputs[0].shape == [6, 5049] else { throw Failure.scores }
            eval(outputs)
            try error.check()
            try Task.checkCancellation()
            let scores = outputs[0].asArray(Float.self)
            guard scores.allSatisfy(\.isFinite) else { throw Failure.scores }
            histories = prefixes
            cache = Array(outputs.dropFirst())
            return scores
        }
    }

    private struct Weights {
        let arrays: [String: MLXArray]

        func tensor(_ key: String, _ shape: [Int]) throws -> MLXArray {
            guard let value = arrays[key], value.dtype == .float16, value.shape == shape else {
                throw Failure.weights
            }
            return value
        }

        func linear(_ key: String, _ shape: [Int]) throws -> (MLXArray) -> MLXArray {
            let w = try tensor(key + ".weight", shape)
            let b = try tensor(key + ".bias", [shape[0]])
            return { addMM(b, $0, w.transposed()) }
        }

        func norm(_ key: String) throws -> (MLXArray) -> MLXArray {
            let w = try tensor(key + ".weight", [512])
            let b = try tensor(key + ".bias", [512])
            return { MLXFast.layerNorm($0, weight: w, bias: b, eps: 1e-12) }
        }

        func layer(_ index: Int) throws -> (MLXArray, MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray) {
            let key = "layers.\(index)."
            let qkv = try linear(key + "qkv", [1536, 512])
            let out = try linear(key + "out", [512, 512])
            let normAttention = try norm(key + "norm_mha")
            let normFF = try norm(key + "norm_ff")
            let up = try linear(key + "up", [2048, 512])
            let down = try linear(key + "down", [512, 2048])
            return { x, previous, parents, mask in
                let projected = qkv(normAttention(x)).reshaped(6, 3, 8, 1, 64).transposed(1, 0, 2, 3, 4)
                let history = previous.take(parents, axis: 1)
                let state = concatenated([history[0..., 0..., 0..., 1...], projected[1...]], axis: 3)
                let attention = MLXFast.scaledDotProductAttention(
                    queries: projected[0], keys: state[0], values: state[1], scale: 1 / 8, mask: mask)
                let y = x + out(attention.reshaped(6, 512))
                return (y + down(maximum(up(normFF(y)), 0)), state)
            }
        }
    }
}
#endif
