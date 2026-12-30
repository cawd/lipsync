import AppIntents
import Foundation

extension Notification.Name {
    static let lipSyncStartRequested = Notification.Name("LipSync.startRequested")
}

/// Public, user-initiated entry point for Shortcuts and the iPhone Action button.
struct StartLipSync: AppIntent {
    static var title: LocalizedStringResource = "Start LipSync"
    static var description = IntentDescription("Open LipSync and warm up the camera for silent typing.")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        // The scene may still be loading on a cold launch.
        UserDefaults.standard.set(Date(), forKey: "lipSyncStartRequested")
        NotificationCenter.default.post(name: .lipSyncStartRequested, object: nil)
        return .result()
    }
}

struct LipSyncShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartLipSync(), phrases: ["Start \(.applicationName)"],
                    shortTitle: "Start LipSync", systemImageName: "video")
    }
}
