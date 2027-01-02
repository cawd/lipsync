import AppKit
import Observation

@MainActor @Observable
final class TypingAccess {
    private(set) var allowed = CursorInsertion.authorized
    private(set) var settingsError: String?
    private(set) var openedSettings = false
    /// The setup window waits beside System Settings with an icon to drag in.
    private(set) var offersDrag = false
    private(set) var dragging = false
    /// Waiting for System Settings to open.
    private(set) var awaitsSettings = false
    /// The setup window may narrow while it sits beside System Settings.
    var minimumSize: CGSize { offersDrag ? SettingsDock.compactSize : SettingsDock.minimumSize }
    private var target: String?
    let payload = SettingsDock.payload(for: Bundle.main.bundleURL)
    @ObservationIgnored let docker = SettingsDocker()
    @ObservationIgnored weak var window: (any DockableWindow)?

    init() {
        docker.onChange = { [weak self] docked in
            self?.offersDrag = docked
            self?.awaitsSettings = false
            if !docked { self?.dragging = false }
        }
        docker.onLate = { [weak self] in
            if self?.awaitsSettings == true { self?.awaitsSettings = false }
        }
    }

    static var pane: String {
        if #available(macOS 27, *) { return "Device Control and Data Access" }
        return "Accessibility"
    }

    func refresh() {
        let current = CursorInsertion.authorized(for: target)
        if current {
            target = nil
            openedSettings = false
            endDrag()
            settingsError = nil
        }
        if current != allowed { allowed = current }
    }

    func checkDestination() -> Bool {
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() {
            target = app.bundleIdentifier
        }
        refresh()
        return allowed
    }

    func openSettings() {
        refresh()
        settingsError = nil
        openedSettings = true
        // The system's first-use prompt is one-shot. Always navigate explicitly,
        // including when a different build is already listed in Privacy & Security.
        let workspace = NSWorkspace.shared
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        if !workspace.open(url) {
            settingsError = "Open System Settings → Privacy & Security → \(Self.pane)."
            if let app = workspace.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
                workspace.open(app)
            }
        }
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences")
            .first?.activate(options: [])
    }

    /// Opens System Settings and brings the setup window alongside it.
    func beginDrag() {
        let first = !openedSettings
        openSettings()
        guard !allowed, settingsError == nil, payload != nil, let window else { return }
        awaitsSettings = first && !offersDrag
        docker.start(window)
    }

    func endDrag() {
        dragging = false
        awaitsSettings = false
        docker.stop()
    }

    func setDragging(_ now: Bool) { dragging = now && offersDrag }

    func revealApp() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
}
