import Foundation
import Observation

@MainActor
protocol ReadingReceiver: AnyObject {
    func sendControl(_ packet: Data) -> Bool
    func resetConnection()
}

/// A route that looks for iPhones waiting to pair.
@MainActor
protocol PairingReceiver: ReadingReceiver {
    /// Drops this iPhone and leaves it alone for the rest of the search.
    func skipPeer()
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

    private(set) var phase = Phase.off {
        didSet { if (oldValue == .off) != (phase == .off) { onLinkChanged(phase != .off) } }
    }
    /// A proven connection began or ended.
    @ObservationIgnored var onLinkChanged: (Bool) -> Void = { _ in }
    private(set) var message: String?
    /// The reader couldn't start for a saved iPhone. That drops the link and
    /// the iPhone retries, so this outlasts `message` until the next success.
    private(set) var readerFailed = false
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
    /// Something the user should hear about briefly, even with no window open.
    /// `problem` marks text that may not have reached the editor.
    @ObservationIgnored var onNotice: (_ text: String, _ problem: Bool) -> Void = { _, _ in }
    @ObservationIgnored private var announcedRefusal: String?
    /// Set while the user ends the connection on this Mac.
    @ObservationIgnored var quietDisconnect = false
    static let discardedNotice = "Phrase discarded."
    /// The notice explains an early stop and outranks the framing hint.
    private(set) var stoppedEarly = false

    struct HistoryEntry: Identifiable, Codable, Equatable {
        let id: UUID
        let date: Date
        let text: String
    }

    static let localHistory = URL.applicationSupportDirectory.appending(
        path: Bundle.main.bundleIdentifier?.hasSuffix(".preview") == true ? "LipSync Preview/History.json"
            : Bundle.main.object(forInfoDictionaryKey: "LipSyncChannel") as? String == "lab"
            ? "LipSync Lab/History.json" : "LipSync/History.json")
    private static let historyLimit = 50
    private let historyURL: URL?
    private(set) var history = [HistoryEntry]()
    private(set) var historyError: String?
    private(set) var historyUnreadable = false

    /// For a moment after a clean reading fills an empty History, the window
    /// marks the success before showing the phrase. `history` already has it.
    private var celebrated: UUID?
    var celebration: HistoryEntry? {
        guard let celebrated, history.count == 1, history[0].id == celebrated else { return nil }
        return history[0]
    }
    @ObservationIgnored var celebrationTime = Duration.milliseconds(1500)
    @ObservationIgnored private var celebrationTimer: Task<Void, Never>?

    func endCelebration() {
        celebrationTimer?.cancel()
        celebrationTimer = nil
        if celebrated != nil { celebrated = nil }
    }

    private func celebrate(_ id: UUID) {
        endCelebration()
        celebrated = id
        celebrationTimer = Task { [weak self, celebrationTime] in
            do { try await Task.sleep(for: celebrationTime) } catch { return }
            self?.endCelebration()
        }
    }

    func removeHistory(_ entry: HistoryEntry) {
        if celebrated == entry.id { endCelebration() }
        if review?.id == entry.id { dropReview() }
        if history.first?.id == entry.id { clearLatestFinal() }
        history.removeAll { $0.id == entry.id }
        saveHistory()
    }

    func clearHistory() {
        endCelebration()
        dropReview()
        clearLatestFinal()
        pendingEntry = nil
        // Nothing from before this point may reappear.
        for leftover in leftovers { leftover.cleared = true }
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
    // Committed pairing with a nearby iPhone. See NearbyPairing.
    private(set) var seeksPhone = false
    /// The current connection in a search may be the saved iPhone.
    @ObservationIgnored private var resumesWhileSeeking = false
    private(set) var pairingNotice: String?
    @ObservationIgnored private var skipReason: String?
    @ObservationIgnored private var exchange: NearbyPairing?
    @ObservationIgnored var pairingLimiter = PairingLimiter.shared
    @ObservationIgnored var macIdentity = MacIdentity(name: "Mac")
    @ObservationIgnored var approvalTime = Duration.seconds(90)
    /// The search ended without a pairing. The route should close.
    @ObservationIgnored var onSearchEnded: () -> Void = {}
    /// Whether this Mac's setup page is on screen to show the code.
    @ObservationIgnored var showsPairingCode: () -> Bool = { true }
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
    @ObservationIgnored private var joiner = WindowJoiner()
    private static let legacyBacklogFrames = 350
    // A fault after this much video keeps the reading.
    private static let progressFrames = 185
    // Older phones renew only the readings they started. A newer phone
    // accepts the offer in the hold ID before sending any sample.
    @ObservationIgnored private var bridgesGaps = false
    @ObservationIgnored private var awaitingAcceptance = false
    // Remembered per hold, because a disconnect drops the channel before
    // deciding whether to keep the buffered video.
    @ObservationIgnored private var offeredContinuous = false
    private var continuous: Bool { offeredContinuous && (bridgesGaps || phoneStarted) }

    struct Timing {
        var renewal = Duration.seconds(2)
        var unattended = Duration.seconds(300)
        var backlogFrames = 1500
    }
    @ObservationIgnored var timing = Timing()

    // Negotiation. `agreement` stays nil with phones from before it.
    @ObservationIgnored var protocolOffer = ProtocolOffer.current
    @ObservationIgnored private(set) var agreement: ProtocolAgreement?
    @ObservationIgnored private var negotiatedReady = true
    private var capture: CaptureFormat { agreement?.capture ?? .v1 }
    private(set) var updateRequired: UpdateRequirement?
    /// Tunables and notice text for the connected iPhone.
    @ObservationIgnored var phoneSettings = PhoneSettings() {
        didSet {
            guard phoneSettings != oldValue else { return }
            switch phase {
            case .ready, .recording, .finishing, .decoding: _ = sendSettings()
            default: break
            }
        }
    }

    // Script channel with the iPhone interface. See ScriptChannel.
    /// `js.` features offered from the next negotiation on.
    @ObservationIgnored var jsFeatures = [String]()
    /// Messages are decoded only while a handler is set.
    @ObservationIgnored var onPhoneMessage: ((_ topic: String, _ data: ChannelJSON) -> Void)?
    @ObservationIgnored var onPhoneRaw: ((_ tag: UInt8, _ body: Data) -> Void)?
    @ObservationIgnored private var inbox: ScriptChannel.Receiver<ScriptChannel.Incoming>?
    @ObservationIgnored private var scriptRecords: UInt16 = 0
    @ObservationIgnored private var outbox: ScriptChannel.Outbox?
    @ObservationIgnored private var pump: Task<Void, Never>?
    private var offered: ProtocolOffer {
        var offer = protocolOffer.adding(scriptFeatures: jsFeatures)
        offer.macName = macIdentity.name
        return offer
    }
    var hasScriptChannel: Bool { outbox != nil }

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
    @ObservationIgnored private var inFlight: (task: Task<ScoredReading, Error>, pass: Pass, id: UInt64,
                                               window: WindowJoiner.Window)?
    @ObservationIgnored private var readerQueue: Task<Void, Never>?
    // Video left by interrupted readings is decoded behind the next connection.
    @MainActor private final class Leftover {
        let reason: String
        let learn: Bool
        let date = Date()
        var text: String
        var joiner: WindowJoiner
        var entry: UUID?
        var cleared = false
        var superseded = false
        init(reason: String, learn: Bool, text: String, joiner: WindowJoiner) {
            self.reason = reason
            self.learn = learn
            self.text = text
            self.joiner = joiner
        }
    }
    @ObservationIgnored private var leftovers = [Leftover]()
    @ObservationIgnored private var salvage: Task<Void, Never>?
    @ObservationIgnored private var salvageWaiters = [CheckedContinuation<Void, Never>]()
    @ObservationIgnored private var quitting = false
    @ObservationIgnored private var typing: Task<Delivery, Never>?
    @ObservationIgnored private var savedNotice: String?
    private(set) var canDiscard = false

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
        clearUpdateRequired()
    }

    #if LIPSYNC_CLIP_PREVIEW
    func startClipSetup(key: Data, deadline: ContinuousClock.Instant) {
        enrollment = (key, deadline)
        startPairingSearch()
    }
    #endif

    func endPairingSearch() {
        if readerFailed { readerFailed = false }
        pairingAllowed = false
        enrollment = nil
        endSeeking()
    }

    // MARK: Nearby pairing

    static let cancelledOnPhone = "Pairing was cancelled on your iPhone."
    static let declinedOnPhone = "Your iPhone skipped this Mac. Try again to pair with it."
    static let pairingTimedOut = "Pairing timed out. Try again."
    static let noOtherPhoneMessage = "No other iPhone is ready to pair."
    static let limitedOnPhone = "That iPhone has had too many pairing attempts. Try again later."
    static let cameraDeniedOnPhone = "Allow camera access for \(PairingChannel.current.appName) in Settings on your iPhone, then try again."

    func seekPhone() {
        guard phase == .off else { return }
        pairingAllowed = false
        message = nil
        pairingNotice = nil
        exchange = nil
        seeksPhone = true
    }

    private func endSeeking() {
        exchange = nil
        resumesWhileSeeking = false
        if seeksPhone { seeksPhone = false }
        if pairingNotice != nil { pairingNotice = nil }
        skipReason = nil
    }

    /// Reached or lost an iPhone waiting for its saved Mac during a search.
    func awaitSavedPhone(_ reached: Bool) {
        guard seeksPhone, exchange == nil else { return }
        if !reached {
            guard resumesWhileSeeking else { return }
            disconnected()
            resumesWhileSeeking = false
            return
        }
        resumesWhileSeeking = phase == .off
    }

    /// Connected to an iPhone that is waiting to pair.
    func greetPhone() {
        guard seeksPhone, phase == .off else { return }
        if let wait = pairingLimiter.wait() { return stopSeeking(nil, PairingLimiter.message(wait: wait)) }
        let next = NearbyPairing(role: .mac, offer: offered, mac: macIdentity)
        guard let greeting = try? next.greet(), receiver?.sendControl(greeting) == true else {
            return dropPhone()
        }
        exchange = next
        schedule(.seconds(8)) { $0.dropPhone() }
    }

    /// The user left setup on this Mac.
    func cancelSeeking() {
        guard seeksPhone else { return }
        pendingResume = nil
        if let exchange { _ = receiver?.sendControl(exchange.end(.cancelled)) }
        endSeeking()
        timer?.cancel()
        channel = nil
        phoneRequestedPairing = false
        disable()
    }

    private func cancelSeekingAndClose() -> Bool {
        stopSeeking(.cancelled, "Setup wasn’t on screen. Try again.")
        return true
    }

    /// Moves on to another iPhone nearby.
    func skipPhone() {
        guard seeksPhone, case .pairing = phase, let exchange else { return }
        _ = receiver?.sendControl(exchange.end(.declined))
        skipReason = Self.noOtherPhoneMessage
        dropPhone(skip: true, notice: "Looking for another iPhone.")
    }

    private func dropPhone(skip: Bool = false, notice: String? = nil) {
        timer?.cancel()
        exchange = nil
        channel = nil
        approvedOnMac = false
        approvedOnPhone = false
        phase = .off
        if let notice { pairingNotice = notice }
        if skip, let route = receiver as? any PairingReceiver { route.skipPeer() }
        else { receiver?.resetConnection() }
    }

    private func stopSeeking(_ reason: NearbyPairing.End?, _ text: String) {
        if let reason, let exchange { _ = receiver?.sendControl(exchange.end(reason)) }
        endSeeking()
        timer?.cancel()
        // Closing the route lets the last packet through.
        channel = nil
        phoneRequestedPairing = false
        disable(text)
        onSearchEnded()
    }

    private func phoneEnded(_ reason: NearbyPairing.End) {
        switch reason {
        case .cancelled: stopSeeking(nil, Self.cancelledOnPhone)
        case .declined:
            skipReason = Self.declinedOnPhone
            dropPhone(skip: true, notice: "Looking for another iPhone.")
        case .busy: dropPhone(notice: "An iPhone nearby is pairing with another Mac.")
        case .limited:
            skipReason = Self.limitedOnPhone
            dropPhone(skip: true)
        case .timedOut: stopSeeking(nil, Self.pairingTimedOut)
        case .cameraDenied:
            stopSeeking(nil, Self.cameraDeniedOnPhone)
        case .failed: stopSeeking(nil, "Your iPhone couldn’t finish pairing. Try again.")
        }
    }

    /// Every iPhone in reach was skipped.
    func noOtherPhone() {
        guard seeksPhone, phase == .off, exchange == nil else { return }
        stopSeeking(nil, skipReason ?? Self.noOtherPhoneMessage)
    }

    /// Returns true when the packet belonged to this search.
    private func receiveSeeking(_ payload: Data) -> Bool {
        guard seeksPhone else { return false }
        if resumesWhileSeeking {
            // This connection carries only the saved pairing's exchange.
            if phase == .preparing { return false }
            if phase == .off, ReadingWire.isResumeOffer(payload) || ReadingWire.isResumeApproval(payload) { return false }
            dropPhone()
            return true
        }
        if let exchange, NearbyPairing.isEnd(payload) {
            if let reason = exchange.endReason(payload) { phoneEnded(reason) }
            else if phase != .preparing { dropPhone(skip: true) }
            return true
        }
        if phase == .preparing { return false }
        guard let exchange else {
            dropPhone()
            return true
        }
        do {
            if NearbyPairing.isCommitment(payload) {
                let reply = try exchange.reveal(after: payload)
                // From here the other side can learn the code.
                guard pairingLimiter.record() else {
                    _ = receiver?.sendControl(NearbyPairing.end(.limited))
                    stopSeeking(nil, PairingLimiter.message(wait: pairingLimiter.wait()))
                    return true
                }
                guard receiver?.sendControl(reply) == true else { dropPhone(); return true }
                schedule(.seconds(8)) {
                    $0.skipReason = "Your iPhone didn’t respond. Try again."
                    $0.dropPhone(skip: true)
                }
            } else if NearbyPairing.isOpening(payload) {
                try exchange.accept(opening: payload)
                guard let code = exchange.code else { throw NearbyPairing.Failure.unexpected }
                channel = exchange.channel
                approvedOnMac = false
                approvedOnPhone = false
                pairingNotice = nil
                phase = .pairing(code)
                schedule(approvalTime) { $0.stopSeeking(.timedOut, Self.pairingTimedOut) }
            } else {
                try exchange.acceptApproval(payload)
                approvedOnPhone = true
                // One tap on the iPhone completes pairing. This Mac answers
                // only while its setup page shows the code.
                guard showsPairingCode() else { return cancelSeekingAndClose() }
                guard let approval = try? exchange.approve(), receiver?.sendControl(approval) == true else {
                    stopSeeking(nil, "The connection was interrupted. Try again.")
                    return true
                }
                approvedOnMac = true
                finishSeeking(exchange)
            }
        } catch {
            // Includes any attempt to fall back to the older exchange.
            skipReason = "Couldn’t verify that iPhone. Try again."
            dropPhone(skip: true)
        }
        return true
    }

    private func finishSeeking(_ exchange: NearbyPairing) {
        guard exchange.isComplete else { return }
        timer?.cancel()
        phoneRequestedPairing = true
        prepare(resuming: exchange.channel)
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
        let connection = ReadingChannel(role: .mac, offer: offered)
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
            // Leftovers of an interrupted reading continue in the background,
            // so a long backlog cannot outlast the phone's reconnect timeout.
            guard !Task.isCancelled else { return }
            do {
                try await reader.warmUp()
                guard !Task.isCancelled else { return }
                work = nil
                if let resumed {
                    channel = resumed
                    phoneRequestedPairing = false
                    phoneControls = true
                    negotiate(resumed, sendsReady: true)
                    return
                }
                beginHandshake()
            } catch {
                if !Task.isCancelled {
                    work = nil
                    disable(error.localizedDescription)
                    if resumed != nil && nearby && !seeksPhone { readerFailed = true }
                }
            }
        }
    }

    private func negotiate(_ connection: ReadingChannel, sendsReady: Bool) {
        guard connection.captions else { return open(connection, sendsReady: sendsReady) }
        negotiatedReady = sendsReady
        if connection.negotiates {
            guard let data = try? connection.negotiate(), receiver?.sendControl(data) == true else {
                return failConnection()
            }
            schedule(.seconds(10)) { $0.failConnection() }
        } else if case .updateRequired(let refusal) = ProtocolOutcome.negotiate(mac: protocolOffer, phone: .legacy) {
            refuse(refusal)
        } else {
            open(connection, sendsReady: sendsReady)
        }
    }

    private func open(_ connection: ReadingChannel, sendsReady: Bool = true) {
        clearUpdateRequired()
        if phoneSettings != PhoneSettings(), !sendSettings() { return }
        if sendsReady {
            guard send(.ready) else { return }
            if approvedOnPhone && approvedOnMac { remember(connection) }
        } else {
            // Older wired phones are ready as soon as they approve.
            if connection.negotiates, !send(.ready) { return }
            remember(connection)
        }
        closeScriptChannel()
        if connection.agreement?.supports(.jsChannel) == true {
            // The USB socket holds 8 KiB and drops the link on a short write.
            outbox = nearby ? ScriptChannel.Outbox() : ScriptChannel.Outbox(chunkSize: 2048, maxRawBytes: 2048)
            inbox = ScriptChannel.Receiver(prepare: { $0 }) { [weak self] incoming, ticket in
                DispatchQueue.main.async {
                    defer { ticket.finish() }
                    guard ticket.isCurrent, let self else { return }
                    switch incoming {
                    case .message(let message): self.onPhoneMessage?(message.topic, message.data)
                    case let .raw(tag, body): self.onPhoneRaw?(tag, body)
                    }
                }
            }
        }
        becomeReady()
    }

    /// Queues a message for the iPhone interface. False when the channel is
    /// closed, the message is invalid or too large, or the rate limit is hit.
    @discardableResult
    func sendToPhone(topic: String, data: ChannelJSON) -> Bool {
        guard outbox?.admits(0) == true, let payload = ScriptChannel.encode(topic: topic, data: data),
              outbox?.enqueue(message: payload) == true else { return false }
        pumpScriptChannel()
        return true
    }

    /// Queues raw bytes under a tag from 201 to 255.
    @discardableResult
    func sendRawToPhone(tag: UInt8, body: Data) -> Bool {
        guard ScriptChannel.rawTags.contains(tag), outbox?.enqueue(tag: tag, body: body) == true else { return false }
        pumpScriptChannel()
        return true
    }

    private func pumpScriptChannel() {
        guard pump == nil else { return }
        pump = Task { [weak self] in
            // Let control messages queued in this turn go first.
            await Task.yield()
            while !Task.isCancelled, self?.writeScriptRecord() == true {
                try? await Task.sleep(for: .milliseconds(20))
            }
            if !Task.isCancelled { self?.pump = nil }
        }
    }

    private func writeScriptRecord() -> Bool {
        guard let record = outbox?.next(), let channel else { return false }
        guard let data = try? channel.packet(.unknown(tag: record.tag, body: record.body)) else { return true }
        guard receiver?.sendControl(data) == true else {
            // The sealed record used a counter, so the link can't continue.
            pump = nil
            failConnection()
            return false
        }
        return true
    }

    private func receiveScriptRecord(_ tag: UInt8, _ body: Data) {
        guard outbox != nil, ScriptChannel.carries(tag) else { return }
        scriptRecords &+= 1
        if Int(scriptRecords) % ScriptChannel.receiptInterval == 0,
           let data = try? channel?.packet(.unknown(tag: ScriptChannel.tag, body: ScriptChannel.receipt(scriptRecords))),
           receiver?.sendControl(data) != true {
            return failConnection()
        }
        guard (tag == ScriptChannel.tag ? onPhoneMessage != nil : onPhoneRaw != nil) else { return }
        inbox?.receive(tag: tag, body: body)
    }

    private func closeScriptChannel() {
        pump?.cancel()
        pump = nil
        outbox = nil
        inbox?.close()
        inbox = nil
        scriptRecords = 0
    }

    private func sendSettings() -> Bool {
        agreement?.supports(.settings) == true ? send(.settings(phoneSettings)) : true
    }

    private func refuse(_ refusal: UpdateRequirement) {
        // Closing tells the phone its reply arrived.
        phoneRequestedPairing = false
        disable(refusal.message)
        updateRequired = refusal
        insertionIssue = refusal.message
        // Reconnect attempts repeat the same refusal.
        if announcedRefusal != refusal.message {
            announcedRefusal = refusal.message
            onNotice(refusal.message, true)
        }
    }

    private func clearUpdateRequired() {
        announcedRefusal = nil
        guard let updateRequired else { return }
        if insertionIssue == updateRequired.message { insertionIssue = savedNotice }
        self.updateRequired = nil
    }

    // The earlier exchange still requires approval on this Mac as well as
    // on the phone, in either order.
    func approveNearby(code: String) {
        guard !seeksPhone else { return }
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
        if readerFailed { readerFailed = false }
        if exchange != nil { pairingLimiter.reset() }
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
        let cutShort = holdID != nil && !discarded && !settled && !quitting && !quietDisconnect
        let earlier = interruption
        endCelebration()
        dropReview()
        deferredIssue = nil
        pendingResume = nil
        revealPendingEntry()
        saveInterrupted()
        let pairedOrPending = channel != nil
        if phoneRequestedPairing {
            _ = receiver?.sendControl(exchange?.end(.failed) ?? ReadingWire.pairingUnavailable())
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
        agreement = nil
        closeScriptChannel()
        work?.cancel()
        work = nil
        if salvage == nil { inFlight?.task.cancel() }
        inFlight = nil
        idleExpiry?.cancel()
        idleExpiry = nil
        if keepIdleReader || salvage != nil {
            expireIdleReader()
        } else {
            reader.retire()
        }
        discardFrames()
        if cutShort, let reason {
            if let savedNotice { onNotice(savedNotice, true) }
            else { onNotice(earlier ?? (reason == Self.connectionEnded ? "Reading stopped. The connection ended." : reason), false) }
        }
        if seeksPhone {
            endSeeking()
            if reason == Self.connectionEnded { message = "The connection was interrupted. Try again." }
            onSearchEnded()
        } else if pairedOrPending { receiver?.resetConnection() }
    }

    private func expireIdleReader() {
        idleExpiry = Task { [weak self] in
            await self?.salvage?.value
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.reader.retire()
        }
    }

    /// True while quitting would cut off a reading, its typing or its review.
    var hasUnfinishedReading: Bool {
        switch phase {
        case .recording, .finishing, .decoding, .pairing: return true
        case .off, .preparing, .connecting, .ready:
            // A new pairing isn't saved until the reader has loaded.
            if seeksPhone && exchange != nil { return true }
            return typing != nil || salvage != nil || review != nil || revision != nil
        }
    }

    /// Quitting saves the text already decoded and stops the reader.
    func shutDown() {
        quitting = true
        salvage?.cancel()
        salvage = nil
        leftovers = []
        resumeSalvage()
        disable()
    }

    func forgetPhone() {
        do {
            try pairingStore?.forget()
            endPairingSearch()
            remembersPhone = false
            pairingIssue = nil
            updateRequired = nil
            disable()
        } catch {
            pairingIssue = "Couldn’t remove the pairing from Keychain. Try again."
        }
    }

    static let connectionEnded = "Connection ended."

    func disconnected() {
        if seeksPhone && phase != .preparing {
            // A drop before both approved. Keep looking.
            timer?.cancel()
            pendingResume = nil
            resumesWhileSeeking = false
            exchange = nil
            channel = nil
            approvedOnMac = false
            approvedOnPhone = false
            phase = .off
            return
        }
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
        if receiveSeeking(payload) { return }
        if phase == .off, ReadingWire.isResumeOffer(payload) {
            let candidate = ReadingChannel(role: .mac, offer: offered)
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
                schedule(.seconds(90)) { session in session.disable(Self.pairingTimedOut) }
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
                    negotiate(channel, sendsReady: false)
                }
            case .negotiate:
                timer?.cancel()
                switch channel.outcome {
                case .agreed(let agreed):
                    agreement = agreed
                    open(channel, sendsReady: negotiatedReady)
                case .updateRequired(let refusal): refuse(refusal)
                case nil: failConnection()
                }
            case let .unknown(tag, body):
                receiveScriptRecord(tag, body)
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
                      continuous || frameCount < 200, pair.count == capture.sampleBytes,
                      timestamp.isFinite, timestamp >= 0 else {
                    return interrupt("The video was incomplete.", otherwise: "Incomplete phrase. Please try again.",
                                     ignoreRest: true)
                }
                // Never skip or overwrite a sample. When the buffer is full,
                // stop capturing and decode everything already received.
                // Older phones wait for at most three passes after stopping.
                let limit = bridges ? timing.backlogFrames : Self.legacyBacklogFrames
                guard bufferedFrames < limit else {
                    return interrupt("The reader fell behind.", otherwise: "", ignoreRest: true, always: true)
                }
                if let lastTimestamp {
                    let gap = timestamp - lastTimestamp
                    if gap <= 0 || (!bridges && gap > capture.maxGap) {
                        return interrupt("Video skipped frames.", otherwise: "Video skipped frames. Please try again.",
                                         ignoreRest: true)
                    }
                    if gap > capture.maxGap || fit != runFit { closeRun() }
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
        // Moving on keeps the phrase that was already typed.
        dropReview()
        let agreed = agreement?.supports(.continuous)
        let offers = agreed ?? (channel?.captions == true)
        var id = ReadingWire.continuousHoldID()
        while (!offers || agreed != nil) && ReadingWire.offersContinuous(id) { id = UInt64.random(in: 1...UInt64.max) }
        guard send(.begin(id, studyMode: false)) else { return }
        endCelebration()
        learning = selfImprovement
        holdID = id
        bridgesGaps = agreed == true
        awaitingAcceptance = offers && agreed == nil
        offeredContinuous = offers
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
        if let revision {
            if origin == .shortcut { holdWaiting?(true) }
            // Pin the next caret only after the previous edit has settled.
            let learn = learning
            let pinned = Task { @MainActor [weak self] () -> Revisable? in
                await revision.value
                guard let self else { return nil }
                // After a disconnect a finished result may still be typed here.
                if self.holdID == id, self.discarded || self.interruption != nil { return nil }
                return self.pinTarget(learn: learn)
            }
            revisable = { text in
                guard let next = await pinned.value else { return Delivery() }
                return await next(text)
            }
        } else if learning, captureRevisable != nil {
            revisable = pinTarget(learn: true)
        } else {
            insertion = captureInsertion()
        }
    }

    private func pinTarget(learn: Bool) -> Revisable? {
        if learn, let captureRevisable { return captureRevisable() }
        guard let insert = captureInsertion() else { return nil }
        return { text in
            let issue = await insert(text)
            return Delivery(issue: issue, mayHaveTyped: issue == nil)
        }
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

    func cancelHold(_ reason: String = ReadingSession.discardedNotice) {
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
        message = Self.discardedNotice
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
            (continuous && (runClosed || bufferedFrames >= Self.progressFrames))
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
        revisable = nil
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
            // A window in flight belongs to the run that just ended.
            joiner.endRun()
        }
    }

    private func advanceRun() {
        while runClosed && frames.count < 10 * ReadingWire.cropBytes {
            frames = laterRuns.removeFirst()
            runClosed = !laterRuns.isEmpty
            lastPreviewCount = 0
            joiner.endRun()
            joiner.close()
        }
    }

    private func dropFrames() {
        frames = Data()
        laterRuns = []
        runClosed = false
        joiner.endRun()
        joiner.close()
    }

    private func notice(_ reason: String) -> String { reason + " Your text is saved in History." }

    private func saveInterrupted() {
        guard let id = holdID, !discarded, !settled else { return }
        let released = phase == .finishing || phase == .decoding
        let keepRest = !quitting && (hasProgress || interruption != nil || released)
        let leftover = Leftover(reason: interruption ?? "The connection ended.", learn: learning, text: committed,
                                joiner: joiner)
        recordSalvage(leftover)
        guard keepRest else { return }

        let running = inFlight
        var windows = [WindowJoiner.Window]()
        let current = running.flatMap { $0.id == id && $0.pass != .preview ? $0.task : nil }
        let currentWindow = running?.window
        // A final pass in flight already covers the buffered frames.
        let runs = current != nil && running?.pass == .final ? [] : [frames] + laterRuns
        for run in runs { windows += joiner.remaining(run) }
        guard current != nil || !windows.isEmpty else { return }
        leftovers.append(leftover)
        let previous = salvage
        salvage = Task { [weak self] in
            // Take the finished window at once, then queue behind older leftovers.
            let first = try? await current?.value
            await previous?.value
            defer { self?.endSalvage(leftover) }
            guard !Task.isCancelled else { return }
            if let first, let currentWindow { self?.appendSalvage(first, for: currentWindow, to: leftover) }
            for window in windows {
                await self?.awaitIdleReader()
                guard !Task.isCancelled, !leftover.cleared,
                      let reply = try? await self?.read(window.frames, learn: leftover.learn, timed: window.joined),
                      !Task.isCancelled else { return }
                self?.appendSalvage(reply, for: window, to: leftover)
            }
        }
    }

    private func endSalvage(_ leftover: Leftover) {
        leftovers.removeAll { $0 === leftover }
        if leftovers.isEmpty { salvage = nil }
    }

    // A new reading and its review own the reader. Leftovers resume afterwards.
    private func awaitIdleReader() async {
        while !quitting && (holdID != nil || inFlight != nil || review != nil) {
            await withCheckedContinuation { salvageWaiters.append($0) }
        }
    }

    private func resumeSalvage() {
        let waiting = salvageWaiters
        salvageWaiters = []
        for waiter in waiting { waiter.resume() }
    }

    private func appendSalvage(_ reply: ScoredReading, for window: WindowJoiner.Window, to leftover: Leftover) {
        guard !leftover.cleared else { return }
        leftover.joiner.add(reply.text, times: reply.times, for: window)
        let text = leftover.joiner.text
        guard !text.isEmpty, text != leftover.text else { return }
        leftover.text = text
        recordSalvage(leftover)
    }

    private func recordSalvage(_ leftover: Leftover) {
        let text = leftover.text.isEmpty ? "" : expand(leftover.text)
        guard !text.isEmpty else { return }
        if let entry = leftover.entry {
            // Respect an entry the user removed in the meantime.
            guard let index = history.firstIndex(where: { $0.id == entry }) else {
                leftover.cleared = true
                return
            }
            history[index] = HistoryEntry(id: entry, date: history[index].date, text: text)
            saveHistory()
            return
        }
        let entry = HistoryEntry(id: UUID(), date: leftover.date, text: text)
        leftover.entry = entry.id
        // Newer readings may have finished while this one waited.
        show(entry, at: history.firstIndex { $0.date <= entry.date } ?? history.count)
        // The notice would seem to describe a newer reading.
        guard !leftover.superseded else { return }
        savedNotice = notice(leftover.reason)
        // `disable` reports its own, and a reading in progress reports at its end.
        if holdID == nil && !quitting { onNotice(notice(leftover.reason), true) }
        if phase == .ready {
            insertionIssue = savedNotice
            stoppedEarly = true
            savedNotice = nil
        }
    }

    private func revealPendingEntry() {
        guard let entry = pendingEntry else { return }
        pendingEntry = nil
        show(entry, save: false)
    }

    private func show(_ entry: HistoryEntry, at index: Int = 0, save: Bool = true) {
        history.insert(entry, at: index)
        if history.count > Self.historyLimit { history.removeLast() }
        if save { saveHistory() }
        probe("history success=\(historyError == nil && !historyUnreadable)")
    }

    func clearText() { transcript = "" }

    private enum Pass { case preview, segment, final }

    /// Finalize a full window once a little more video follows it, so even
    /// an immediate release leaves a tail. The next window starts inside the
    /// one before and `WindowJoiner` merges their text. A run that fits in
    /// one window is read whole.
    private func updateTextIfNeeded() {
        guard work == nil, !discarded, let id = holdID,
              phase == .recording || phase == .decoding else { return }
        advanceRun()
        let count = frames.count / ReadingWire.cropBytes
        let pass: Pass
        let window: WindowJoiner.Window
        if continuous && joiner.isDue(frames) {
            pass = .segment
            window = joiner.next(&frames)
            lastPreviewCount = 0
        } else if runClosed {
            pass = .segment
            window = joiner.last(frames)
            frames = Data()
            lastPreviewCount = 0
        } else if phase == .recording {
            pass = .preview
            // First look at 640 ms, then at most once per 400 ms of new video.
            guard !catchingUp, count >= 16,
                  count - lastPreviewCount >= joiner.draftInterval(after: count) else { return }
            lastPreviewCount = count
            window = joiner.draft(frames)
        } else {
            pass = .final
            window = count >= WindowJoiner.minimumFrames ? joiner.last(frames)
                : WindowJoiner.Window(frames: frames, start: 0, shared: 0, joined: false, endsRun: true)
        }
        let snapshot = window.frames

        segmentInFlight = pass == .segment
        let learn = learning && pass != .preview
        let decoding = Task { try await decode(snapshot, pass: pass, id: id, learn: learn, timed: window.joined) }
        inFlight = (decoding, pass, id, window)
        work = Task {
            guard !Task.isCancelled else { return }
            do {
                let scored = try await decoding.value
                guard !Task.isCancelled else { return }
                inFlight = nil
                resumeSalvage()
                segmentInFlight = false
                if holdID == id, !discarded {
                    let text = scored.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let spoken: String
                    if pass == .preview {
                        spoken = joiner.preview(text, for: window)
                    } else {
                        let part = joiner.add(text, times: scored.times, for: window)
                        spoken = joiner.text
                        if learn && window.count >= WindowJoiner.minimumFrames {
                            if let end = part.previousEnd { evidence.trimLatest(to: end) }
                            evidence.add(scored, silent: part.kept.isEmpty, kept: part.kept, total: part.total)
                        }
                        // Only new video and its words show that someone is still talking.
                        if pass == .segment { noteProgress(part.fresh, frames: window.fresh) }
                    }
                    switch pass {
                    case .final:
                        // Only the Mac gets saved shortcut expansions. A phone
                        // sees what was spoken, even if insertion takes longer.
                        let result = spoken.isEmpty ? "" : expand(spoken)
                        let entry = UUID()
                        // The phrase is already typed, so ignoring the prompt costs nothing.
                        // After an early stop nothing is typed and the reason stays in view.
                        let pending = learning && interruption == nil && !result.isEmpty
                            && evidence.reviewable(spoken)
                            ? PhraseReview(id: entry, phrase: spoken, confidence: evidence.confidence,
                                           readings: evidence.readings, kept: evidence.kept) : nil
                        if !result.isEmpty {
                            for leftover in leftovers { leftover.superseded = true }
                            savedNotice = nil
                        }
                        let target = settle(result)
                        // The text is complete. Neither a lost phone nor its
                        // finish timeout may drop it or cut typing short.
                        // History shows it once typing ends.
                        if !result.isEmpty {
                            pendingEntry = HistoryEntry(id: entry, date: Date(), text: result)
                            saveHistory()
                        }
                        let delivered = sendCaption(spoken, final: true)
                        if delivered {
                            probe("final isEmpty=\(spoken.isEmpty)")
                            transcript = result
                            if spoken.isEmpty { message = interruption ?? "No words recognized." }
                        }
                        var delivery = Delivery()
                        if let target, !result.isEmpty {
                            delivery = await type(result, into: target)
                            probe("insertion success=\(delivery.issue == nil)")
                            if delivery.issue == nil && delivery.mayHaveTyped { insertedCount += 1 }
                            guard !Task.isCancelled, holdID == id, phase == .decoding else { return }
                            insertionIssue = delivery.issue
                        }
                        guard delivered else { return }
                        let kept = pendingEntry != nil
                        let first = kept && history.isEmpty && !historyUnreadable && !stoppedEarly
                            && savedNotice == nil && deferredIssue == nil
                        // Trying a first phrase inside LipSync is expected.
                        if first, insertionIssue == Delivery.inFront { insertionIssue = nil }
                        revealPendingEntry()
                        work = nil
                        finishReading(sentFinal: true)
                        if first, phase == .ready { celebrate(entry) }
                        if let pending, kept, selfImprovement, phase == .ready { open(pending, delivery) }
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
                resumeSalvage()
                segmentInFlight = false
                if holdID != id || discarded { updateTextIfNeeded(); return }
                if pass == .preview {
                    evidence.forget()
                    if phase == .recording { showDraft(committed) }
                    lastPreviewCount = WindowJoiner.limitFrames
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

    private func decode(_ snapshot: Data, pass: Pass, id: UInt64, learn: Bool,
                        timed: Bool = false) async throws -> ScoredReading {
        // A gap or a fault can leave nothing decodable after the last window.
        if pass == .final && snapshot.count < 10 * ReadingWire.cropBytes { return ScoredReading(text: "") }
        do {
            return try await read(snapshot, preview: pass == .preview, learn: learn, timed: timed)
        } catch {
            // Give a failed window one more attempt per reading.
            guard pass == .segment, bridgesGaps, !retried, !Task.isCancelled,
                  holdID == id, !discarded else { throw error }
            retried = true
            evidence.forget()
            return try await read(snapshot, learn: learn, timed: timed)
        }
    }

    // The reader serves one request at a time, across connections.
    private func read(_ frames: Data, preview: Bool = false, learn: Bool,
                      timed: Bool = false) async throws -> ScoredReading {
        let previous = readerQueue
        let request = Task { [reader] () async throws -> ScoredReading in
            await previous?.value
            try Task.checkCancellation()
            if timed && !preview { return try await reader.transcribeWindow(frames, learn: learn) }
            if learn { return try await reader.transcribeLearning(frames) }
            return ScoredReading(text: try await reader.transcribe(frames, preview: preview))
        }
        let turn = Task { _ = await request.result }
        readerQueue = turn
        defer { if readerQueue == turn { readerQueue = nil } }
        return try await withTaskCancellationHandler {
            try await request.value
        } onCancel: {
            request.cancel()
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

    private func settle(_ result: String) -> Revisable? {
        canDiscard = false
        settled = true
        guard let interruption else {
            if let revisable { return revisable }
            guard let insertion else { return nil }
            return { text in
                let issue = await insertion(text)
                return Delivery(issue: issue, mayHaveTyped: issue == nil)
            }
        }
        insertion = nil
        revisable = nil
        stoppedEarly = true
        if !result.isEmpty {
            insertionIssue = notice(interruption)
            savedNotice = insertionIssue
        }
        return nil
    }

    // Typing outlives the connection. A later result waits its turn.
    private func type(_ text: String, into target: @escaping Revisable) async -> Delivery {
        let previous = typing
        let current = Task { @MainActor in
            _ = await previous?.value
            return await target(text)
        }
        typing = current
        let delivery = await current.value
        if typing == current { typing = nil }
        return delivery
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
        resumeSalvage()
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
        case .confirmed: teach(.confirm, pending)
        case .corrected(let phrase):
            let text = expand(phrase)
            transcript = text
            if let index = history.firstIndex(where: { $0.id == id }) {
                history[index] = HistoryEntry(id: id, date: history[index].date, text: text)
                saveHistory()
            }
            if phrase.utf8.count <= ReviewLimits.maxBytes { teach(.correct(phrase), pending) }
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

    private func teach(_ feedback: ReadingFeedback, _ review: PhraseReview) {
        let sent = reader.learn(feedback, readings: review.readings, kept: review.kept)
        Task { [weak self] in
            if await sent.value != nil {
                self?.feedbackCount += 1
            } else if let self, self.phase == .ready, self.message == nil, case .correct = feedback {
                self.message = "Couldn’t learn from that correction."
                self.onNotice("Couldn’t learn from that correction.", false)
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
        // Only a leftover from an earlier connection sets this mid-reading.
        if interruption == nil, let savedNotice, insertionIssue == nil {
            insertionIssue = savedNotice
            stoppedEarly = true
        }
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
        if let deferredIssue {
            insertionIssue = insertionIssue ?? deferredIssue
            self.deferredIssue = nil
        }
        if let insertionIssue { onNotice(insertionIssue, true) }
        else if let message, !message.isEmpty, message != Self.discardedNotice { onNotice(message, false) }
    }

    private func discardFrames() {
        if shortcutStarted && phase != .finishing { onShortcutEnded() }
        laterRuns = []
        runClosed = false
        bridgesGaps = false
        awaitingAcceptance = false
        offeredContinuous = false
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
        joiner = WindowJoiner()
        learning = false
        evidence = ReviewEvidence()
        revisable = nil
        holdWaiting?(false)
        holdID = nil
        discarded = false
        resumeSalvage()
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
