#if canImport(MLX) && !targetEnvironment(simulator)
import Foundation
import MLX
#if os(macOS)
import CryptoKit
#endif

/// Foreground-only visual Auto-AVSR. The decoder actor serializes GPU work.
/// The export folds batch normalization and the selected speaker adapter.
final class MLXReader {
    private let forward: ([MLXArray]) -> [MLXArray]
    #if os(macOS)
    private let bundledProjection: MLXArray
    private let modelFingerprint: Data
    private var replacement: (digest: Data, weight: MLXArray)?
    #endif

    init(url: URL) throws {
        let weights = Weights(arrays: try loadArrays(url: url))
        let stem = try weights.convolution("stem", [64, 7, 7, 5], stride: 2, padding: 3)
        let trunk = try (0..<8).map { try weights.residualBlock($0) }
        #if os(macOS)
        let (projectionWeight, projectionBias) = try weights.pair("projection", [768, 512])
        bundledProjection = projectionWeight
        // Immutable parameters in the same order as server/mac_adapter.py.
        // The projection itself can already contain a bundled speaker adapter.
        var fingerprint = SHA256()
        for tensor in [projectionBias, try weights.tensor("norm.weight", [768]),
                       try weights.tensor("norm.bias", [768]), try weights.tensor("ctc.bias", [5049])] {
            fingerprint.update(data: tensor.asData(access: .copy).data)
        }
        modelFingerprint = Data(fingerprint.finalize())
        #else
        let projection = try weights.linear("projection", [768, 512])
        #endif
        let layers = try (0..<12).map { try weights.encoderLayer("layers.\($0).") }
        let normalize = try weights.norm("norm")
        let ctc = try weights.linear("ctc", [5049, 768])

        // Each new clip length gets an exact graph. Temporal padding to a fixed
        // bucket would change both the attention mask and the CTC outputs.
        forward = compile(inputs: []) { (inputs: [MLXArray]) -> [MLXArray] in
            let frames = inputs[0].asType(.float32)
            let count = frames.dim(0)
            let pixels = (frames / 255 - Float(0.421)) / Float(0.165)
            let paddedFrames = padded(pixels.asType(.float16), widths: [2, 0, 0])
            let windows = stacked((0..<5).map { paddedFrames[$0..<($0 + count)] }, axis: -1)
            var x = maxPool(silu(stem(windows)))
            for block in trunk { x = block(x) }
            let features = x.asType(.float32).mean(axes: [1, 2]).asType(.float16)
            #if os(macOS)
            // A runtime input keeps the compiled graph valid across published weights.
            x = addMM(projectionBias, features, inputs[1].transposed()) * Float(768).squareRoot()
            #else
            x = projection(features) * Float(768).squareRoot()
            #endif
            for layer in layers { x = layer(x) }
            let memory = normalize(x)
            return [ctc(memory).asType(.float32), memory.asType(.float32)]
        }
    }

    #if os(macOS)
    /// Called between holds by the serial decoder. A corrupt or incompatible
    /// update leaves the last usable projection in place. Removing the file
    /// restores the bundled projection, which may itself be personalized.
    @discardableResult
    func reloadProjection(from url: URL) throws -> Bool {
        let file: FileHandle
        do {
            file = try FileHandle(forReadingFrom: url)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            let changed = replacement != nil
            replacement = nil
            return changed
        }
        defer { try? file.close() }
        let byteCount = 768 * 512 * 2
        guard let data = try file.read(upToCount: 72 + byteCount + 1),
              data.count == 72 + byteCount, data.starts(with: "LSPROJ1\0".utf8),
              data[8..<40] == modelFingerprint else { throw DecodeError.invalidResponse }
        let payload = data.dropFirst(72)
        let digest = Data(SHA256.hash(data: payload))
        guard data[40..<72] == digest else { throw DecodeError.invalidResponse }
        if replacement?.digest == digest { return false }
        guard payload.withUnsafeBytes({ bytes in
            bytes.bindMemory(to: Float16.self).allSatisfy(\.isFinite)
        }) else { throw DecodeError.invalidResponse }
        let weight = try withError { MLXArray(payload, [768, 512], type: Float16.self) }
        replacement = (digest, weight)
        return true
    }
    #endif

    func predict(_ clip: MouthClip) throws -> (logits: [Float], memory: [Float]) {
        try clip.validate()
        try Task.checkCancellation()
        let count = clip.frames.count
        var bytes = Data(capacity: count * MouthClip.frameSize)
        for frame in clip.frames { bytes.append(frame) }
        return try withError { error in
            let frames = MLXArray(bytes, [count, 88, 88], type: UInt8.self)
            #if os(macOS)
            let outputs = forward([frames, replacement?.weight ?? bundledProjection])
            #else
            let outputs = forward([frames])
            #endif
            try error.check()
            guard outputs.count == 2, outputs[0].shape == [count, 5049],
                  outputs[1].shape == [count, 768] else { throw DecodeError.modelUnavailable }
            eval(outputs)
            try error.check()
            try Task.checkCancellation()
            return (outputs[0].asArray(Float.self), outputs[1].asArray(Float.self))
        }
    }
}

private func silu(_ x: MLXArray) -> MLXArray {
    x * sigmoid(x)
}

/// 3x3 max pooling on the 44x44 NHWC stem, stride 2, one pixel of padding.
private func maxPool(_ x: MLXArray) -> MLXArray {
    let image = padded(x, widths: [0, 1, 1, 0], value: MLXArray(-Float.infinity).asType(x.dtype))
    let row = 46 * 64
    let windows = asStrided(image, [x.dim(0), 22, 22, 3, 3, 64],
                            strides: [46 * row, 2 * row, 2 * 64, row, 64, 1])
    return windows.max(axes: [3, 4])
}

private typealias Transform = (MLXArray) -> MLXArray

/// Resolve and validate every parameter once, before tracing any MLX operations.
private struct Weights {
    let arrays: [String: MLXArray]

    func tensor(_ key: String, _ shape: [Int]) throws -> MLXArray {
        guard let value = arrays[key], value.dtype == .float16, value.shape == shape else {
            throw DecodeError.modelUnavailable
        }
        return value
    }

    func pair(_ key: String, _ shape: [Int]) throws -> (MLXArray, MLXArray) {
        try (tensor(key + ".weight", shape), tensor(key + ".bias", [shape[0]]))
    }

    func linear(_ key: String, _ shape: [Int]) throws -> Transform {
        #if os(macOS)
        if let packed = arrays[key + ".weight"], packed.dtype == .uint32 {
            // The compressor packs 32-bit words along the input axis and
            // retains the original FP16 output bias separately.
            let rows = shape[0], columns = shape[1]
            guard let bits = [6, 8].first(where: { packed.shape == [rows, columns * $0 / 32] })
            else { throw DecodeError.modelUnavailable }
            let groups = [rows, columns / 64]
            let scales = try tensor(key + ".scales", groups)
            let offsets = try tensor(key + ".biases", groups)
            let bias = try tensor(key + ".bias", [rows])
            return { x in
                quantizedMM(x, packed, scales: scales, biases: offsets, groupSize: 64,
                            bits: bits, mode: .affine) + bias
            }
        }
        #endif
        let (weight, bias) = try pair(key, shape)
        return { addMM(bias, $0, weight.transposed()) }
    }

    func norm(_ key: String) throws -> Transform {
        let (weight, bias) = try pair(key, [768])
        return { MLXFast.layerNorm($0, weight: weight, bias: bias, eps: 1e-12) }
    }

    func convolution(_ key: String, _ shape: [Int], stride: IntOrPair, padding: IntOrPair) throws -> Transform {
        let (weight, bias) = try pair(key, shape)
        return { conv2d($0, weight, stride: stride, padding: padding) + bias }
    }

    func residualBlock(_ index: Int) throws -> Transform {
        let prefix = "trunk.\(index)."
        let channels = 64 << (index / 2)
        let downsample = index > 0 && index.isMultiple(of: 2)
        let input = downsample ? channels / 2 : channels
        let first = try convolution(prefix + "conv1", [channels, 3, 3, input],
                                    stride: downsample ? 2 : 1, padding: 1)
        let second = try convolution(prefix + "conv2", [channels, 3, 3, channels], stride: 1, padding: 1)
        let skip = downsample
            ? try convolution(prefix + "skip", [channels, 1, 1, input], stride: 2, padding: 0)
            : nil
        return { x in silu(second(silu(first(x))) + (skip?(x) ?? x)) }
    }

    func encoderLayer(_ prefix: String) throws -> Transform {
        let first = try feedForward(prefix, suffix: "_macaron")
        let attend = try attention(prefix)
        let convolve = try temporalConvolution(prefix)
        let second = try feedForward(prefix, suffix: "")
        let normalize = try norm(prefix + "norm_final")
        return { x in normalize(second(convolve(attend(first(x))))) }
    }

    func feedForward(_ prefix: String, suffix: String) throws -> Transform {
        let normalize = try norm(prefix + "norm_ff" + suffix)
        let up = try linear(prefix + "feed_forward" + suffix + ".w_1", [3072, 768])
        let down = try linear(prefix + "feed_forward" + suffix + ".w_2", [768, 3072])
        return { x in x + down(maximum(up(normalize(x)), 0)) * Float(0.5) }
    }

    func temporalConvolution(_ prefix: String) throws -> Transform {
        let normalize = try norm(prefix + "norm_conv")
        let first = try linear(prefix + "pointwise1", [1536, 768])
        let (kernel, bias) = try pair(prefix + "depthwise", [768, 31, 1])
        let second = try linear(prefix + "pointwise2", [768, 768])
        return { x in
            let (value, gate) = first(normalize(x)).split(axis: -1)
            let gated = (value * sigmoid(gate)).expandedDimensions(axis: 0)
            let temporal = conv1d(gated, kernel, padding: 15, groups: 768)
            return x + second(silu(temporal[0] + bias))
        }
    }

    func attention(_ prefix: String) throws -> Transform {
        let normalize = try norm(prefix + "norm_mha")
        let qkv = try linear(prefix + "qkv", [2304, 768])
        let out = try linear(prefix + "out", [768, 768])
        let u = try tensor(prefix + "u", [12, 1, 64])
        let v = try tensor(prefix + "v", [12, 1, 64])
        let positions = try tensor(prefix + "positions", [12, 64, 749])
        return { x in
            let t = x.dim(0)
            let projected = qkv(normalize(x)).reshaped(t, 3, 12, 64).transposed(1, 2, 0, 3)
            let query = projected[0]
            let relative = matmul(query + v, positions[0..., 0..., (375 - t)..<(375 + t - 1)])
            // ESPnet's relative shift selects column t-1-i+j for query i and key j.
            let shifted = asStrided(relative, [12, t, t],
                                    strides: [t * (2 * t - 1), 2 * t - 2, 1], offset: t - 1)
            let scale: Float = 1 / 8
            let result = MLXFast.scaledDotProductAttention(
                queries: (query + u).expandedDimensions(axis: 0),
                keys: projected[1].expandedDimensions(axis: 0),
                values: projected[2].expandedDimensions(axis: 0),
                scale: scale, mask: shifted.expandedDimensions(axis: 0) * scale)
            return x + out(result[0].transposed(1, 0, 2).reshaped(t, 768))
        }
    }
}
#endif
