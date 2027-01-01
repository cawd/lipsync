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
    private var applyWindow: Date?
    private var urgent = false
    private var observers: [NSObjectProtocol] = []
    private let fallback = UpdatesFallbackScreen()
    private var away = false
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
        if let text = ProcessInfo.processInfo.environment["LIPSYNC_OTA_APPLY_AFTER"], let seconds = Double(text) {
            schedule.applyAfter = seconds
        }
        #endif

        let enabled = bridge.install(
            quarantined: guardian.record.quarantined,
            willLaunch: { update in Self.onMain { $0.willLaunch(update) } },
            fatal: { message in Self.onMain { $0.reportFatal(message) } },
            changed: { DispatchQueue.main.async { UpdatesCoordinator.shared.queueRefresh() } }
        )
        snapshot.enabled = enabled
        snapshot.runtime = bridge.runtimeVersion ?? Self.configuredRuntime()
        UpdatesStatusBox.shared.set(snapshot)
        guard enabled else { return }

        schedule.lastCheck = Date() // expo-updates checks at launch.
        observe(UIApplication.didEnterBackgroundNotification) { $0.enteredBackground() }
        observe(UIApplication.willEnterForegroundNotification) { $0.enteringForeground() }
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

    private func willLaunch(_ update: LipSyncLaunchedUpdate) {
        // UIKit reports .background until the first scene connects, so track it here.
        guardian.launch(id: update.id, embedded: update.embedded, foreground: !away)
        save()
        lastTick = ProcessInfo.processInfo.systemUptime
        fallback.hide()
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

    func markHealthy() {
        guardian.markHealthy()
    }

    func reportFatal(_ message: String) {
        guard snapshot.enabled else { return }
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
        if pending, !relaunching, !LipSyncCore.isBusy, state == .active {
            if urgent || (applyWindow.map { Date() < $0 } ?? false) {
                Task { await applyNow() }
            }
        }
    }

    private func perform(_ action: LaunchGuard.Action) {
        switch action {
        case .none:
            break
        case .quarantine(let id):
            save()
            Self.log.error("Quarantined \(id, privacy: .public)")
            bridge.quarantine(id)
            Task {
                if !(await relaunch()) { showFallback() }
            }
        case .fallback:
            showFallback()
            Task { await check() }
        }
    }

    private func showFallback() {
        LipSyncCore.camera.stop()
        fallback.show(
            retry: { [weak self] in
                guard let self else { return }
                Task {
                    await self.check(timeout: 5)
                    _ = await self.relaunch()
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
        guard snapshot.enabled, !relaunching, !LipSyncCore.isBusy else { return false }
        refresh()
        guard pending else { return false }
        urgent = false
        applyWindow = nil
        return await relaunch()
    }

    private func relaunch() async -> Bool {
        guard !relaunching else { return true }
        relaunching = true
        defer { relaunching = false; refresh() }
        return await withCheckedContinuation { done in
            bridge.relaunch { done.resume(returning: $0) }
        }
    }

    private func enteredBackground() {
        away = true
        guardian.enteredBackground()
        save()
        schedule.backgrounded = Date()
        applyWindow = nil
    }

    private func enteringForeground() {
        away = false
        guardian.enteredForeground()
        save()
        lastTick = ProcessInfo.processInfo.systemUptime
        refresh()
        let now = Date()
        // Allow a moment for the app to become active.
        if schedule.returned(now: now), pending { applyWindow = now.addingTimeInterval(3) }
        if schedule.shouldCheck(now: now) { Task { await check() } }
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
