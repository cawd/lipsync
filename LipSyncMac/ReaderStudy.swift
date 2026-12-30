import CryptoKit
import Foundation
import Accelerate

/// Offline replay through the actual Mac encoder and decoder. The group used to
/// pick a search setting excludes every fourth prompt and newer feedback.
enum ReaderStudy {
    struct Policy {
        let ctc: Double
        let length: Double
        let view: View
        let stopWhenSettled: Bool
        let searchWidth: Int
        let languageWeight: Double
        enum View: String { case original, mirror, blend, lift, wider, zoom, withQuick, withResearch, routeQuick, routeResearch }
        init(_ ctc: Double = 0.1, _ length: Double = 0, _ view: View = .original, searchWidth: Int = 6, stopWhenSettled: Bool = true, languageWeight: Double = 0) {
            self.languageWeight = languageWeight
            self.stopWhenSettled = stopWhenSettled
            self.searchWidth = searchWidth
            self.ctc = ctc
            self.length = length
            self.view = view
        }
    }

    struct Results {
        var errors = 0, count = 0, exact = 0, oracle = 0, clips = 0
        mutating func add(_ lines: [String], _ expected: String) {
            let truth = words(expected)
            let distances = (lines.isEmpty ? [""] : lines).map { text in
                let predicted = words(text)
                var row = Array(0...predicted.count)
                for (i, source) in truth.enumerated() {
                    let old = row
                    row = [i+1]
                    for (j, target) in predicted.enumerated() {
                        row.append(min(old[j+1]+1, row[j]+1, old[j]+(source == target ? 0 : 1)))
                    }
                }
                return row.last!
            }
            count += truth.count
            errors += distances[0]
            oracle += distances.min()!
            exact += distances[0] == 0 ? 1 : 0
            clips += 1
        }
        private func words(_ text: String) -> [Substring] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }
        }
        var report: String { "\(errors)/\(count) exact \(exact)/\(clips) best3 \(oracle)" }
    }

    static func run(test: Bool) async throws {
        let reader = CoreMLDecoder()
        await reader.warmUp()
        if CommandLine.arguments.contains("--recall") {
            let requested = ProcessInfo.processInfo.environment["LIPSYNC_STUDY_READER"] ?? "Quick"
            guard let choice = MacReaderChoice(rawValue: requested) else { throw DecodeError.invalidResponse }
            if choice == .personal {
                let url = URL.applicationSupportDirectory.appendingPathComponent("LipSync/Learning/projection.bin")
                guard try await reader.refreshProjection(at: url) else { throw DecodeError.invalidResponse }
            } else {
                try await reader.selectReader(choice, projection: nil)
            }
            try await recall(reader, choice: choice)
            return
        }
        let url = ProcessInfo.processInfo.environment["LIPSYNC_STUDY_PROJECTION"].map { URL(fileURLWithPath: $0) }
        if let directory = ProcessInfo.processInfo.environment["LIPSYNC_BENCHMARK"] {
            if let name = ProcessInfo.processInfo.environment["LIPSYNC_STUDY_READER"] {
                guard url == nil, let choice = MacReaderChoice(rawValue: name) else {
                    throw DecodeError.invalidResponse
                }
                if choice == .personal {
                    let projection = URL.applicationSupportDirectory.appendingPathComponent("LipSync/Learning/projection.bin")
                    guard try await reader.refreshProjection(at: projection) else { throw DecodeError.invalidResponse }
                } else {
                    try await reader.selectReader(choice, projection: nil)
                }
                print("study-reader", choice.rawValue)
            } else if let url {
                guard try await reader.refreshProjection(at: url) else { throw DecodeError.invalidResponse }
            }
            if CommandLine.arguments.contains("--memory-study") {
                try await memoryStudy(reader, directory: URL(fileURLWithPath: directory))
                return
            }
            if CommandLine.arguments.contains("--repeat-study") {
                try await repeatStudy(reader, directory: URL(fileURLWithPath: directory))
                return
            }
            if CommandLine.arguments.contains("--activity-study") {
                try await activityStudy(reader, directory: URL(fileURLWithPath: directory))
                return
            }
            try await videoBenchmark(reader, directory: URL(fileURLWithPath: directory))
            return
        }
        let store = LearningStore()
        try await reader.refreshProjection(at: url ?? store.projection)
        var data = [(MouthClip, String, Bool)]()
        await VisualMemory.backfill(store: store) { clip, target, parent in
            if parent == nil { data.append((clip, target, true)) }
        }
        // Freeze the original correction cohort across runs. Later recordings
        // are evaluated separately, never used to pick the search weights.
        let report = CommandLine.arguments.contains("--report")
        if !report { data = test ? Array(data.dropLast(13)) : Array(data.suffix(13)) }
        for i in 0..<24 where report || (i % 4 == 3) == test {
            let bytes = try Data(contentsOf: store.root.appendingPathComponent(String(format: "parker/%02d.clip", i)))
            guard let end = bytes.firstIndex(of: 10) else { throw DecodeError.invalidFrames }
            let raw = bytes.dropFirst(end+1), size = MouthClip.frameSize
            guard raw.count.isMultiple(of: size) else { throw DecodeError.invalidFrames }
            let clip = MouthClip(frames: stride(from: raw.startIndex, to: raw.endIndex, by: size).map { Data(raw[$0..<$0+size]) })
            data.append((clip, String(decoding: bytes.prefix(end), as: UTF8.self), false))
        }
        if report {
            try await compare(reader, data)
            return
        }
        let settings: [Policy] = test ? [.init(), challenger] :
            [.init(), .init(0.02), .init(0.22), .init(0.35), .init(0.1, 0.4), .init(0.1, -0.4),
             .init(0.1, 0, .blend), .init(0.1, 0, .mirror), .init(0.1, 0, .lift), .init(0.1, 0, .zoom),
             .init(0.1, 0, .wider)]
        for setting in settings {
            let start = ContinuousClock.now
            var cal = Results(), feedback = Results()
            for (clip, expected, corrected) in data {
                let lines = try await reader.study(clip, policy: setting)
                if corrected { feedback.add(lines, expected) }
                else { cal.add(lines, expected) }
            }
            print(setting.view.rawValue, setting.ctc, setting.length, "prompts", cal.report, "feedback", feedback.report, start.duration(to: .now))
            fflush(stdout)
        }
    }

    /// Replay the index in order, without current dictionary or name hints.
    /// The Personal projection can include corrections. Its replay is a
    /// safety check only and cannot measure generalization to unseen clips.
    private static func recall(_ reader: CoreMLDecoder, choice: MacReaderChoice) async throws {
        typealias Correction = (clip: MouthClip, phrase: String, parent: Data?)
        var groups = [[Correction]]()
        await VisualMemory.backfill(store: LearningStore()) { clip, phrase, parent in
            if parent == nil { groups.append([]) }
            groups[groups.count - 1].append((clip, phrase, parent))
        }
        var memory = VisualMemory()
        var examples: [(signature: VisualSignature, phrase: String)] = []
        var labels = Set<String>(), recordings = Set<Data>()
        var raw = Results(), replayed = Results(), withNames = Results()
        var guarded = Results(), foilCount = 0, unsafe = 0, guardedUnsafe = 0
        var resolved = 0, nameErrors = 0, offers = 0, badOffers = 0, conflicts = 0, falseNames = 0
        var guardedFalseNames = 0
        var repeats = 0, recalled = 0, falseMatches = 0, duplicates = 0
        var nameLabels = Set<String>(), nameRepeats = 0, nameMatches = 0
        func normalized(_ phrase: String) -> String {
            phrase.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        }
        for group in groups.reversed() {
            guard let sample = group.first else { throw DecodeError.invalidResponse }
            let fingerprint = Data(SHA256.hash(data: sample.clip.frames.reduce(into: Data()) { $0.append($1) }))
            guard recordings.insert(fingerprint).inserted else { duplicates += 1; continue }
            let reading = try await reader.memoryHold(sample.clip)
            let beams = reading.beams, signature = reading.signature
            guard signature != nil, !beams.isEmpty else { throw DecodeError.invalidResponse }
            let match = memory.capture(sample.clip, signature: signature, beams: beams,
                                       evidence: reading.evidence)
            let target = normalized(sample.phrase)
            let support = memory.names(for: signature, text: beams[0])
            let name = PersonalNames.resolve(beams[0], corrections: [:], visual: support)
            let supported = PersonalNames.supported(support, by: beams)
            let guardedName = PersonalNames.resolve(beams[0], corrections: [:], visual: supported)
            let guardedText = memory.strongMatch ? match?.text : (guardedName ?? match?.text)
            guarded.add(guardedText.map { text in [text] + beams.filter { $0 != text }.prefix(2) } ?? beams, sample.phrase)
            if let topName = PersonalNames.name(in: beams[0]), topName.split(separator: " ").count == 2,
               !support.isEmpty {
                // Deliberately contradictory decoder paths. The visual scores
                // come from the real query, but these names are artificial.
                let foils = ["My name is Robin North", "My name is Rowan North", "My name is Ron North"]
                if !support.contains(where: { $0.name.lowercased().hasSuffix(" north") }) {
                    foilCount += 1
                    if PersonalNames.resolve(foils[0], corrections: [:], visual: support) != nil { unsafe += 1 }
                    let restricted = PersonalNames.supported(support, by: foils)
                    if PersonalNames.resolve(foils[0], corrections: [:], visual: restricted) != nil { guardedUnsafe += 1 }
                }
            }
            let selected = memory.strongMatch ? match?.text : (name ?? match?.text)
            let paths = selected.map { text in [text] + beams.filter { $0 != text } } ?? beams
            withNames.add(Array(paths.prefix(3)), sample.phrase)
            // Only the guarded decision determines whether a manual suggestion
            // could actually be shown. Keep the old score for comparison.
            if let guardedText {
                if normalized(guardedText) == target { resolved += 1 } else { nameErrors += 1 }
            } else if let signature, let proposal = memory.manualSuggestion ?? memory.suggestion(for: signature, beams: beams) {
                if normalized(proposal) == target { offers += 1 } else { badOffers += 1 }
            }
            if let intended = PersonalNames.name(in: sample.phrase), PersonalNames.name(in: beams[0]) != nil {
                let competing = support.filter { normalized($0.name) != normalized(intended) }
                if !competing.isEmpty {
                    conflicts += 1
                    if PersonalNames.resolve(beams[0], corrections: [:], visual: competing) != nil { falseNames += 1 }
                    let supportedRivals = PersonalNames.supported(competing, by: beams)
                    if PersonalNames.resolve(beams[0], corrections: [:], visual: supportedRivals) != nil {
                        guardedFalseNames += 1
                    }
                }
            }
            if labels.contains(target) {
                repeats += 1
                if CommandLine.arguments.contains("--diagnostics"), let signature {
                    let scores = examples.map { ($0.phrase, VisualPhraseMatcher.similarity(signature, $0.signature)) }
                    let positive = scores.filter { normalized($0.0) == target }.map { $0.1 }.max() ?? 0
                    let rival = scores.filter { normalized($0.0) != target }.map { $0.1 }.max() ?? 0
                    let overlap = beams.map { Set(normalized($0).split(separator: " ")).intersection(target.split(separator: " ")).count }.max() ?? 0
                    print("Repeat",raw.clips,"hit",match != nil,"score",positive,"rival",rival,
                          "tokens",target.split(separator: " ").count,"overlap",overlap,
                          "intro",PersonalNames.name(in: sample.phrase) != nil,"in3",beams.map(normalized).contains(target))
                }
            }
            if nameLabels.contains(target) {
                nameRepeats += 1
                if let match, normalized(match.text) == target { nameMatches += 1 }
            }
            if let match {
                if normalized(match.text) == target { recalled += 1 }
                else {
                    falseMatches += 1
                    if let signature, CommandLine.arguments.contains("--diagnostics") {
                        let ranks = VisualPhraseMatcher.ranked(signature, examples: examples)
                        let evidence = reading.evidence(match.text, beams[0])
                        let text = normalized(match.text)
                        let tokens = text.split(separator: " ")
                        let truth = target.split(separator: " ")
                        print("Mismatch", raw.clips, "expected words",truth.count,
                              "predicted words",tokens.count, "raw words",normalized(beams[0]).split(separator: " ").count,
                              "common",Set(tokens).intersection(truth).count, "prefix",target.hasPrefix(text),
                              text.hasPrefix(target),"topPrefix",normalized(beams[0]).hasPrefix(text),
                              "savedIntro",PersonalNames.name(in: match.text) != nil,
                              "scores",ranks.prefix(2).map(\.score),"ratio",ranks.first?.ratio ?? 0,
                              "cost",evidence?.cost ?? -1,"gap",evidence?.gap ?? -1)
                    }
                }
            }
            raw.add(beams, sample.phrase)
            replayed.add(match.map { [$0.text] + $0.alternatives } ?? beams, sample.phrase)
            // Only now can this example and its derived name span become evidence.
            for example in group {
                let visual = example.parent == nil ? signature : await reader.checkSignature(example.clip)
                guard visual != nil else { throw DecodeError.invalidResponse }
                memory.add(example.clip, phrase: example.phrase, backfill: false, parent: example.parent) { visual }
                if let visual { examples.append((visual, example.phrase)) }
                labels.insert(normalized(example.phrase))
                if let name = PersonalNames.name(in: example.phrase) {
                    nameLabels.insert(normalized(name))
                }
            }
        }
        print(choice.rawValue, "visual memory", "raw", raw.report, "replayed", replayed.report,
              "repeats", repeats, "recalled", recalled, "false matches", falseMatches, "duplicates", duplicates)
        print("Guarded names",guarded.report,"synthetic conflict",foilCount,"prior",unsafe,"guarded",guardedUnsafe)
        print("Unguarded introductions",withNames.report,"rival names only",conflicts,"triggered",falseNames)
        print("Guarded decisions","correct",resolved,"wrong",nameErrors,
              "extra suggestions",offers,"wrong suggestions",badOffers,"rival names only",conflicts,"triggered",guardedFalseNames)
        print("Standalone names after introductions", nameRepeats, "recalled", nameMatches)
        guard let path = ProcessInfo.processInfo.environment["LIPSYNC_RECALL_NEGATIVES"] else { return }
        // Freeze the index. These holds must be unrelated to every learned
        // phrase and derived span. Never learn from them or print their labels.
        let directory = URL(fileURLWithPath: path)
        let manifest = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        let rows = try JSONDecoder().decode([Example].self, from: manifest)
        guard !rows.isEmpty else { throw DecodeError.invalidResponse }
        var matches = 0, suggested = 0, renamed = 0
        for (index, row) in rows.enumerated() {
            guard row.id == String(index), !normalized(row.reference).isEmpty,
                  !labels.contains(normalized(row.reference)) else { throw DecodeError.invalidResponse }
            let data = try Data(contentsOf: directory.appendingPathComponent(row.id + ".gray"))
            let size = MouthClip.frameSize
            guard !data.isEmpty, data.count.isMultiple(of: size),
                  recordings.insert(Data(SHA256.hash(data: data))).inserted else { throw DecodeError.invalidFrames }
            let clip = MouthClip(frames: stride(from: 0, to: data.count, by: size).map { Data(data[$0..<$0+size]) })
            let reading = try await reader.memoryHold(clip)
            let beams = reading.beams, signature = reading.signature
            guard signature != nil, !beams.isEmpty else { throw DecodeError.invalidResponse }
            let match = memory.capture(clip, signature: signature, beams: beams, evidence: reading.evidence)
            let supported = PersonalNames.supported(memory.names(for: signature, text: beams[0]), by: beams)
            let name = PersonalNames.resolve(beams[0], corrections: [:], visual: supported)
            if match != nil { matches += 1 }
            if !memory.strongMatch, name != nil { renamed += 1 }
            if name == nil, match == nil,
               memory.manualSuggestion != nil || memory.suggestion(for: signature, beams: beams) != nil { suggested += 1 }
        }
        print("Unrelated holds", rows.count, "false matches", matches,"suggested",suggested,"renamed",renamed)
    }
    private static func compare(_ reader: CoreMLDecoder, _ data: [(MouthClip, String, Bool)]) async throws {
        let hints = try PersonalVocabulary().decoderEntries()
        var saved = [(MouthClip, String, Data?)]()
        await VisualMemory.backfill(store: LearningStore()) { saved.append(($0, $1, $2)) }
        for (clip, phrase, parent) in saved {
            await reader.indexCorrection(clip, phrase: phrase, backfill: true, parent: parent)
        }
        for corrected in [false, true] {
            var baseline = Results(), ranked = Results(), processed = Results(), clean = Results()
            var greedy = Results(), draft = Results()
            var drafts = [Double](), latency = [Double]()
            for (clip, expected, feedback) in data where corrected == feedback {
                let fast = try await reader.preview(MouthClip(frames: Array(clip.frames.suffix(100))))
                greedy.add([fast ?? ""], expected)
                let draftStart = Date()
                let text = try await reader.livePreview(MouthClip(frames: Array(clip.frames.suffix(160))))
                drafts.append(-draftStart.timeIntervalSinceNow)
                draft.add([text ?? ""], expected)
                baseline.add(try await reader.study(clip, policy: Policy(), hints: hints), expected)
                ranked.add(try await reader.study(clip, policy: challenger, hints: hints), expected)
                let started = Date()
                let raw = try await reader.decodeHold(clip)
                let final = await MacCleanup.clean(raw, context: "")
                latency.append(-started.timeIntervalSinceNow)
                processed.add([raw.text] + raw.alternatives, expected)
                clean.add([final.text] + final.alternatives, expected)
            }
            print(corrected ? "Corrections including replay" : "Calibration", "greedy", greedy.report,
                  "draft", draft.report, "old", baseline.report, "trial", ranked.report,
                  "processed", processed.report, "clean", clean.report)
            if !drafts.isEmpty {
                print("Median ms draft", Int(1000 * drafts.sorted()[drafts.count/2]),
                      "release", Int(1000 * latency.sorted()[latency.count/2]))
            }
            fflush(stdout)
        }
    }
    /// Study only. Compare the models on visible speech, excluding confident
    /// silence. Average the strongest token mass conditional on a nonblank.
    static func confidence(_ logits: [Float], vocabulary: Int) -> Double {
        guard vocabulary > 2, logits.count.isMultiple(of: vocabulary) else { return 0 }
        var evidence = 0.0, mass = 0.0
        for start in stride(from: 0, to: logits.count, by: vocabulary) {
            let row = logits[(start+1)..<(start+vocabulary-1)]
            guard let peak = row.max(), peak.isFinite, logits[start].isFinite else { return 0 }
            let scale = max(peak, logits[start])
            let tokens = row.reduce(0.0) { $0 + exp(Double($1 - scale)) }
            let total = tokens + exp(Double(logits[start] - scale))
            evidence += exp(Double(peak - scale)) / total
            mass += tokens / total
        }
        return mass >= 1 ? evidence / mass : 0
    }

    static let challenger = Policy(0.02)

    static func transform(_ clip: MouthClip, _ view: Policy.View) -> MouthClip {
        let offsets = (0..<7744).map { i -> Int in
            let x = i%88, y = i/88
            if view == .mirror || view == .blend { return y*88 + 87-x }
            let scale: Double = view == .zoom ? 0.93 : 1.07
            func pixel(_ v: Int) -> Int { min(87, max(0, Int(((Double(v)-43.5)*scale+43.5).rounded()))) }
            return pixel(y)*88 + pixel(x)
        }
        return MouthClip(frames: clip.frames.map { frame in
            var result = Data(count: 7744)
            result.withUnsafeMutableBytes { mem in
                frame.withUnsafeBytes { src in
                    let a = src.bindMemory(to: UInt8.self), b = mem.bindMemory(to: UInt8.self)
                    for i in offsets.indices { b[i] = view == .lift ? UInt8(clamping: Int(a[i]) + 15) : a[offsets[i]] }
                }
            }
            return result
        })
    }
}

extension ReaderStudy {
    /// Visual-only external corpus. No vocabulary, correction index, or saved camera recordings.
    private struct Example: Decodable {
        let id: String
        let reference: String
    }

    /// Compare speech and negative controls with no transcripts, hints,
    /// vocabulary, or learned phrase matches in the scoring process.
    private static func activityStudy(_ reader: CoreMLDecoder, directory: URL) async throws {
        let data = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        let items = try JSONDecoder().decode([Example].self, from: data)
        guard !items.isEmpty else { throw DecodeError.invalidResponse }
        for (i, item) in items.enumerated() {
            guard item.id == String(i), item.reference == "hidden" else { throw DecodeError.invalidResponse }
            let pixels = try Data(contentsOf: directory.appendingPathComponent(item.id + ".gray"))
            let size = MouthClip.frameSize
            guard pixels.count.isMultiple(of: size), (5...375).contains(pixels.count / size)
            else { throw DecodeError.invalidFrames }
            let clip = MouthClip(frames: stride(from: 0, to: pixels.count, by: size).map { Data(pixels[$0..<$0+size]) })
            let reading = try await reader.memoryHold(clip)
            let width = reading.width
            let top = reading.beams.first ?? ""
            let frozen = FrozenMouth.detected(clip.frames)
            guard width > 2, reading.logits.count == (frozen ? 0 : clip.frames.count * width)
            else { throw DecodeError.invalidResponse }
            var blankCost = 0.0, mass = 0.0, peak = 0.0, strongest = 0.0, expected = 0.0
            var previous = [Double](repeating: 0, count: width)
            for base in stride(from: 0, to: reading.logits.count, by: width) {
                let row = reading.logits[base..<(base+width)]
                guard let best = row.max(), best.isFinite else { throw DecodeError.invalidResponse }
                let shift = Double(best)
                var probs = row.map { exp(Double($0)-shift) }
                let sum = probs.reduce(0,+)
                guard sum.isFinite else { throw DecodeError.invalidResponse }
                for j in probs.indices { probs[j] /= sum }
                blankCost += log(sum) + shift - Double(row[base])
                let activity = 1 - probs[0]
                mass += activity
                peak = max(peak, activity)
                for j in 1..<(width-1) {
                    strongest = max(strongest, probs[j])
                    expected += probs[j] * (1 - previous[j])
                }
                previous = probs
            }
            let evidence = reading.evidence(top, top)
            let quiet = QuietHold.detected(clip.frames)
            let weak = CTCSearch.lacksTokenEvidence(reading.logits, width: width)
            let blocked = CoreMLDecoder.isRest(clip, logits: reading.logits, width: width)
            guard blocked == (quiet && weak),
                  !MacReaderChoice.preview || !blocked || (top.isEmpty && reading.signature == nil)
            else { throw DecodeError.invalidResponse }
            let values = [Double(i), Double(clip.frames.count), top.isEmpty ? 0.0 : 1.0, frozen ? 1.0 : 0.0,
                          blankCost, mass, peak, strongest, expected, evidence?.cost ?? -1.0,
                          quiet ? 1.0 : 0.0, weak ? 1.0 : 0.0, blocked ? 1.0 : 0.0]
            print("activity", String(decoding: try JSONEncoder().encode(values), as: UTF8.self))
        }
    }

    private static func videoBenchmark(_ reader: CoreMLDecoder, directory: URL) async throws {
        let manifest = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        let rows = try JSONDecoder().decode([Example].self, from: manifest)
        guard !rows.isEmpty, Set(rows.map(\.id)).count == rows.count,
              rows.allSatisfy({ !$0.id.isEmpty && !$0.reference.isEmpty && !$0.id.contains("/") }) else {
            throw DecodeError.invalidResponse
        }
        let env = ProcessInfo.processInfo.environment
        let names = (env["LIPSYNC_POLICIES"] ?? "original").components(separatedBy: ",")
        // Opt-in local timing with synthetic hints. Never load a user's
        // personal vocabulary into public or private benchmark results.
        let hints = env["LIPSYNC_SYNTHETIC_HINTS"] == "1"
            ? [VocabularyEntry(text: "Jane Hill", source: "Correction"),
               VocabularyEntry(text: "New York", source: "Correction")] : []
        if names.contains(where: { $0.hasPrefix("english") }) {
            guard let path = env["LIPSYNC_STUDY_ENGLISH"] else { throw DecodeError.modelUnavailable }
            try await reader.openStudyEnglish(at: URL(fileURLWithPath: path))
        }
        for name in names {
            let policy: Policy
            switch name {
            case "english": policy = .init(languageWeight: 0.3)
            case "englishLight": policy = .init(languageWeight: 0.12)
            case "englishMiddle": policy = .init(languageWeight: 0.2)
            case "exhaustive": policy = .init(stopWhenSettled: false)
            case "beam3": policy = .init(searchWidth: 3)
            case "beam12": policy = .init(searchWidth: 12)
            case "beam24": policy = .init(searchWidth: 24)
            case "beam40": policy = .init(searchWidth: 40)
            case "alignment": policy = .init(0.3)
            case "attention": policy = .init(0.02)
            case "length": policy = .init(0.1, 0.45)
            default:
                guard let view = Policy.View(rawValue: name) else { throw DecodeError.invalidResponse }
                policy = .init(0.1, 0, view)
            }
            var raw = Results(), cleaned = Results()
            var wins = 0, losses = 0, missing = 0, empty = 0
            var timings = [Double]()
            for item in rows {
                MacCleanup.warmUp()
                let file = directory.appendingPathComponent(item.id + ".gray")
                var lines = [String]()
                let start = ProcessInfo.processInfo.systemUptime
                if FileManager.default.fileExists(atPath: file.path) {
                    let data = try Data(contentsOf: file), size = MouthClip.frameSize
                    guard data.count.isMultiple(of: size) else { throw DecodeError.invalidFrames }
                    let clip = MouthClip(frames: stride(from: 0, to: data.count, by: size).map { Data(data[$0..<$0+size]) })
                    lines = try await reader.study(clip, policy: policy, hints: hints)
                    if lines.isEmpty { empty += 1 }
                } else { missing += 1 }
                let decoded = ProcessInfo.processInfo.systemUptime - start
                let input = DecodeResult(text: lines.first ?? "", alternatives: Array(lines.dropFirst()), mock: false)
                let output = await MacCleanup.clean(input, context: "")
                timings.append(ProcessInfo.processInfo.systemUptime - start)
                if env["LIPSYNC_STUDY_TIMINGS"] == "1" {
                    print("study-ms", name, item.id, timings.last! * 1000, decoded * 1000)
                }
                let previous = raw.errors - cleaned.errors
                raw.add(lines, item.reference)
                cleaned.add([output.text] + output.alternatives, item.reference)
                let delta = raw.errors - cleaned.errors - previous
                if delta > 0 { wins += 1 }
                if delta < 0 { losses += 1 }
                if env["LIPSYNC_PRINT_BEAMS"] == "1" {
                    print(String(decoding: try JSONEncoder().encode([item.id, output.text] + lines), as: UTF8.self))
                }
            }
            print(name, "raw", raw.report, "clean", cleaned.report, "improved", wins, "hurt", losses,
                  "missing", missing, "empty", empty, "median ms", Int(1000 * timings.sorted()[timings.count/2]))
            fflush(stdout)
        }
    }
}

extension ReaderStudy {
    // Public, previously decoded recordings. Never write visual signatures to disk.
    private struct RepeatSample: Decodable {
        let index: Int
        let enrollment: Bool
        let phrase: String
        let beams: [String]
    }

    private static func repeatStudy(_ reader: CoreMLDecoder, directory: URL) async throws {
        let manifest = try Data(contentsOf: directory.appendingPathComponent("repeat.json"))
        let rows = try JSONDecoder().decode([RepeatSample].self, from: manifest)
        var entries: [(signature: VisualSignature, phrase: String)] = []
        var hashes = Set<Data>()
        for (index,row) in rows.enumerated() {
            let data = try Data(contentsOf: directory.appendingPathComponent("\(index).gray"))
            let size = MouthClip.frameSize
            guard row.index == index, data.count.isMultiple(of: size),
                  hashes.insert(Data(SHA256.hash(data: data))).inserted else { throw DecodeError.invalidFrames }
            let clip = MouthClip(frames: stride(from: 0, to: data.count, by: size).map { Data(data[$0..<$0+size]) })
            guard let query = await reader.checkSignature(clip) else { throw DecodeError.invalidResponse }
            if row.enrollment {
                guard entries.count == index, !row.phrase.isEmpty else { throw DecodeError.invalidResponse }
                entries.append((query,row.phrase))
                continue
            }
            guard row.phrase.isEmpty, entries.count == 26 else { throw DecodeError.invalidResponse }
            let scores = entries.map { VisualPhraseMatcher.similarity(query,$0.signature) }
            func selection(excluding index: Int?) -> Int {
                let samples = entries.enumerated().filter { $0.offset != index }.map { $0.element }
                let match = VisualPhraseMatcher.match(query, examples: samples, candidates: row.beams)
                return entries.firstIndex { $0.phrase == match } ?? -1
            }
            let choice = selection(excluding: nil)
            let alternate = choice < 0 ? -1 : selection(excluding: choice)
            func suggestion(excluding index: Int?, paths: [String]) -> Int {
                let samples = entries.enumerated().filter { $0.offset != index }.map { $0.element }
                let proposal = VisualPhraseMatcher.suggestion(query, examples: samples, candidates: paths)
                return entries.firstIndex { $0.phrase == proposal } ?? -1
            }
            let offer = suggestion(excluding: nil, paths: row.beams)
            let next = offer < 0 ? -1 : suggestion(excluding: offer, paths: row.beams)
            // Does a misleading second beam alone cause a retrieval?
            let nearest = scores.firstIndex(of: scores.max()!)!
            let lure = suggestion(excluding: nil, paths: [row.beams[0],entries[nearest].phrase])
            let result = [index,choice,alternate,offer,next,lure].map { Float($0) } + scores
            print("repeat-result",String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
        }
    }
}


extension ReaderStudy {
    // Mac-only benchmark. Each speaker gets a fresh process and an empty
    // library. Only enrollment rows carry text. Never load the user's examples.
    private struct MatchEvidence: Encodable {
        let frames: Int
        let eligible: Int
        let visual: Float
        let ratio: Float
        let second: Float?
        let cost: Double?
        let gap: Double?
    }

    private struct MemoryOutput: Encodable {
        let index: Int
        let beams: [String]
        let legacy: Int
        let automatic: Int
        let manual: Int
        let removing: [Int]
        let nearest: Int
        let match: MatchEvidence?
        let ms: Double
        let matchMS: Double
    }

    private static func memoryStudy(_ reader: CoreMLDecoder, directory: URL) async throws {
        let manifest = try Data(contentsOf: directory.appendingPathComponent("repeat.json"))
        let rows = try JSONDecoder().decode([RepeatSample].self, from: manifest)
        var memory = VisualMemory()
        var entries: [(signature: VisualSignature, phrase: String)] = []
        var labels = [String: Int](), hashes = Set<Data>()
        let clock = ContinuousClock()
        for (index, row) in rows.enumerated() {
            let data = try Data(contentsOf: directory.appendingPathComponent("\(index).gray"))
            let size = MouthClip.frameSize
            guard row.index == index, data.count.isMultiple(of: size),
                  (5...375).contains(data.count / size), row.beams.isEmpty,
                  hashes.insert(Data(SHA256.hash(data: data))).inserted else { throw DecodeError.invalidFrames }
            let clip = MouthClip(frames: stride(from: 0, to: data.count, by: size).map { Data(data[$0..<$0+size]) })
            if row.enrollment {
                guard !row.phrase.isEmpty, labels[row.phrase] == nil, entries.count == index, index < 96,
                      let signature = await reader.checkSignature(clip) else { throw DecodeError.invalidResponse }
                let phrase = PersonalNames.formatted(row.phrase)
                entries.append((signature, phrase))
                labels[phrase] = index
                memory.add(clip, phrase: phrase, backfill: false) { signature }
                continue
            }
            guard row.phrase.isEmpty, !entries.isEmpty else { throw DecodeError.invalidResponse }
            let start = clock.now
            let reading = try await reader.memoryHold(clip)
            guard let signature = reading.signature, let top = reading.beams.first else { throw DecodeError.invalidResponse }
            let encoded = clock.now
            let decision = memory.capture(clip, signature: signature, beams: reading.beams,
                                          evidence: reading.evidence)
            let end = clock.now
            func elapsed(_ a: ContinuousClock.Instant) -> Double {
                let c = a.duration(to: end).components
                return Double(c.seconds) * 1000 + Double(c.attoseconds) * 1e-15
            }
            let ranked = VisualPhraseMatcher.ranked(signature, examples: entries)
            func id(_ phrase: String?) -> Int { phrase.flatMap { labels[$0] } ?? -1 }
            var costs = [String: (cost: Double, gap: Double)]()
            func evidence(_ saved: String, _ top: String) -> (cost: Double, gap: Double)? {
                if let value = costs[saved] { return value }
                costs[saved] = reading.evidence(saved, top)
                return costs[saved]
            }
            let original = VisualPhraseMatcher.match(ranked, frames: clip.frames.count, candidates: reading.beams)
            // Generate every leave-one-label-out decision before the scoring
            // script learns which label, if any, was the intended target.
            let omitted = entries.map { item -> Int in
                let subset = ranked.filter { $0.phrase != item.phrase }
                if let prior = VisualPhraseMatcher.match(subset, frames: clip.frames.count, candidates: reading.beams) {
                    return id(prior)
                }
                let candidate = VisualPhraseMatcher.recover(subset, frames: clip.frames.count,
                                                             top: top, alternatives: Array(reading.beams.dropFirst()),
                                                             evidence: evidence)
                return candidate?.automatic == true ? id(candidate?.phrase) : -1
            }
            // Collect the numbers *after* the timed path. The benchmark can
            // compare safer policies without rerunning or saving an encoder.
            let match = ranked.first.map { first in
                let forced = evidence(first.phrase, top)
                return MatchEvidence(frames: clip.frames.count, eligible: ranked.count,
                                     visual: first.score, ratio: first.ratio,
                                     second: ranked.dropFirst().first?.score,
                                     cost: forced.flatMap { $0.cost.isFinite ? $0.cost : nil },
                                     gap: forced.flatMap { $0.gap.isFinite ? $0.gap : nil })
            }
            let result = MemoryOutput(index: index, beams: reading.beams, legacy: id(original),
                                      automatic: id(decision?.text), manual: id(memory.manualSuggestion),
                                      removing: omitted, nearest: id(ranked.first?.phrase), match: match,
                                      ms: elapsed(start), matchMS: elapsed(encoded))
            print("memory-result", String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
            fflush(stdout)
        }
    }
}
