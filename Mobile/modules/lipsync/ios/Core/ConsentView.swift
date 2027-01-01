import ExpoModulesCore
import UIKit

/// Inline consent placed by script. Approval happens only on a real tap here.
final class ConsentView: ExpoView {
    let onHeight = EventDispatcher()
    let onApproved = EventDispatcher()
    var promptID = ""
    var theme = BridgeConsent.Theme()

    private let panel = ConsentPanel()
    private var dwell = BridgeConsent.Dwell()
    private var reported: CGFloat = 0
    private var buttonVisible = false
    private var shown: (id: String, approved: Bool, replaces: Bool, theme: BridgeConsent.Theme)?

    required init(appContext: AppContext? = nil) {
        super.init(appContext: appContext)
        clipsToBounds = true
        panel.isHidden = true
        panel.onAllow = { [weak self] in self?.approve() }
        addSubview(panel)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        dwell = BridgeConsent.Dwell()
        if window != nil { CoreController.shared.consent.register(self) }
        refresh()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        panel.frame = bounds
        measure()
    }

    private var prompt: PairingPrompt? {
        guard let prompt = CoreController.shared.camera.prompt, prompt.request.uuidString == promptID.uppercased()
        else { return nil }
        return prompt
    }

    func refresh() {
        guard let prompt else {
            panel.isHidden = true
            shown = nil
            dwell = BridgeConsent.Dwell()
            return
        }
        let camera = CoreController.shared.camera
        let next = (id: promptID, approved: camera.approvedPrompt, replaces: camera.remembersMac, theme: theme)
        if let shown, shown == next { return }
        if shown?.id != next.id { dwell = BridgeConsent.Dwell() }
        shown = next
        panel.isHidden = false
        panel.show(prompt, approved: next.approved, replaces: next.replaces, theme: theme)
        measure()
    }

    private func measure() {
        guard !panel.isHidden, bounds.width > 0 else { return }
        let height = panel.height(for: bounds.width)
        if height != reported {
            reported = height
            onHeight(["height": Double(height)])
        }
    }

    /// Samples placement. Called on a timer while a prompt is pending.
    @discardableResult
    func check() -> Bool {
        let ok = prompt != nil && !panel.isHidden && BridgeConsent.acceptable(placement())
        dwell.update(ok, at: ProcessInfo.processInfo.systemUptime)
        return ok
    }

    private func approve() {
        guard let prompt, check(), dwell.ready(at: ProcessInfo.processInfo.systemUptime), buttonVisible,
              UIApplication.shared.applicationState == .active else { return }
        if CoreController.shared.approve(prompt.request) { onApproved() }
    }

    private func placement() -> BridgeConsent.Placement {
        let required = bounds.width > 0 ? panel.height(for: bounds.width) : 0
        var result = BridgeConsent.Placement(width: bounds.width, height: bounds.height, requiredHeight: required,
                                             onScreen: false, unobscured: false, opacity: 0, transformed: false)
        buttonVisible = false
        guard let window else { return result }
        let content = convert(CGRect(x: 0, y: 0, width: bounds.width, height: required), to: window)
        var visible = window.bounds
        var viewport: CGFloat?
        var overflow: CGFloat = 0
        var opacity = 1.0
        var view: UIView? = self
        while let current = view {
            let layer = current.layer
            opacity *= current.isHidden ? 0 : Double(layer.presentation()?.opacity ?? layer.opacity)
            let t = layer.transform
            if abs(t.m11 - 1) > 0.02 || abs(t.m22 - 1) > 0.02 || abs(t.m12) > 0.02 || abs(t.m21) > 0.02
                || abs(t.m13) > 0.02 || abs(t.m23) > 0.02 || abs(t.m34) > 0.0001 {
                result.transformed = true
            }
            if layer.mask != nil || !(layer.filters ?? []).isEmpty || layer.compositingFilter != nil {
                opacity = 0
            }
            if let scroll = current as? UIScrollView, scroll.isScrollEnabled, viewport == nil {
                viewport = scroll.convert(scroll.bounds, to: window).intersection(window.bounds).height
                overflow = scroll.contentSize.height - scroll.bounds.height
            }
            if current !== self, current.clipsToBounds {
                visible = visible.intersection(current.convert(current.bounds, to: window))
            }
            view = current.superview
        }
        result.opacity = opacity
        guard !visible.isNull else { return result }
        let area = visible.insetBy(dx: -1, dy: -1)
        var shownArea = content
        if area.contains(content) {
            result.onScreen = true
        } else if let viewport, BridgeConsent.scrollable(overflow: overflow, viewport: viewport),
                  content.minX >= area.minX, content.maxX <= area.maxX {
            shownArea = content.intersection(visible)
            result.scrolls = true
            result.onScreen = !shownArea.isNull && shownArea.height >= min(viewport, required) * 0.3
        }
        guard result.onScreen else { return result }
        panel.layoutIfNeeded()
        let button = panel.allow.convert(panel.allow.bounds, to: window)
        buttonVisible = area.contains(button)
        let inset = shownArea.insetBy(dx: 4, dy: 4)
        var points = [CGPoint(x: inset.minX, y: inset.minY), CGPoint(x: inset.maxX, y: inset.minY),
                      CGPoint(x: inset.minX, y: inset.maxY), CGPoint(x: inset.maxX, y: inset.maxY),
                      CGPoint(x: shownArea.midX, y: shownArea.midY)]
        if buttonVisible { points.append(CGPoint(x: button.midX, y: button.midY)) }
        result.unobscured = points.allSatisfy { point in
            guard let hit = window.hitTest(point, with: nil), hit.isDescendant(of: self) else { return false }
            return !covered(at: point, in: window)
        }
        return result
    }

    /// Finds overlays drawn above this view that ignore touches.
    private func covered(at point: CGPoint, in window: UIWindow) -> Bool {
        var child: UIView = self
        while let parent = child.superview {
            let siblings = parent.subviews
            if let index = siblings.firstIndex(of: child) {
                for (i, other) in siblings.enumerated() where other !== child {
                    let above = other.layer.zPosition > child.layer.zPosition
                        || (other.layer.zPosition == child.layer.zPosition && i > index)
                    if above && Self.paints(other, at: point, in: window) { return true }
                }
            }
            child = parent
        }
        return false
    }

    private static func paints(_ view: UIView, at point: CGPoint, in window: UIWindow) -> Bool {
        guard !view.isHidden, view.alpha > 0.05 else { return false }
        let inside = view.convert(view.bounds, to: window).contains(point)
        if !inside && view.clipsToBounds { return false }
        if inside {
            if (view.backgroundColor?.cgColor.alpha ?? 0) > 0.05 || (view.layer.backgroundColor?.alpha ?? 0) > 0.05 {
                return true
            }
            if view.layer.contents != nil || view is UIVisualEffectView || view is UIImageView { return true }
            if let layers = view.layer.sublayers {
                let local = view.convert(point, from: window)
                for layer in layers where !(layer.delegate is UIView) && !layer.isHidden && layer.opacity > 0.05 {
                    if layer.frame.contains(local) && (layer.contents != nil || layer is CAGradientLayer
                        || layer is CAShapeLayer || (layer.backgroundColor?.alpha ?? 0) > 0.05) { return true }
                }
            }
        }
        return view.subviews.contains { paints($0, at: point, in: window) }
    }
}

/// Shows a native sheet when script leaves a pending prompt without a usable consent view.
@MainActor
final class ConsentCoordinator {
    private let views = NSHashTable<ConsentView>.weakObjects()
    private var watchdog = BridgeConsent.Watchdog()
    private var timer: Timer?
    private var sheet: ConsentSheet?

    func register(_ view: ConsentView) { views.add(view) }

    private var pending: PairingPrompt? {
        let camera = LipSyncCore.camera
        guard camera.state == .idle, !camera.approvedPrompt else { return nil }
        return camera.prompt
    }

    func update() {
        for view in views.allObjects { view.refresh() }
        if pending != nil {
            if timer == nil {
                timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
                    MainActor.assumeIsolated { CoreController.shared.consent.tick() }
                }
            }
        } else {
            timer?.invalidate()
            timer = nil
            tick()
        }
    }

    private func tick() {
        let prompt = pending
        let visible = views.allObjects.map { $0.check() }.contains(true)
        let active = UIApplication.shared.applicationState == .active
        let fallback = watchdog.update(prompt: active ? prompt?.request.uuidString : nil, visible: visible,
                                       at: ProcessInfo.processInfo.systemUptime)
        if let sheet, !fallback || sheet.request != prompt?.request {
            sheet.dismiss(animated: false)
            self.sheet = nil
        }
        guard fallback, let prompt, sheet == nil, let host = CoreController.presenter() else { return }
        let next = ConsentSheet(prompt: prompt)
        sheet = next
        host.present(next, animated: true)
    }
}

final class ConsentSheet: UIViewController {
    let request: UUID
    private let prompt: PairingPrompt
    private var shownAt = Double.infinity

    init(prompt: PairingPrompt) {
        self.prompt = prompt
        request = prompt.request
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        isModalInPresentation = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        overrideUserInterfaceStyle = .dark
        let id = request.uuidString
        let panel = ConsentPanel(onDecline: { _ = CoreController.shared.decline(id) },
                                 onCancel: { _ = CoreController.shared.disconnect() })
        panel.onAllow = { [weak self] in
            guard let self, ProcessInfo.processInfo.systemUptime - shownAt >= BridgeConsent.dwell else { return }
            _ = CoreController.shared.approve(request)
        }
        panel.show(prompt, approved: false, replaces: LipSyncCore.camera.remembersMac, theme: .init())
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        panel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(panel)
        let width = panel.widthAnchor.constraint(equalToConstant: 320)
        width.priority = .defaultHigh
        let fill = scroll.contentLayoutGuide.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor)
        fill.priority = .defaultLow
        let center = panel.centerYAnchor.constraint(equalTo: scroll.contentLayoutGuide.centerYAnchor)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            scroll.contentLayoutGuide.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            panel.centerXAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerXAnchor),
            panel.widthAnchor.constraint(lessThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -40),
            panel.bottomAnchor.constraint(equalTo: panel.stack.bottomAnchor),
            panel.topAnchor.constraint(greaterThanOrEqualTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            panel.bottomAnchor.constraint(lessThanOrEqualTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16),
            width, center, fill,
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        shownAt = ProcessInfo.processInfo.systemUptime
    }
}
