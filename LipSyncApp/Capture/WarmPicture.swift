import AVKit
import SwiftUI

/// Mirror only the preview layer. The samples used by Vision and the decoder
/// remain upright and unmirrored, and never contain the overlay.
final class PreviewSurface: UIView {
    private let display = AVSampleBufferDisplayLayer()
    private let outline = CAShapeLayer()
    private let anchors = CAShapeLayer()
    private weak var camera: CameraEngine?
    private var subscription: UUID?
    private var lastSeen = -Double.infinity
    private var tracking = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = .black
        display.videoGravity = .resizeAspectFill
        display.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))
        layer.addSublayer(display)
        outline.fillColor = nil
        outline.strokeColor = UIColor.white.withAlphaComponent(0.84).cgColor
        outline.lineWidth = 1
        outline.lineJoin = .round
        anchors.fillColor = UIColor.white.cgColor
        for shape in [outline, anchors] {
            shape.shadowOpacity = 0.55
            shape.shadowRadius = 1.5
            shape.shadowOffset = .zero
            layer.addSublayer(shape)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        display.bounds = bounds
        display.position = CGPoint(x: bounds.midX, y: bounds.midY)
        outline.frame = bounds
        anchors.frame = bounds
    }

    func connect(_ camera: CameraEngine, onTracking: @escaping (Bool) -> Void) {
        guard subscription == nil else { return }
        let id = UUID()
        subscription = id
        self.camera = camera
        camera.showPreview(id: id, renderer: display.sampleBufferRenderer) { [weak self] contour in
            DispatchQueue.main.async {
                guard let self, self.subscription == id else { return }
                let found = self.render(contour)
                if found != self.tracking {
                    self.tracking = found
                    onTracking(found)
                }
            }
        }
    }

    func disconnect() {
        guard let subscription else { return }
        camera?.hidePreview(id: subscription)
        self.subscription = nil
        lastSeen = -Double.infinity
        tracking = false
        outline.path = nil
        anchors.path = nil
    }

    private func render(_ contour: MouthContour?) -> Bool {
        let now = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let contour, !bounds.isEmpty else {
            // Brief detector gaps should not flash a warning on every frame.
            if now - lastSeen < 0.16 { return tracking }
            outline.path = nil
            anchors.path = nil
            return false
        }
        let size = contour.imageSize
        let scale = max(bounds.width / size.width, bounds.height / size.height)
        // Horizontal flip for the selfie preview, vertical flip for Vision's
        // bottom-left origin, then the same centered aspect fill as the layer.
        let points = contour.visionPoints.map {
            CGPoint(x: bounds.midX - ($0.x - size.width / 2) * scale,
                    y: bounds.midY - ($0.y - size.height / 2) * scale)
        }
        guard points.count >= 4, points.allSatisfy(bounds.insetBy(dx: 4, dy: 4).contains),
              let left = points.min(by: { $0.x < $1.x }),
              let right = points.max(by: { $0.x < $1.x }),
              let top = points.min(by: { $0.y < $1.y }),
              let bottom = points.max(by: { $0.y < $1.y }) else {
            outline.path = nil
            anchors.path = nil
            return false
        }
        lastSeen = now
        let line = CGMutablePath()
        line.addLines(between: points)
        line.closeSubpath()
        outline.path = line
        let dots = CGMutablePath()
        for point in [left, right, top, bottom] {
            dots.addEllipse(in: CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4))
        }
        anchors.path = dots
        return true
    }
}

private struct PreviewRenderer: UIViewRepresentable {
    let camera: CameraEngine
    let picture: WarmPicture?
    let enabled: Bool
    @Binding var tracked: Bool

    func makeUIView(context: Context) -> PreviewSurface {
        let surface = PreviewSurface()
        picture?.source = surface
        return surface
    }

    func updateUIView(_ surface: PreviewSurface, context: Context) {
        if enabled {
            surface.connect(camera) { tracked = $0 }
        } else {
            surface.disconnect()
        }
    }

    static func dismantleUIView(_ surface: PreviewSurface, coordinator: ()) {
        surface.disconnect()
    }
}

struct CameraPreview: View {
    let camera: CameraEngine
    var picture: WarmPicture?
    var enabled = true
    var recording = false
    var whisper: Bool?
    @Environment(\.scenePhase) private var scene
    @State private var tracked = false

    private var visible: Bool { enabled && scene == .active }

    var body: some View {
        PreviewRenderer(camera: camera, picture: picture, enabled: visible, tracked: $tracked)
            .onChange(of: visible) { _, _ in tracked = false }
            .overlay(alignment: .topLeading) {
                if visible {
                    HStack(spacing: 7) {
                        Circle().strokeBorder(.white, lineWidth: 1)
                            .background(Circle().fill(tracked ? .white : .clear))
                            .frame(width: 7, height: 7)
                        Text(!tracked ? "Center your lips" : recording ? "Recording" : "Lips tracked")
                        if let whisper {
                            Image(systemName: whisper ? "mic.fill" : "mic.slash.fill")
                                .accessibilityLabel(whisper ? "Whisper" : "Silent")
                        }
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.black.opacity(0.54), in: Capsule())
                    .padding(14)
                    .accessibilityElement(children: .combine)
                }
            }
    }
}

private final class FloatingSurface: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

@MainActor
final class WarmPicture: NSObject, @preconcurrency AVPictureInPictureControllerDelegate {
    weak var source: PreviewSurface?
    var onClose: (() -> Void)?
    var onFailure: (() -> Void)?
    private var controller: AVPictureInPictureController?
    private var restoring = false
    var isActive: Bool { controller?.isPictureInPictureActive == true }

    func prepare(camera: CameraEngine) -> Bool {
        guard AVPictureInPictureController.isPictureInPictureSupported(), let source else { return false }
        let content = AVPictureInPictureVideoCallViewController()
        content.preferredContentSize = CGSize(width: 240, height: 300)
        let surface = FloatingSurface(frame: content.view.bounds)
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.display.videoGravity = .resizeAspectFill
        surface.transform = CGAffineTransform(scaleX: -1, y: 1)
        content.view.addSubview(surface)
        let video = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: source,
            contentViewController: content
        )
        controller = AVPictureInPictureController(contentSource: video)
        guard let controller else { return false }
        restoring = false
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        camera.setRenderer(surface.display.sampleBufferRenderer)
        return true
    }

    func start() {
        guard let controller, controller.isPictureInPicturePossible else {
            onFailure?()
            return
        }
        controller.startPictureInPicture()
    }

    func clear(camera: CameraEngine) {
        controller?.delegate = nil
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        if isActive { controller?.stopPictureInPicture() }
        controller?.contentSource = nil
        controller = nil
        camera.setRenderer(nil)
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        restoring = true
        completionHandler(true)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard pictureInPictureController === controller else { return }
        if !restoring { onClose?() }
        restoring = false
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        if pictureInPictureController === controller { onFailure?() }
    }
}
