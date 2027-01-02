import Foundation

/// Shared access to the native core for every module in this pod.
@MainActor
enum LipSyncCore {
    /// Simulator only. "native-<state>" fixes the native state; other names are left to script.
    nonisolated static let previewName: String? = {
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        return environment["LIPSYNC_PREVIEW"] ?? (environment["LIPSYNC_PREVIEW_MAC"] != nil ? "native-consent" : nil)
        #else
        return nil
        #endif
    }()

    #if targetEnvironment(simulator)
    static let camera: Camera = {
        if let name = previewName, name.hasPrefix("native-"),
           let fixture = Camera.fixture(String(name.dropFirst(7))) { return fixture }
        return Camera.preview ?? Camera(pairingStore: SavedMacs())
    }()
    #else
    static let camera = Camera(pairingStore: SavedMacs())
    #endif

    /// A reading or a pairing prompt is in progress.
    static var isBusy: Bool {
        switch camera.link {
        case .starting, .finishing, .pairing, .confirm, .compare, .reading(sharing: true): return true
        default: return camera.discovering && camera.reconnecting
        }
    }

    static var onFrame: ((FaceFrame, LipMotion.Response) -> Void)? {
        get { camera.onFrame }
        set { camera.onFrame = newValue }
    }

    /// Replaced whenever the connection resets.
    static var stream: PhoneStream { camera.currentStream }

    /// Lets the data module wrap the hooks attached to each new stream.
    static var extendHooks: ((inout PhoneStreamHooks) -> Void)? {
        didSet { attach(to: camera.currentStream) }
    }

    /// Stops the connection and keeps it off until `unsuspend` or the next script runtime.
    static func suspend() { CoreController.shared.suspend() }
    static func unsuspend() { if installed { CoreController.shared.unsuspend() } }

    private static var installed = false
    private static var generation = 0

    static func install() {
        guard !installed else { return }
        installed = true
        Camera.configureStream = { attach(to: $0) }
        attach(to: camera.currentStream)
        // Before listening, so the first connection offers script's features.
        DataHub.shared.install()
        CoreController.shared.start()
    }

    private nonisolated static func deliver(_ current: Int, _ work: @escaping @MainActor @Sendable (CoreController) -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if current == generation { work(CoreController.shared) }
            }
        }
    }

    private static func attach(to stream: PhoneStream) {
        generation += 1
        let current = generation
        // The replaced stream's closing event is dropped, so clear its state here.
        if installed { CoreController.shared.sessionChanged(nil, legacy: false) }
        var hooks = PhoneStreamHooks()
        hooks.onSession = { agreement, legacy in Self.deliver(current) { $0.sessionChanged(agreement, legacy: legacy) } }
        hooks.onSettings = { settings in Self.deliver(current) { $0.settingsChanged(settings) } }
        hooks.onEvent = { event in Self.deliver(current) { $0.received(event) } }
        extendHooks?(&hooks)
        stream.attach(hooks)
    }
}
