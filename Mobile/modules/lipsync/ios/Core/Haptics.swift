import Observation
import SwiftUI
import UIKit

@MainActor
enum Haptics {
    @Observable final class Trigger {
        var start = 0
        var stop = 0
    }

    /// SwiftUI's start and stop feedback have no public UIKit equivalent.
    private struct Host: SwiftUI.View {
        let trigger: Trigger
        var body: some SwiftUI.View {
            Color.clear
                .sensoryFeedback(.start, trigger: trigger.start)
                .sensoryFeedback(.stop, trigger: trigger.stop)
        }
    }

    private static let trigger = Trigger()
    private static var host: UIHostingController<Host>?

    private static func installHost() -> Bool {
        if host?.view.window != nil { return true }
        guard let window = CoreController.keyWindow() else { return false }
        let controller = UIHostingController(rootView: Host(trigger: trigger))
        controller.view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        controller.view.accessibilityElementsHidden = true
        window.insertSubview(controller.view, at: 0)
        host = controller
        return false
    }

    /// Kept ready, so a tap lands with the finger.
    private static var impacts: [Int: UIImpactFeedbackGenerator] = [:]

    private static func prepared(_ style: UIImpactFeedbackGenerator.FeedbackStyle) -> UIImpactFeedbackGenerator {
        if let known = impacts[style.rawValue] { return known }
        let made = UIImpactFeedbackGenerator(style: style)
        impacts[style.rawValue] = made
        return made
    }

    static func prepare() {
        _ = installHost()
        for style in [UIImpactFeedbackGenerator.FeedbackStyle.soft, .light, .medium, .rigid] { prepared(style).prepare() }
    }

    static func play(_ kind: String, intensity: Double?) {
        func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
            let generator = prepared(style)
            defer { generator.prepare() }
            if let intensity, intensity.isFinite {
                generator.impactOccurred(intensity: min(1, max(0, intensity)))
            } else {
                generator.impactOccurred()
            }
        }
        switch kind {
        case "start", "stop":
            let fire = { @MainActor in
                if kind == "start" { trigger.start += 1 } else { trigger.stop += 1 }
            }
            if installHost() { fire() } else { DispatchQueue.main.async { fire() } }
        case "light": impact(.light)
        case "medium": impact(.medium)
        case "heavy": impact(.heavy)
        case "soft": impact(.soft)
        case "rigid": impact(.rigid)
        case "selection": UISelectionFeedbackGenerator().selectionChanged()
        case "success": UINotificationFeedbackGenerator().notificationOccurred(.success)
        case "warning": UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case "error": UINotificationFeedbackGenerator().notificationOccurred(.error)
        default: break
        }
    }
}
