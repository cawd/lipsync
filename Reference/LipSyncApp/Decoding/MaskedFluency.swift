#if os(macOS)
import CoreML
import Foundation

/// CPU-only BERT Mini scoring. No generation, text persistence or network access.
/// Synchronous, so call it off the main actor. A single caller owns the Core ML
/// model and its prediction buffers at a time.
final class MaskedFluency: @unchecked Sendable {
    static let shared: MaskedFluency? = {
        guard let model = Bundle.main.url(forResource: "LipMasked", withExtension: "mlmodelc"),
              let vocabulary = Bundle.main.url(forResource: "LipMasked", withExtension: "txt")
        else { return nil }
        return MaskedFluency(modelURL: model, vocabularyURL: vocabulary)
    }()

    private enum Failure: Error { case unsupportedInput, invalidPrediction }
    private let vocabulary: [String: Int32]
    private let model: MLModel
    private let temporaryModel: URL?
    private let lock = NSLock()

    init?(modelURL: URL, vocabularyURL: URL) {
        guard let contents = try? Data(contentsOf: vocabularyURL) else { return nil }
        var words = [String: Int32](minimumCapacity: 30_522)
        let lines = contents.split(separator: 10)
        guard lines.count == 30_522 else { return nil }
        for (index, bytes) in lines.enumerated() {
            words[String(decoding: bytes, as: UTF8.self)] = Int32(index)
        }
        guard words["[PAD]"] == 0, words["[UNK]"] == 100, words["[CLS]"] == 101,
              words["[SEP]"] == 102, words["[MASK]"] == 103 else { return nil }
        vocabulary = words
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        var compiled: URL?
        do {
            if modelURL.pathExtension == "mlpackage" {
                compiled = try MLModel.compileModel(at: modelURL)
            }
            model = try MLModel(contentsOf: compiled ?? modelURL, configuration: configuration)
            temporaryModel = compiled
        } catch {
            if let compiled { try? FileManager.default.removeItem(at: compiled) }
            return nil
        }
    }

    deinit {
        if let temporaryModel { try? FileManager.default.removeItem(at: temporaryModel) }
    }

    /// Sum of masked WordPiece natural log probabilities in input order.
    /// No length adjustment. Invalid or oversized inputs fail the entire batch.
    func scores(_ texts: [String]) throws -> [Double] {
        lock.lock()
        defer { lock.unlock() }
        try Task.checkCancellation()
        let sentences = try texts.map(tokenize)
        var result = Array(repeating: 0.0, count: sentences.count)
        // Each inference row is one copy of a sentence with one piece masked.
        // Limit the large output projection to 64 positions at a time.
        var rows: [(sentence: Int, position: Int)] = []
        for (index, sentence) in sentences.enumerated() {
            for position in 1..<(sentence.count - 1) {
                rows.append((index, position))
                if rows.count == 64 {
                    try predict(sentences, rows, into: &result)
                    rows.removeAll(keepingCapacity: true)
                }
            }
        }
        if !rows.isEmpty { try predict(sentences, rows, into: &result) }
        return result
    }

    private func predict(_ sentences: [[Int32]], _ rows: [(sentence: Int, position: Int)],
                         into result: inout [Double]) throws {
        try Task.checkCancellation()
        try autoreleasepool {
            let width = rows.reduce(0) { max($0, sentences[$1.sentence].count) }
            let height = NSNumber(value: rows.count)
            let ids = try MLMultiArray(shape: [height, NSNumber(value: width)], dataType: .int32)
            let labels = try MLMultiArray(shape: [height], dataType: .int32)
            ids.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, strides in
                labels.withUnsafeMutableBufferPointer(ofType: Int32.self) { targets, labelStrides in
                    for (i, row) in rows.enumerated() {
                        let pieces = sentences[row.sentence]
                        for j in 0..<width {
                            buffer[i * strides[0] + j * strides[1]] =
                                j == row.position ? 103 : (j < pieces.count ? pieces[j] : 0)
                        }
                        targets[i * labelStrides[0]] = pieces[row.position]
                    }
                }
            }
            let input = try MLDictionaryFeatureProvider(dictionary: ["ids": ids, "labels": labels])
            let output = try model.prediction(from: input)
            try Task.checkCancellation()
            guard let values = output.featureValue(for: "logp")?.multiArrayValue,
                  values.count == rows.count else { throw Failure.invalidPrediction }
            for (index, row) in rows.enumerated() {
                let value = values[index].doubleValue
                guard value.isFinite, value <= 0 else { throw Failure.invalidPrediction }
                result[row.sentence] += value
            }
        }
    }

    /// Uncased English BERT basic tokenization followed by greedy WordPiece.
    private func tokenize(_ text: String) throws -> [Int32] {
        guard text.utf8.count <= 2048 else { throw Failure.unsupportedInput }
        var tokens: [Int32] = [101]
        var word = ""
        func finishWord() {
            guard !word.isEmpty else { return }
            defer { word.removeAll(keepingCapacity: true) }
            if let id = vocabulary[word] {
                tokens.append(id)
                return
            }
            let pieces = Array(word.unicodeScalars)
            guard pieces.count <= 100 else { tokens.append(100); return }
            let count = tokens.count
            var start = 0
            while start < pieces.count {
                var end = pieces.count
                while end > start {
                    let suffix = String(String.UnicodeScalarView(pieces[start..<end]))
                    if let id = vocabulary[start == 0 ? suffix : "##" + suffix] {
                        tokens.append(id)
                        break
                    }
                    end -= 1
                }
                guard end > start else {
                    tokens.removeLast(tokens.count - count)
                    tokens.append(100)
                    return
                }
                start = end
            }
        }

        for c in text.lowercased().decomposedStringWithCanonicalMapping.unicodeScalars {
            if c.properties.isWhitespace {
                finishWord()
            } else if c.properties.generalCategory == .nonspacingMark || c == "\u{FFFD}"
                        || CharacterSet.controlCharacters.contains(c) {
                continue
            } else if CharacterSet.punctuationCharacters.contains(c) ||
                        (c.isASCII && !CharacterSet.alphanumerics.contains(c)) {
                finishWord()
                tokens.append(vocabulary[String(c)] ?? 100)
            } else {
                word.unicodeScalars.append(c)
            }
        }
        finishWord()
        guard (2...129).contains(tokens.count) else { throw Failure.unsupportedInput }
        tokens.append(102)
        return tokens
    }
}
#endif
