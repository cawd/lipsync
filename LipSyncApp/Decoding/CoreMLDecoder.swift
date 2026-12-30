import Accelerate
import CoreML
#if os(macOS)
import CryptoKit
#endif
import Foundation
#if os(iOS) && !SWIFT_PACKAGE
import LipSyncShared
#endif
#if canImport(MLX) && !targetEnvironment(simulator)
import MLX
#endif

/// The model is compiled by Xcode and runs only in the containing app.
/// One serial executor bounds memory even when release interrupts a live preview.
actor CoreMLDecoder: LipDecoder {
    private let modelURL: URL?
    private let rankerURL: URL?
    private var ranker: MLModel?
    private let vocabularyURL: URL?
    private let phrases: LocalPhrases
    private var vocabulary: [String]?
    private var fallbackReader: MLModel?
    private var tokenizer: HintTokenizer?
    private var activeEntries: [VocabularyEntry] = []
    private var activeBias: VocabularyBias?

    private func loadedTokenizer(_ pieces: [String]) -> HintTokenizer? {
        if tokenizer == nil {
            let scores = Bundle.main.url(forResource: "unigram-scores", withExtension: "json")
                .flatMap { try? JSONDecoder().decode([Double].self, from: Data(contentsOf: $0)) }
            tokenizer = HintTokenizer(tokens: pieces, scores: scores)
        }
        return tokenizer
    }

    private func bias(for entries: [VocabularyEntry]) throws -> VocabularyBias? {
        if entries == activeEntries { return activeBias }
        guard !entries.isEmpty else {
            activeEntries = []
            activeBias = nil
            return nil
        }
        let pieces = try tokens()
        guard let tokenizer = loadedTokenizer(pieces) else { return nil }
        activeBias = VocabularyBias(entries: entries, tokenizer: tokenizer, tokens: pieces)
        activeEntries = entries
        return activeBias
    }

    #if canImport(MLX) && !targetEnvironment(simulator)
    private var foreground = true
    private var metal: MLXReader?
    private var failedToLoadMetal = false
    #endif

    nonisolated static var isInstalled: Bool {
        guard Bundle.main.url(forResource: "tokens", withExtension: "json") != nil else { return false }
        #if os(macOS) && canImport(MLX)
        return Bundle.main.url(forResource: "MacReader", withExtension: "safetensors") != nil &&
            Bundle.main.url(forResource: "LipRanker", withExtension: "mlmodelc") != nil
        #else
        return Bundle.main.url(forResource: "LipReader", withExtension: "mlmodelc") != nil
        #endif
    }

    init(modelURL: URL? = Bundle.main.url(forResource: "LipReader", withExtension: "mlmodelc"),
         rankerURL: URL? = Bundle.main.url(forResource: "LipRanker", withExtension: "mlmodelc"),
         vocabularyURL: URL? = Bundle.main.url(forResource: "tokens", withExtension: "json"),
         phrases: LocalPhrases = LocalPhrases()) {
        self.modelURL = modelURL
        self.rankerURL = rankerURL
        self.vocabularyURL = vocabularyURL
        self.phrases = phrases
    }

    private func tokens() throws -> [String] {
        if let vocabulary { return vocabulary }
        guard let vocabularyURL else { throw DecodeError.modelUnavailable }
        let values = try JSONDecoder().decode([String].self, from: Data(contentsOf: vocabularyURL))
        vocabulary = values
        return values
    }

    private func cpuReader() throws -> MLModel {
        if let fallbackReader { return fallbackReader }
        guard let modelURL else { throw DecodeError.modelUnavailable }
        let model = try load(modelURL)
        fallbackReader = model
        return model
    }

    func setForeground(_ active: Bool) {
        #if canImport(MLX) && !targetEnvironment(simulator)
        foreground = active
        if !active, metal != nil {
            metal = nil
            Memory.clearCache()
        }
        #endif
    }

    #if canImport(MLX) && !targetEnvironment(simulator)
    private func metalReader() -> MLXReader? {
        guard foreground, !failedToLoadMetal else { return nil }
        if let metal { return metal }
        #if os(macOS)
        #if !SWIFT_PACKAGE
        if researchActive {
            try? selectReader(activeReader, projection: nil)
            return metal
        }
        #endif
        let name = "MacReader"
        #else
        let name = "LipReader"
        #endif
        guard let url = Bundle.main.url(forResource: name, withExtension: "safetensors") else { return nil }
        // Only one set of encoder weights should be resident at a time.
        fallbackReader = nil
        Memory.cacheLimit = 32 * 1024 * 1024
        metal = try? withError { try MLXReader(url: url) }
        failedToLoadMetal = metal == nil
        return metal
    }
    #endif

    #if os(macOS) && canImport(MLX) && !SWIFT_PACKAGE
    private var visual = VisualMemory()
    private var activeReader = MacReaderChoice.personal
    private var researchActive: Bool { activeReader != .personal }

    // Validate and warm the replacement before releasing the current reader.
    // Never carry embeddings or a projection across encoder versions.
    func selectReader(_ choice: MacReaderChoice, projection: URL?) throws {
        let url = try choice.verifiedURL()
        Memory.cacheLimit = 32 * 1024 * 1024
        let candidate = try withError { try MLXReader(url: url) }
        if choice == .personal, let projection { try candidate.reloadProjection(from: projection) }
        let blank = Data(repeating: 107, count: MouthClip.frameSize)
        let test = try candidate.predict(MouthClip(frames: Array(repeating: blank, count: 17)))
        let width = try tokens().count
        guard test.logits.count == 17 * width, test.memory.count == 17 * 768,
              test.logits.allSatisfy(\.isFinite), test.memory.allSatisfy(\.isFinite)
        else { throw DecodeError.invalidResponse }
        activeReader = choice
        metal = candidate
        failedToLoadMetal = false
        visual = VisualMemory()
    }

    @discardableResult
    func refreshProjection(at url: URL) throws -> Bool {
        guard !researchActive else { return false }
        guard let reader = metalReader() else { throw DecodeError.modelUnavailable }
        guard try reader.reloadProjection(from: url) else { return false }
        visual = VisualMemory()
        return true
    }

    /// Only completed live holds participate. Previews, the public demo and
    /// held-out model evaluation stay on their existing paths.
    func analyzeHold(_ clip: MouthClip, hints: [VocabularyEntry] = []) throws -> (beams: [String], signature: VisualSignature?) {
        var signature: VisualSignature?
        let beams = try candidates(clip, preview: false, bias: bias(for: hints),
                                   onMemory: { signature = VisualSignature(states: $0) })
        return (beams, signature)
    }

    /// Kept only through the matching step for one release. Neither the
    /// correction index nor the draft stream retains logits.
    struct MemoryReading: Sendable {
        let beams: [String]
        let signature: VisualSignature?
        let logits: [Float]
        let width: Int
        let tokenizer: HintTokenizer?

        func evidence(_ saved: String, _ top: String) -> (cost: Double, gap: Double)? {
            guard let tokenizer else { return nil }
            return CTCSearch.evidence(logits: logits, width: width,
                                      saved: tokenizer.sentence(saved), top: tokenizer.sentence(top))
        }
    }

    func memoryHold(_ clip: MouthClip, hints: [VocabularyEntry] = []) throws -> MemoryReading {
        let pieces = try tokens()
        if FrozenMouth.detected(clip.frames) {
            return MemoryReading(beams: [], signature: nil, logits: [], width: pieces.count, tokenizer: nil)
        }
        var signature: VisualSignature?
        var logits = [Float]()
        let beams = try candidates(clip, preview: false, bias: bias(for: hints),
                                   onLogits: { logits = $0 }, onMemory: { signature = VisualSignature(states: $0) })
        return MemoryReading(beams: beams, signature: beams.isEmpty ? nil : signature, logits: logits,
                             width: pieces.count, tokenizer: loadedTokenizer(pieces))
    }

    /// Never suppress speech on low confidence alone. This is a local
    /// preview experiment, shared by drafts, releases and offline replay.
    nonisolated static func isRest(_ clip: MouthClip, logits: [Float], width: Int) -> Bool {
        width > 2 && logits.count / width == clip.frames.count &&
            QuietHold.detected(clip.frames) && CTCSearch.lacksTokenEvidence(logits, width: width)
    }

    /// Start with a cheap alignment. As soon as there is sentence context,
    /// use the same local word hypotheses as release, without writing memory.
    func livePreview(_ clip: MouthClip) throws -> String? {
        guard !FrozenMouth.detected(clip.frames) else { return nil }
        if clip.frames.count < 17 { return try preview(clip) }
        let hints = (try? PersonalVocabulary().decoderEntries()) ?? []
        return try candidates(clip, preview: false, bias: bias(for: hints), draft: true).first
    }

    func decodeHold(_ clip: MouthClip) async throws -> DecodeResult {
        try await decodeHoldOptions(clip).result
    }

    // Keep a retrieved editing suggestion scoped to this hold and outside the
    // cleanup candidate list. Neither the preview nor automatic insertion sees it.
    func decodeHoldOptions(_ clip: MouthClip) async throws -> (result: DecodeResult, suggestion: String?) {
        let hints = (try? PersonalVocabulary().decoderEntries()) ?? []
        let reading = try memoryHold(clip, hints: hints)
        let beams = reading.beams, signature = reading.signature
        let replay = visual.capture(clip, signature: signature, beams: beams,
                                    evidence: MacReaderChoice.preview ? reading.evidence : nil)
        guard let top = beams.first else { throw DecodeError.server("No words detected. Try again facing the camera.") }
        let raw = DecodeResult(text: top, alternatives: Array(beams.dropFirst()), mock: false)
        let matches = PersonalNames.supported(visual.names(for: signature, text: top), by: beams)
        let strong = visual.strongMatch
        let suggestion = replay == nil ? (visual.manualSuggestion ?? visual.suggestion(for: signature, beams: beams)) : nil
        let corrected = await phrases.apply(to: raw, recognizeNames: true, visual: matches)
        // A high-confidence whole-phrase match can disambiguate two
        // different recordings that produce the same raw name or words.
        if let replay, strong { return (replay, nil) }
        if corrected.original != nil { return (corrected, nil) }
        return (replay ?? raw, suggestion)
    }

    // Used only by the headless Mac benchmark. Never load a second encoder for a live hold.
    private var studyPeer: (choice: MacReaderChoice, reader: MLXReader)?

    private var studyEnglish: EnglishLanguageModel?

    // Public English LM, headless study only. Reject stale or unrelated
    // weights before MLX opens the file. No network access or installation.
    func openStudyEnglish(at url: URL) throws {
        guard CommandLine.arguments.contains("--study-reader"), url.isFileURL else {
            throw DecodeError.invalidResponse
        }
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == "47ee70cb694c07f74f8824dd93d7b5a5d300f722e6ae6e0387f3dae9205c188e" else {
            throw DecodeError.invalidResponse
        }
        let language = try EnglishLanguageModel(url: url)
        _ = try language.scores(Array(repeating: [5048], count: 6))
        language.reset()
        studyEnglish = language
    }

    func study(_ clip: MouthClip, policy: ReaderStudy.Policy, hints: [VocabularyEntry] = []) throws -> [String] {
        guard !FrozenMouth.detected(clip.frames) else { return [] }
        guard let reader = metalReader(), let ranker else { throw DecodeError.modelUnavailable }
        let tokens = try tokens()
        let route = policy.view == .routeQuick || policy.view == .routeResearch
        let paired = route || policy.view == .withQuick || policy.view == .withResearch
        let input = paired || policy.view == .original ? clip : ReaderStudy.transform(clip, policy.view)
        var output = try reader.predict(input)
        if policy.view == .blend || paired {
            let other: MLXReader
            if paired {
                let choice: MacReaderChoice = (policy.view == .withQuick || policy.view == .routeQuick) ? .quick : .research
                if studyPeer?.choice != choice {
                    studyPeer = nil
                    let url = try choice.verifiedURL()
                    studyPeer = (choice, try withError { try MLXReader(url: url) })
                }
                guard let peer = studyPeer else { throw DecodeError.modelUnavailable }
                other = peer.reader
            } else {
                other = reader
            }
            let original = try other.predict(clip)
            guard original.logits.count == output.logits.count,
                  original.memory.count == output.memory.count else { throw DecodeError.invalidResponse }
            if route {
                if ReaderStudy.confidence(original.logits, vocabulary: tokens.count) >
                    ReaderStudy.confidence(output.logits, vocabulary: tokens.count) {
                    output = original
                }
            } else {
                output.logits = vDSP.multiply(0.5, vDSP.add(output.logits, original.logits))
                output.memory = vDSP.multiply(0.5, vDSP.add(output.memory, original.memory))
            }
        }
        if Self.isRest(clip, logits: output.logits, width: tokens.count) { return [] }
        let count = clip.frames.count
        let states = try MLMultiArray(shape: [1, NSNumber(value: count), 768], dataType: .float32)
        states.withUnsafeMutableBytes { buffer, _ in
            output.memory.withUnsafeBytes { buffer.copyMemory(from: $0) }
        }
        let english = policy.languageWeight > 0 ? studyEnglish : nil
        if policy.languageWeight > 0 && english == nil { throw DecodeError.modelUnavailable }
        english?.reset()
        defer { english?.reset() }
        let result = try attention(ranker, memory: states, tokens: tokens, frames: count, logits: output.logits,
                             bias: bias(for: hints), ctcWeight: policy.ctc, tokenReward: policy.length,
                             searchWidth: policy.searchWidth, stopWhenSettled: policy.stopWhenSettled,
                             languageWeight: policy.languageWeight, language: english?.scores)
        guard let lines = result.accepted else { throw DecodeError.invalidResponse }
        return lines
    }

    func checkSignature(_ clip: MouthClip) -> VisualSignature? {
        guard let output = try? metalReader()?.predict(clip) else { return nil }
        return VisualSignature(states: output.memory)
    }

    func clearNameSegments() {
        if !Task.isCancelled { visual.clearSegments() }
    }

    func indexCorrection(_ clip: MouthClip, phrase: String, backfill: Bool, parent: Data? = nil) {
        guard !Task.isCancelled, let reader = metalReader() else { return }
        visual.add(clip, phrase: phrase, backfill: backfill, parent: parent) {
            guard let output = try? reader.predict(clip) else { return nil }
            return VisualSignature(states: output.memory)
        }
    }
    #endif

    private func load(_ url: URL) throws -> MLModel {
        let configuration = MLModelConfiguration()
        // CPU execution also handles PiP and changing input lengths. Avoid
        // per-shape GPU compilation on the autoregressive history.
        configuration.computeUnits = .cpuOnly
        return try MLModel(contentsOf: url, configuration: configuration)
    }

    func warmUp() {
        guard !Task.isCancelled else { return }
        _ = try? tokens()
        #if canImport(MLX) && !targetEnvironment(simulator)
        if let reader = metalReader() {
            // MLX loads weights lazily. Pay the first Metal dispatch cost on
            // the decoder actor while the camera opens, before a real hold.
            let blank = Data(repeating: 107, count: MouthClip.frameSize)
            _ = try? reader.predict(MouthClip(frames: Array(repeating: blank, count: 17)))
        } else { _ = try? cpuReader() }
        #else
        _ = try? cpuReader()
        #endif
        if ranker == nil, let rankerURL { ranker = try? load(rankerURL) }
    }
    func unload() {
        fallbackReader = nil
        ranker = nil
        #if canImport(MLX) && !targetEnvironment(simulator)
        metal = nil
        Memory.clearCache()
        #endif
    }

    func preview(_ clip: MouthClip) throws -> String? {
        try candidates(clip, preview: true).first
    }

    func decode(_ clip: MouthClip, context: String) async throws -> DecodeResult {
        #if os(iOS) && !SWIFT_PACKAGE
        let approved = (try? KeyboardVocabulary().load()) ?? []
        let hints = (try? PersonalVocabulary().decoderEntries(approved: approved)) ?? []
        return try await personalized(candidates(clip, preview: false, bias: bias(for: hints)))
        #else
        // Public demo and offline model checks must not measure personal hints.
        return try await personalized(candidates(clip, preview: false))
        #endif
    }

    private func personalized(_ beams: [String]) async throws -> DecodeResult {
        guard let text = beams.first else {
            throw DecodeError.server("No words detected. Try again facing the camera.")
        }
        return await phrases.apply(to: DecodeResult(text: text, alternatives: Array(beams.dropFirst()), mock: false))
    }

    func remember(original: String, phrase: String) async throws {
        try await phrases.save(original: original, phrase: phrase)
    }

    #if os(macOS)
    /// A cleanup pass can select a different beam or remove a stutter,
    /// producing a previously corrected phrase that the raw lookup missed.
    /// Never chain replacements over a saved text or visual correction.
    nonisolated func presentHold(_ raw: DecodeResult, cleaned: DecodeResult, suggestion: String? = nil) async -> DecodeResult {
        guard !raw.mock, raw.original == nil else { return raw }
        if cleaned.text != raw.text, !cleaned.mock {
            let selected = DecodeResult(text: cleaned.text, alternatives: cleaned.alternatives, mock: false)
            let corrected = await phrases.apply(to: selected, recognizeNames: true)
            if corrected.original != nil { return corrected }
        }
        // Keep the original beam for a later edit when no saved rule matched.
        let final = LocalCleanup.present(cleaned, personalized: false)
        guard let suggestion, !final.mock, !suggestion.isEmpty else { return final }
        func key(_ phrase: String) -> [Substring] {
            phrase.lowercased().split { !$0.isLetter && !$0.isNumber }
        }
        let saved = key(suggestion)
        guard !saved.isEmpty, key(final.text) != saved else { return final }
        let other = final.alternatives.filter { key($0) != saved && key($0) != key(final.text) }
        return DecodeResult(text: final.text, alternatives: [suggestion] + other.prefix(1),
                            mock: false, original: final.original)
    }
    #endif

    private func candidates(_ clip: MouthClip, preview: Bool, bias: VocabularyBias? = nil, draft: Bool = false, onLogits: (([Float]) -> Void)? = nil, onMemory: (([Float]) -> Void)? = nil) throws -> [String] {
        try clip.validate()
        try Task.checkCancellation()
        let tokens = try tokens()
        let count = clip.frames.count
        let (logits, states) = try encode(clip, width: tokens.count, preview: preview, onMemory: onMemory)
        try Task.checkCancellation()
        onLogits?(logits)
        #if os(macOS) && canImport(MLX) && !SWIFT_PACKAGE
        if MacReaderChoice.preview && Self.isRest(clip, logits: logits, width: tokens.count) { return [] }
        #endif
        // Drafts skip the autoregressive decoder. On release the attention
        // head scores the whole clip. CTC still works without the second model.
        if !preview, let rankerURL, let memory = states {
            do {
                if ranker == nil { ranker = try load(rankerURL) }
                if let ranker {
                    // Partial words often have weak alignment at the right edge.
                    // Keep the standard joint search on release, including iOS.
                    let weight = draft ? 0.02 : 0.1
                    let result = try attention(ranker, memory: memory, tokens: tokens, frames: count, logits: logits,
                                              bias: bias, ctcWeight: weight, draft: draft)
                    // A deliberate empty result must reach the no-words path
                    // unchanged, including the visual memory reset.
                    if let lines = result.accepted { return lines }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                // A Core ML backend can reject a particular dynamic shape.
                // Keep the local CTC result available without a network retry.
            }
        }
        return CTCSearch.decode(logits: logits, frameCount: count, tokens: tokens, preview: preview)
    }

    private func encode(_ clip: MouthClip, width: Int, preview: Bool,
                        onMemory: (([Float]) -> Void)?) throws -> ([Float], MLMultiArray?) {
        let count = clip.frames.count
        #if canImport(MLX) && !targetEnvironment(simulator)
        if let reader = metalReader() {
            do {
                let output = try reader.predict(clip)
                guard output.logits.count == count * width, output.memory.count == count * 768,
                      output.logits.allSatisfy(\.isFinite), output.memory.allSatisfy(\.isFinite)
                else { throw DecodeError.invalidResponse }
                if preview { return (output.logits, nil) }
                onMemory?(output.memory)
                let states = try MLMultiArray(shape: [1, NSNumber(value: count), 768], dataType: .float32)
                states.withUnsafeMutableBytes { buffer, _ in
                    output.memory.withUnsafeBytes { buffer.copyMemory(from: $0) }
                }
                return (output.logits, states)
            } catch {
                try Task.checkCancellation()
                metal = nil
                failedToLoadMetal = true
                Memory.clearCache()
            }
        }
        #endif
        #if os(macOS) && canImport(MLX) && !SWIFT_PACKAGE
        if researchActive { throw DecodeError.modelUnavailable }
        #endif
        let model = try cpuReader()
        try Task.checkCancellation()
        let input = try MLMultiArray(shape: [1, NSNumber(value: count), 88, 88], dataType: .float32)
        input.withUnsafeMutableBytes { raw, _ in
            let pixels = raw.bindMemory(to: Float.self)
            for (index, frame) in clip.frames.enumerated() {
                frame.withUnsafeBytes { source in
                    vDSP_vfltu8(source.bindMemory(to: UInt8.self).baseAddress!, 1,
                                pixels.baseAddress! + index * MouthClip.frameSize, 1,
                                vDSP_Length(MouthClip.frameSize))
                }
            }
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: ["frames": input])
        let prediction = try model.prediction(from: provider)
        try Task.checkCancellation()
        guard let output = prediction.featureValue(for: "logits")?.multiArrayValue,
              output.dataType == .float32, output.shape.map(\.intValue) == [1, count, width] else {
            throw DecodeError.server("The iPhone model and its vocabulary don’t match.")
        }
        let logits = output.withUnsafeBytes { buffer -> [Float] in
            let values = buffer.bindMemory(to: Float.self)
            let stride = output.strides[1].intValue
            let step = output.strides[2].intValue
            if stride == width && step == 1 { return Array(values.prefix(output.count)) }
            var packed = [Float]()
            packed.reserveCapacity(output.count)
            for t in 0..<count {
                for v in 0..<width { packed.append(values[t * stride + v * step]) }
            }
            return packed
        }
        return (logits, preview ? nil : prediction.featureValue(for: "memory")?.multiArrayValue)
    }

    private func attention(_ model: MLModel, memory: MLMultiArray, tokens: [String], frames: Int, logits: [Float], bias: VocabularyBias?, ctcWeight: Double = 0.1, tokenReward: Double = 0, draft: Bool = false, searchWidth: Int = 6, stopWhenSettled: Bool = true,
                           languageWeight: Double = 0,
                           language: (([[Int]]) throws -> [Float])? = nil) throws -> CTCSearch.AttentionResult {
        let budget = CTCSearch.attentionBudget(frames: frames, draft: draft)
        return try CTCSearch.attentionResult(tokens: tokens, maxTokens: budget, ctcLogits: logits, bias: bias,
                                             ctcWeight: ctcWeight, tokenReward: tokenReward, draft: draft,
                                             searchWidth: searchWidth, stopWhenSettled: stopWhenSettled,
                                             languageWeight: languageWeight, language: language) { prefixes in
            try Task.checkCancellation()
            return try autoreleasepool {
                let length = prefixes[0].count
                let history = try MLMultiArray(shape: [6, NSNumber(value: length)], dataType: .int32)
                history.withUnsafeMutableBytes { raw, _ in
                    let values = raw.bindMemory(to: Int32.self)
                    for (row, prefix) in prefixes.enumerated() {
                        for (i, token) in prefix.enumerated() { values[row * length + i] = Int32(token) }
                    }
                }
                let input = try MLDictionaryFeatureProvider(dictionary: ["memory": memory, "history": history])
                let result = try model.prediction(from: input)
                guard let logits = result.featureValue(for: "nextLogits")?.multiArrayValue,
                      logits.dataType == .float32, logits.shape.map(\.intValue) == [6, tokens.count] else {
                    return []
                }
                return logits.withUnsafeBytes { raw in
                    let values = raw.bindMemory(to: Float.self)
                    let stride = logits.strides[0].intValue
                    if stride == tokens.count { return Array(values.prefix(logits.count)) }
                    return (0..<6).flatMap { row in
                        Array(values[(row * stride)..<(row * stride + tokens.count)])
                    }
                }
            }
        }
    }
}
