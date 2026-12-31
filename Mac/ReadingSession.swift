import Foundation
import Observation

@MainActor
protocol ReadingReceiver: AnyObject {
    func sendControl(_ packet: Data) -> Bool
    func resetConnection()
}

/// A single authenticated session owns the live draft. Only an
/// acknowledged, complete hold is typed. An interrupted hold keeps the
/// text it had already finished.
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
    /// The notice explains an early stop and outranks the framing hint.
    private(set) var stoppedEarly = false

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
        pendingEntry = nil
        // Nothing from before this point may reappear.
        salvageEntry = UUID()
        salvaged = ""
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
            let entries = pendingEntry.map { Array(([$0] + history).prefix(Self.historyLimit)) } ?? history
            let data = try JSONEncoder().encode(entries)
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
        stoppedEarly = false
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
    // Older phones renew only the readings they started. A newer phone
    // accepts the offer in the hold ID before sending any sample.
    @ObservationIgnored private var bridgesGaps = false
    @ObservationIgnored private var awaitingAcceptance = false
    private var continuous: Bool { channel?.captions == true && (bridgesGaps || phoneStarted) }

    struct Timing {
        var renewal = Duration.seconds(2)
        var unattended = Duration.seconds(300)
        var backlogFrames = 1500
    }
    @ObservationIgnored var timing = Timing()
    // `frames` holds the run being decoded. Once a gap closes that run,
    // later runs wait here so no decoder window spans a gap.
    @ObservationIgnored private var laterRuns = [Data]()
    @ObservationIgnored private var runClosed = false
    @ObservationIgnored private var runFit: UInt16?
    @ObservationIgnored private var segmentInFlight = false
    @ObservationIgnored private var catchingUp = false
    @ObservationIgnored private var retried = false
    @ObservationIgnored private var handsFree = false
    @ObservationIgnored private var lastWords = ContinuousClock.now
    @ObservationIgnored private var interruption: String?
    @ObservationIgnored private var ignoreSamples = false
    @ObservationIgnored private var settled = false
    @ObservationIgnored private var lastSpeech = ""
    // Written to disk at once, shown when typing ends.
    @ObservationIgnored private var pendingEntry: HistoryEntry?
    // The decode in flight outlives its connection so its text can be kept.
    @ObservationIgnored private var inFlight: (task: Task<String, Error>, pass: Pass, id: UInt64)?
    @ObservationIgnored private var salvage: Task<Void, Never>?
    @ObservationIgnored private var salvageEntry: UUID?
    @ObservationIgnored private var salvaged = ""
    @ObservationIgnored private var quitting = false
    @ObservationIgnored private var typing: Task<String?, Never>?
    @ObservationIgnored private var savedNotice: String?
    private(set) var canDiscard = false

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
            // Finish decoding what an interrupted reading left behind.
            await salvage?.value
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
        if let savedNotice {
            insertionIssue = savedNotice
            stoppedEarly = true
            self.savedNotice = nil
        }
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
        pendingResume = nil
        revealPendingEntry()
        saveInterrupted()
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
        insertionIssue = savedNotice
        stoppedEarly = savedNotice != nil
        phoneControls = false
        message = reason
        transcript = ""
        channel = nil
        work?.cancel()
        work = nil
        if salvage == nil { inFlight?.task.cancel() }
        inFlight = nil
        idleExpiry?.cancel()
        idleExpiry = nil
        if keepIdleReader || salvage != nil {
            expireIdleReader()
        } else {
            reader.cancel()
        }
        discardFrames()
        if pairedOrPending { receiver?.resetConnection() }
    }

    private func expireIdleReader() {
        idleExpiry = Task { [weak self] in
            await self?.salvage?.value
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.reader.cancel()
        }
    }

    /// Quitting saves the text already decoded and stops the reader.
    func shutDown() {
        quitting = true
        salvage?.cancel()
        salvage = nil
        disable()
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
        // Losing a hold never types. Reuse a warm worker when it has no
        // inference in flight or still has video to decode for History.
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
        // Samples carry their own track, so a negotiated reading waits here.
        guard !bridgesGaps, !awaitingAcceptance else { return }
        interrupt("Tracking was lost.", otherwise: "Tracking changed. Face the camera and try again.")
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
                guard id == holdID, !discarded, !ignoreSamples else { return }
                if awaitingAcceptance { declineContinuous() }
                let bridges = bridgesGaps
                guard sequence == UInt64(frameCount), bridges || fit == generation,
                      continuous || frameCount < 200, pair.count == ReadingWire.cropBytes,
                      timestamp.isFinite, timestamp >= 0 else {
                    return interrupt("The video was incomplete.", otherwise: "Incomplete phrase. Please try again.",
                                     ignoreRest: true)
                }
                // Never skip or overwrite a sample. When the buffer is full,
                // stop capturing and decode everything already received.
                // Older phones wait for at most three passes after stopping.
                let limit = bridges ? timing.backlogFrames : 2 * Self.segmentFrames
                guard bufferedFrames < limit else {
                    return interrupt("The reader fell behind.", otherwise: "", ignoreRest: true, always: true)
                }
                if let lastTimestamp {
                    let gap = timestamp - lastTimestamp
                    if gap <= 0 || (!bridges && gap > ReadingWire.maxSampleGap) {
                        return interrupt("Video skipped frames.", otherwise: "Video skipped frames. Please try again.",
                                         ignoreRest: true)
                    }
                    if gap > ReadingWire.maxSampleGap || fit != runFit { closeRun() }
                }
                runFit = fit
                lastTimestamp = timestamp
                lastArrival = .now
                if runClosed { laterRuns[laterRuns.count - 1].append(pair) } else { frames.append(pair) }
                frameCount += 1
                if frameCount == 1 { probe("first sample") }
                updateTextIfNeeded()
            case .acceptContinuous(let id):
                guard id == holdID, awaitingAcceptance else { return }
                awaitingAcceptance = false
                bridgesGaps = true
                if phase == .recording { scheduleRenewal() }
            case .lock(let id):
                guard id == holdID, !handsFree else { return }
                handsFree = true
                lastWords = .now
            case .reject(let id):
                guard id == holdID else { return }
                if !discarded && (hasProgress || interruption != nil) {
                    markInterrupted("The video from your iPhone was interrupted.")
                    timer?.cancel()
                    phase = .decoding
                    updateTextIfNeeded()
                    return
                }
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
        let offers = channel?.captions == true
        var id = ReadingWire.continuousHoldID()
        while !offers && ReadingWire.offersContinuous(id) { id = UInt64.random(in: 1...UInt64.max) }
        guard send(.begin(id, studyMode: false)) else { return }
        holdID = id
        awaitingAcceptance = offers
        self.origin = origin
        message = nil
        transcript = ""
        frames.reserveCapacity(200 * ReadingWire.cropBytes)
        phase = .recording
        probe("begin")
        insertionIssue = nil
        stoppedEarly = false
        handsFree = origin == .indicator
        lastWords = .now
        canDiscard = true
        if continuous {
            scheduleRenewal()
        } else {
            schedule(.milliseconds(7500)) { $0.release() }
        }
        insertion = captureInsertion()
    }

    private func declineContinuous() {
        awaitingAcceptance = false
        if generation == nil {
            interrupt("Tracking was lost.", otherwise: "Tracking changed. Face the camera and try again.")
        }
    }

    // Renew the phone's eight-second watchdog well before it lapses, so a
    // hung Mac still stops capture. A release ends the lease.
    private func scheduleRenewal() {
        schedule(timing.renewal) { session in
            guard session.phase == .recording, let id = session.holdID else { return }
            if session.handsFree, session.lastWords.duration(to: .now) >= session.timing.unattended {
                let reason = "Stopped after no words were recognized for a while."
                return session.interrupt(reason, otherwise: reason)
            }
            let silence = session.lastArrival?.duration(to: .now)
            if !session.bridgesGaps, silence.map({ $0 > .milliseconds(250) }) ?? true {
                // An older phone accepts renewal only on a fresh stream.
                guard let silence, silence < .seconds(1) else {
                    return session.interrupt("Video stopped.", otherwise: "Video stopped. Please try again.")
                }
                return session.scheduleRenewal()
            }
            if session.send(.renew(id)) { session.scheduleRenewal() }
        }
    }

    func release() {
        guard phase == .recording, let holdID, send(.stop(holdID)) else { return }
        phase = .finishing
        if shortcutStarted { onShortcutEnded() }
        // Keep the live draft provisional until the phone flushes its last samples.
        schedule(.seconds(bridgesGaps || awaitingAcceptance ? 6 : 2)) { $0.failConnection() }
    }

    func cancelHold(_ reason: String = "Phrase discarded.") {
        guard phase == .recording || phase == .finishing, holdID != nil, !discarded else { return }
        // Drain packets already in flight. Ignore any outstanding draft reply.
        transcript = ""
        discarded = true
        canDiscard = false
        dropFrames()
        committed = ""
        frameCount = 0
        message = reason
        release()
    }

    /// Throw away the whole reading, up until its text is being typed.
    func discardReading() {
        guard canDiscard, phase == .decoding else { return cancelHold() }
        discarded = true
        transcript = ""
        message = "Phrase discarded."
        finishReading()
    }

    /// End capture early because the Mac is going away. Keeps finished text.
    func interruptReading(_ reason: String) {
        interrupt(reason, otherwise: reason)
    }

    private var bufferedFrames: Int {
        laterRuns.reduce(frames.count) { $0 + $1.count } / ReadingWire.cropBytes
    }

    private var hasProgress: Bool {
        !committed.isEmpty || segmentInFlight ||
            (continuous && (runClosed || bufferedFrames >= Self.segmentFrames + 10))
    }

    private func interrupt(_ reason: String, otherwise legacy: String,
                           ignoreRest: Bool = false, always: Bool = false) {
        guard phase == .recording || phase == .finishing, holdID != nil, !discarded else { return }
        guard always || hasProgress || interruption != nil else { return cancelHold(legacy) }
        if ignoreRest { ignoreSamples = true }
        markInterrupted(reason)
        release()
    }

    private func markInterrupted(_ reason: String) {
        if interruption == nil { interruption = reason }
        insertion = nil
    }

    private func closeRun() {
        let minimum = 10 * ReadingWire.cropBytes
        if runClosed {
            if laterRuns[laterRuns.count - 1].count < minimum { laterRuns.removeLast() }
            laterRuns.append(Data())
        } else if frames.count >= minimum {
            runClosed = true
            laterRuns = [Data()]
        } else {
            frames = Data()
            lastPreviewCount = 0
        }
    }

    private func advanceRun() {
        while runClosed && frames.count < 10 * ReadingWire.cropBytes {
            frames = laterRuns.removeFirst()
            runClosed = !laterRuns.isEmpty
            lastPreviewCount = 0
        }
    }

    private func dropFrames() {
        frames = Data()
        laterRuns = []
        runClosed = false
    }

    private func notice(_ reason: String) -> String { reason + " Your text is saved in History." }

    private func saveInterrupted() {
        guard let id = holdID, !discarded, !settled else { return }
        let reason = interruption ?? "The connection ended."
        let released = phase == .finishing || phase == .decoding
        let keepRest = !quitting && (hasProgress || interruption != nil || released)
        salvaged = committed
        salvageEntry = nil
        recordSalvage(reason)
        guard keepRest else { return }

        let running = inFlight
        var windows = [Data]()
        let current = running.flatMap { $0.id == id && $0.pass != .preview ? $0.task : nil }
        // A final pass in flight already covers the buffered frames.
        let runs = current != nil && running?.pass == .final ? [] : [frames] + laterRuns
        let size = ReadingWire.cropBytes
        for run in runs {
            var rest = run[...]
            while rest.count >= (Self.segmentFrames + 10) * size {
                windows.append(Data(rest.prefix(Self.segmentFrames * size)))
                rest = rest.dropFirst(Self.segmentFrames * size)
            }
            if rest.count >= 10 * size { windows.append(Data(rest)) }
        }
        guard current != nil || !windows.isEmpty else { return }
        salvage = Task { [weak self, reader] in
            defer { if !Task.isCancelled { self?.salvage = nil } }
            // The reader serves one request at a time.
            let first = try? await running?.task.value
            guard !Task.isCancelled else { return }
            if current != nil, let first { self?.appendSalvage(first, reason) }
            for window in windows {
                guard let reply = try? await reader.transcribe(window, preview: false),
                      !Task.isCancelled else { return }
                self?.appendSalvage(reply, reason)
            }
        }
    }

    private func appendSalvage(_ reply: String, _ reason: String) {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        salvaged = [salvaged, text].filter { !$0.isEmpty }.joined(separator: " ")
        recordSalvage(reason)
    }

    private func recordSalvage(_ reason: String) {
        let text = salvaged.isEmpty ? "" : expand(salvaged)
        guard !text.isEmpty else { return }
        if let salvageEntry {
            // Respect an entry the user removed in the meantime.
            guard let index = history.firstIndex(where: { $0.id == salvageEntry }) else { return }
            history[index] = HistoryEntry(id: salvageEntry, date: history[index].date, text: text)
            saveHistory()
            return
        }
        salvageEntry = addToHistory(text)
        savedNotice = notice(reason)
        if phase == .ready {
            insertionIssue = savedNotice
            stoppedEarly = true
            savedNotice = nil
        }
    }

    @discardableResult
    private func addToHistory(_ text: String) -> UUID {
        let entry = HistoryEntry(id: UUID(), date: Date(), text: text)
        show(entry)
        return entry.id
    }

    private func revealPendingEntry() {
        guard let entry = pendingEntry else { return }
        pendingEntry = nil
        show(entry, save: false)
    }

    private func show(_ entry: HistoryEntry, save: Bool = true) {
        history.insert(entry, at: 0)
        if history.count > Self.historyLimit { history.removeLast() }
        if save { saveHistory() }
        probe("history success=\(historyError == nil && !historyUnreadable)")
    }

    func clearText() { transcript = "" }

    private enum Pass { case preview, segment, final }

    /// FLARE needs 10...200 frames per call. Finalize a seven-second window
    /// only once there is enough new video to decode even an immediate release.
    /// The next window begins at the very next sample on the same hold.
    private func updateTextIfNeeded() {
        guard work == nil, !discarded, let id = holdID,
              phase == .recording || phase == .decoding else { return }
        advanceRun()
        let count = frames.count / ReadingWire.cropBytes
        let pass: Pass
        let snapshot: Data
        if continuous && count >= Self.segmentFrames + 10 {
            pass = .segment
            let split = Self.segmentFrames * ReadingWire.cropBytes
            snapshot = Data(frames.prefix(split))
            frames = Data(frames.dropFirst(split))
            lastPreviewCount = 0
        } else if runClosed {
            pass = .segment
            snapshot = frames
            frames = Data()
            lastPreviewCount = 0
        } else {
            pass = phase == .recording ? .preview : .final
            if pass == .preview {
                // First look at 640 ms, then at most once per 400 ms of new video.
                guard !catchingUp, count >= 16, count - lastPreviewCount >= 10 else { return }
                lastPreviewCount = count
            }
            snapshot = frames
        }

        segmentInFlight = pass == .segment
        let decoding = Task { try await decode(snapshot, pass: pass, id: id) }
        inFlight = (decoding, pass, id)
        work = Task {
            guard !Task.isCancelled else { return }
            do {
                let reply = try await decoding.value
                guard !Task.isCancelled else { return }
                inFlight = nil
                segmentInFlight = false
                if holdID == id, !discarded {
                    let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                    let spoken = [committed, text].filter { !$0.isEmpty }.joined(separator: " ")
                    if pass == .segment { noteProgress(text, frames: snapshot) }
                    switch pass {
                    case .final:
                        // Only the Mac gets saved shortcut expansions. A phone
                        // sees what was spoken, even if insertion takes longer.
                        let result = spoken.isEmpty ? "" : expand(spoken)
                        let target = settle(result)
                        // The text is complete. Neither a lost phone nor its
                        // finish timeout may drop it or cut typing short.
                        // History shows it once typing ends.
                        if !result.isEmpty {
                            pendingEntry = HistoryEntry(id: UUID(), date: Date(), text: result)
                            saveHistory()
                        }
                        let delivered = sendCaption(spoken, final: true)
                        if delivered {
                            probe("final isEmpty=\(spoken.isEmpty)")
                            transcript = result
                            if spoken.isEmpty { message = interruption ?? "No words recognized." }
                        }
                        if let target, !result.isEmpty {
                            let issue = await type(result, into: target)
                            probe("insertion success=\(issue == nil)")
                            if issue == nil { insertedCount += 1 }
                            guard !Task.isCancelled, holdID == id, phase == .decoding else { return }
                            insertionIssue = issue
                        }
                        guard delivered else { return }
                        revealPendingEntry()
                        work = nil
                        finishReading(sentFinal: true)
                        return
                    case .segment:
                        committed = spoken
                        if phase == .recording { showDraft(spoken) }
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
                inFlight = nil
                segmentInFlight = false
                if holdID != id || discarded { updateTextIfNeeded(); return }
                if pass == .preview {
                    if phase == .recording { showDraft(committed) }
                    lastPreviewCount = 200
                    updateTextIfNeeded()
                } else if !committed.isEmpty {
                    // Keep what was finished and stop asking the reader.
                    markInterrupted("The reader stopped working.")
                    ignoreSamples = true
                    dropFrames()
                    if phase == .decoding { updateTextIfNeeded() } else { release() }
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

    private func decode(_ snapshot: Data, pass: Pass, id: UInt64) async throws -> String {
        // A gap or a fault can leave nothing decodable after the last window.
        if pass == .final && snapshot.count < 10 * ReadingWire.cropBytes { return "" }
        do {
            return try await reader.transcribe(snapshot, preview: pass == .preview)
        } catch {
            // Give a failed window one more attempt per reading.
            guard pass == .segment, bridgesGaps, !retried, !Task.isCancelled,
                  holdID == id, !discarded else { throw error }
            retried = true
            return try await reader.transcribe(snapshot, preview: false)
        }
    }

    private func noteProgress(_ text: String, frames window: Data) {
        if handsFree, !text.isEmpty {
            if text != lastSpeech, SpeechActivity.isSpeech(text, frames: window) { lastWords = .now }
            lastSpeech = text
        }
        // Leave the reader free for full passes until it catches up.
        catchingUp = bufferedFrames > 75
        // Progress keeps the phone waiting while a long backlog decodes.
        if phase == .decoding && bridgesGaps { _ = sendCaption(committed, final: false) }
    }

    private func settle(_ result: String) -> Insertion? {
        canDiscard = false
        settled = true
        guard let interruption else { return insertion }
        insertion = nil
        stoppedEarly = true
        if !result.isEmpty {
            insertionIssue = notice(interruption)
            savedNotice = insertionIssue
        }
        return nil
    }

    // Typing outlives the connection. A later result waits its turn.
    private func type(_ text: String, into target: @escaping Insertion) async -> String? {
        let previous = typing
        let current = Task { @MainActor in
            _ = await previous?.value
            return await target(text)
        }
        typing = current
        let issue = await current.value
        if typing == current { typing = nil }
        return issue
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
        savedNotice = nil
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
        laterRuns = []
        runClosed = false
        bridgesGaps = false
        awaitingAcceptance = false
        runFit = nil
        segmentInFlight = false
        catchingUp = false
        retried = false
        handsFree = false
        interruption = nil
        ignoreSamples = false
        settled = false
        lastSpeech = ""
        canDiscard = false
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

/// Decides whether a finished window shows someone talking. The decoder
/// invents a few words from incidental movement, so a window counts only
/// with several distinct words and sustained motion around the mouth.
enum SpeechActivity {
    static func isSpeech(_ text: String, frames: Data) -> Bool {
        let count = frames.count / ReadingWire.cropBytes
        guard count >= 10 else { return false }
        // Per seven seconds: three distinct words and half a second of
        // motion. Mouthed test windows had at least ten words and three seconds.
        let scale = min(1, Double(count) / 175)
        let words = Set(text.lowercased().split(whereSeparator: \.isWhitespace))
        guard words.count >= max(2, Int((3 * scale).rounded(.up))) else { return false }
        return movingFrames(frames, enough: max(4, Int(12 * scale)))
    }

    /// Follows the engine's motion gate: pooled cells of the lip crop,
    /// compared 120 ms apart after removing global change. Sampling half
    /// the pixels and frames keeps this cheap on the main actor.
    private static func movingFrames(_ frames: Data, enough: Int) -> Bool {
        let side = ReadingWire.cropWidth, cells = side / 4, total = cells * cells
        let count = frames.count / ReadingWire.cropBytes
        let needed = (enough + 1) / 2
        var grid = [Float](repeating: 0, count: total)
        var delta = [Float](repeating: 0, count: total)
        return frames.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
            func pool(_ index: Int, _ sign: Float) {
                let base = index * ReadingWire.cropBytes + side * side
                for row in stride(from: 0, to: side, by: 2) {
                    for column in stride(from: 0, to: side, by: 2) {
                        grid[(row >> 2) * cells + (column >> 2)] += sign * Float(bytes[base + row * side + column])
                    }
                }
            }
            var moving = 0
            for index in stride(from: 3, to: count, by: 2) {
                for cell in 0..<total { grid[cell] = 0 }
                pool(index, 0.25)
                pool(index - 3, -0.25)
                delta = grid.sorted()
                let median = (delta[total / 2 - 1] + delta[total / 2]) / 2
                var inner: Float = 0, outer: Float = 0
                for row in 7..<15 {
                    for column in 4..<18 { inner += abs(grid[row * cells + column] - median) }
                }
                for cell in 0..<(4 * cells) {
                    outer += abs(grid[cell] - median) + abs(grid[total - 1 - cell] - median)
                }
                inner /= 8 * 14
                outer /= Float(8 * cells)
                if inner > 2.3 && inner > 1.15 * outer + 0.65 {
                    moving += 1
                    if moving >= needed { return true }
                }
            }
            return false
        }
    }
}
