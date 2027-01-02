import AppKit

/// Where the setup window sits while the user works in System Settings.
/// All rectangles use AppKit screen coordinates.
enum SettingsDock {
    static let gap: CGFloat = 12
    static let margin: CGFloat = 8
    /// Matches the setup window's usual minimum size.
    static let minimumSize = CGSize(width: 480, height: 410)
    /// The setup window may shrink this far while docked.
    static let compactSize = CGSize(width: 300, height: 360)
    /// A conservative width for the System Settings sidebar, which may be covered.
    static let sidebar: CGFloat = 200

    /// Beside System Settings, on the left when it fits. The window narrows
    /// before it overlaps, and then covers only the sidebar, never the list.
    static func frame(for size: CGSize, beside settings: CGRect, in screen: CGRect) -> CGRect {
        let area = screen.insetBy(dx: margin, dy: margin)
        let left = settings.minX - gap - area.minX, right = area.maxX - settings.maxX - gap
        let usual = min(size.width, minimumSize.width), least = min(size.width, compactSize.width)
        let height = min(size.height, area.height)
        let top = min(max(settings.maxY - height, area.minY), max(area.minY, area.maxY - height)).rounded()
        func beside(left onLeft: Bool, _ width: CGFloat) -> CGRect {
            let width = width.rounded(.down)
            let x = onLeft ? settings.minX - gap - width : settings.maxX + gap
            return CGRect(x: min(max(x, area.minX), max(area.minX, area.maxX - width)).rounded(), y: top,
                          width: width, height: height)
        }
        for floor in [size.width, usual, least] {
            if left >= floor { return beside(left: true, min(size.width, left)) }
            if right >= floor { return beside(left: false, min(size.width, right)) }
        }
        // Overlap the sidebar, staying as narrow as that needs.
        let clear = settings.minX + sidebar - area.minX
        if clear >= least { return beside(left: true, min(usual, clear)) }
        // System Settings hugs the left edge. Look below or above it.
        let width = min(size.width, max(usual, min(settings.width, area.width)), area.width).rounded(.down)
        let x = min(max(settings.minX, area.minX), max(area.minX, area.maxX - width)).rounded()
        // Leave room for a title bar above the content.
        let low = min(size.height, compactSize.height + 40)
        let below = settings.minY - gap - area.minY, above = area.maxY - settings.maxY - gap
        if below >= low {
            let h = min(height, below).rounded(.down)
            return CGRect(x: x, y: (settings.minY - gap - h).rounded(), width: width, height: h)
        }
        if above >= low {
            return CGRect(x: x, y: (settings.maxY + gap).rounded(), width: width, height: min(height, above).rounded(.down))
        }
        return beside(left: true, least)
    }

    /// The main window of `owner` in a window list. Bounds and owners need no
    /// Screen Recording permission.
    static func window(of owner: pid_t, in list: [[String: Any]], primaryHeight: CGFloat) -> CGRect? {
        list.compactMap { info -> CGRect? in
            guard info[kCGWindowOwnerPID as String] as? pid_t == owner,
                  info[kCGWindowLayer as String] as? Int == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width >= 400, rect.height >= 300 else { return nil }
            return CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
        }
        .max { $0.width * $0.height < $1.width * $1.height }
    }

    static func settingsWindow() -> CGRect? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first,
              !app.isHidden, let primary = NSScreen.screens.first else { return nil }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        return window(of: app.processIdentifier, in: list as? [[String: Any]] ?? [], primaryHeight: primary.frame.height)
    }

    /// The bundle System Settings can take from a drag. A translocated copy
    /// lives at a temporary path, so it keeps the Finder route.
    static func payload(for bundle: URL) -> URL? {
        let url = bundle.standardizedFileURL.resolvingSymlinksInPath()
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
              !url.path.contains("/AppTranslocation/"),
              Bundle(url: url)?.bundleIdentifier != nil else { return nil }
        return url
    }

    /// A plain file URL, as Finder offers. Never a move, so dropping the icon
    /// on the desktop can't carry the app away.
    static func writer(for payload: URL) -> any NSPasteboardWriting { payload as NSURL }
    static let operations: NSDragOperation = [.copy, .link]
}

/// The window that moves beside System Settings.
@MainActor protocol DockableWindow: AnyObject {
    var dockFrame: CGRect { get }
    var canDock: Bool { get }
    func place(at frame: CGRect)
}

extension NSWindow: DockableWindow {
    var dockFrame: CGRect { frame }
    var canDock: Bool { isVisible && !isMiniaturized && !styleMask.contains(.fullScreen) && !inLiveResize }
    func place(at frame: CGRect) {
        // SwiftUI lowers the minimum a moment after docking starts.
        if frame.width < contentMinSize.width || frame.height < contentMinSize.height {
            contentMinSize = NSSize(width: min(contentMinSize.width, frame.width),
                                    height: min(contentMinSize.height, frame.height))
        }
        setFrame(frame, display: true)
    }
}

/// Keeps a window beside System Settings and puts it back afterwards.
@MainActor final class SettingsDocker {
    /// How long System Settings gets to show its window.
    static let patience: TimeInterval = 10

    var locate: () -> CGRect? = SettingsDock.settingsWindow
    var isRunning: () -> Bool = {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences")
            .contains { !$0.isTerminated }
    }
    var screens: () -> [CGRect] = { NSScreen.screens.map(\.visibleFrame) }
    var animates: () -> Bool = { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var onChange: (Bool) -> Void = { _ in }
    /// System Settings took too long to appear.
    var onLate: () -> Void = {}

    private(set) var docked = false { didSet { if docked != oldValue { onChange(docked) } } }
    private weak var window: (any DockableWindow)?
    private var timer: Timer?
    private var home: CGRect?
    private var placed: CGRect?
    private var settings: CGRect?
    private var glide: (from: CGRect, to: CGRect, start: TimeInterval)?
    private var missingSince: TimeInterval?
    private var released = false
    private var following = false
    private var lastLook: TimeInterval = 0
    private var startedAt: TimeInterval?
    private var seen = false
    private var placedAt: TimeInterval = 0
    var isTracking: Bool { following }

    func start(_ window: any DockableWindow) {
        if self.window !== window { finish(restore: false) }
        self.window = window
        released = false
        following = true
        settings = nil
        missingSince = nil
        startedAt = nil
        seen = false
        run()
    }

    /// Stops following. The window returns unless the user moved it.
    func stop() {
        following = false
        docked = false
        settings = nil
        if let home, !released { move(to: home, animated: true, now: ProcessInfo.processInfo.systemUptime) }
        home = nil
        if glide == nil { finish(restore: false) }
    }

    /// Puts the window back at once, as when the app quits.
    func reset() {
        if let target = home ?? (following ? nil : glide?.to), !released { window?.place(at: target) }
        finish(restore: false)
    }

    private func finish(restore: Bool) {
        if restore, let home, !released { window?.place(at: home) }
        timer?.invalidate()
        timer = nil
        home = nil
        placed = nil
        settings = nil
        glide = nil
        following = false
        docked = false
    }

    private func run() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.tick(ProcessInfo.processInfo.systemUptime) }
        }
        timer.tolerance = 0.004
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func tick(_ now: TimeInterval) {
        guard let window else { return finish(restore: false) }
        if let glide {
            let t = min(1, max(0, (now - glide.start) / 0.45))
            // Ease out, close to the springs used inside the window.
            let e = 1 - pow(1 - t, 3)
            func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { (a + (b - a) * e).rounded() }
            place(t >= 1 ? glide.to : CGRect(x: mix(glide.from.minX, glide.to.minX), y: mix(glide.from.minY, glide.to.minY),
                                             width: mix(glide.from.width, glide.to.width),
                                             height: mix(glide.from.height, glide.to.height)))
            if t >= 1 { self.glide = nil }
        } else if let placed, home != nil, !released, !Self.near(window.dockFrame, placed) {
            if now - placedAt < 1, window.dockFrame.size != placed.size, NSEvent.pressedMouseButtons == 0 {
                // SwiftUI settled on a slightly different size.
                self.placed = window.dockFrame
            } else {
                // The user took the window elsewhere.
                released = true
                home = nil
            }
        }
        guard following else {
            if glide == nil { finish(restore: false) }
            return
        }
        // Look less often while nothing moves, and rarely while Settings is put away.
        let interval = seen && !docked ? 0.5 : NSEvent.pressedMouseButtons != 0 ? 0 : 0.1
        guard now - lastLook >= interval else { return }
        lastLook = now
        look(now)
    }

    func look(_ now: TimeInterval) {
        guard following, let window else { return }
        guard let found = locate() else {
            guard docked else {
                if seen {
                    if !isRunning() { stop() }
                    return
                }
                let since = startedAt ?? now
                startedAt = since
                if now - since > Self.patience { onLate(); stop() }
                else if now - since > 1.5 { onLate() }
                return
            }
            let since = missingSince ?? now
            missingSince = since
            if now - since > 0.6 {
                docked = false
                settings = nil
                if let home, !released { move(to: home, animated: true, now: now) }
                home = nil
                // A minimized or hidden window may come back.
                if !isRunning() { stop() }
            }
            return
        }
        missingSince = nil
        seen = true
        guard found != settings else { return }
        let first = settings == nil
        settings = found
        docked = true
        guard !released, window.canDock,
              let screen = screens().max(by: { Self.overlap($0, found) < Self.overlap($1, found) }) else { return }
        let home = self.home ?? glide?.to ?? window.dockFrame
        self.home = home
        let target = SettingsDock.frame(for: home.size, beside: found, in: screen)
        if let glide { self.glide = (glide.from, target, glide.start) }
        else { move(to: target, animated: first, now: now) }
    }

    private func move(to target: CGRect, animated: Bool, now: TimeInterval) {
        guard let window else { return }
        if animated && animates() && window.canDock {
            glide = (window.dockFrame, target, now)
            run()
        } else {
            glide = nil
            place(target)
        }
    }

    private func place(_ frame: CGRect) {
        window?.place(at: frame)
        // AppKit may adjust the frame it was given.
        placed = window?.dockFrame
        placedAt = ProcessInfo.processInfo.systemUptime
    }

    private static func near(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 3 && abs(a.minY - b.minY) < 3 && abs(a.width - b.width) < 3 && abs(a.height - b.height) < 3
    }

    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let shared = a.intersection(b)
        return shared.isNull ? 0 : shared.width * shared.height
    }
}
