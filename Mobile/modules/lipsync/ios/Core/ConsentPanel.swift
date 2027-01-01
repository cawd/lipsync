import UIKit

extension BridgeConsent.RGB {
    var color: UIColor { UIColor(red: r, green: g, blue: b, alpha: 1) }
}

/// The fixed consent content. Script can restyle it only within BridgeConsent's limits.
final class ConsentPanel: UIView {
    let stack = UIStackView()
    let allow = UIButton(type: .system)
    private let title = UILabel()
    private let code = UILabel()
    private let instruction = UILabel()
    private let disclosure = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let extras = UIStackView()
    var onAllow: (() -> Void)?

    init(onDecline: (() -> Void)? = nil, onCancel: (() -> Void)? = nil) {
        super.init(frame: .zero)
        stack.axis = .vertical
        stack.spacing = 18
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        for label in [title, instruction, disclosure] {
            label.numberOfLines = 0
            label.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        title.numberOfLines = 3
        title.accessibilityTraits = .header
        code.adjustsFontSizeToFitWidth = true
        code.minimumScaleFactor = 0.35
        allow.addAction(UIAction { [weak self] _ in self?.onAllow?() }, for: .primaryActionTriggered)
        allow.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        allow.widthAnchor.constraint(greaterThanOrEqualToConstant: 176).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: 44).isActive = true
        for view in [title, code, instruction, disclosure, allow, spinner] { stack.addArrangedSubview(view) }
        stack.setCustomSpacing(12, after: title)
        for label in [title, code, instruction, disclosure] {
            label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        extras.spacing = 28
        for (name, action) in [("Not My Mac", onDecline), ("Cancel", onCancel)] {
            guard let action else { continue }
            let button = UIButton(type: .system, primaryAction: UIAction(title: name) { _ in action() })
            button.tintColor = BridgeConsent.Theme().secondary.color
            button.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            extras.addArrangedSubview(button)
        }
        if !extras.arrangedSubviews.isEmpty {
            stack.setCustomSpacing(4, after: allow)
            stack.addArrangedSubview(extras)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func height(for width: CGFloat) -> CGFloat {
        ceil(stack.systemLayoutSizeFitting(CGSize(width: width, height: 0),
                                           withHorizontalFittingPriority: .required,
                                           verticalFittingPriority: .fittingSizeLevel).height)
    }

    func show(_ prompt: PairingPrompt, approved: Bool, replaces: Bool, theme: BridgeConsent.Theme) {
        // Keeping the text style keeps the leading SwiftUI uses.
        func font(_ style: UIFont.TextStyle, _ weight: UIFont.Weight) -> UIFont {
            let base = UIFont.preferredFont(forTextStyle: style)
            let size = base.pointSize * theme.scale
            if weight == .regular { return theme.scale == 1 ? base : base.withSize(size) }
            let descriptor = base.fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
            return UIFont(descriptor: descriptor, size: size)
        }
        backgroundColor = theme.background.color
        stack.alignment = theme.leading ? .leading : .center
        for label in [title, code, instruction, disclosure] { label.textAlignment = theme.leading ? .natural : .center }

        title.text = "Connect to \(prompt.macName)?"
        title.font = font(.title3, .semibold)
        title.textColor = theme.text.color

        let size = min(UIFontMetrics(forTextStyle: .largeTitle).scaledValue(for: 40), 64) * theme.scale
        let base = UIFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
        let rounded = base.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: size) } ?? base
        code.attributedText = NSAttributedString(string: "\(prompt.code.prefix(3)) \(prompt.code.suffix(3))", attributes: [
            .font: rounded, .kern: 1.5, .foregroundColor: theme.text.color,
        ])
        code.accessibilityLabel = "Code \(prompt.code.map(String.init).joined(separator: " "))"

        instruction.font = font(.subheadline, .regular)
        disclosure.font = font(.footnote, .regular)
        disclosure.textColor = theme.secondary.color
        disclosure.text = "While connected, that Mac can receive your face’s shape and movements. It receives images of your face and lips only while you read."
            + (replaces ? " This replaces the Mac you paired before." : "")

        if approved {
            instruction.text = "Click Pair on your Mac to finish."
            instruction.textColor = theme.secondary.color
            spinner.color = theme.secondary.color
            spinner.startAnimating()
        } else {
            instruction.text = "Check that this code matches the one on your Mac."
            instruction.textColor = theme.text.mixed(theme.background, 0.15).legible(on: theme.background).color
            spinner.stopAnimating()
        }
        spinner.isHidden = !approved
        disclosure.isHidden = approved
        allow.isHidden = approved
        extras.isHidden = approved
        allow.configuration = configuration(theme, font: font(.body, .semibold))
    }

    private func configuration(_ theme: BridgeConsent.Theme, font: UIFont) -> UIButton.Configuration {
        var config: UIButton.Configuration
        var foreground = theme.text
        switch theme.buttonStyle {
        case "filled":
            let fill = theme.accent ?? theme.text
            config = .filled()
            config.baseBackgroundColor = fill.color
            foreground = theme.background.legible(on: fill)
        case "glass":
            if #available(iOS 26, *) {
                config = .glass()
            } else {
                config = .gray()
                config.baseBackgroundColor = theme.text.color.withAlphaComponent(0.2)
            }
        default:
            config = .gray()
            config.baseBackgroundColor = (theme.accent ?? theme.text).color.withAlphaComponent(0.2)
        }
        config.baseForegroundColor = foreground.color
        config.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 17, bottom: 7, trailing: 17)
        if let radius = theme.cornerRadius {
            config.cornerStyle = .fixed
            config.background.cornerRadius = radius
        } else {
            config.cornerStyle = .capsule
        }
        config.attributedTitle = AttributedString("Allow Lip Reading", attributes: AttributeContainer([.font: font]))
        return config
    }
}
