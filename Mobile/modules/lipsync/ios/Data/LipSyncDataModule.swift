import ExpoModulesCore

// Stub. The facade uses the mock while isStub is true.
public final class LipSyncDataModule: Module {
    public func definition() -> ModuleDefinition {
        Name("LipSyncData")
        Constant("isStub") { true }
    }
}
