import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Watches touches in every window without taking part in gesture handling.
@MainActor
final class TouchObserver {
    var gate = BridgeGate()
    var onAllReleased: (() -> Void)?

    static var assistive: Bool {
        UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
            || UIAccessibility.isAssistiveTouchRunning
    }

    func attachToWindows() {
        for scene in UIApplication.shared.connectedScenes {
            guard let scene = scene as? UIWindowScene else { continue }
            for window in scene.windows where !(window.gestureRecognizers ?? []).contains(where: { $0 is Recognizer }) {
                window.addGestureRecognizer(Recognizer(owner: self))
            }
        }
    }

    func reset() {
        gate.reset()
        CoreCache.shared.store(touch: [])
    }

    fileprivate func began(_ touches: Set<UITouch>) {
        let now = ProcessInfo.processInfo.systemUptime
        for touch in touches { gate.began(ObjectIdentifier(touch).hashValue, at: now) }
    }

    fileprivate func ended(_ touches: Set<UITouch>) {
        let now = ProcessInfo.processInfo.systemUptime
        let was = gate.touching
        for touch in touches { gate.ended(ObjectIdentifier(touch).hashValue, at: now) }
        if was && !gate.touching { onAllReleased?() }
    }

    private final class Recognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
        private weak var owner: TouchObserver?
        private var live = Set<UITouch>()

        init(owner: TouchObserver) {
            self.owner = owner
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
            delegate = self
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            live.formUnion(touches)
            owner?.began(touches)
            sample()
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { sample() }

        /// Exposes how a lone finger presses, for drawing only. Consent and fallback windows stay private.
        private func sample() {
            guard live.count == 1, let touch = live.first, touch.type == .direct,
                  (view as? UIWindow)?.windowLevel == .normal else {
                CoreCache.shared.store(touch: [])
                return
            }
            let radius = Double(touch.majorRadius)
            let limit = Double(touch.maximumPossibleForce)
            let force = limit > 0 ? Double(touch.force) / limit : 0
            CoreCache.shared.store(touch: [radius.isFinite ? radius : 0, force.isFinite ? min(1, max(0, force)) : 0])
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish(touches) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(touches) }

        private func finish(_ touches: Set<UITouch>) {
            live.subtract(touches)
            owner?.ended(touches)
            sample()
            if live.isEmpty { state = .failed }
        }

        override func reset() {
            super.reset()
            if !live.isEmpty {
                owner?.ended(live)
                live = []
                sample()
            }
        }

        override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
