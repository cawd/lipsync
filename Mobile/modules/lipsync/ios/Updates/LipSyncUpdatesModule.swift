import ExpoModulesCore
import Foundation

private final class WeakModule: @unchecked Sendable {
    weak var module: LipSyncUpdatesModule?
    init(_ module: LipSyncUpdatesModule) { self.module = module }
}

public final class LipSyncUpdatesModule: Module {
    /// The launch this runtime belongs to.
    private var generation = 0

    public func definition() -> ModuleDefinition {
        Name("LipSyncUpdates")
        Events("onStatus")

        OnCreate {
            self.generation = LaunchGeneration.shared.current
        }

        OnStartObserving("onStatus") {
            let target = WeakModule(self)
            UpdatesStatusBox.shared.listen(ObjectIdentifier(self)) { snapshot in
                target.module?.sendEvent("onStatus", snapshot.dictionary)
            }
        }
        OnStopObserving("onStatus") {
            UpdatesStatusBox.shared.listen(ObjectIdentifier(self), nil)
        }
        OnDestroy {
            UpdatesStatusBox.shared.listen(ObjectIdentifier(self), nil)
        }

        Function("getStatus") { () -> [String: Any] in
            UpdatesStatusBox.shared.snapshot.dictionary
        }
        Function("markHealthy") {
            let generation = self.generation
            DispatchQueue.main.async { UpdatesCoordinator.shared.markHealthy(generation: generation) }
        }
        Function("reportFatal") { (message: String) in
            let message = String(message.prefix(2000))
            let generation = self.generation
            DispatchQueue.main.async { UpdatesCoordinator.shared.reportFatal(message, generation: generation) }
        }
        AsyncFunction("check") { (promise: Promise) in
            Task { @MainActor in
                promise.resolve(await UpdatesCoordinator.shared.check().dictionary)
            }
        }
        AsyncFunction("applyNow") { (promise: Promise) in
            Task { @MainActor in
                promise.resolve(await UpdatesCoordinator.shared.applyNow())
            }
        }
    }
}
