import UIKit

/// Shown when even the bundle inside the app fails.
@MainActor
final class UpdatesFallbackScreen {
    private var window: UIWindow?
    private var again: UIButton?
    var isShown: Bool { window != nil }

    /// Lets the user try once more after a failed attempt.
    func reset() {
        again?.configuration?.showsActivityIndicator = false
        again?.isEnabled = true
    }

    func show(retry: @escaping @MainActor () -> Void, disconnect: @escaping @MainActor () -> Void) {
        guard window == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.show(retry: retry, disconnect: disconnect)
            }
            return
        }

        let title = UILabel()
        title.text = "LipSync couldn’t start"
        title.font = .preferredFont(forTextStyle: .title2)
        title.adjustsFontForContentSizeCategory = true
        title.numberOfLines = 0
        title.textAlignment = .center
        title.accessibilityTraits = .header

        var primary = UIButton.Configuration.filled()
        primary.title = "Try Again"
        primary.cornerStyle = .capsule
        primary.buttonSize = .large
        let again = UIButton(configuration: primary, primaryAction: UIAction { action in
            (action.sender as? UIButton)?.configuration?.showsActivityIndicator = true
            (action.sender as? UIButton)?.isEnabled = false
            retry()
        })

        var secondary = UIButton.Configuration.plain()
        secondary.title = "Disconnect"
        secondary.buttonSize = .large
        let leave = UIButton(configuration: secondary, primaryAction: UIAction { action in
            disconnect()
            (action.sender as? UIButton)?.configuration?.title = "Disconnected"
            (action.sender as? UIButton)?.isEnabled = false
        })

        let stack = UIStackView(arrangedSubviews: [title, again, leave])
        stack.axis = .vertical
        stack.spacing = 16
        stack.setCustomSpacing(28, after: title)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let controller = UIViewController()
        controller.view.backgroundColor = .black
        controller.view.addSubview(stack)
        let safe = controller.view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 24),
        ])

        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .dark
        window.windowLevel = .alert + 2 // Above Expo's reload overlay.
        window.rootViewController = controller
        window.makeKeyAndVisible()
        self.window = window
        self.again = again
        UIAccessibility.post(notification: .screenChanged, argument: title)
    }

    func hide() {
        guard let window else { return }
        window.isHidden = true
        self.window = nil
        again = nil
        window.windowScene?.windows.first { !$0.isHidden && $0.windowLevel == .normal }?.makeKey()
    }
}
