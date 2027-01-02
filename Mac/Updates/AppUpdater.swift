import Foundation
import Observation

/// The update engine behind `AppUpdater`. It reports back through the
/// `AppUpdater` event methods.
@MainActor
protocol UpdateBackend: AnyObject {
    var automaticallyChecks: Bool { get set }
    /// False while the engine is busy with a check of its own.
    var canCheck: Bool { get }
    func start() throws
    func check()
    func checkInBackground()
    /// Whether an update can be downloaded and unpacked ahead of time
    /// without prompting for permission or using a metered connection.
    var canPrepareAhead: Bool { get }
    /// The newest build the feed lists, or nil when it can't be read.
    func newestBuild() async -> String?
}

/// Finds updates quietly, downloads and unpacks them in the background, and
/// relaunches only when asked. A relaunch always waits for an active reading
/// to finish.
@MainActor @Observable
final class AppUpdater {
    enum Phase: Equatable {
        case unavailable
        case idle
        case checking
        case upToDate(String?)
        case available
        case downloading(Double?)
        case preparing
        case waitingForReading
        case relaunching
        case failed(String)
    }

    /// `discard` cancels an update that was already unpacked.
    enum Choice { case install, later, discard }

    struct Timing {
        var poll = Duration.milliseconds(250)
        /// Quiet time required after a reading that delayed the relaunch.
        var settle = Duration.seconds(3)
        /// How long new readings are held back once a relaunch is committed.
        var hold = Duration.seconds(10)
        /// How often to look for a newer release while one is prepared.
        var recheck: Duration?
        var discard = Duration.seconds(3)
        /// Least time between any check and one prompted by the user returning.
        var throttle = Duration.seconds(300)
        /// The network often needs a moment after waking.
        var afterWake = Duration.seconds(10)
        /// A failure this close before the wake notice counts as caused by waking.
        var wakeWindow = Duration.seconds(60)
        /// How long a wake check waits for a check already running.
        var wakePatience = Duration.seconds(120)
    }

    let configuration: UpdateConfiguration
    private(set) var phase: Phase
    private(set) var update: AvailableUpdate?
    private(set) var automaticallyChecks = false

    @ObservationIgnored var isReading: () -> Bool = { false }
    @ObservationIgnored var openPage: (URL) -> Void = { _ in }
    @ObservationIgnored var timing = Timing()
    @ObservationIgnored var now: () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored private var lastCheck: ContinuousClock.Instant?
    @ObservationIgnored private var lastFailed = false
    @ObservationIgnored private var prompted: Task<Void, Never>?
    @ObservationIgnored private var waking: Task<Void, Never>?

    private enum Request { case check, install }
    @ObservationIgnored private var backend: (any UpdateBackend)?
    @ObservationIgnored private var request: Request?
    @ObservationIgnored private var queued = false
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var gate: Task<Void, Never>?
    @ObservationIgnored private var heldUntil: ContinuousClock.Instant?
    @ObservationIgnored private var expected: UInt64 = 0
    @ObservationIgnored private var received: UInt64 = 0

    // Work done before anyone asks. The engine's session stays open for it.
    private enum Ahead {
        case none
        case deferred((Choice) -> Void)
        case downloading(Double?)
        case preparing
        case ready((Choice) -> Void)
        case discarding
    }
    @ObservationIgnored private var ahead = Ahead.none
    @ObservationIgnored private var aheadTask: Task<Void, Never>?
    @ObservationIgnored private var cancelDownload: (() -> Void)?
    @ObservationIgnored private var recheckAfterDiscard = false
    /// A build that failed to prepare ahead is left for the user to start.
    @ObservationIgnored private var failedAhead: String?
    /// The feed build that last replaced prepared work, so a build the
    /// engine passes over causes only one more check.
    @ObservationIgnored private var supersededBy: String?
    private(set) var isPrepared = false

    /// Without a backend or a feed the updater stays inactive.
    init(configuration: UpdateConfiguration, backend: (any UpdateBackend)? = nil) {
        self.configuration = configuration
        self.backend = configuration.feed == nil ? nil : backend
        phase = self.backend == nil ? .unavailable : .idle
    }

    func start() {
        guard let backend else { return }
        do {
            try backend.start()
            automaticallyChecks = backend.automaticallyChecks
            if automaticallyChecks { lastCheck = now() }
        } catch {
            self.backend = nil
            phase = .unavailable
        }
    }

    // MARK: Presentation

    var isAvailable: Bool { phase != .unavailable }
    var isWorking: Bool {
        switch phase {
        case .checking, .downloading, .preparing, .waitingForReading, .relaunching: true
        case .unavailable, .idle, .upToDate, .available, .failed: false
        }
    }
    var showsButton: Bool { update != nil }
    var updateLabel: String { update?.label(replacing: configuration) ?? "" }
    var installTitle: String { update?.informational == true ? "View Update" : "Install and Relaunch" }

    var failure: String? {
        if case .failed(let message) = phase { return message }
        return nil
    }

    var status: String {
        switch phase {
        case .unavailable: "Updates aren’t available in this build."
        case .idle: automaticallyChecks ? "Checks for updates automatically." : "Automatic checks are off."
        case .checking: "Checking for updates…"
        case .upToDate(let note): note ?? "\(configuration.name) is up to date."
        case .available: isPrepared ? "Version \(updateLabel) is ready to install." : "Version \(updateLabel) is available."
        case .downloading(let progress):
            "Downloading \(updateLabel)…" + (progress.map { " \(Int(($0 * 100).rounded(.down)))%" } ?? "")
        case .preparing: "Preparing \(updateLabel)…"
        case .waitingForReading: "LipSync will relaunch after this reading."
        case .relaunching: "Relaunching…"
        case .failed(let message): message
        }
    }

    // MARK: Actions

    func setAutomaticallyChecks(_ enabled: Bool) {
        guard let backend else { return }
        backend.automaticallyChecks = enabled
        automaticallyChecks = backend.automaticallyChecks
        // Turning checks off also drops work nobody asked for.
        if !automaticallyChecks { discardAhead(recheck: false) }
    }

    /// Looks quietly when someone returns to the app or wakes the Mac.
    /// Failed checks count toward the throttle too.
    func checkSoon(afterWake: Bool = false) {
        guard backend != nil, automaticallyChecks else { return }
        if afterWake {
            checkAfterWake()
            return
        }
        // A pending wake check covers this one.
        guard waking == nil else { return }
        if !isReading() {
            checkIfDue()
            return
        }
        guard prompted == nil else { return }
        prompted = Task { [weak self, timing] in
            defer { if !Task.isCancelled { self?.prompted = nil } }
            do {
                while self?.isReading() == true { try await Task.sleep(for: timing.poll) }
            } catch { return }
            self?.checkIfDue()
        }
    }

    /// The engine's overdue check fires as soon as the Mac wakes and often
    /// fails before the network is back. That failure earns one retry.
    private func checkAfterWake() {
        prompted?.cancel()
        prompted = nil
        waking?.cancel()
        let since = now() - timing.wakeWindow
        waking = Task { [weak self, timing] in
            defer { if !Task.isCancelled { self?.waking = nil } }
            do {
                try await Task.sleep(for: timing.afterWake)
                var waited = Duration.zero
                while let self {
                    if self.isReading() {
                        try await Task.sleep(for: timing.poll)
                    } else if self.awaitsBackgroundCheck, waited < timing.wakePatience {
                        try await Task.sleep(for: timing.poll)
                        waited += timing.poll
                    } else { break }
                }
            } catch { return }
            guard let self, !Task.isCancelled else { return }
            let retry = self.lastFailed && self.lastCheck.map { $0 >= since } == true
            self.checkIfDue(retry: retry)
        }
    }

    private var awaitsBackgroundCheck: Bool {
        guard let backend, case .none = ahead, aheadTask == nil, request == nil else { return false }
        return !backend.canCheck
    }

    private func checkIfDue(retry: Bool = false) {
        // Prepared work has its own watch for newer builds.
        guard let backend, automaticallyChecks, case .none = ahead, aheadTask == nil,
              request == nil, !isReading(), backend.canCheck else { return }
        if !retry, let lastCheck, now() - lastCheck < timing.throttle { return }
        lastCheck = now()
        lastFailed = false
        backend.checkInBackground()
    }

    func checkForUpdates() {
        guard backend != nil, !isWorking else { return }
        phase = .checking
        begin(.check)
    }

    func install() {
        guard backend != nil, let update, !isWorking else { return }
        if update.informational {
            if let page = update.page { openPage(page) }
            return
        }
        switch ahead {
        case .none, .discarding:
            expected = 0
            received = 0
            phase = .downloading(nil)
            begin(.install)
        case .deferred(let reply):
            takeOver(.downloading(nil))
            reply(.install)
        case .downloading(let progress):
            takeOver(.downloading(progress))
        case .preparing:
            takeOver(.preparing)
        case .ready(let reply):
            takeOver(.preparing)
            relaunchWhenIdle { reply(.install) }
        }
    }

    private func takeOver(_ next: Phase) {
        request = .install
        clearAhead()
        phase = next
    }

    private func clearAhead() {
        ahead = .none
        aheadTask?.cancel()
        aheadTask = nil
        cancelDownload = nil
        isPrepared = false
    }

    /// True for the moment between committing to a relaunch and quitting.
    var holdsReadings: Bool {
        guard let heldUntil else { return false }
        return ContinuousClock.now < heldUntil
    }

    private func begin(_ next: Request) {
        request = next
        lastCheck = now()
        lastFailed = false
        guard let backend else { return }
        if backend.canCheck, aheadTask == nil {
            backend.check()
            return
        }
        // A background check is running. Wait for it to end.
        queued = true
        queue?.cancel()
        queue = Task { [weak self, poll = timing.poll] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: poll) } catch { return }
                guard let self, self.queued else { return }
                self.startQueued()
            }
        }
    }

    private func startQueued() {
        guard queued, aheadTask == nil, let backend, backend.canCheck else { return }
        queued = false
        queue?.cancel()
        queue = nil
        backend.check()
    }

    private func finish() {
        request = nil
        queued = false
        queue?.cancel()
        queue = nil
        gate?.cancel()
        gate = nil
        heldUntil = nil
    }

    // MARK: Engine events

    /// A found update is remembered and the engine's session is released,
    /// so later checks can still find a newer release or drop a withdrawn one.
    func found(_ found: AvailableUpdate, reply: @escaping (Choice) -> Void) {
        var found = found
        if let page = found.page, UpdateConfiguration.allowedURL(page.absoluteString) == nil { found.page = nil }
        if found.informational && found.page == nil {
            reply(.later)
            notFound(note: nil)
            return
        }
        update = found
        guard request == .install, !found.informational else {
            finish()
            phase = .available
            guard !found.informational, found.stage != .installing, found.build != failedAhead,
                  backend?.canPrepareAhead == true else { return reply(.later) }
            prepareAhead(found.stage, reply)
            return
        }
        // Take over the running session, even one the engine started.
        queued = false
        queue?.cancel()
        queue = nil
        switch found.stage {
        case .notDownloaded:
            phase = .downloading(nil)
            reply(.install)
        case .downloaded:
            phase = .preparing
            reply(.install)
        case .installing:
            relaunchWhenIdle { reply(.install) }
        }
    }

    func notFound(note: String?) {
        finish()
        update = nil
        phase = .upToDate(note)
    }

    func downloadStarted(cancel: (() -> Void)? = nil) {
        switch ahead {
        case .downloading, .preparing:
            expected = 0
            received = 0
            ahead = .downloading(nil)
            cancelDownload = cancel
            return
        default: break
        }
        guard request == .install else { return }
        expected = 0
        received = 0
        phase = .downloading(nil)
    }

    func downloadExpects(_ length: UInt64) {
        expected = length
        received = 0
        reportProgress()
    }

    func downloadReceived(_ length: UInt64) {
        received &+= length
        reportProgress()
    }

    private func reportProgress() {
        guard expected > 0 else { return }
        let progress = min(1, Double(received) / Double(expected))
        // Whole percents are enough to redraw.
        func changed(_ shown: Double?) -> Bool {
            guard let shown, progress < 1 else { return true }
            return Int(progress * 100) != Int(shown * 100)
        }
        if case .downloading(let shown) = ahead {
            if changed(shown) { ahead = .downloading(progress) }
        } else if case .downloading(let shown) = phase, changed(shown) {
            phase = .downloading(progress)
        }
    }

    func preparing() {
        if case .downloading = ahead {
            ahead = .preparing
            cancelDownload = nil
            return
        }
        guard request == .install else { return }
        phase = .preparing
    }

    func readyToRelaunch(reply: @escaping (Choice) -> Void) {
        switch ahead {
        case .downloading, .preparing:
            ahead = .ready(reply)
            cancelDownload = nil
            isPrepared = true
            watchForNewerBuild()
            return
        case .discarding:
            return reply(.discard)
        case .none, .deferred, .ready: break
        }
        guard request == .install else { return reply(.later) }
        relaunchWhenIdle { reply(.install) }
    }

    /// A last check just before the engine quits the app. Returns true when
    /// `resume` will be called later.
    func postponeRelaunch(_ resume: @escaping () -> Void) -> Bool {
        guard isReading() else {
            commitRelaunch()
            return false
        }
        relaunchWhenIdle(resume)
        return true
    }

    func failed(_ failure: UpdateFailure) {
        guard let request, !queued else { return }
        finish()
        phase = .failed(failure.message(installing: request == .install))
    }

    /// Every engine session ends here, including silent background ones.
    func cycleEnded(failure: UpdateFailure? = nil) {
        lastCheck = now()
        // Only a failed background check is worth retrying quietly.
        lastFailed = failure != nil && request == nil
        switch ahead {
        case .none: break
        case .discarding:
            clearAhead()
            let recheck = recheckAfterDiscard
            recheckAfterDiscard = false
            // Give the cancelled installer a moment to exit, or the next
            // check would try to resume it.
            aheadTask = Task { [weak self, delay = timing.discard] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self else { return }
                self.aheadTask = nil
                if self.queued { self.startQueued() } else if recheck { self.backend?.checkInBackground() }
            }
            return
        default:
            // Stay quiet. Clicking tries again and reports any failure.
            failedAhead = update?.build
            clearAhead()
            return
        }
        if queued {
            if let failure, request == .check { failed(afterQueue: failure) } else { startQueued() }
            return
        }
        guard let request else { return }
        finish()
        if let failure {
            phase = .failed(failure.message(installing: request == .install))
        } else {
            phase = update == nil ? .idle : .available
        }
    }

    private func failed(afterQueue failure: UpdateFailure) {
        finish()
        phase = .failed(failure.message(installing: false))
    }

    // MARK: Preparing ahead

    private func prepareAhead(_ stage: AvailableUpdate.Stage, _ reply: @escaping (Choice) -> Void) {
        expected = 0
        received = 0
        let next: Ahead = stage == .downloaded ? .preparing : .downloading(nil)
        guard isReading() else {
            ahead = next
            reply(.install)
            return
        }
        // Keep the work off the machine until the reading ends.
        ahead = .deferred(reply)
        aheadTask = Task { [weak self, poll = timing.poll] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: poll) } catch { return }
                guard let self else { return }
                guard case .deferred(let reply) = self.ahead else { return }
                if self.isReading() { continue }
                self.aheadTask = nil
                self.ahead = next
                reply(.install)
                return
            }
        }
    }

    /// The engine can't check again while it holds a prepared update, so
    /// watch the feed and hand a changed one back to the engine.
    private func watchForNewerBuild() {
        let interval = timing.recheck ?? .seconds(configuration.checkInterval)
        aheadTask?.cancel()
        aheadTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let backend = self?.backend else { return }
                guard self?.automaticallyChecks == true, let newest = await backend.newestBuild() else { continue }
                guard !Task.isCancelled, let self, case .ready = self.ahead else { return }
                if newest != self.update?.build, newest != self.supersededBy {
                    self.supersededBy = newest
                    self.aheadTask = nil
                    self.discardAhead(recheck: true)
                    return
                }
            }
        }
    }

    private func discardAhead(recheck: Bool) {
        let current = ahead
        let cancel = cancelDownload
        switch current {
        case .none, .discarding: return
        default: break
        }
        clearAhead()
        ahead = .discarding
        recheckAfterDiscard = recheck
        switch current {
        case .deferred(let reply): reply(.later)
        case .ready(let reply): reply(.discard)
        case .downloading: cancel?()
        // Unpacking can't be stopped. It is discarded once ready.
        case .preparing, .none, .discarding: break
        }
    }

    // MARK: Relaunch gate

    private func relaunchWhenIdle(_ relaunch: @escaping () -> Void) {
        gate?.cancel()
        gate = nil
        guard isReading() else {
            commitRelaunch()
            relaunch()
            return
        }
        heldUntil = nil
        phase = .waitingForReading
        gate = Task { [weak self, timing] in
            var idleSince: ContinuousClock.Instant?
            while !Task.isCancelled {
                do { try await Task.sleep(for: timing.poll) } catch { return }
                guard let self else { return }
                if self.isReading() {
                    idleSince = nil
                    continue
                }
                let since = idleSince ?? .now
                idleSince = since
                guard ContinuousClock.now - since >= timing.settle else { continue }
                self.gate = nil
                self.commitRelaunch()
                relaunch()
                return
            }
        }
    }

    private func commitRelaunch() {
        phase = .relaunching
        heldUntil = .now + timing.hold
    }
}
