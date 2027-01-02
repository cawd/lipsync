import AppKit
import Observation
import SwiftUI

/// Keep the viewer above ordinary windows but under the nonactivating pill.
struct ViewerWindowLevel: NSViewRepresentable {
    var desktop: DesktopController? = nil

    final class Anchor: NSView {
        weak var desktop: DesktopController?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            desktop?.window = window
            window.level = .init(rawValue: NSWindow.Level.floating.rawValue - 1)
            window.hidesOnDeactivate = false
        }
    }

    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.desktop = desktop
        return anchor
    }
    func updateNSView(_ nsView: Anchor, context: Context) {}
}

/// The viewer and worker live as long as the application, even without a window.
@MainActor
final class DesktopController: NSObject, NSApplicationDelegate {
    let viewer = Viewer()
    let preferences = LipPreferences()
    let access = TypingAccess()
    let updater = AppUpdater.sparkle()
    private let monitor = ShortcutMonitor()
    private var indicator: FloatingIndicator?
    private var menu: StatusMenu?
    let settingsRequest = SettingsRequest()
    private var setupVisible = false
    weak var window: NSWindow? { didSet { access.window = window } }

    /// The setup page is actually on screen: its window isn't minimized,
    /// hidden or on another Space, and this Mac isn't locked.
    var setupOnScreen: Bool {
        guard setupVisible, access.allowed, let window, window.isVisible, !window.isMiniaturized,
              window.isOnActiveSpace, !NSApp.isHidden else { return false }
        let info = CGSessionCopyCurrentDictionary() as? [String: Any]
        return info?["CGSSessionScreenIsLocked"] as? Bool != true && info?["kCGSSessionOnConsoleKey"] as? Bool != false
    }
    private var reviews: ReviewCoordinator?
    private var openViewer: (() -> Void)?
    private var activity: (any NSObjectProtocol)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let session = viewer.reading
        session.expand = { [preferences] in preferences.expand($0) }
        session.captureInsertion = { CursorInsertion.capture() }
        session.captureRevisable = { CursorInsertion.captureRevisable() }
        session.authorizeReading = { [weak self] in
            guard let self, !self.updater.holdsReadings else { return false }
            guard self.access.checkDestination() else {
                self.showViewer()
                return false
            }
            return true
        }
        viewer.setupOnScreen = { [weak self] in self?.setupOnScreen ?? false }
        session.onPairing = { [weak self] in
            self?.viewer.showPairing()
            self?.showViewer()
        }
        session.onShortcutEnded = { [weak monitor] in monitor?.endHold() }
        monitor.isReading = { [weak session] in
            session?.phase == .recording && session?.shortcutStarted == true
        }
        installShortcut()
        followSelfImprovement()
        reviews = ReviewCoordinator(session: session, anchor: { [weak self] in self?.indicator?.restingFrame },
                                    attach: { [weak self] in self?.indicator?.setLearning($0) })
        followReading()
        for name in [NSWorkspace.willSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(leaveDesktop), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(leaveDesktop), name: .init("com.apple.screenIsLocked"), object: nil)
        // Pairing loads the reader, so the models come first.
        if !ModelSetup.shared.isReady { setupVisible = true }
        ModelSetup.shared.begin { [viewer] in viewer.launch(offerClip: ConnectPage.hasClip) }
        #if LIPSYNC_CLIP_PREVIEW
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(resumePhone), name: NSWorkspace.didWakeNotification, object: nil
        )
        #endif
        let toggle: () -> Void = { [weak self] in
            if !session.toggleIndicator() { self?.showViewer() }
        }
        let open: () -> Void = { [weak self] in self?.showViewer() }
        let panel = FloatingIndicator(source: viewer, toggle: toggle, open: open)
        panel.onMove = { [weak self] in self?.reviews?.follow($0) }
        indicator = panel
        menu = StatusMenu(source: viewer, name: PairingChannel.current.appName, updater: updater, actions: .init(
            open: open,
            settings: { [weak self] in self?.showSettings() },
            updates: { [weak self] in self?.showUpdates() }))
        if !setupVisible && !viewer.showingSetup && access.allowed { panel.show() }
        updater.isReading = { [weak session] in session?.hasUnfinishedReading ?? false }
        updater.start()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(checkAfterWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        updater.checkSoon()
        if monitor.awaitsAccess { installShortcut() }
    }

    @objc private func checkAfterWake() { updater.checkSoon(afterWake: true) }

    // Nobody can release a key or click the pill from here on.
    @objc private func leaveDesktop() {
        monitor.abandonHold()
        viewer.reading.interruptReading("Reading stopped when this Mac locked or went to sleep.")
    }

    // Keep App Nap from delaying lease renewals while no window is visible.
    private func followReading() {
        let phase = withObservationTracking {
            viewer.reading.phase
        } onChange: { [weak self] in
            Task { @MainActor in self?.followReading() }
        }
        let busy = phase == .recording || phase == .finishing || phase == .decoding
        if busy, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Lip reading")
        } else if !busy, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    #if LIPSYNC_CLIP_PREVIEW
    @objc private func resumePhone() {
        viewer.reconnectPreview()
    }
    #endif

    func setSetupVisible(_ visible: Bool) {
        setupVisible = visible
        if visible { indicator?.hide() }
        else { indicator?.show() }
    }

    func attach(_ action: @escaping () -> Void) {
        openViewer = action
        updater.checkSoon()
    }

    func showViewer() {
        updater.checkSoon()
        NSApp.activate(ignoringOtherApps: true)
        openViewer?()
    }

    func showSettings() {
        settingsRequest.pending = true
        showViewer()
    }

    /// The result of a check shows only in Settings.
    func showUpdates() {
        if updater.update == nil { updater.checkForUpdates() }
        settingsRequest.updates = true
        showSettings()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showViewer()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        access.docker.reset()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        #if LIPSYNC_CLIP_PREVIEW
        ClipCode.preview.stop()
        #endif
        // Save finished text before the shortcut lets go.
        viewer.reading.shutDown()
        monitor.abandonHold()
        monitor.unregister()
        indicator?.close()
        menu?.remove()
        viewer.stop()
    }

    private func followSelfImprovement() {
        viewer.reading.selfImprovement = withObservationTracking {
            preferences.selfImprovement
        } onChange: { [weak self] in
            Task { @MainActor in self?.followSelfImprovement() }
        }
    }

    private func installShortcut() {
        let prefs = preferences
        reviews?.suspendShortcuts(preferences.recordingShortcut)
        let shortcut = withObservationTracking {
            guard prefs.shortcutEnabled, !prefs.recordingShortcut else { return HoldShortcut?.none }
            // Only a lone modifier depends on typing access.
            if prefs.shortcut.loneModifier != nil { _ = access.allowed }
            return prefs.shortcut
        } onChange: { [weak self] in
            Task { @MainActor in self?.installShortcut() }
        }
        monitor.unregister()
        prefs.shortcutError = nil
        guard let shortcut else { return }
        let session = viewer.reading
        do {
            try monitor.register(shortcut, pressed: { [weak self] in
                guard let self, prefs.shortcutEnabled, !prefs.recordingShortcut else { return }
                if session.canStart { session.pressShortcut() }
                else if session.phase == .ready, !self.updater.holdsReadings, self.access.allowed,
                        self.indicator?.showMissingFace() == true { return }
                // Holding a modifier is too common to pull the window forward.
                else if shortcut.loneModifier == nil, session.phase == .off || session.phase == .ready {
                    self.showViewer()
                }
            }, released: {
                if session.shortcutStarted { session.release() }
            }, cancelled: {
                if session.shortcutStarted { session.discardReading() }
            })
        } catch {
            prefs.shortcutError = error.localizedDescription
        }
    }
}

/// Asks the window, which may not exist yet, to show Settings.
@MainActor @Observable
final class SettingsRequest {
    var pending = false
    /// Scroll down to the update status.
    var updates = false
}

extension Viewer: IndicatorSource {}
