import EXUpdates
import Foundation
import Observation
import UIKit
import os

/// What JavaScript sees as UpdateStatus.
struct UpdatesSnapshot: Equatable, Sendable {
    var enabled = false
    var runtime = ""
    var updateId: String?
    var embedded = true
    var createdAt: String?
    var state = "idle"
    var rolledBackFrom: String?
    var extra = Data("{}".utf8)

    var dictionary: [String: Any] {
        [
            "enabled": enabled,
            "runtime": runtime,
            "updateId": updateId ?? NSNull(),
            "embedded": embedded,
            "createdAt": createdAt ?? NSNull(),
            "state": state,
            "rolledBackFrom": rolledBackFrom ?? NSNull(),
            "extra": (try? JSONSerialization.jsonObject(with: extra)) ?? [String: Any](),
        ]
    }
}

/// The latest snapshot, readable from the JavaScript thread.
final class UpdatesStatusBox: @unchecked Sendable {
    static let shared = UpdatesStatusBox()
    private let lock = NSLock()
    private var value = UpdatesSnapshot()
    private var listeners: [ObjectIdentifier: @Sendable (UpdatesSnapshot) -> Void] = [:]

    var snapshot: UpdatesSnapshot { lock.withLock { value } }

    func set(_ next: UpdatesSnapshot) {
        let notify = lock.withLock { () -> [@Sendable (UpdatesSnapshot) -> Void] in
            guard next != value else { return [] }
            value = next
            return Array(listeners.values)
        }
        notify.forEach { $0(next) }
    }

    func listen(_ owner: ObjectIdentifier, _ listener: (@Sendable (UpdatesSnapshot) -> Void)?) {
        lock.withLock { listeners[owner] = listener }
    }
}

/// Numbers each launch so a late error from a replaced runtime can be dropped.
final class LaunchGeneration: @unchecked Sendable {
    static let shared = LaunchGeneration()
    private let lock = NSLock()
    private var value = 0
    var current: Int { lock.withLock { value } }
    func advance() -> Int { lock.withLock { value += 1; return value } }
}

/// Runs the launch guard and decides when updates are fetched and applied.
@MainActor
final class UpdatesCoordinator {
    static let shared = UpdatesCoordinator()
    private static let log = Logger(subsystem: "LipSync", category: "updates")

    private let bridge = LipSyncOTA.shared
    private var guardian = LaunchGuard()
    private var saved = LaunchGuard.Record()
    private var schedule = UpdateSchedule()
    private var snapshot = UpdatesSnapshot()
    private var installed = false
    private var pending = false
    private var checking: Task<Void, Never>?
    private var relaunching = false
    private var timer: Timer?
    private var lastTick = ProcessInfo.processInfo.systemUptime
    private var applyOnReturn = false
    private var urgent = false
    private var observers: [NSObjectProtocol] = []
    private let fallback = UpdatesFallbackScreen()
    private var away = false
    private var generation = 0
    private var triedFix = false
    private var refreshQueued = false

    private let file: URL = {
        let folder = URL.applicationSupportDirectory.appending(path: "LipSyncUpdates", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = folder
        try? excluded.setResourceValues(values)
        return folder.appending(path: "guard.json")
    }()

    /// Runs before expo-updates chooses what to launch.
    func install() {
        guard !installed else { return }
        installed = true
        if let data = try? Data(contentsOf: file),
           let record = try? JSONDecoder().decode(LaunchGuard.Record.self, from: data) {
            saved = record
            guardian = LaunchGuard(record: record)
        }
        if let dead = guardian.recoverFromPreviousProcess() {
            Self.log.error("Quarantined \(dead, privacy: .public) after repeated failed launches")
        }
        save()
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        if let seconds = environment["LIPSYNC_OTA_APPLY_AFTER"].flatMap(Double.init) { schedule.applyAfter = seconds }
        if let seconds = environment["LIPSYNC_OTA_DEADLINE"].flatMap(Double.init) { guardian.deadline = seconds }
        #endif

        let enabled = bridge.install(
            quarantined: guardian.record.quarantined,
            willLaunch: { update in
                let generation = LaunchGeneration.shared.advance()
                Self.onMain { $0.willLaunch(update, generation: generation) }
            },
            fatal: { message in
                let generation = LaunchGeneration.shared.current
                DispatchQueue.main.async { UpdatesCoordinator.shared.reportFatal(message, generation: generation) }
            },
            changed: { DispatchQueue.main.async { UpdatesCoordinator.shared.queueRefresh() } }
        )
        snapshot.enabled = enabled
        snapshot.runtime = bridge.runtimeVersion ?? Self.configuredRuntime()
        UpdatesStatusBox.shared.set(snapshot)
        guard enabled else { return }

        schedule.lastCheck = Date() // expo-updates checks at launch.
        observe(UIApplication.didEnterBackgroundNotification) { $0.enteredBackground() }
        observe(UIApplication.willEnterForegroundNotification) { $0.enteringForeground() }
        observe(UIApplication.didBecomeActiveNotification) { $0.applyIfDue() }
        observe(UIApplication.willTerminateNotification) { $0.guardian.enteredBackground(); $0.save() }
        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated { UpdatesCoordinator.shared.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        watchLink()
    }

    private nonisolated static func onMain(_ body: @escaping @MainActor @Sendable (UpdatesCoordinator) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { body(shared) }
        } else {
            DispatchQueue.main.sync { MainActor.assumeIsolated { body(shared) } }
        }
    }

    private static func configuredRuntime() -> String {
        guard let url = Bundle.main.url(forResource: "Expo", withExtension: "plist"),
              let plist = NSDictionary(contentsOf: url) else { return "" }
        return plist["EXUpdatesRuntimeVersion"] as? String ?? ""
    }

    private func observe(_ name: Notification.Name, _ body: @escaping @MainActor (UpdatesCoordinator) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { body(UpdatesCoordinator.shared) }
        })
    }

    private func save() {
        guard guardian.record != saved else { return }
        saved = guardian.record
        try? JSONEncoder().encode(saved).write(to: file, options: .atomic)
    }

    // MARK: Launch guard

    private func willLaunch(_ update: LipSyncLaunchedUpdate, generation: Int) {
        self.generation = generation
        // UIKit reports .background until the first scene connects, so track it here.
        guardian.launch(id: update.id, embedded: update.embedded, foreground: !away)
        save()
        lastTick = ProcessInfo.processInfo.systemUptime
        fallback.hide()
        LipSyncCore.unsuspend()
        Self.log.notice("Launching \(update.embedded ? "embedded" : update.id, privacy: .public)")
        snapshot.updateId = update.id.isEmpty ? nil : update.id
        snapshot.embedded = update.embedded
        snapshot.createdAt = update.id.isEmpty ? nil : update.createdAt.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        snapshot.extra = update.extra
        snapshot.rolledBackFrom = guardian.rolledBackFrom
        snapshot.state = "idle"
        pending = false
        UpdatesStatusBox.shared.set(snapshot)
    }

    func markHealthy(generation: Int) {
        guard generation == self.generation else { return }
        guardian.markHealthy()
    }

    func reportFatal(_ message: String, generation: Int) {
        guard snapshot.enabled, generation == self.generation, !guardian.failed else { return }
        // Messages can contain private text, so keep them out of public logs.
        Self.log.error("Fatal error in \(self.guardian.current ?? "?", privacy: .public): \(message, privacy: .private)")
        perform(guardian.fail())
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        // A suspended or stalled process shouldn't use up the whole allowance at once.
        let elapsed = min(max(now - lastTick, 0), 1)
        lastTick = now
        let state = UIApplication.shared.applicationState
        if state == .active {
            let action = guardian.tick(elapsed)
            save()
            perform(action)
        }
        applyIfDue()
    }

    /// Wider than LipSyncCore.isBusy: a reload would also cut off finishing and pairing.
    private var busy: Bool {
        if LipSyncCore.isBusy { return true }
        switch LipSyncCore.camera.link {
        case .finishing, .pairing, .confirm, .compare: return true
        default: return false
        }
    }

    private func applyIfDue() {
        guard !relaunching, UIApplication.shared.applicationState == .active else { return }
        if fallback.isShown {
            if pending, !triedFix {
                triedFix = true
                Task { if fallback.isShown { _ = await relaunch(interrupt: false) } }
            }
            return
        }
        guard urgent || applyOnReturn else { return }
        // One chance per return, so an update never interrupts later use.
        applyOnReturn = false
        if pending, checking == nil, !busy { Task { await applyNow() } }
    }

    private func perform(_ action: LaunchGuard.Action) {
        switch action {
        case .none:
            break
        case .retry:
            save()
            Self.log.error("Retrying \(self.guardian.current ?? "?", privacy: .public)")
            recover()
        case .quarantine(let id):
            save()
            Self.log.error("Quarantined \(id, privacy: .public)")
            bridge.quarantine(id)
            recover()
        case .fallback:
            save()
            showFallback()
            Task { await check() }
        }
    }

    private func recover() {
        Task {
            // One failure often raises several errors. Let them arrive before the next launch.
            try? await Task.sleep(for: .milliseconds(500))
            while relaunching { try? await Task.sleep(for: .milliseconds(100)) }
            if guardian.failed, !(await relaunch(interrupt: true)) { showFallback() }
        }
    }

    private func showFallback() {
        triedFix = false
        LipSyncCore.suspend()
        bridge.hideReloadScreen()
        fallback.show(
            retry: { [weak self] in
                guard let self else { return }
                Task {
                    await self.check(timeout: 5)
                    if self.fallback.isShown, !self.relaunching, !(await self.relaunch(interrupt: true)) {
                        self.fallback.reset()
                    }
                }
            },
            disconnect: { LipSyncCore.camera.disconnect() }
        )
    }

    // MARK: Checking and applying

    private func queueRefresh() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            self.refreshQueued = false
            self.refresh()
        }
    }

    private func refresh() {
        guard snapshot.enabled else { return }
        let state = bridge.state()
        pending = state.pending
        snapshot.state = checking != nil && state.phase == "idle" ? "checking" : state.phase
        UpdatesStatusBox.shared.set(snapshot)
    }

    @discardableResult
    func check() async -> UpdatesSnapshot {
        guard snapshot.enabled else { return snapshot }
        if let checking {
            await checking.value
            return snapshot
        }
        schedule.lastCheck = Date()
        let task = Task {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                bridge.check { done.resume() }
            }
        }
        checking = task
        refresh()
        await task.value
        checking = nil
        refresh()
        return snapshot
    }

    private func check(timeout: Double) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let once = Once { done.resume() }
            Task { await self.check(); once.run() }
            Task { try? await Task.sleep(for: .seconds(timeout)); once.run() }
        }
    }

    @discardableResult
    func applyNow() async -> Bool {
        guard snapshot.enabled, !relaunching, !busy else { return false }
        refresh()
        guard pending else { return false }
        urgent = false
        applyOnReturn = false
        return await relaunch(interrupt: false, unlessBusy: true)
    }

    private func relaunch(interrupt: Bool, unlessBusy: Bool = false) async -> Bool {
        guard !relaunching else { return false }
        relaunching = true
        defer { relaunching = false; refresh() }
        var allowed: (@Sendable () -> Bool)?
        if unlessBusy {
            // The relaunch may have waited in a queue.
            allowed = {
                // An idle queue starts the relaunch on the calling thread.
                if Thread.isMainThread { return MainActor.assumeIsolated { !UpdatesCoordinator.shared.busy } }
                return DispatchQueue.main.sync { MainActor.assumeIsolated { !UpdatesCoordinator.shared.busy } }
            }
        }
        return await withCheckedContinuation { done in
            bridge.relaunch(interrupt: interrupt, allowed: allowed) { done.resume(returning: $0) }
        }
    }

    private func enteredBackground() {
        away = true
        guardian.enteredBackground()
        save()
        schedule.backgrounded = Date()
        applyOnReturn = false
    }

    private func enteringForeground() {
        away = false
        guardian.enteredForeground()
        save()
        lastTick = ProcessInfo.processInfo.systemUptime
        refresh()
        let now = Date()
        applyOnReturn = schedule.returned(now: now) && pending
        if schedule.shouldCheck(now: now) {
            Task {
                // Let a waiting update apply before a download occupies the queue.
                try? await Task.sleep(for: .seconds(2))
                await check()
            }
        }
    }

    private func watchLink() {
        let link = withObservationTracking {
            LipSyncCore.camera.link
        } onChange: {
            Task { @MainActor in UpdatesCoordinator.shared.watchLink() }
        }
        if case .updateRequired(let need) = link, need.device == .phone {
            guard !urgent else { return }
            urgent = true
            Task {
                await check()
                if !pending { urgent = false }
            }
        }
    }
}

@MainActor
private final class Once {
    private var body: (() -> Void)?
    init(_ body: @escaping () -> Void) { self.body = body }
    func run() { let b = body; body = nil; b?() }
}
