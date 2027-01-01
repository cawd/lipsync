import ExpoModulesCore

public final class LipSyncAppDelegate: ExpoAppDelegateSubscriber {
    public func application(_ application: UIApplication,
                            didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Egress.install()
        // Earlier builds saved a black root view here, which would outlast the upgrade.
        UserDefaults.standard.removeObject(forKey: "ExpoSystemUI.backgroundColor")
        MainActor.assumeIsolated { LipSyncCore.install() }
        return true
    }
}
