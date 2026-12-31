import Foundation
import Observation

/// A single USB connection owns the live draft and its worker. Only an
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
        if history.first?.id == entry.id { clearLatestFinal() }
        history.removeAll { $0.id == entry.id }
        saveHistory()
    }

    func clearHistory() {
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
    @ObservationIgnored private var insertion: Insertion?
    @ObservationIgnored var onPairing: () -> Void = {}
    @ObservationIgnored var onShortcutEnded: () -> Void = {}
    @ObservationIgnored weak var receiver: USBReceiver?
    @ObservationIgnored private var channel: ReadingChannel?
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

    func enable() {
        prepare(resuming: nil)
    }

    private func prepare(resuming resumed: ReadingChannel?) {
        guard phase == .off, receiver != nil else { return }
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
                    if send(.ready) { phase = .ready }
                    return
                }
                let connection = ReadingChannel(role: .mac)
                channel = connection
                phoneRequestedPairing = false
                phase = .connecting
                guard receiver?.sendControl(connection.hello()) == true else {
                    return failConnection()
                }
                schedule(.seconds(5)) { session in
                    session.disable("No response. Check that both apps are up to date.")
                }
            } catch {
                if !Task.isCancelled { disable(error.localizedDescription) }
            }
        }
    }

    func disable(_ reason: String? = nil) {
        pendingResume = nil
        let pairedOrPending = channel != nil
        if phoneRequestedPairing {
            _ = receiver?.sendControl(ReadingWire.pairingUnavailable())
            phoneRequestedPairing = false
        }
        phase = .off
        insertionIssue = nil
        phoneControls = false
        message = reason
        transcript = ""
        channel = nil
        work?.cancel()
        work = nil
        reader.cancel()
        discardFrames()
        if pairedOrPending { receiver?.resetConnection() }
    }

    func forgetPhone() {
        do {
            try pairingStore?.forget()
            remembersPhone = false
            pairingIssue = nil
            disable()
        } catch {
            pairingIssue = "Couldn’t remove the pairing from Keychain. Try again."
        }
    }

    static let connectionEnded = "Connection ended."

    func disconnected() {
        pendingResume = nil
        generation = nil
        guard phase != .off else { return }
        // The old socket is gone. Never close a replacement the USB loop may
        // already have opened by the time the UI processes the disconnect.
        channel = nil
        phoneRequestedPairing = false
        disable(Self.connectionEnded)
    }

    func track(_ frame: FaceFrame) {
        let next = frame.isTracked ? frame.signal("fitGeneration").flatMap {
            UInt16(exactly: ($0 * Float(UInt16.max)).rounded())
        } : nil
        guard next != generation else { return }
        generation = next
        cancelHold("Tracking changed. Face the camera and try again.")
    }

    func receive(_ payload: Data) {
        if phase == .off, ReadingWire.isResumeOffer(payload) {
            let candidate = ReadingChannel(role: .mac)
            pendingResume = nil
            guard let credential = try? pairingStore?.load(),
                  let reply = try? candidate.resumeReply(to: payload, using: credential),
                  receiver?.sendControl(reply) == true else {
                _ = receiver?.sendControl(ReadingWire.pairingUnavailable())
                return
            }
            pendingResume = candidate
            schedule(.seconds(3)) { session in session.pendingResume = nil }
            return
        }
        if phase == .off, ReadingWire.isResumeApproval(payload) {
            let candidate = pendingResume
            pendingResume = nil
            guard let candidate, let credential = try? pairingStore?.load() else {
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
            phoneRequestedPairing = true
            prepare(resuming: candidate)
            return
        }
        if payload == ReadingWire.pairingRequestPayload {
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
            switch try channel.receive(payload) {
            case .hello(let study):
                guard phase == .connecting, !study, !channel.dual,
                      let code = channel.fingerprint else { return failConnection() }
                try channel.confirmPairing()
                phase = .pairing(code)
                onPairing()
                schedule(.seconds(90)) { session in session.disable("Pairing timed out. Try again.") }
            case .allow, .allowCaptions:
                guard case .pairing = phase else { return failConnection() }
                timer?.cancel()
                if channel.captions { phoneControls = true }
                if let pairingStore, let credential = channel.approvedCredential {
                    do {
                        try pairingStore.save(credential)
                        remembersPhone = true
                        pairingIssue = nil
                    } catch {
                        pairingIssue = "Couldn’t save this pairing in Keychain. You may need to pair again."
                    }
                }
                phase = .ready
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
                updateTextIfNeeded()
            case .reject(let id):
                guard id == holdID else { return }
                transcript = ""
                if !discarded { message = "Tracking lost. Try again." }
                finishReading()
            case .end(let id):
                guard id == holdID else { return }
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
        let id = UInt64.random(in: 1...UInt64.max)
        guard send(.begin(id, studyMode: false)) else { return }
        holdID = id
        self.origin = origin
        message = nil
        transcript = ""
        frames.reserveCapacity(200 * ReadingWire.cropBytes)
        phase = .recording
        insertionIssue = nil
        if continuous {
            scheduleRenewal()
        } else {
            schedule(.milliseconds(7500)) { $0.release() }
        }
        insertion = captureInsertion()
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
                let reply = try await reader.transcribe(snapshot, preview: pass == .preview)
                guard !Task.isCancelled else { return }
                if holdID == id, !discarded {
                    let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                    let spoken = [committed, text].filter { !$0.isEmpty }.joined(separator: " ")
                    switch pass {
                    case .final:
                        // Only the Mac gets saved shortcut expansions. A phone
                        // sees what was spoken, even if insertion takes longer.
                        guard sendCaption(spoken, final: true) else { return }
                        transcript = spoken.isEmpty ? "" : expand(spoken)
                        if spoken.isEmpty { message = "No words recognized." }
                        if let insertion, !transcript.isEmpty {
                            let issue = await insertion(transcript)
                            guard !Task.isCancelled, holdID == id, phase == .decoding else { return }
                            insertionIssue = issue
                            if issue == nil { insertedCount += 1 }
                        }
                        if !transcript.isEmpty {
                            history.insert(HistoryEntry(id: UUID(), date: Date(), text: transcript), at: 0)
                            if history.count > Self.historyLimit { history.removeLast() }
                            saveHistory()
                        }
                        work = nil
                        finishReading(sentFinal: true)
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

    private func showDraft(_ text: String) {
        guard transcript != text else { return }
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
