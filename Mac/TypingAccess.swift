import AppKit
import Observation

@MainActor @Observable
final class TypingAccess {
    private(set) var allowed = CursorInsertion.authorized
    private(set) var settingsError: String?
    private(set) var openedSettings = false
    private var target: String?

    static var pane: String {
        if #available(macOS 27, *) { return "Device Control and Data Access" }
        return "Accessibility"
    }

    func refresh() {
        let current = CursorInsertion.authorized(for: target)
        if current {
            target = nil
            openedSettings = false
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

    func revealApp() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
}
