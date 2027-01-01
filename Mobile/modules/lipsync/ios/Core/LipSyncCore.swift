import Foundation

/// Shared access to the native core for every module in this pod.
@MainActor
enum LipSyncCore {
    #if targetEnvironment(simulator)
    static let camera = Camera.preview ?? Camera()
    #else
    static let camera = Camera()
    #endif

    /// A reading or a pairing prompt is in progress.
    static var isBusy: Bool {
        camera.sharing || camera.link == .starting || camera.prompt != nil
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

    static func install() {
        Camera.configureStream = { attach(to: $0) }
        attach(to: camera.currentStream)
    }

    private static func attach(to stream: PhoneStream) {
        var hooks = PhoneStreamHooks()
        extendHooks?(&hooks)
        stream.attach(hooks)
    }
}
