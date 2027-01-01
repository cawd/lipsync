import ExpoModulesCore

public final class LipSyncAppDelegate: ExpoAppDelegateSubscriber {
    public func application(_ application: UIApplication,
                            didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        MainActor.assumeIsolated { LipSyncCore.install() }
        return true
    }
}
