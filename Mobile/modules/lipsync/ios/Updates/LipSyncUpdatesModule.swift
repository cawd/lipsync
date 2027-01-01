import ExpoModulesCore

// Stub. The facade uses the mock while isStub is true.
public final class LipSyncUpdatesModule: Module {
    public func definition() -> ModuleDefinition {
        Name("LipSyncUpdates")
        Constant("isStub") { true }
    }
}
