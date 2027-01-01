import ExpoModulesCore

// Stub. The facade uses the mock while isStub is true.
public final class LipSyncModule: Module {
    public func definition() -> ModuleDefinition {
        Name("LipSync")
        Constant("isStub") { true }
    }
}
