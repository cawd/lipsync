// sh Tools/test-camera-setup.sh. Real Camera, PhoneStream and Mac connection.
// Only the platform camera and lifecycle callbacks are simulated.
#if APPCLIP && LIPSYNC_LOOPBACK_TEST
import Foundation
import Synchronization

@MainActor final class UIApplication {
    enum State { case active, inactive }
    static let shared = UIApplication()
    var applicationState = State.active
    var isIdleTimerDisabled = false
}

enum AVCaptureDevice {
    enum Media { case video }
    enum Authorization { case authorized }
    static func authorizationStatus(for: Media) -> Authorization { .authorized }
}

enum ReadingLight {
    enum Phase: Equatable { case idle, holding(at: CGPoint, progress: CGFloat), locked }
}

enum CaptureState: Equatable { case idle, requesting, running, denied, interrupted }

@MainActor final class FaceCapture {
    static weak var current: FaceCapture?
    static var granted = false
    static var prompts = 0
    private let frame: @Sendable (FaceFrame) -> Void
    private let state: @MainActor (CaptureState) -> Void
    private var pending = false
    private var stopped = false

    init(onFrame: @escaping @Sendable (FaceFrame) -> Void,
         visualRequest: @escaping @Sendable () -> UInt64?,
         onVisualFrame: @escaping @Sendable (UInt64, Double, UInt16, Data) -> Void,
         onState: @escaping @MainActor (CaptureState) -> Void) {
        frame = onFrame
        state = onState
        Self.current = self
    }

    func start() {
        if Self.granted { state(.running); return }
        Self.prompts += 1
        state(.requesting)
    }

    func authorize(_ granted: Bool) {
        guard !stopped else { return }
        guard granted else { state(.denied); return }
        Self.granted = true
        pending = true
        resumeAfterPermission()
    }

    func resumeAfterPermission() {
        guard !stopped, pending, UIApplication.shared.applicationState == .active else { return }
        pending = false
        state(.running)
    }

    // FaceCapture.stop delivers .idle synchronously, including inside a
    // scene deactivation or ARKit interruption. The socket remains open.
    func stop() { stopped = true; state(.idle) }
    func interrupt() { state(.interrupted) }
    func updateOrientation() {}
    func firstFrame() { frame(.absent(at: 1)) }
}

@main @MainActor enum CameraSetupCheck {
    static func wait(line: Int = #line, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            precondition(ContinuousClock.now < deadline, "Timed out at line \(line)")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    static func main() async throws {
        let scenario = CommandLine.arguments[1]
        let store = TestPairingStore()
        let camera = Camera(pairingStore: store)
        let app = UIApplication.shared
        let inbox = Mutex<[Data]>([])
        let mac = NearbyReceiver(direct: ("127.0.0.1", FaceWire.port), onState: { _ in }) { packet in
            inbox.withLock { $0.append(packet) }
        }
        defer { mac.stop(); camera.stop() }
        let channel = ReadingChannel(role: .mac)
        let invitation = SetupKey.decode(ProcessInfo.processInfo.environment["LIPSYNC_SETUP_KEY"]!)!
        camera.listen()
        try await wait { camera.link == .listening }
        mac.start()
        try await wait { inbox.withLock { !$0.isEmpty } }
        let offer = inbox.withLock { $0.removeFirst() }
        let reply = try channel.resumeReply(to: offer, using: invitation, enrolling: true)
        precondition(mac.sendControl(reply))
        try await wait { camera.pendingApproval != nil }
        let request = camera.pendingApproval!
        camera.approveSetup(UUID())
        precondition(camera.pendingApproval == request && FaceCapture.prompts == 0)
        camera.approveSetup(request)
        precondition(camera.state == .requesting && camera.pendingApproval == nil)
        let sensor = FaceCapture.current!

        app.applicationState = .inactive
        camera.becameInactive()
        if scenario == "cancel" {
            camera.disconnect()
            sensor.authorize(true)
            app.applicationState = .active
            camera.resumeAfterPermission()
            camera.listen()
            precondition(camera.paused && camera.link == .stopped && !camera.tracking)
            precondition(camera.needsScan && !camera.canResumeSavedMac)
            precondition(!PhoneStream.hasSetupKey && store.load() == nil)
            print("Cancelled setup rejected late camera permission")
            return
        }
        if scenario == "deny" {
            sensor.authorize(false)
            app.applicationState = .active
            camera.resumeAfterPermission()
            precondition(camera.state == .denied && !camera.paired && store.load() == nil)
            print("Denied camera access kept the Mac unpaired")
            return
        }

        if scenario == "permissionFirst" {
            sensor.authorize(true)
            precondition(camera.state == .requesting)
        }
        app.applicationState = .active
        camera.resumeAfterPermission()
        if scenario != "permissionFirst" { sensor.authorize(true) }
        precondition(camera.state == .running)

        if scenario == "cameraInterrupt" {
            sensor.interrupt()
        } else {
            app.applicationState = .inactive
            camera.becameInactive()
        }
        precondition(camera.link == .restoring(request) && camera.pendingApproval == nil)
        app.applicationState = .active
        camera.resumeAfterPermission()
        if camera.state == .idle { camera.listen() }
        try await wait { camera.state == .running }
        precondition(FaceCapture.prompts == 1 && inbox.withLock { $0.isEmpty })
        FaceCapture.current!.firstFrame()
        try await wait { inbox.withLock { !$0.isEmpty } }
        try channel.acceptResume(inbox.withLock { $0.removeFirst() }, using: invitation)
        let ready = try channel.packet(.ready)
        precondition(mac.sendControl(ready))
        try await wait { camera.paired }
        precondition(store.load() != nil && store.load() != invitation && !PhoneStream.hasSetupKey)
        print("\(scenario) paired on the original connection after one approval")
        guard scenario == "disconnect" else { return }

        func resumeFromMac() async throws {
            let credential = store.load()!
            let channel = ReadingChannel(role: .mac)
            mac.start()
            try await wait { inbox.withLock { !$0.isEmpty } }
            let offer = inbox.withLock { $0.removeFirst() }
            let reply = try channel.resumeReply(to: offer, using: credential)
            precondition(mac.sendControl(reply))
            try await wait { inbox.withLock { !$0.isEmpty } }
            try channel.acceptResume(inbox.withLock { $0.removeFirst() }, using: credential)
            let ready = try channel.packet(.ready)
            precondition(mac.sendControl(ready))
            try await wait { camera.paired }
            precondition(camera.tracking && FaceCapture.prompts == 1)
        }

        mac.stop()
        try await wait { camera.waitingForSavedMac }
        precondition(!camera.canResumeSavedMac && !camera.tracking && !camera.needsScan)
        try await resumeFromMac()
        camera.disconnect()
        mac.stop()
        camera.listen()
        camera.resumeAfterPermission()
        precondition(camera.canResumeSavedMac && !camera.tracking && camera.link == .stopped)
        camera.resumeSavedMac()
        try await wait { camera.link == .listening }
        precondition(camera.waitingForSavedMac && !camera.searching && !camera.tracking)
        try await resumeFromMac()
        camera.disconnect()
        camera.forgetMac()
        precondition(camera.needsScan && !camera.canResumeSavedMac && store.load() == nil)
        print("Mac and iPhone disconnect, saved resume, and forget passed")
    }
}
#endif
