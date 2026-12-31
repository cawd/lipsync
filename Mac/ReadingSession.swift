import Foundation
import Observation

@MainActor
protocol ReadingReceiver: AnyObject {
    func sendControl(_ packet: Data) -> Bool
    func resetConnection()
}

/// A single authenticated session owns the live draft. Only an
/// acknowledged, complete hold can replace the draft with a final result.
@MainActor @Observable
final class ReadingSession {
    enum Phase: Equatable {
        case off, preparing, connecting, pairing(String), ready, recording, finishing, decoding
    }
    private enum Origin { case phone, shortcut, indicator }

    private(set) var phase = Phase.off
    private(set) var message: String?
    private(set) var transcript = ""
    private(set) var frameCount = 0
    private(set) var generation: UInt16?
    private var origin: Origin?
    var phoneStarted: Bool { origin == .phone }
    var shortcutStarted: Bool { origin == .shortcut }
    var indicatorStarted: Bool { origin == .indicator }
    private(set) var insertedCount = 0
    private(set) var insertionIssue: String?
    var canStart: Bool { phase == .ready && generation != nil }

    struct HistoryEntry: Identifiable, Codable, Equatable {
        let id: UUID
        let date: Date
        let text: String
    }

    static let localHistory = URL.applicationSupportDirectory.appending(path: "LipSync/History.json")
    private static let historyLimit = 50
    private let historyURL: URL?
    private(set) var history = [HistoryEntry]()
    private(set) var historyError: String?
    private(set) var historyUnreadable = false

    func removeHistory(_ entry: HistoryEntry) {
        if review?.id == entry.id { dropReview() }
        if history.first?.id == entry.id { clearLatestFinal() }
        history.removeAll { $0.id == entry.id }
        saveHistory()
    }

    func clearHistory() {
        dropReview()
        clearLatestFinal()
        history.removeAll()
        historyUnreadable = false
        saveHistory()
    }

    // Only completed text enters this bounded file. Commit each change before
    // returning, including deletions, so quitting cannot lose a pending write.
    private func saveHistory() {
        guard let historyURL, !historyUnreadable else { return }
        do {
            let directory = historyURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(history)
            try data.write(to: historyURL, options: .atomic)
            historyError = nil
        } catch {
            historyError = "Couldn’t save history changes on this Mac."
        }
    }

    private func clearLatestFinal() {
        guard phase == .ready, history.first?.text == transcript else { return }
        clearText()
        insertionIssue = nil
    }

    @ObservationIgnored var expand: (String) -> String = { $0 }
    typealias Insertion = @MainActor (String) async -> String?
    @ObservationIgnored var captureInsertion: () -> Insertion? = { nil }
    @ObservationIgnored var authorizeReading: () -> Bool = { true }
    @ObservationIgnored private var insertion: Insertion?
    @ObservationIgnored var onPairing: () -> Void = {}
    @ObservationIgnored var onShortcutEnded: () -> Void = {}
    @ObservationIgnored weak var receiver: (any ReadingReceiver)?
    @ObservationIgnored var nearby = false
    @ObservationIgnored var pairingAllowed = false
    private(set) var approvedOnMac = false
    private(set) var approvedOnPhone = false
    @ObservationIgnored var onNearbyUpdate: (ReadingMessage, ContinuousClock.Instant) throws -> Void = { _, _ in }
    @ObservationIgnored var onReady: () -> Void = {}
    @ObservationIgnored private var idleExpiry: Task<Void, Never>?
    @ObservationIgnored private var sendingPreview = false
    @ObservationIgnored private var channel: ReadingChannel?
    @ObservationIgnored private var enrollment: (key: Data, deadline: ContinuousClock.Instant)?
    private var pendingResume: ReadingChannel?
    var reconnecting: Bool { pendingResume != nil }
    private let pairingStore: (any PairingStore)?
    private(set) var remembersPhone = false
    var pairingIssue: String?
    @ObservationIgnored private var phoneRequestedPairing = false
    // All phones use the same hello. Legacy phones cannot receive Ready.
    private let legacyMeshPhone: Bool
    @ObservationIgnored private var phoneControls = false
    @ObservationIgnored private let reader = ReaderProcess()
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var holdID: UInt64?
    @ObservationIgnored private var discarded = false
    @ObservationIgnored private var lastTimestamp: Double?
    @ObservationIgnored private var lastArrival: ContinuousClock.Instant?
    @ObservationIgnored private var frames = Data()
    @ObservationIgnored private var lastPreviewCount = 0
    @ObservationIgnored private var committed = ""
    private static let segmentFrames = 175
    private var continuous: Bool { phoneStarted && channel?.captions == true }

    // Self improvement. The choice is fixed when a hold begins.
    var selfImprovement = false {
        didSet { if !selfImprovement, let review { answer(review.id, .dismissed) } }
    }
    private(set) var review: PhraseReview?
    private(set) var feedbackCount = 0
    typealias Revisable = @MainActor (String) async -> Delivery
    /// Used instead of `captureInsertion` for holds that may be reviewed.
    @ObservationIgnored var captureRevisable: (() -> Revisable?)?
    @ObservationIgnored var onReview: (PhraseReview) -> Void = { _ in }
    @ObservationIgnored var onReviewEnded: () -> Void = {}
    /// Reports whether a correction or discard reached the editor.
    @ObservationIgnored var onRevised: (UUID, String?) -> Void = { _, _ in }
    /// Runs after the prompt closes and before typed text is changed.
    @ObservationIgnored var settleReview: @MainActor () async -> Void = {}
    // Backstops. The prompt normally ends its own countdown first.
    @ObservationIgnored var reviewTimeout = Duration.seconds(75)
    @ObservationIgnored var editingTimeout = Duration.seconds(300)
    @ObservationIgnored private var learning = false
    @ObservationIgnored private var evidence = ReviewEvidence()
    @ObservationIgnored private var revisable: Revisable?
    @ObservationIgnored private var delivered: Delivery?
    @ObservationIgnored private var reviewTimer: Task<Void, Never>?
    @ObservationIgnored private var revision: Task<Void, Never>?
    @ObservationIgnored private var holdWaiting: (@MainActor (Bool) -> Void)?
    @ObservationIgnored private var deferredIssue: String?

    @ObservationIgnored lazy var corrections = CorrectionLibrary(.init(
        list: { [reader] in try await reader.corrections() },
        remove: { [reader] in try await reader.removeCorrection($0) },
        clear: { [reader] in try await reader.clearCorrections() }))

    // Opt-in physical test timing. Never emit pairing details, frames or text.
    #if LIPSYNC_CLIP_PREVIEW
    private static let probing = ProcessInfo.processInfo.environment["LIPSYNC_WIRELESS_PROBE"] == "1"
    #endif
    private func probe(_ event: @autoclosure () -> String) {
        #if LIPSYNC_CLIP_PREVIEW
        guard Self.probing && nearby else { return }
        let now = String(format: "%.3f", Date.now.timeIntervalSince1970)
        FileHandle.standardError.write(Data("LipSync Wi-Fi \(now) \(event())\n".utf8))
        #endif
    }

    init(legacyMeshPhone: Bool = false, historyURL: URL? = nil, pairingStore: (any PairingStore)? = nil) {
        self.legacyMeshPhone = legacyMeshPhone
        self.historyURL = historyURL
        self.pairingStore = pairingStore
        remembersPhone = (try? pairingStore?.load()) != nil
        guard let historyURL else { return }
        do {
            let entries = try JSONDecoder().decode([HistoryEntry].self, from: Data(contentsOf: historyURL))
            history = Array(entries.prefix(Self.historyLimit))
        } catch CocoaError.fileReadNoSuchFile {
            // First launch.
        } catch {
            // Never overwrite an unreadable archive with a new empty session.
            historyUnreadable = true
            historyError = "Couldn’t open saved history. Clear history to start over."
        }
    }

    func startPairingSearch() {
        guard phase == .off else { return }
        pairingAllowed = enrollment == nil
        message = nil
    }

    #if LIPSYNC_CLIP_PREVIEW
    func startClipSetup(key: Data, deadline: ContinuousClock.Instant) {
        enrollment = (key, deadline)
        startPairingSearch()
    }
    #endif

    func endPairingSearch() {
        pairingAllowed = false
        enrollment = nil
    }

    // A freshly launched Clip must prove this specific invitation. Never
    // fall back to a saved pair or a comparison-code exchange on this route.
    private func resumeCredential() -> Data? {
        if let enrollment {
            guard nearby, ContinuousClock.now < enrollment.deadline else { return nil }
            return enrollment.key
        }
        return try? pairingStore?.load()
    }

    func enable() {
        guard phase == .off, receiver != nil else { return }
        if nearby {
            // Discovery is public. Never let an unknown device load the model
            // or interrupt an existing user's desktop with a pairing prompt.
            guard pairingAllowed else { return }
            message = nil
            pendingResume = nil
            beginHandshake()
        } else {
            prepare(resuming: nil)
        }
    }

    private func beginHandshake() {
        approvedOnMac = false
        approvedOnPhone = false
        let connection = ReadingChannel(role: .mac)
        channel = connection
        phoneRequestedPairing = false
        phase = .connecting
        guard receiver?.sendControl(connection.hello()) == true else { return failConnection() }
        schedule(.seconds(5)) { session in
            session.disable("No response. Check that both apps are up to date.")
        }
    }

    private func prepare(resuming resumed: ReadingChannel?) {
        guard receiver != nil else { return }
        idleExpiry?.cancel()
        idleExpiry = nil
        pendingResume = nil
        message = nil
        phase = .preparing
        work = Task {
            guard !Task.isCancelled else { return }
            do {
                try await reader.warmUp()
                guard !Task.isCancelled else { return }
                work = nil
                if let resumed {
                    channel = resumed
                    phoneRequestedPairing = false
                    phoneControls = true
                    if send(.ready) {
                        if approvedOnPhone && approvedOnMac { remember(resumed) }
                        becomeReady()
                    }
                    return
                }
                beginHandshake()
            } catch {
                if !Task.isCancelled {
                    work = nil
                    disable(error.localizedDescription)
                }
            }
        }
    }

    // A nearby phone is also an input device. A new relationship requires
    // approval on this Mac as well as on that phone, in either order.
    func approveNearby(code: String) {
        guard nearby, pairingAllowed, phase == .pairing(code), let channel else { return }
        approvedOnMac = true
        if approvedOnPhone { prepareApprovedPair(channel) }
    }

    private func prepareApprovedPair(_ connection: ReadingChannel) {
        pairingAllowed = false
        timer?.cancel()
        prepare(resuming: connection)
    }

    private func remember(_ connection: ReadingChannel) {
        guard let pairingStore, let credential = connection.approvedCredential else { return }
        do {
            try pairingStore.save(credential)
            remembersPhone = true
            pairingIssue = nil
        } catch {
            pairingIssue = "Couldn’t save this pairing in Keychain. You may need to pair again."
        }
    }

    private func becomeReady() {
        phase = .ready
        probe("ready")
        endPairingSearch()
        onReady()
    }

    func requestPreview(_ enabled: Bool) {
        guard nearby, sendingPreview != enabled else { return }
        switch phase {
        case .ready, .recording, .finishing, .decoding:
            if send(.preview(enabled)) { sendingPreview = enabled }
        default: break
        }
    }

    func disable(_ reason: String? = nil, keepIdleReader: Bool = false) {
        dropReview()
        deferredIssue = nil
        pendingResume = nil
        let pairedOrPending = channel != nil
        if phoneRequestedPairing {
            _ = receiver?.sendControl(ReadingWire.pairingUnavailable())
            phoneRequestedPairing = false
        }
        phase = .off
        // Wireless tracking belongs to one authenticated connection. Even a
        // fast reconnect must wait for a fresh, tracked frame before a hold.
        if nearby { generation = nil }
        approvedOnMac = false
        approvedOnPhone = false
        sendingPreview = false
        insertionIssue = nil
        phoneControls = false
        message = reason
        transcript = ""
        channel = nil
        work?.cancel()
        work = nil
        idleExpiry?.cancel()
        idleExpiry = nil
        if keepIdleReader {
            idleExpiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(45)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.reader.retire()
            }
        } else {
            reader.retire()
        }
        discardFrames()
        if pairedOrPending { receiver?.resetConnection() }
    }

    func forgetPhone() {
        do {
            try pairingStore?.forget()
            endPairingSearch()
            remembersPhone = false
            pairingIssue = nil
            disable()
        } catch {
            pairingIssue = "Couldn’t remove the pairing from Keychain. Try again."
        }
    }

    static let connectionEnded = "Connection ended."

    func disconnected() {
        if pendingResume != nil { timer?.cancel() }
        pendingResume = nil
        generation = nil
        guard phase != .off else { return }
        probe("interruption")
        // The old socket is gone. Never close a replacement the USB loop may
        // already have opened by the time the UI processes the disconnect.
        channel = nil
        phoneRequestedPairing = false
        // Losing a hold discards its frames and never schedules a final.
        // Reuse a warm worker only when it has no inference in flight.
        let idle = work == nil && (phase == .ready || phase == .recording || phase == .finishing)
        disable(Self.connectionEnded, keepIdleReader: idle)
    }

    func track(_ frame: FaceFrame) {
        let next = frame.isTracked ? frame.signal("fitGeneration").flatMap {
            UInt16(exactly: ($0 * Float(UInt16.max)).rounded())
        } : nil
        trackGeneration(next)
    }

    func trackGeneration(_ next: UInt16?) {
        guard next != generation else { return }
        if generation == nil && next != nil { probe("first tracked") }
        generation = next
        cancelHold("Tracking changed. Face the camera and try again.")
    }

    func receive(_ payload: Data, arrival: ContinuousClock.Instant = .now) {
        if phase == .off, ReadingWire.isResumeOffer(payload) {
            let candidate = ReadingChannel(role: .mac)
            pendingResume = nil
            guard let credential = resumeCredential(),
                  let reply = try? candidate.resumeReply(to: payload, using: credential, enrolling: enrollment != nil),
                  receiver?.sendControl(reply) == true else {
                _ = receiver?.sendControl(ReadingWire.pairingUnavailable())
                return
            }
            pendingResume = candidate
            // The phone waits for camera authorization and capture startup
            // before returning its proof. Match the restoring state timeout.
            schedule(.seconds(enrollment == nil ? 95 : 150)) { session in session.pendingResume = nil }
            return
        }
        if phase == .off, ReadingWire.isResumeApproval(payload) {
            let candidate = pendingResume
            timer?.cancel()
            pendingResume = nil
            guard let candidate, let credential = resumeCredential() else {
                _ = receiver?.sendControl(ReadingWire.pairingUnavailable())
                return
            }
            do {
                try candidate.acceptResume(payload, using: credential)
            } catch {
                _ = receiver?.sendControl(ReadingWire.pairingUnavailable())
                return
            }
            // Warm up only after both proofs succeed. Don't bring the window
            // forward, resume an interrupted phrase or send a begin command.
            if enrollment != nil {
                // The Mac issued the invitation to its paired development
                // device. The phone released its proof only after approval.
                // Save the channel's separate binding only after Ready.
                approvedOnMac = true
                approvedOnPhone = true
            } else {
                remembersPhone = true
                pairingIssue = nil
            }
            phoneRequestedPairing = true
            prepare(resuming: candidate)
            return
        }
        if payload == ReadingWire.pairingRequestPayload {
            if nearby && !pairingAllowed {
                _ = receiver?.sendControl(ReadingWire.pairingUnavailable())
                return
            }
            switch phase {
            case .off, .preparing:
                phoneControls = true
                phoneRequestedPairing = true
                // Show progress and recovery instructions even if warming up
                // the reader fails before a comparison code is available.
                if phase == .off { onPairing() }
                enable()
                return
            case .connecting:
                // Both devices asked to pair. Our hello is already in flight.
                phoneControls = true
                return
            default: break
            }
        }
        guard let channel else { return }
        do {
            let received = try channel.receive(payload)
            switch received {
            case .tracking, .mesh:
                guard nearby else { return failConnection() }
                switch phase {
                case .ready, .recording, .finishing, .decoding:
                    try onNearbyUpdate(received, arrival)
                default: failConnection()
                }
            case .hello(let study):
                guard phase == .connecting, !study, !channel.dual,
                      let code = channel.fingerprint else { return failConnection() }
                try channel.confirmPairing()
                phase = .pairing(code)
                onPairing()
                schedule(.seconds(90)) { session in session.disable("Pairing timed out. Try again.") }
            case .allow, .allowCaptions:
                guard case .pairing = phase else { return failConnection() }
                guard !nearby || channel.captions else { return failConnection() }
                if channel.captions { phoneControls = true }
                if nearby {
                    guard pairingAllowed, !approvedOnPhone else { return failConnection() }
                    approvedOnPhone = true
                    if approvedOnMac { prepareApprovedPair(channel) }
                } else {
                    timer?.cancel()
                    remember(channel)
                    becomeReady()
                }
            case .requestStart:
                phoneControls = true
                switch phase {
                case .ready:
                    if canStart { begin(.phone) } else { _ = send(.ready) }
                case .recording, .finishing:
                    // The Mac won a simultaneous start. Its existing begin
                    // serves as the response. Never queue a second phrase.
                    break
                default: failConnection()
                }
            case let .sample(id, sequence, timestamp, fit, pair):
                // A cancelled hold can still have records in flight.
                guard id == holdID, !discarded else { return }
                guard sequence == UInt64(frameCount), fit == generation,
                      continuous || frameCount < 200, pair.count == ReadingWire.cropBytes,
                      timestamp.isFinite, timestamp >= 0 else {
                    return cancelHold("Incomplete phrase. Please try again.")
                }
                // While one window is decoding, allow one queued window plus
                // the tail being captured. Never skip or overwrite a sample.
                guard frames.count < 2 * Self.segmentFrames * ReadingWire.cropBytes else {
                    return cancelHold("The reader fell behind. Please try again.")
                }
                if let lastTimestamp, timestamp <= lastTimestamp || timestamp - lastTimestamp > 0.09 {
                    return cancelHold("Video skipped frames. Please try again.")
                }
                lastTimestamp = timestamp
                lastArrival = .now
                frames.append(pair)
                frameCount += 1
                if frameCount == 1 { probe("first sample") }
                updateTextIfNeeded()
            case .reject(let id):
                guard id == holdID else { return }
                transcript = ""
                if !discarded { message = "Tracking lost. Try again." }
                finishReading()
            case .end(let id):
                guard id == holdID else { return }
                probe("end frames=\(frameCount)")
                // A release on the phone closes the hold immediately, even if
                // the Mac has not sent a stop or its stop is still in flight.
                guard phase == .recording || phase == .finishing else { return failConnection() }
                if discarded {
                    finishReading()
                    return
                }
                timer?.cancel()
                if frameCount < 10 {
                    message = "Try a slightly longer phrase."
                    finishReading()
                    return
                }
                phase = .decoding
                updateTextIfNeeded()
            default:
                failConnection()
            }
        } catch {
            failConnection()
        }
    }

    func pressShortcut() {
        begin(.shortcut)
    }

    /// Return false only when the viewer should open for setup. Busy clicks
    /// never take focus or stop a phrase started with another control.
    func toggleIndicator() -> Bool {
        switch phase {
        case .ready where canStart: begin(.indicator)
        case .recording:
            if indicatorStarted { release() }
        case .finishing, .decoding: break
        case .off, .preparing, .connecting, .pairing, .ready: return false
        }
        return true
    }

    private func begin(_ origin: Origin) {
        guard canStart else { return }
        guard authorizeReading() else {
            if origin == .phone { _ = send(.ready) }
            return
        }
        // Moving on keeps the phrase that was already typed.
        dropReview()
        let id = UInt64.random(in: 1...UInt64.max)
        guard send(.begin(id, studyMode: false)) else { return }
        learning = selfImprovement
        holdID = id
        self.origin = origin
        message = nil
        transcript = ""
        frames.reserveCapacity(200 * ReadingWire.cropBytes)
        phase = .recording
        probe("begin")
        insertionIssue = nil
        if continuous {
            scheduleRenewal()
        } else {
            schedule(.milliseconds(7500)) { $0.release() }
        }
        if let revision {
            holdWaiting?(true)
            // Pin the next caret only after the previous edit has settled.
            let pinned = Task { @MainActor [weak self] () -> Revisable? in
                await revision.value
                guard let self, self.holdID == id else { return nil }
                return self.pinTarget()
            }
            revisable = { text in
                guard let next = await pinned.value else { return Delivery() }
                return await next(text)
            }
            insertion = { [revisable] text in await revisable?(text).issue }
        } else if learning, captureRevisable != nil {
            revisable = pinTarget()
            insertion = nil
        } else {
            insertion = captureInsertion()
        }
    }

    private func pinTarget() -> Revisable? {
        if learning, let captureRevisable { return captureRevisable() }
        guard let insert = captureInsertion() else { return nil }
        return { text in
            let issue = await insert(text)
            return Delivery(issue: issue, mayHaveTyped: issue == nil)
        }
    }

    // Renew the phone's eight-second watchdog only for an uninterrupted
    // phone gesture. A release, interruption or stale feed ends the lease.
    private func scheduleRenewal() {
        schedule(.milliseconds(7200)) { session in
            guard session.phase == .recording, let id = session.holdID else { return }
            guard let last = session.lastArrival, last.duration(to: .now) <= .milliseconds(250) else {
                return session.cancelHold("Video stopped. Please try again.")
            }
            if session.send(.renew(id)) { session.scheduleRenewal() }
        }
    }

    func release() {
        guard phase == .recording, let holdID, send(.stop(holdID)) else { return }
        phase = .finishing
        if shortcutStarted { onShortcutEnded() }
        // Keep the live draft provisional until the phone flushes its last samples.
        schedule(.seconds(2)) { $0.failConnection() }
    }

    func cancelHold(_ reason: String = "Phrase discarded.") {
        guard phase == .recording || phase == .finishing, holdID != nil, !discarded else { return }
        // Drain packets already in flight. Ignore any outstanding draft reply.
        transcript = ""
        discarded = true
        frames = Data()
        frameCount = 0
        message = reason
        release()
    }

    func clearText() { transcript = "" }

    private enum Pass { case preview, segment, final }

    /// FLARE needs 10...200 frames per call. Finalize a seven-second window
    /// only once there is enough new video to decode even an immediate release.
    /// The next window begins at the very next sample on the same hold.
    private func updateTextIfNeeded() {
        guard work == nil, !discarded, let id = holdID,
              phase == .recording || phase == .decoding else { return }
        let count = frames.count / ReadingWire.cropBytes
        let pass: Pass
        let snapshot: Data
        if continuous && count >= Self.segmentFrames + 10 {
            pass = .segment
            let split = Self.segmentFrames * ReadingWire.cropBytes
            snapshot = Data(frames.prefix(split))
            frames = Data(frames.dropFirst(split))
            lastPreviewCount = 0
        } else {
            pass = phase == .recording ? .preview : .final
            if pass == .preview {
                // First look at 640 ms, then at most once per 400 ms of new video.
                guard count >= 16, count - lastPreviewCount >= 10 else { return }
                lastPreviewCount = count
            }
            snapshot = frames
        }

        work = Task {
            guard !Task.isCancelled else { return }
            do {
                let scored: ScoredReading
                if learning && pass != .preview {
                    scored = try await reader.transcribeLearning(snapshot)
                } else {
                    scored = ScoredReading(text: try await reader.transcribe(snapshot, preview: pass == .preview))
                }
                guard !Task.isCancelled else { return }
                if holdID == id, !discarded {
                    let text = scored.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if learning && pass != .preview { evidence.add(scored, silent: text.isEmpty) }
                    let spoken = [committed, text].filter { !$0.isEmpty }.joined(separator: " ")
                    switch pass {
                    case .final:
                        // Only the Mac gets saved shortcut expansions. A phone
                        // sees what was spoken, even if insertion takes longer.
                        guard sendCaption(spoken, final: true) else { return }
                        probe("final isEmpty=\(spoken.isEmpty)")
                        transcript = spoken.isEmpty ? "" : expand(spoken)
                        if spoken.isEmpty { message = "No words recognized." }
                        var delivery = Delivery()
                        if let revisable, !transcript.isEmpty {
                            delivery = await revisable(transcript)
                            guard !Task.isCancelled, holdID == id, phase == .decoding else { return }
                            insertionIssue = delivery.issue
                            probe("insertion success=\(delivery.issue == nil)")
                            if delivery.issue == nil && delivery.mayHaveTyped { insertedCount += 1 }
                        } else if let insertion, !transcript.isEmpty {
                            let issue = await insertion(transcript)
                            guard !Task.isCancelled, holdID == id, phase == .decoding else { return }
                            insertionIssue = issue
                            probe("insertion success=\(issue == nil)")
                            if issue == nil { insertedCount += 1 }
                        }
                        let entry = UUID()
                        if !transcript.isEmpty {
                            history.insert(HistoryEntry(id: entry, date: Date(), text: transcript), at: 0)
                            if history.count > Self.historyLimit { history.removeLast() }
                            saveHistory()
                            probe("history success=\(historyError == nil && !historyUnreadable)")
                        }
                        // The phrase is already typed, so ignoring the prompt costs nothing.
                        let pending = learning && selfImprovement && evidence.reviewable(spoken)
                            ? PhraseReview(id: entry, phrase: spoken, confidence: evidence.confidence,
                                           readings: evidence.readings) : nil
                        work = nil
                        finishReading(sentFinal: true)
                        if let pending, phase == .ready { open(pending, delivery) }
                        return
                    case .segment:
                        committed = spoken
                        if phase == .recording { showDraft(spoken) }
                        // Finish exceptionally long dictations with their tail
                        // intact rather than accumulating unbounded history text.
                        if committed.utf8.count >= 64 * 1024 { release() }
                    case .preview:
                        if phase == .recording && !text.isEmpty { showDraft(spoken) }
                    }
                }
                // An end marker or fresh samples may have arrived during inference.
                work = nil
                updateTextIfNeeded()
            } catch {
                guard !Task.isCancelled else { return }
                work = nil
                if holdID != id || discarded { updateTextIfNeeded(); return }
                if pass == .preview {
                    if phase == .recording { showDraft(committed) }
                    lastPreviewCount = 200
                    updateTextIfNeeded()
                } else if phase == .decoding {
                    transcript = ""
                    message = "Couldn’t read that phrase. Try again."
                    finishReading()
                } else {
                    cancelHold("Couldn’t read that phrase. Try again.")
                }
            }
        }
    }

    private func open(_ pending: PhraseReview, _ delivery: Delivery) {
        review = pending
        delivered = delivery
        expireReview(after: reviewTimeout)
        onReview(pending)
    }

    /// Give someone who is working in the prompt more time.
    func extendReview() {
        if review != nil { expireReview(after: editingTimeout) }
    }

    private func expireReview(after delay: Duration) {
        reviewTimer?.cancel()
        reviewTimer = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, let self, let id = self.review?.id else { return }
            self.answer(id, .dismissed)
        }
    }

    private func dropReview() {
        reviewTimer?.cancel()
        reviewTimer = nil
        delivered = nil
        guard review != nil else { return }
        review = nil
        onReviewEnded()
    }

    /// Resolve the open review once. Late or repeated answers are ignored.
    func answer(_ id: UUID, _ choice: PhraseReview.Answer) {
        guard let pending = review, pending.id == id else { return }
        var choice = choice
        if case .corrected(let raw) = choice {
            let text = ReviewLimits.clean(raw)
            choice = text.isEmpty ? .dismissed : text == ReviewLimits.clean(pending.phrase) ? .confirmed : .corrected(text)
        }
        let delivery = delivered ?? Delivery()
        dropReview()
        switch choice {
        case .dismissed: break
        case .confirmed: teach(.confirm, pending.readings)
        case .corrected(let phrase):
            let text = expand(phrase)
            transcript = text
            if let index = history.firstIndex(where: { $0.id == id }) {
                history[index] = HistoryEntry(id: id, date: history[index].date, text: text)
                saveHistory()
            }
            if phrase.utf8.count <= ReviewLimits.maxBytes { teach(.correct(phrase), pending.readings) }
            revise(id, delivery, to: text)
        case .discarded:
            revise(id, delivery, to: "")
        }
    }

    private func revise(_ id: UUID, _ delivery: Delivery, to text: String) {
        let discard = text.isEmpty
        guard delivery.mayHaveTyped else {
            if discard { forget(id) }
            onRevised(id, nil)
            return
        }
        holdWaiting = delivery.holdWaiting
        revision = Task { [weak self, settleReview] in
            var outcome = Delivery.Outcome.untouched
            if let revise = delivery.revise {
                await settleReview()
                outcome = await revise(text)
            }
            guard let self else { return }
            self.revision = nil
            self.holdWaiting = nil
            let issue: String? = switch outcome {
            case .revised: nil
            case .untouched: discard ? Delivery.notRemoved : Delivery.keptInHistory
            case .uncertain: Delivery.unconfirmed
            }
            if discard && issue == nil { self.forget(id) }
            if let issue {
                if self.phase == .ready, self.history.first?.id == id {
                    self.insertionIssue = issue
                } else if self.phase == .ready {
                    self.insertionIssue = self.insertionIssue ?? Delivery.earlier
                } else if self.holdID != nil {
                    self.deferredIssue = Delivery.earlier
                }
            }
            self.onRevised(id, issue)
        }
    }

    private func forget(_ id: UUID) {
        guard let entry = history.first(where: { $0.id == id }) else { return }
        removeHistory(entry)
    }

    private func teach(_ feedback: ReadingFeedback, _ readings: [String]) {
        let sent = reader.learn(feedback, readings: readings)
        Task { [weak self] in
            if await sent.value != nil {
                self?.feedbackCount += 1
            } else if let self, self.phase == .ready, self.message == nil, case .correct = feedback {
                self.message = "Couldn’t learn from that correction."
            }
        }
    }

    private func showDraft(_ text: String) {
        guard transcript != text else { return }
        probe("draft")
        transcript = text
        _ = sendCaption(text, final: false)
    }

    private func sendCaption(_ text: String, final: Bool) -> Bool {
        guard channel?.captions == true, let holdID else { return true }
        // Send a small, self-contained replacement so a correction can
        // remove earlier words. Start long tails on a UTF-8 scalar boundary.
        var caption = text
        if text.utf8.count > ReadingWire.maxCaptionBytes {
            let tail = text.utf8.suffix(ReadingWire.maxCaptionBytes - 3).drop { $0 & 0xC0 == 0x80 }
            caption = "…" + String(decoding: tail, as: UTF8.self)
        }
        return send(.caption(holdID: holdID, text: caption, final: final))
    }

    private func finishReading(sentFinal: Bool = false) {
        // A rejected, short, cancelled or failed hold invalidates its draft.
        guard sentFinal || sendCaption("", final: true) else { return }
        discardFrames()
        // Older phones return to idle on End/Reject. Sending an extra
        // message closes their socket, even for a short or cancelled hold.
        if !legacyMeshPhone || phoneControls {
            guard send(.ready) else { return }
        }
        phase = .ready
        if let deferredIssue {
            insertionIssue = insertionIssue ?? deferredIssue
            self.deferredIssue = nil
        }
    }

    private func discardFrames() {
        if shortcutStarted && phase != .finishing { onShortcutEnded() }
        origin = nil
        insertion = nil
        timer?.cancel()
        timer = nil
        frames = Data()
        frameCount = 0
        lastPreviewCount = 0
        lastTimestamp = nil
        lastArrival = nil
        committed = ""
        learning = false
        evidence = ReviewEvidence()
        revisable = nil
        holdWaiting?(false)
        holdID = nil
        discarded = false
    }

    private func schedule(_ duration: Duration, action: @escaping @MainActor (ReadingSession) -> Void) {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            if let self, !Task.isCancelled { action(self) }
        }
    }

    private func send(_ message: ReadingMessage) -> Bool {
        guard let data = try? channel?.packet(message), receiver?.sendControl(data) == true else {
            failConnection()
            return false
        }
        return true
    }

    private func failConnection() {
        disable("Couldn’t verify the reading stream. Reconnect and try again.")
    }
}
