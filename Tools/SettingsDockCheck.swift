import AppKit
import UniformTypeIdentifiers

@MainActor final class FakeWindow: DockableWindow {
    var dockFrame: CGRect
    var canDock = true
    init(_ frame: CGRect) { dockFrame = frame }
    func place(at frame: CGRect) { dockFrame = frame }
}

final class OffscreenWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@main struct SettingsDockCheck {
    @MainActor static func main() async {
        placement()
        lookup()
        await payload()
        following()
        await live()
        print("Settings dock checks passed")
    }

    static func placement() {
        let size = CGSize(width: 860, height: 480)
        let wide = CGRect(x: 0, y: 0, width: 2560, height: 1400)
        let settings = CGRect(x: 1200, y: 500, width: 720, height: 700)
        let left = SettingsDock.frame(for: size, beside: settings, in: wide)
        precondition(left == CGRect(x: 328, y: 720, width: 860, height: 480), "\(left)")

        let laptop = CGRect(x: 0, y: 70, width: 1512, height: 880)
        let narrowed = SettingsDock.frame(for: size, beside: CGRect(x: 700, y: 150, width: 720, height: 700), in: laptop)
        precondition(narrowed.width == 680 && narrowed.maxX == 688, "\(narrowed)")

        let right = SettingsDock.frame(for: size, beside: CGRect(x: 20, y: 150, width: 720, height: 700), in: laptop)
        precondition(right.minX == 752 && laptop.contains(right), "\(right)")

        // Typical MacBook widths, with System Settings anywhere on screen.
        for (w, h) in [(1280.0, 720.0), (1352, 800), (1440, 820), (1470, 850), (1512, 880), (1710, 1000), (1728, 1010)] {
            let screen = CGRect(x: 0, y: 60, width: w, height: h)
            for x in stride(from: 0, through: w - 720, by: 10) {
                let settings = CGRect(x: x, y: screen.maxY - 700, width: 720, height: 700)
                let frame = SettingsDock.frame(for: size, beside: settings, in: screen)
                let list = CGRect(x: x + 215, y: settings.minY, width: 505, height: 700)
                precondition(screen.contains(frame) && !frame.intersects(list), "\(frame) covers \(settings) on \(w)")
                if frame.intersects(settings) { precondition(frame.minX < settings.minX) }
            }
        }
        // A tall display leaves room underneath.
        let tall = CGRect(x: 0, y: 0, width: 1000, height: 1600)
        let under = SettingsDock.frame(for: size, beside: CGRect(x: 0, y: 900, width: 720, height: 700), in: tall)
        precondition(under.maxY == 888, "\(under)")

        for screen in [wide, laptop, CGRect(x: -1280, y: -200, width: 1280, height: 760)] {
            for x in stride(from: screen.minX - 300, through: screen.maxX, by: 97) {
                for y in stride(from: screen.minY - 300, through: screen.maxY, by: 131) {
                    let frame = SettingsDock.frame(for: size, beside: CGRect(x: x, y: y, width: 720, height: 700), in: screen)
                    precondition(screen.contains(frame) && frame.width >= 300 && frame.height >= 400, "\(frame) in \(screen)")
                }
            }
        }
    }

    static func lookup() {
        func entry(_ pid: Int32, _ rect: CGRect, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
            [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowLayer as String: NSNumber(value: layer),
             kCGWindowAlpha as String: NSNumber(value: alpha), kCGWindowBounds as String: rect.dictionaryRepresentation]
        }
        let list = [entry(9, CGRect(x: 0, y: 0, width: 2000, height: 1000)),
                    entry(5, CGRect(x: 0, y: 0, width: 1500, height: 1000), layer: 3),
                    entry(5, CGRect(x: 0, y: 0, width: 1500, height: 1000), alpha: 0),
                    entry(5, CGRect(x: 10, y: 10, width: 200, height: 100)),
                    entry(5, CGRect(x: 100, y: 50, width: 720, height: 600))]
        precondition(SettingsDock.window(of: 5, in: list, primaryHeight: 1000) == CGRect(x: 100, y: 350, width: 720, height: 600))
        precondition(SettingsDock.window(of: 7, in: list, primaryHeight: 1000) == nil)
    }

    static func payload() async {
        let root = FileManager.default.temporaryDirectory.appending(path: "dock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func bundle(_ path: String) -> URL {
            let url = root.appending(path: path)
            try! FileManager.default.createDirectory(at: url.appending(path: "Contents"), withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": "test.dock.\(UUID().uuidString)", "CFBundlePackageType": "APPL"]
            try! PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: url.appending(path: "Contents/Info.plist"))
            return url
        }
        let app = bundle("Some App.app")
        let payload = SettingsDock.payload(for: app)!
        precondition(SettingsDock.payload(for: root) == nil)
        precondition(SettingsDock.payload(for: bundle("AppTranslocation/X/d/Some.app")) == nil)
        precondition(!SettingsDock.operations.contains(.move) && SettingsDock.operations.contains(.copy))

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        precondition(board.writeObjects([SettingsDock.writer(for: payload)]))
        precondition(board.types?.contains(.fileURL) == true)
        let read = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        precondition(read?.first?.path == payload.path)

        // System Settings reads drops through an item provider for public.file-url.
        let data = board.data(forType: .fileURL)!
        let provider = NSItemProvider(item: data as NSData, typeIdentifier: UTType.fileURL.identifier)
        let loaded: URL? = await withCheckedContinuation { done in
            provider.loadItem(forTypeIdentifier: "public.file-url") { item, _ in
                done.resume(returning: (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) })
            }
        }
        precondition(loaded?.standardizedFileURL.path == payload.path, "\(String(describing: loaded))")
        precondition((try? loaded?.resourceValues(forKeys: [.isApplicationKey]))?.isApplication == true)
    }

    @MainActor static func following() {
        let home = CGRect(x: 600, y: 300, width: 860, height: 480)
        var settings: CGRect?
        var changes = [Bool]()
        let window = FakeWindow(home)
        let docker = SettingsDocker()
        var running = true
        docker.locate = { settings }
        docker.isRunning = { running }
        docker.screens = { [CGRect(x: 0, y: 0, width: 2560, height: 1400)] }
        docker.animates = { false }
        docker.onChange = { changes.append($0) }

        var late = false
        docker.onLate = { late = true }
        docker.start(window)
        docker.look(1)
        precondition(window.dockFrame == home && !docker.docked && !late)
        docker.look(3)
        precondition(late)
        settings = CGRect(x: 1200, y: 500, width: 720, height: 700)
        docker.look(2)
        precondition(window.dockFrame.maxX == 1188 && docker.docked)
        settings!.origin.x += 200
        docker.look(3)
        precondition(window.dockFrame.maxX == 1388)

        // A brief disappearance is ignored; hiding returns home and keeps watching.
        let kept = settings
        settings = nil
        docker.look(4)
        precondition(docker.docked)
        docker.look(5)
        precondition(!docker.docked && window.dockFrame == home && docker.isTracking)
        settings = kept
        docker.look(6)
        docker.stop()
        precondition(window.dockFrame == home && changes == [true, false, true, false])

        // Quitting System Settings ends tracking, also after it was hidden.
        docker.start(window)
        docker.look(6)
        settings = nil
        running = false
        docker.look(6)
        docker.look(7)
        precondition(!docker.isTracking && window.dockFrame == home)
        settings = kept
        docker.look(8)
        precondition(!docker.docked && window.dockFrame == home)
        running = true
        docker.start(window)
        docker.look(9)
        settings = nil
        docker.look(9)
        docker.look(10)
        running = false
        docker.look(30)
        precondition(!docker.isTracking)
        running = true

        // A window that never appears is given up on.
        docker.start(window)
        docker.look(40)
        docker.look(49)
        precondition(docker.isTracking)
        docker.look(51)
        precondition(!docker.isTracking)
        settings = kept

        // Moving the window by hand ends following and keeps that place.
        docker.start(window)
        docker.look(7)
        let chosen = CGRect(x: 50, y: 50, width: 860, height: 480)
        window.dockFrame = chosen
        docker.tick(8)
        settings!.origin.x -= 100
        docker.look(9)
        docker.stop()
        precondition(window.dockFrame == chosen)

        // The glide lands exactly.
        docker.animates = { true }
        docker.start(window)
        docker.look(10)
        docker.tick(10.2)
        precondition(window.dockFrame != chosen)
        docker.tick(11)
        precondition(window.dockFrame.maxX == settings!.minX - 12)
        docker.stop()
        docker.tick(ProcessInfo.processInfo.systemUptime + 1)
        precondition(window.dockFrame == chosen)
    }

    /// Follows a real window through the window server, outside every display.
    @MainActor static func live() async {
        guard !NSScreen.screens.isEmpty else { return print("No display; skipped live window tracking") }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let screen = CGRect(x: -20000, y: -20000, width: 2400, height: 1400)
        func make(_ frame: CGRect) -> NSWindow {
            let window = OffscreenWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.ignoresMouseEvents = true
            window.backgroundColor = .gray
            window.setFrame(frame, display: false)
            window.orderFrontRegardless()
            return window
        }
        let target = make(CGRect(x: -18800, y: -19500, width: 720, height: 700))
        let home = CGRect(x: -19900, y: -19900, width: 860, height: 480)
        let follower = make(home)
        let docker = SettingsDocker()
        docker.screens = { [screen] }
        docker.animates = { false }
        docker.isRunning = { true }
        docker.locate = {
            let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(target.windowNumber))
            return SettingsDock.window(of: getpid(), in: list as? [[String: Any]] ?? [],
                                       primaryHeight: NSScreen.screens.first?.frame.height ?? 0)
        }
        func settle(_ what: String, _ done: () -> Bool) async {
            for _ in 0..<60 {
                if done() { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
            fatalError("timed out: \(what) \(follower.frame) \(String(describing: docker.locate()))")
        }
        docker.start(follower)
        await settle("dock") { follower.frame.maxX == target.frame.minX - 12 && follower.frame.maxY == target.frame.maxY }
        target.setFrameOrigin(CGPoint(x: -18500, y: -19700))
        await settle("follow") { follower.frame.maxX == target.frame.minX - 12 && follower.frame.maxY == target.frame.maxY }
        docker.stop()
        precondition(follower.frame == home)
        target.close()
        follower.close()
    }
}
