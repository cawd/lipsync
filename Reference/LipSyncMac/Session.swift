import AppKit
import AVFoundation
import SwiftUI

@MainActor
final class Session: ObservableObject {
    let shortcut = ShortcutController()
    private let camera = MacCamera()
    lazy var practice = Practice(camera: camera)
    private let decoder = CoreMLDecoder()
    private let pill = PillPanel()
    private var target: TextDestination?
    private var receipt: TextDestination.Receipt?
    private var work: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var liveDraft: Task<Void, Never>?
    private var recording = false
    private var started = false
    private var draft = ""
    private var sample = false
    private let store = LearningStore()
    private var indexing: Task<Void, Never>?
    private var lastNativeClip: MouthClip?
    private var lastCaptured = Date.distantPast
    private var captureSession = UUID()
    @Published private(set) var lastSaved = false
    var canConfirm: Bool {
        guard let last, lastNativeClip != nil, !lastWasSample, !last.mock, !busy, !lastSaved else { return false }
        return (1...240).contains(last.text.count) && last.text.contains { $0.isLetter || $0.isNumber }
    }
    private var nextTraining = false
    private var workerRunning = false
    private var pendingRefresh: LearningStore.Status?
    @Published private(set) var learning: LearningIndicator?
    var closeMenu: () -> Void = {}
    var editLast: () -> Void = {}
    @Published private(set) var insertionNotice: String?
    @Published private(set) var busy = false
    @Published private(set) var last: DecodeResult?
    @Published private(set) var lastWasSample = false
    @Published private(set) var ready = false
    @Published private(set) var readerChoice = MacReaderChoice.personal
    @Published private(set) var switchingReader = false
    @Published private(set) var readerError: String?
    @AppStorage("insertOnRelease") var autoInsert = true

    func setup() {
        pill.onConfirm = { [weak self] in self?.confirmLast() }
        pill.onPaste = { [weak self] in self?.pasteLast() }
        pill.onEdit = { [weak self] in self?.editLast() }
        pill.onCancel = { [weak self] in self?.cancel() }
        shortcut.onPress = { [weak self] in self?.press() }
        shortcut.onRelease = { [weak self] in self?.release() }
        shortcut.onCancel = { [weak self] in self?.cancel() }
        shortcut.start()
        camera.warmUp()
        let startup = store.status
        learning = store.needsRun ? .starting : startup?.indicator
        Task.detached(priority: .userInitiated) { MacCleanup.warmUp() }
        Task {
            await restoreReader()
            await decoder.warmUp()
            do {
                try await refreshModel(required: startup?.state == "ready")
            } catch {
                if !workerRunning, !store.needsRun {
                    if startup?.state == "ready" { pendingRefresh = startup }
                    learning = .paused(error.localizedDescription)
                }
            }
            ready = CoreMLDecoder.isInstalled
            if !workerRunning, store.needsRun || learning?.running == true { train() }
        }
    }

    private func restoreReader() async {
        let choice = MacReaderChoice.selected
        guard choice != .personal else { return }
        do {
            try await decoder.selectReader(choice, projection: nil)
            readerChoice = choice
        } catch {
            readerError = "\(choice.rawValue) couldn’t load. Using Personal."
            MacReaderChoice.selected = .personal
        }
    }

    func changeReader(_ choice: MacReaderChoice) {
        guard ready, !busy, !workerRunning, !switchingReader, choice != readerChoice, practice.phase == .idle else { return }
        switchingReader = true
        readerError = nil
        indexing?.cancel()
        Task {
            do {
                try await decoder.selectReader(choice, projection: store.projection)
                readerChoice = choice
                MacReaderChoice.selected = choice
            } catch {
                readerError = "Couldn’t switch models. Your previous model is still active."
            }
            rebuildMemory()
            switchingReader = false
        }
    }

    private func press() {
        guard ready, !switchingReader, !busy, practice.phase == .idle else { return }
        if practice.focused { practice.press(); return }
        busy = true
        recording = true
        sample = false
        draft = ""
        // Return immediately from the event tap. Don't wait there for AX or AVFoundation.
        work = Task {
            guard !Task.isCancelled else { return }
            let front = autoInsert ? TextDestination.prepare() : nil
            // A local hold needs the menu to stay focused through key-up.
            if !shortcut.localOnly { closeMenu() }
            do {
                // Ordinary Option shortcuts shouldn't flash the HUD or open the camera.
                try await Task.sleep(for: .milliseconds(95))
                Task.detached(priority: .userInitiated) { LocalCleanup.warmUp() }
                pill.show(.starting, "Starting camera…")
                async let opening: Void = camera.begin()
                target = front?.resolve()
                if let screen = target?.screen { pill.display = screen }
                try await opening
                try Task.checkCancellation()
                started = true
                pill.show(.tracking, "Finding your lips…")
                timeout = Task {
                    try? await Task.sleep(for: .seconds(15))
                    if !Task.isCancelled { release() }
                }
                try await stream()
            } catch { fail(error) }
        }
    }

    private func stream() async throws {
        var sent = 0
        while !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(55))
            let tracked = await camera.tracking()
            try Task.checkCancellation()
            guard let tracked else {
                pill.show(.tracking, "Face the camera")
                continue
            }
            pill.levels = tracked
            pill.show(.live, draft.isEmpty ? "Mouth your message" : draft)
            // Keep motion feedback responsive during recognition. Do not queue
            // old frames behind the reader or let a late draft overwrite release.
            guard liveDraft == nil, let clip = await camera.snapshot(),
                  clip.frames.count >= 11, clip.frames.count >= sent + 6 else { continue }
            try Task.checkCancellation()
            sent = clip.frames.count
            let window = MouthClip(frames: Array(clip.frames.suffix(160)))
            liveDraft = Task {
                defer { if !Task.isCancelled { liveDraft = nil } }
                let text = try? await decoder.livePreview(window)
                guard !Task.isCancelled, recording, let text, !text.isEmpty else { return }
                draft = LocalCleanup.capitalizingPronouns(text)
                if pill.phase == .live { pill.show(.live, draft) }
            }
        }
    }

    private func preview(_ clip: MouthClip) async throws {
        try Task.checkCancellation()
        let words = try? await decoder.preview(clip)
        try Task.checkCancellation()
        if let words, !words.isEmpty {
            draft = words
            pill.show(.live, words)
        }
    }

    private func release() {
        if practice.phase != .idle { practice.release(); return }
        guard recording else { return }
        guard started else { cancel(); return }
        let releasedAt = ContinuousClock.now
        recording = false
        started = false
        timeout?.cancel()
        liveDraft?.cancel()
        liveDraft = nil
        work?.cancel()
        pill.show(.finishing, draft.isEmpty ? "Reading lips…" : draft)
        work = Task {
            do {
                try Task.checkCancellation()
                let clips = try await camera.finish(at: releasedAt)
                try await finalize(clips.recognition, native: clips.native)
            } catch { fail(error) }
        }
    }

    private func finalize(_ clip: MouthClip, native: MouthClip?, insertSample: Bool = false) async throws {
        try Task.checkCancellation()
        let start = ContinuousClock.now
        let raw: DecodeResult
        let suggestion: String?
        if sample {
            raw = try await decoder.decode(clip, context: "")
            suggestion = nil
        } else {
            (raw, suggestion) = try await decoder.decodeHoldOptions(clip)
        }
        try Task.checkCancellation()
        pill.show(.finishing, raw.text)
        let final = ContinuousClock.now
        var context = ""
        if !sample, let prior = receipt, let last, let target, target.continues(prior, previous: last.text) {
            context = String(last.text.suffix(240))
        }
        receipt = nil
        let cleaned = await MacCleanup.clean(raw, context: context)
        let result: DecodeResult
        if sample { result = LocalCleanup.present(cleaned, personalized: raw.original != nil) }
        else { result = await decoder.presentHold(raw, cleaned: cleaned, suggestion: suggestion) }
        try Task.checkCancellation()
        if CommandLine.arguments.contains("--smoke-test") {
            print("Recognition", start.duration(to: final), "cleanup", final.duration(to: .now))
        }
        var inserted = false
        var notice: String?
        if (!sample || insertSample) && autoInsert {
            if let target {
                let separator = LocalCleanup.separator(after: context, before: result.text)
                notice = await target.insert(separator + result.text)
                try Task.checkCancellation()
                inserted = notice == nil
                if inserted && !sample { receipt = target.receipt(prefix: separator) }
            } else {
                notice = TextDestination.authorized ? "Click in a text field before holding the shortcut." : "Allow Accessibility to insert text."
            }
        }
        insertionNotice = notice
        if !sample {
            let now = Date()
            if now.timeIntervalSince(lastCaptured) > 15 * 60 { captureSession = UUID() }
            lastCaptured = now
        }
        lastSaved = false
        lastNativeClip = sample ? nil : native
        last = result
        lastWasSample = sample
        target = nil
        busy = false
        pill.setConfirmation(canConfirm: canConfirm, saved: lastSaved)
        pill.editable = !sample
        pill.show(inserted ? .inserted : .copy, result.text)
    }

    /// An explicit retry into the currently focused editor. The panel is
    /// nonactivating. Never try the original target again after an uncertain write.
    func pasteLast() {
        guard !busy, let last else { return }
        receipt = nil
        let front = TextDestination.prepare()
        closeMenu()
        busy = true
        pill.show(.finishing, last.text)
        work = Task {
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            let notice: String?
            if let destination = front?.resolve() {
                notice = await destination.insert(last.text)
            } else {
                notice = TextDestination.authorized ? "Focus a text field, then click Paste." : "Allow Accessibility to insert text."
            }
            guard !Task.isCancelled else { return }
            insertionNotice = notice
            busy = false
            pill.setConfirmation(canConfirm: canConfirm, saved: lastSaved)
            pill.editable = !lastWasSample
            pill.show(notice == nil ? .inserted : .copy, last.text)
        }
    }

    func cancel() {
        if practice.phase != .idle { practice.cancel(); return }
        liveDraft?.cancel()
        liveDraft = nil
        work?.cancel()
        timeout?.cancel()
        camera.cancel()
        target = nil
        busy = false
        recording = false
        started = false
        pill.dismiss()
    }

    private func fail(_ error: Error) {
        guard !Task.isCancelled else { return }
        cancel()
        pill.show(.error, error.localizedDescription)
    }

    func trySample(insert: Bool = false) {
        guard ready, !switchingReader, !busy, practice.phase == .idle else { return }
        let front = insert && autoInsert ? TextDestination.prepare() : nil
        sample = true
        busy = true
        draft = ""
        closeMenu()
        Task.detached(priority: .userInitiated) { LocalCleanup.warmUp() }
        pill.show(.starting, "Reading sample…")
        work = Task {
            do {
                if insert {
                    try await Task.sleep(for: .milliseconds(95))
                    target = front?.resolve()
                    if let screen = target?.screen { pill.display = screen }
                }
                let clip = try await Self.demoClip()
                let start = ContinuousClock.now
                for count in stride(from: 15, through: clip.frames.count, by: 10) {
                    try await Task.sleep(until: start.advanced(by: .milliseconds(count * 40)), clock: .continuous)
                    try await preview(MouthClip(frames: Array(clip.frames.prefix(count).suffix(100))))
                }
                pill.show(.finishing, draft.isEmpty ? "Reading lips…" : draft)
                try await finalize(clip, native: nil, insertSample: insert)
            } catch { fail(error) }
        }
    }

    private nonisolated static func demoClip() async throws -> MouthClip {
        guard let file = Bundle.main.url(forResource: "cropped", withExtension: "gif") else {
            throw DecodeError.server("Run scripts/setup-model.sh and rebuild to include the sample.")
        }
        return try MouthClip.sample(at: file)
    }

    static func checkReaders() async throws {
        let decoder = CoreMLDecoder()
        let store = LearningStore()
        let clip = try await Self.demoClip()
        await decoder.warmUp()
        var previous = [MacReaderChoice: [String]]()
        for choice in MacReaderChoice.available + MacReaderChoice.available.reversed() {
            try await decoder.selectReader(choice, projection: store.projection)
            if choice != .personal {
                let changed = try await decoder.refreshProjection(at: store.projection)
                guard !changed else { throw DecodeError.invalidResponse }
            }
            let draft = try await decoder.livePreview(clip)
            let beams = try await decoder.analyzeHold(clip).beams
            guard draft?.isEmpty == false, beams.first?.isEmpty == false else { throw DecodeError.invalidResponse }
            if choice != .personal {
                if let prior = previous[choice], prior != beams { throw DecodeError.invalidResponse }
                previous[choice] = beams
            }
            print(choice.rawValue, "preview and final OK", beams.count, "candidates")
        }
    }

    // Runs only the public sample, with no camera, event listeners, clipboard or AX.
    func smokeTest() async throws {
        let clip = try await Self.demoClip()
        let start = ContinuousClock.now
        let warm = Task.detached { MacCleanup.warmUp() }
        await restoreReader()
        if readerError != nil { throw DecodeError.modelUnavailable }
        print("Reader", readerChoice.rawValue)
        await decoder.warmUp()
        await warm.value
        print("Warm-up", start.duration(to: .now))
        for count in [15, 25, 50, 75, 100] {
            let tick = ContinuousClock.now
            try await preview(MouthClip(frames: Array(clip.frames.prefix(count))))
            print("Draft", count, tick.duration(to: .now), "characters", draft.count)
        }
        guard !draft.isEmpty else { throw DecodeError.invalidResponse }
        sample = true
        let release = ContinuousClock.now
        try await finalize(clip, native: nil)
        guard let last, !last.text.isEmpty else { throw DecodeError.invalidResponse }
        print("Final", release.duration(to: .now), "characters", last.text.count, "LLM available", LocalCleanup.isAvailable)
        pill.dismiss()
    }

    func confirmLast() {
        guard canConfirm, let last, let lastNativeClip else { return }
        do {
            try store.save(clip: lastNativeClip, original: last.text, phrase: last.text, confirmed: true,
                           sessionID: captureSession, createdAt: lastCaptured)
            lastSaved = true
            train()
            pill.setConfirmation(canConfirm: canConfirm, saved: lastSaved)
        } catch {
            pill.setConfirmation(canConfirm: canConfirm, saved: lastSaved)
            pill.show(.error, error.localizedDescription)
        }
    }

    func correct(_ text: String) async throws {
        guard let last, let lastNativeClip, !lastWasSample else { return }
        let text = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let original = last.original ?? last.text
        if text == last.text {
            if !lastSaved {
                try store.save(clip: lastNativeClip, original: text, phrase: text, confirmed: true,
                               sessionID: captureSession, createdAt: lastCaptured)
                lastSaved = true
                pill.setConfirmation(canConfirm: false, saved: true)
                train()
            }
            return
        }
        receipt = nil
        try store.save(clip: lastNativeClip, original: original, phrase: text,
                       sessionID: captureSession, createdAt: lastCaptured)
        lastSaved = true
        pill.setConfirmation(canConfirm: false, saved: true)
        train()
        // The signature cache keys by crop bytes. If recognition was stabilized,
        // only an explicit edit needs a fresh native signature for backfill parity.
        await decoder.indexCorrection(lastNativeClip, phrase: text, backfill: false)
        try await decoder.remember(original: original, phrase: text)
        NotificationCenter.default.post(name: .vocabularyChanged, object: nil)
        if self.last?.text == last.text {
            self.last = DecodeResult(text: text, alternatives: [], mock: false, original: original)
        }
    }

    private func refreshModel(required: Bool = true) async throws {
        if readerChoice != .personal { rebuildMemory(); return }
        if FileManager.default.fileExists(atPath: store.projection.path) {
            do { try await decoder.refreshProjection(at: store.projection) }
            catch { throw DecodeError.server("Couldn’t load the model update. The previous reader is still active.") }
        } else if required {
            throw DecodeError.server("The saved model update is missing. Check the local learning folder.")
        }
        rebuildMemory()
    }

    private func rebuildMemory() {
        // Newly aligned name clips are available even if the existing projection won.
        indexing?.cancel()
        indexing = Task.detached(priority: .utility) { [weak self, store, decoder] in
            await decoder.clearNameSegments()
            await VisualMemory.backfill(store: store) { clip, phrase, parent in
                while !Task.isCancelled, await self?.busy == true {
                    try? await Task.sleep(for: .milliseconds(150))
                }
                guard !Task.isCancelled, self != nil else { return }
                await decoder.indexCorrection(clip, phrase: phrase, backfill: true, parent: parent)
            }
        }
    }

    func train(optimize: Bool = false) {
        if workerRunning { nextTraining = true; return }
        workerRunning = true
        learning = pendingRefresh != nil && !store.needsRun ? .loading : .starting
        Task {
            defer { workerRunning = false }
            var fullFit = optimize
            repeat {
                nextTraining = false
                let previous = pendingRefresh
                pendingRefresh = nil
                do {
                    let report: LearningStore.Status
                    if let previous, !store.needsRun, !fullFit {
                        report = previous
                    } else {
                        report = try await store.run(optimize: fullFit) { [self] progress in
                            guard !Task.isCancelled, learning != progress else { return }
                            learning = progress
                        }
                    }
                    fullFit = false
                    if report.state == "ready" {
                        pendingRefresh = report
                        learning = .loading
                        try await refreshModel()
                        pendingRefresh = nil
                    }
                    // The worker normally consumes edits made during a pass.
                    // Only relaunch if an edit arrived after its final scan.
                    if nextTraining && store.needsRun { learning = .starting }
                    else { learning = report.indicator; return }
                } catch {
                    learning = .paused(error.localizedDescription)
                    return
                }
            } while nextTraining
        }
    }
}
