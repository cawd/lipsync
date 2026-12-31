import ARKit
import AVFoundation
import Synchronization
import UIKit

enum CaptureState: Equatable, Sendable {
    case idle, requesting, running, denied, unsupported, interrupted, failed(String)
}

/// An empty pair is a capture failure. The stream skips it on a negotiated
/// link and otherwise rejects the hold. It never goes on the wire.
typealias VisualFrameHandler = @Sendable (_ hold: UInt64, _ time: Double, _ generation: UInt16, _ pair: Data) -> Void

@MainActor
final class FaceCapture {
    private let onFrame: @Sendable (FaceFrame) -> Void
    private let visualRequest: @Sendable () -> UInt64?
    private let onVisualFrame: VisualFrameHandler
    private let onState: @MainActor @Sendable (CaptureState) -> Void
    private var runID: UUID?
    private var pendingFormat: ARConfiguration.VideoFormat?
    private var session: ARSession?
    private var receiver: FrameReceiver?
    private weak var scene: UIWindowScene?

    init(onFrame: @escaping @Sendable (FaceFrame) -> Void,
         visualRequest: @escaping @Sendable () -> UInt64? = { nil },
         onVisualFrame: @escaping VisualFrameHandler = { _, _, _, _ in },
         onState: @escaping @MainActor @Sendable (CaptureState) -> Void) {
        self.onFrame = onFrame
        self.visualRequest = visualRequest
        self.onVisualFrame = onVisualFrame
        self.onState = onState
    }

    func start() {
        guard runID == nil else { return }
        // Face tracking alone is also supported on some RGB-only cameras.
        guard ARFaceTrackingConfiguration.isSupported else {
            onState(.unsupported)
            return
        }
        let formats = ARFaceTrackingConfiguration.supportedVideoFormats.filter {
            $0.captureDevicePosition == .front && $0.captureDeviceType == .builtInTrueDepthCamera
        }
        guard let format = formats.first(where: { $0.framesPerSecond == 60 }) ?? formats.first else {
            onState(.unsupported)
            return
        }

        let id = UUID()
        runID = id
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            begin(format, id: id)
        case .notDetermined:
            onState(.requesting)
            Task { [weak self] in
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                guard let self, runID == id else { return }
                guard granted else { finish(.denied); return }
                // The authorization callback can run before the permission
                // sheet leaves. Starting ARKit there can interrupt setup.
                pendingFormat = format
                resumeAfterPermission()
            }
        default:
            finish(.denied)
        }
    }

    func resumeAfterPermission() {
        guard let format = pendingFormat, let id = runID,
              UIApplication.shared.applicationState == .active else { return }
        pendingFormat = nil
        begin(format, id: id)
    }

    func stop() {
        finish(.idle)
    }

    /// Sample on the main thread with the phone preview. This also handles
    /// launching in landscape and rotations between the two landscape sides.
    func updateOrientation() {
        if scene?.keyWindow == nil {
            scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState != .background && $0.keyWindow != nil }
            if #available(iOS 27, *) { session?.viewLayer = scene?.keyWindow?.layer }
        }
        guard let orientation = scene?.effectiveGeometry.interfaceOrientation, orientation != .unknown else { return }
        receiver?.orientation.withLock { $0 = orientation }
    }

    private func finish(_ state: CaptureState) {
        runID = nil
        pendingFormat = nil
        session?.delegate = nil
        session?.pause()
        receiver?.invalidate()
        receiver = nil
        session = nil
        scene = nil
        onState(state)
    }

    private func begin(_ format: ARConfiguration.VideoFormat, id: UUID) {
        let configuration = ARFaceTrackingConfiguration()
        configuration.videoFormat = format
        configuration.maximumNumberOfTrackedFaces = 1
        configuration.isLightEstimationEnabled = false
        configuration.providesAudioData = false
        let session = ARSession()
        let receiver = FrameReceiver(cameraFPS: format.framesPerSecond, onFrame: onFrame,
                                     visualRequest: visualRequest, onVisualFrame: onVisualFrame) { [weak self] state in
            guard let self, runID == id else { return }
            if case .failed = state { finish(state) } else { onState(state) }
        }
        self.receiver = receiver
        self.session = session
        updateOrientation()
        session.delegateQueue = receiver.queue
        session.delegate = receiver
        session.run(configuration)
        onState(.running)
    }
}

/// ARKit delivers every callback on this serial queue. No ARFrame escapes it.
private final class FrameReceiver: NSObject, ARSessionDelegate {
    let orientation = Mutex<UIInterfaceOrientation>(.portrait)
    let queue = DispatchQueue(label: "LipSync.face", qos: .userInitiated)
    private let cameraFPS: Int
    private let onFrame: @Sendable (FaceFrame) -> Void
    private let visualRequest: @Sendable () -> UInt64?
    private let onVisualFrame: VisualFrameHandler
    private let onState: @MainActor @Sendable (CaptureState) -> Void
    private var active = true
    private var indices: [UInt16] = []
    private var lastTime = -Double.infinity
    private var lastAbsent = -Double.infinity
    private var fusion = FaceFusion()
    private var cropper = VisualCropper()

    init(cameraFPS: Int, onFrame: @escaping @Sendable (FaceFrame) -> Void,
         visualRequest: @escaping @Sendable () -> UInt64?, onVisualFrame: @escaping VisualFrameHandler,
         onState: @escaping @MainActor @Sendable (CaptureState) -> Void) {
        self.cameraFPS = cameraFPS
        self.onFrame = onFrame
        self.visualRequest = visualRequest
        self.onVisualFrame = onVisualFrame
        self.onState = onState
    }

    func invalidate() {
        queue.sync { active = false }
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let time = frame.timestamp
        guard active, time.isFinite, time > lastTime else { return }
        lastTime = time
        let hold = visualRequest()
        guard let face = frame.anchors.first(where: { $0 is ARFaceAnchor }) as? ARFaceAnchor,
              face.isTracked else {
            fusion.reset()
            cropper = VisualCropper()
            if let hold { onVisualFrame(hold, time, 0, Data()) }
            if time - lastAbsent >= 0.2 {
                lastAbsent = time
                onFrame(.absent(at: time))
            }
            return
        }
        lastAbsent = -.infinity

        // Face topology is constant. Only the vertex positions change each frame.
        let geometry = face.geometry
        if indices.isEmpty {
            indices = geometry.triangleIndices.map(UInt16.init(bitPattern:))
        }
        let coefficients = face.blendShapes
        var shapes = [String: Float](minimumCapacity: coefficients.count)
        for (location, value) in coefficients {
            shapes[location.rawValue] = value.floatValue
        }

        // Compensate for display rotation once, before either device mirrors.
        let view: simd_float4x4
        if #available(iOS 27, *), let angle = session.viewRotationAngle {
            view = frame.camera.viewMatrix(viewRotationAngle: angle)
        } else {
            view = frame.camera.viewMatrix(for: orientation.withLock { $0 })
        }
        EyePose.encode(left: face.leftEyeTransform, right: face.rightEyeTransform, into: &shapes)
        let transform = simd_inverse(frame.camera.transform) * face.transform
        let fitted = fusion.frame(
            anchorID: face.identifier, time: time, vertices: geometry.vertices, indices: indices,
            pose: view * face.transform, transform: transform,
            intrinsics: frame.camera.intrinsics, resolution: frame.camera.imageResolution,
            image: frame.capturedImage, map: frame.capturedDepthData,
            depthTime: frame.capturedDepthDataTimestamp, coefficients: shapes)
        onFrame(fitted)

        // Sample at the sensor, independently of the coalesced mesh preview.
        guard cropper.shouldSample(hold: hold, at: time, cameraFPS: cameraFPS),
              let hold, visualRequest() == hold else { return }
        let pair = cropper.pair(fitted, image: frame.capturedImage, transform: transform,
                                intrinsics: frame.camera.intrinsics, resolution: frame.camera.imageResolution,
                                calibration: frame.capturedDepthData?.cameraCalibrationData)
        guard visualRequest() == hold else { return }
        let generation = UInt16((fitted["fitGeneration"] * Float(UInt16.max)).rounded())
        onVisualFrame(hold, time, generation, pair ?? Data())
    }

    func sessionWasInterrupted(_ session: ARSession) {
        fusion.reset()
        cropper = VisualCropper()
        DispatchQueue.main.async { [onState] in onState(.interrupted) }
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        DispatchQueue.main.async { [onState] in onState(.running) }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        DispatchQueue.main.async { [onState] in onState(.failed(message)) }
    }
}
