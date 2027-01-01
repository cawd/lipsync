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
}

/// Finds updates quietly and installs one only when asked. A relaunch
/// always waits for an active reading to finish.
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

    enum Choice { case install, later }

    struct Timing {
        var poll = Duration.milliseconds(250)
        /// Quiet time required after a reading that delayed the relaunch.
        var settle = Duration.seconds(3)
        /// How long new readings are held back once a relaunch is committed.
        var hold = Duration.seconds(10)
    }

    let configuration: UpdateConfiguration
    private(set) var phase: Phase
    private(set) var update: AvailableUpdate?
    private(set) var automaticallyChecks = false

    @ObservationIgnored var isReading: () -> Bool = { false }
    @ObservationIgnored var openPage: (URL) -> Void = { _ in }
    @ObservationIgnored var timing = Timing()

    private enum Request { case check, install }
    @ObservationIgnored private var backend: (any UpdateBackend)?
    @ObservationIgnored private var request: Request?
    @ObservationIgnored private var queued = false
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var gate: Task<Void, Never>?
    @ObservationIgnored private var heldUntil: ContinuousClock.Instant?
    @ObservationIgnored private var expected: UInt64 = 0
    @ObservationIgnored private var received: UInt64 = 0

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
        case .available: "Version \(updateLabel) is available."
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
        expected = 0
        received = 0
        phase = .downloading(nil)
        begin(.install)
    }

    /// True for the moment between committing to a relaunch and quitting.
    var holdsReadings: Bool {
        guard let heldUntil else { return false }
        return ContinuousClock.now < heldUntil
    }

    private func begin(_ next: Request) {
        request = next
        guard let backend else { return }
        if backend.canCheck {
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
        guard queued, let backend, backend.canCheck else { return }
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
            reply(.later)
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

    func downloadStarted() {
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
        guard case .downloading(let shown) = phase, expected > 0 else { return }
        let progress = min(1, Double(received) / Double(expected))
        // Whole percents are enough to redraw.
        if let shown, progress < 1, Int(progress * 100) == Int(shown * 100) { return }
        phase = .downloading(progress)
    }

    func preparing() {
        guard request == .install else { return }
        phase = .preparing
    }

    func readyToRelaunch(reply: @escaping (Choice) -> Void) {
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
