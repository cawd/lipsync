import ExpoModulesCore
import MetalKit
import UIKit

/// The particle swarm, driven by native motion unless JS overrides it.
final class DataSwarmView: ExpoView, DataFrameObserver {
    var expanded: Bool?
    var live: Bool?
    var drive: LipMotion.Response?
    var reduceMotion: Bool?
    var gain, speed, hue, intensity, fps: Double?
    var onLight = false

    private let surface = SignalSwarm.Surface.make()

    required init(appContext: AppContext? = nil) {
        super.init(appContext: appContext)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        surface.isUserInteractionEnabled = false
        surface.frame = bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(surface)
        NotificationCenter.default.addObserver(self, selector: #selector(motionSettingChanged),
                                               name: UIAccessibility.reduceMotionStatusDidChangeNotification,
                                               object: nil)
        apply()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            DataHub.shared.remove(self)
            surface.isPaused = true
        } else {
            DataHub.shared.add(self)
            apply()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        surface.frame = bounds
        if surface.isPaused { surface.setNeedsDisplay() }
    }

    @objc private func motionSettingChanged() { apply() }

    func dataChanged() { apply() }

    func apply() {
        let look = ChannelSwarmLook(gain: gain, speed: speed, hue: hue, intensity: intensity, fps: fps)
        surface.style = .init(gain: look.gain, speed: look.speed, hue: look.hue, intensity: look.intensity, onLight: onLight)
        if surface.preferredFramesPerSecond != look.fps { surface.preferredFramesPerSecond = look.fps }
        let camera = LipSyncCore.camera
        let motion = drive ?? (camera.tracked ? DataHub.shared.motion : LipMotion.Response())
        surface.show(motion, sharing: live ?? camera.sharing,
                     expanded: expanded ?? (camera.paired && camera.tracked),
                     reduceMotion: reduceMotion ?? UIAccessibility.isReduceMotionEnabled)
        if window == nil { surface.isPaused = true }
    }
}

/// Local preview of the face mesh, drawn by the renderer behind `FaceMeshView`.
final class DataMeshView: ExpoView, DataFrameObserver {
    var mirrored = true
    var mouthOnly = false
    private let surface: Surface?

    required init(appContext: AppContext? = nil) {
        surface = MeshGPU.shared.map { Surface(gpu: $0) }
        super.init(appContext: appContext)
        isUserInteractionEnabled = false
        if let surface {
            surface.frame = bounds
            surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(surface)
        }
        isAccessibilityElement = true
        accessibilityTraits = .image
        apply()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { DataHub.shared.remove(self) } else { DataHub.shared.add(self); apply() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        surface?.frame = bounds
        surface?.setNeedsDisplay()
    }

    func dataChanged() { apply() }

    func apply() {
        accessibilityLabel = mouthOnly ? "3D mouth mesh" : "3D face mesh"
        guard let surface else { return }
        surface.input = (DataHub.shared.frame, mirrored, mouthOnly)
        surface.setNeedsDisplay()
    }

    private final class Surface: MTKView {
        let gpu: MeshGPU
        var input = (frame: FaceFrame.absent(at: 0), mirrored: true, mouthOnly: false)
        private var mesh = Mesh()

        init(gpu: MeshGPU) {
            self.gpu = gpu
            super.init(frame: .zero, device: gpu.queue.device)
            isPaused = true
            enableSetNeedsDisplay = true
            isOpaque = false
            backgroundColor = .clear
            clearColor = MTLClearColorMake(0, 0, 0, 0)
            depthStencilPixelFormat = .depth32Float
        }

        @available(*, unavailable)
        required init(coder: NSCoder) { fatalError() }

        override func draw(_ rect: CGRect) {
            guard let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
                  let command = gpu.queue.makeCommandBuffer(),
                  let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
            mesh.draw(frame: input.frame, mirrored: input.mirrored, mouthOnly: input.mouthOnly,
                      reference: nil, gpu: gpu, size: drawableSize, encoder: encoder)
            encoder.endEncoding()
            command.present(drawable)
            command.commit()
        }
    }
}
