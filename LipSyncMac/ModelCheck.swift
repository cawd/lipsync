import Foundation

/// Optional private regression check. No phrase dictionary, postprocessor or
/// logging of labels or predictions. Same six untouched clips as train.split.
enum ModelCheck {
    static func run(folder: URL, projection: URL?) async throws {
        let model = CoreMLDecoder(phrases: LocalPhrases(url: URL(fileURLWithPath: "/dev/null")))
        await model.warmUp()
        if let projection { try await model.refreshProjection(at: projection) }
        var total = 0, errors = 0
        for i in stride(from: 3, to: 24, by: 4) {
            let data = try Data(contentsOf: folder.appendingPathComponent(String(format: "%02d.clip", i)))
            guard let end = data.firstIndex(of: 10) else { throw DecodeError.invalidFrames }
            let bytes = data.dropFirst(end + 1)
            let size = MouthClip.frameSize
            guard bytes.count.isMultiple(of: size) else { throw DecodeError.invalidFrames }
            let frames = stride(from: bytes.startIndex, to: bytes.endIndex, by: size).map { Data(bytes[$0..<$0+size]) }
            let clip = MouthClip(frames: frames)
            let start = ContinuousClock.now
            _ = try await model.preview(clip)
            let release = ContinuousClock.now
            let result = try await model.decode(clip, context: "")
            let elapsed = release.duration(to: .now)
            let expected = words(String(decoding: data.prefix(end), as: UTF8.self))
            let actual = words(result.text)
            var row = Array(0...actual.count)
            for (index, word) in expected.enumerated() {
                let previous = row
                row = [index+1]
                for (j, guess) in actual.enumerated() {
                    row.append(min(previous[j+1]+1, row[j]+1, previous[j]+(word == guess ? 0 : 1)))
                }
            }
            total += expected.count
            errors += row[actual.count]
            print("Frames", frames.count, "preview", start.duration(to: release), "final", elapsed)
        }
        print("Word errors", errors, "of", total)
    }

    private static func words(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }
}

extension ModelCheck {
    /// Private replay of existing corrections. Exclude the query from the
    /// memory every time. The projection may have seen these clips in training.
    static func repeats() async throws {
        let store = LearningStore()
        let model = CoreMLDecoder(phrases: LocalPhrases(url: URL(fileURLWithPath: "/dev/null")))
        await model.warmUp()
        try await model.refreshProjection(at: store.projection)
        typealias Row = (source: Int, segment: Bool, signature: VisualSignature, phrase: String, beams: [String])
        var rows = [Row]()
        var source = 0, skipped = 0
        await VisualMemory.backfill(store: store) { clip, phrase, parent in
            if parent == nil { source += 1 }
            guard let (beams, signature) = try? await model.analyzeHold(clip),
                  let signature, !beams.isEmpty else { skipped += 1; return }
            rows.append((source, parent != nil, signature, phrase, beams))
        }
        var full = 0, fullHits = 0, segments = 0, segmentHits = 0, wrong = 0, baseline = 0
        for query in rows {
            // Exclude both forms of this recording. Do not load the dictionary
            // of the user's known substitutions for this check.
            let other = rows.filter { $0.source != query.source }
            let examples = other.map { (signature: $0.signature, phrase: $0.phrase) }
            let expected = words(query.phrase)
            let whole = VisualPhraseMatcher.match(query.signature, examples: examples, candidates: query.beams)
            let support = other.compactMap { example -> (name: String, score: Float)? in
                guard let name = PersonalNames.name(in: example.phrase) else { return nil }
                return (name, VisualPhraseMatcher.similarity(query.signature, example.signature))
            }
            let supported = PersonalNames.supported(support, by: query.beams)
            let replay = whole ?? VisualPhraseMatcher.repeatedName(query.signature, examples: examples)
            let match = PersonalNames.resolve(query.beams[0], corrections: [:], visual: supported)
                ?? replay.flatMap { PersonalNames.conflictingIntroduction($0, candidates: query.beams) ? nil : $0 }
            if let match, words(match) != expected { wrong += 1 }
            let correct = words(match ?? query.beams[0]) == expected
            if let name = PersonalNames.name(in: query.phrase), words(name).count >= 2 {
                full += 1
                if whole.map(words) == expected { baseline += 1 }
                if correct { fullHits += 1 }
            } else if query.segment && expected.count >= 2 {
                segments += 1
                if correct { segmentHits += 1 }
            }
        }
        // Use complete, unrelated calibration holds and name-length windows
        // within them to check whether short clips trigger spurious names.
        let examples = rows.map { (signature: $0.signature, phrase: $0.phrase) }
        var negatives = 0, falseMatches = 0
        for index in 0..<24 {
            let url = store.root.appendingPathComponent(String(format: "parker/%02d.clip", index))
            guard let data = try? Data(contentsOf: url), let end = data.firstIndex(of: 10) else { continue }
            let bytes = data.dropFirst(end + 1), size = MouthClip.frameSize
            guard bytes.count.isMultiple(of: size) else { continue }
            let frames = stride(from: bytes.startIndex, to: bytes.endIndex, by: size).map { Data(bytes[$0..<$0+size]) }
            for part in [frames, Array(frames.prefix(26)), Array(frames.suffix(31))] {
                guard let signature = await model.checkSignature(MouthClip(frames: part)) else { continue }
                negatives += 1
                if VisualPhraseMatcher.repeatedName(signature, examples: examples) != nil { falseMatches += 1 }
            }
        }
        print("Unrelated windows", negatives, "name matches", falseMatches)
        print("Full-name introductions", fullHits, "of", full, "whole-phrase baseline", baseline,
              "isolated full names", segmentHits, "of", segments, "incorrect substitutions", wrong, "skipped", skipped)
    }
}

extension ModelCheck {
    /// Compare the production quantized reader with and without local hints.
    /// Targets arrive on stdin. Only aggregate counts leave this process.
    static func vocabulary() async throws {
        guard let target = readLine().flatMap(PersonalVocabulary.clean),
              let foil = readLine().flatMap(PersonalVocabulary.clean),
              target.lowercased() != foil.lowercased() else { throw DecodeError.invalidResponse }
        let store = LearningStore()
        let model = CoreMLDecoder(phrases: LocalPhrases(url: URL(fileURLWithPath: "/dev/null")))
        await model.warmUp()
        try await model.refreshProjection(at: store.projection)
        let entries = try PersonalVocabulary().decoderEntries()
        let variants: [[VocabularyEntry]] = [[], entries, [VocabularyEntry(text: foil, source: "Test")]]
        var clips = [(MouthClip, String)]()
        await VisualMemory.backfill(store: store) { clip, phrase, parent in
            if parent == nil { clips.append((clip, phrase)) }
        }
        func contains(_ text: String, _ phrase: String) -> Bool {
            let tokens = words(text), sought = words(phrase)
            return tokens.indices.contains { tokens[$0...].starts(with: sought) }
        }
        guard !clips.isEmpty else { throw DecodeError.invalidFrames }
        let correctionCount = clips.count
        for slot in 0..<24 {
            let path = store.root.appendingPathComponent(String(format: "parker/%02d.clip", slot))
            let data = try Data(contentsOf: path)
            guard let end = data.firstIndex(of: 10) else { throw DecodeError.invalidFrames }
            let bytes = data.dropFirst(end + 1), size = MouthClip.frameSize
            guard bytes.count.isMultiple(of: size) else { throw DecodeError.invalidFrames }
            let frames = stride(from: bytes.startIndex, to: bytes.endIndex, by: size).map { Data(bytes[$0..<$0+size]) }
            clips.append((MouthClip(frames: frames), String(decoding: data.prefix(end), as: UTF8.self)))
        }
        for (index, hints) in variants.enumerated() {
            var positive = 0, hits = 0, any = 0, wrong = 0, exact = 0
            let key = index == 2 ? foil : target
            let start = ContinuousClock.now
            var calibration = 0
            for (clipIndex, row) in clips.enumerated() {
                let (clip, expected) = row
                let guesses = try await model.analyzeHold(clip, hints: hints).beams
                let first = guesses.first ?? ""
                if words(first) == words(expected) {
                    if clipIndex < correctionCount { exact += 1 } else { calibration += 1 }
                }
                if contains(expected, key) {
                    positive += 1
                    if contains(first, key) { hits += 1 }
                    if guesses.contains(where: { contains($0, key) }) { any += 1 }
                } else if contains(first, key) { wrong += 1 }
            }
            print(["Baseline", "Saved hints", "Control"][index], "entries", hints.count,
                  "exact", exact, "of", correctionCount, "calibration", calibration, "of 24", "name", hits, "of", positive, "top3", any,
                  "false", wrong, "elapsed", start.duration(to: .now))
        }
    }
}
