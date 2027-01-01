import ExpoModulesCore
import UIKit

// Registered in expo-module.config.json. Keep these class names.

/// Installs the launch guard before expo-updates chooses an update.
public final class LipSyncUpdatesAppDelegate: ExpoAppDelegateSubscriber {
    public func application(_ application: UIApplication,
                            willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        MainActor.assumeIsolated { UpdatesCoordinator.shared.install() }
        return true
    }

    public func application(_ application: UIApplication,
                            didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        MainActor.assumeIsolated { UpdatesCoordinator.shared.install() }
        return true
    }
}

/// Covers hosts that create the root view without the launch callbacks.
public final class LipSyncUpdatesReactDelegate: ExpoReactDelegateHandler {
    public override func createReactRootView(
        reactDelegate: ExpoReactDelegate,
        moduleName: String,
        initialProperties: [AnyHashable: Any]?,
        launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> UIView? {
        MainActor.assumeIsolated { UpdatesCoordinator.shared.install() }
        return nil
    }
}
