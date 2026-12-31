import AVFoundation
import AppKit
import SwiftUI
import Combine
import ApplicationServices

@MainActor
let lipMark: NSImage = {
    let image = NSImage(size: NSSize(width: 22, height: 18), flipped: false) { _ in
        let path = NSBezierPath()
        path.move(to: .init(x: 1, y: 9))
        path.curve(to: .init(x: 11, y: 13.7), controlPoint1: .init(x: 6, y: 13), controlPoint2: .init(x: 6, y: 16))
        path.curve(to: .init(x: 21, y: 9), controlPoint1: .init(x: 16, y: 16), controlPoint2: .init(x: 16, y: 13))
        path.curve(to: .init(x: 1, y: 9), controlPoint1: .init(x: 15.5, y: 1.2), controlPoint2: .init(x: 6.5, y: 1.2))
        path.close()
        for (x, y) in [(8.0, 0.6), (11.0, 1.7), (14.0, 0.6)] {
            path.move(to: .init(x: x, y: 9-y))
            path.line(to: .init(x: x, y: 9+y))
        }
        path.lineWidth = 1.75
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        NSColor.black.setStroke()
        path.stroke()
        return true
    }
    image.isTemplate = true
    return image
}()

@main
struct LipSyncMacMain {
    @MainActor static func main() {
        // Offline replays must never create a second GUI session during Practice.
        let args = CommandLine.arguments
        if args.contains("--study-reader") {
            Task {
                do { try await ReaderStudy.run(test: args.contains("--test-split")); exit(0) }
                catch { print("Study failed", error); exit(1) }
            }
            dispatchMain()
        }
        if args.contains("--check-readers") {
            Task {
                do { try await Session.checkReaders(); exit(0) }
                catch { print("Reader check failed", error); exit(1) }
            }
            dispatchMain()
        }
        if MacReaderChoice.preview, let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: {
               $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated
           }) {
            print("Quit LipSync before starting the preview.")
            exit(1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    let session = Session()
    private var menu: MenuPanel?
    private var item: NSStatusItem?
    private var correcting = false
    private var feedback: Task<Void, Never>?
    private var learningSubscription: AnyCancellable?
    private var lastIndicator: LearningIndicator?
    private lazy var library = LearningWindow(session: session)
    private lazy var shortcutWindow = ShortcutWindow(controller: session.shortcut)

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if args.contains("--check-vocabulary") {
            Task {
                do { try await ModelCheck.vocabulary(); exit(0) }
                catch { print("Vocabulary check failed"); exit(1) }
            }
            return
        }
        if args.contains("--check-repeats") {
            Task {
                do { try await ModelCheck.repeats(); exit(0) }
                catch { print("Repeat check failed", error); exit(1) }
            }
            return
        }
        if args.count >= 3, args[1] == "--check-model" {
            Task {
                do {
                    try await ModelCheck.run(folder: URL(fileURLWithPath: args[2]),
                        projection: args.count > 3 ? URL(fileURLWithPath: args[3]) : nil)
                    exit(0)
                } catch { print("Check failed", error); exit(1) }
            }
            return
        }
        if args.contains("--smoke-test") {
            Task {
                do { try await session.smokeTest(); exit(0) }
                catch { print("Sample failed", error); exit(1) }
            }
            return
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.item = item
        item.button?.image = lipMark
        item.button?.toolTip = "LipSync"
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.sendAction(on: .leftMouseDown)
        if let button = item.button {
            menu = MenuPanel(button: button, session: session, settings: { [weak self] in self?.changeShortcut() },
                             learning: { [weak self] in
                                 self?.menu?.dismiss()
                                 self?.library.present()
                             })
        }
        session.closeMenu = { [weak self] in self?.menu?.dismiss() }
        session.editLast = { [weak self] in self?.correct() }
        learningSubscription = session.$learning.removeDuplicates().sink { [weak self] indicator in
            self?.showLearning(indicator)
        }
        session.setup()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sleep),
            name: NSWorkspace.willSleepNotification, object: nil)
        if !UserDefaults.standard.bool(forKey: "introduced") {
            UserDefaults.standard.set(true, forKey: "introduced")
            showMenu()
        }
    }

    @objc private func sleep() {
        menu?.dismiss()
        session.cancel()
    }

    @objc private func toggle() {
        guard !correcting, let menu else { return }
        if menu.isVisible { menu.dismiss() } else { menu.show(atClick: true) }
    }

    private func showMenu() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.correcting else { return }
            self.menu?.show(atClick: false)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMenu() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let practice = session.practice
        guard practice.phase == .saving || practice.phase == .ready else { return .terminateNow }
        Task {
            let saved = await practice.finishBeforeQuit()
            sender.reply(toApplicationShouldTerminate: saved)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        TemporaryPaste.restoreAll()
        menu?.dismiss()
        session.shortcut.stop()
        session.cancel()
    }

    private func changeShortcut() {
        menu?.dismiss()
        NSApp.activate()
        shortcutWindow.showWindow(nil)
        shortcutWindow.window?.makeKeyAndOrderFront(nil)
    }

    private func badge(_ text: String) {
        guard let button = item?.button else { return }
        button.imagePosition = text.isEmpty ? .imageOnly : .imageLeading
        button.title = text.isEmpty ? "" : " " + text
        button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        button.setAccessibilityLabel(text.isEmpty ? "LipSync" : "LipSync, " + text)
    }

    private func showLearning(_ indicator: LearningIndicator?) {
        let finished = lastIndicator?.running == true && indicator?.running == false
        lastIndicator = indicator
        item?.button?.toolTip = indicator.map { "LipSync · " + $0.title + "\n" + $0.detail } ?? "LipSync"
        if finished || indicator?.retry == true {
            feedback?.cancel()
            feedback = nil
            if let indicator, !indicator.retry { confirm(indicator.badge, seconds: 4); return }
        }
        if feedback == nil { showCurrentBadge() }
    }

    private func showCurrentBadge() {
        guard let status = lastIndicator else { badge(""); return }
        badge(status.running ? status.badge : (status.retry ? "!" : ""))
    }

    private func confirm(_ message: String, seconds: Double = 1.6) {
        feedback?.cancel()
        badge(message)
        feedback = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.feedback = nil
            self?.showCurrentBadge()
        }
    }

    @objc private func correct() {
        guard !correcting, !session.busy, !session.lastWasSample, let result = session.last else { return }
        menu?.dismiss()
        correcting = true
        session.shortcut.stop()
        Task {
            defer {
                correcting = false
                session.shortcut.start()
            }
            NSApp.activate()
            let alert = NSAlert()
            alert.messageText = "Correct the last phrase"
            alert.informativeText = "LipSync saves the corrected phrase and its mouth video on this Mac for training."
            alert.addButton(withTitle: "Save & Learn")
            alert.addButton(withTitle: "Cancel")
            let field: NSTextField
            let suggestions = result.alternatives.filter { !$0.isEmpty && $0 != result.text }
            if suggestions.isEmpty {
                field = NSTextField(string: result.text)
            } else {
                let choices = NSComboBox(frame: .zero)
                choices.isEditable = true
                choices.completes = false
                choices.addItems(withObjectValues: [result.text] + suggestions)
                choices.stringValue = result.text
                choices.toolTip = "Pick a suggestion or type your correction."
                field = choices
            }
            field.frame.size = NSSize(width: 360, height: field.intrinsicContentSize.height)
            field.setAccessibilityLabel("Corrected phrase")
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            while alert.runModal() == .alertFirstButtonReturn {
                do {
                    try await session.correct(field.stringValue)
                    confirm("Saved")
                    return
                } catch {
                    alert.informativeText = error.localizedDescription
                }
            }
        }
    }
}

private struct MenuAccess: Equatable {
    let camera: AVAuthorizationStatus
    let insertion: Bool
    let intelligence: Bool
}

@MainActor private final class MenuCache: ObservableObject {
    @Published var access: MenuAccess?
    var resize: (CGFloat) -> Void = { _ in }
    var dismiss: () -> Void = {}
    private var refreshing = false

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        Task {
            let updated = await Task.detached(priority: .utility) {
                MenuAccess(camera: AVCaptureDevice.authorizationStatus(for: .video),
                           insertion: AXIsProcessTrusted(), intelligence: LocalCleanup.isAvailable)
            }.value
            if updated != access { access = updated }
            refreshing = false
        }
    }
}

private final class PanelHost: NSHostingView<MenuContent> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor private final class MenuPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private let cache = MenuCache()
    private weak var button: NSStatusBarButton?
    private var monitors: [Any] = []
    private var refresh: Task<Void, Never>?
    private var anchor = CGPoint.zero
    private var bounds = CGRect.zero
    private var height: CGFloat = 180
    private static let width: CGFloat = 338

    init(button: NSStatusBarButton, session: Session, settings: @escaping () -> Void, learning: @escaping () -> Void) {
        self.button = button
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 180),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        becomesKeyOnlyIfNeeded = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        let material = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 16
        material.layer?.cornerCurve = .continuous
        material.layer?.masksToBounds = true
        contentView = material
        cache.resize = { [weak self] height in
            guard let self, height > 0, self.height != ceil(height) else { return }
            self.height = ceil(height)
            if self.isVisible {
                // Finish SwiftUI's layout pass before changing the host window.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isVisible else { return }
                    self.position()
                }
            }
        }
        cache.dismiss = { [weak self] in self?.dismiss() }
        let host = PanelHost(rootView: MenuContent(session: session, shortcut: session.shortcut,
                                                   cache: cache, settings: settings, learning: learning))
        host.sizingOptions = []
        host.frame = material.bounds
        host.autoresizingMask = [.width, .height]
        material.addSubview(host)
        host.layoutSubtreeIfNeeded()
        cache.refresh()
    }

    func show(atClick: Bool) {
        guard !isVisible, let button, let window = button.window else { return }
        let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
        let cursor = NSEvent.mouseLocation
        let clicked = atClick ? NSScreen.screens.first(where: { $0.frame.contains(cursor) }) : nil
        guard let screen = clicked ?? window.screen ?? NSScreen.main else { return }
        bounds = screen.visibleFrame.insetBy(dx: 7, dy: 5)
        // macOS can replicate the status item on another display without
        // updating its window frame until after the click has been delivered.
        let current = !rect.isEmpty && rect.minY > screen.frame.maxY - 100 &&
            (!atClick || rect.insetBy(dx: -3, dy: -3).contains(cursor))
        anchor.x = current ? rect.midX : (atClick ? cursor.x : bounds.maxX - Self.width / 2)
        anchor.y = min(bounds.maxY, (current ? rect.minY : screen.frame.maxY - NSStatusBar.system.thickness) - 5)
        position()
        orderFrontRegardless()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let local = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            if let self, event.window !== self, event.window !== self.button?.window { self.dismiss() }
            return event
        }) { monitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            self?.dismiss()
        }) { monitors.append(global) }
        refresh = Task { [weak self] in
            while !Task.isCancelled {
                self?.cache.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func position() {
        let x = min(max(bounds.minX, anchor.x - Self.width / 2), bounds.maxX - Self.width)
        let h = min(height, anchor.y - bounds.minY)
        setFrame(NSRect(x: round(x), y: round(anchor.y) - h, width: Self.width, height: h), display: true)
        invalidateShadow()
    }

    func dismiss() {
        orderOut(nil)
        refresh?.cancel()
        refresh = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }
}

private struct MenuContent: View {
    @ObservedObject var session: Session
    @ObservedObject var shortcut: ShortcutController
    @ObservedObject var cache: MenuCache
    let settings: () -> Void
    let learning: () -> Void
    @State private var copied = false
    @AppStorage("insertOnRelease") private var autoInsert = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                HStack(spacing: 10) {
                    Image(nsImage: lipMark).foregroundStyle(.white)
                        .frame(width: 32, height: 32).background(.black, in: RoundedRectangle(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("LipSync").font(.system(size: 17, weight: .semibold))
                        Text(session.ready ? (cache.access?.intelligence == true ? "Ready · Apple Intelligence" : "Ready · On device") : "Loading model…")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(session.busy ? "Cancel" : "Try Sample") {
                        if session.busy { session.cancel() } else { session.trySample() }
                    }.controlSize(.small)
                }
                Divider()
                Button(action: settings) {
                    HStack {
                        Label("Hold to type", systemImage: "keyboard")
                        Spacer()
                        Text(shortcut.label).font(.system(size: 12, weight: .medium, design: .rounded))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.primary.opacity(0.13)))
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(session.busy).help("Change or try the shortcut")
                Toggle(isOn: Binding(get: { autoInsert }, set: { enabled in
                    session.autoInsert = enabled
                    autoInsert = enabled
                })) {
                    Label("Insert on release", systemImage: "text.cursor")
                }.toggleStyle(.switch).controlSize(.small)
                if MacReaderChoice.available.count > 1 {
                    VStack(alignment: .leading, spacing: 5) {
                        if MacReaderChoice.preview {
                            Text("Preview · Model choice resets on quit. Corrections are saved.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Picker("Model", selection: Binding(get: { session.readerChoice },
                                                          set: { session.changeReader($0) })) {
                            ForEach(MacReaderChoice.available, id: \.self) { choice in
                                Text(choice.rawValue).tag(choice)
                            }
                        }.pickerStyle(.segmented).controlSize(.small)
                            .disabled(!session.ready || session.busy || session.switchingReader || session.learning?.running == true)
                        if session.switchingReader {
                            Text("Switching models…").font(.caption).foregroundStyle(.secondary)
                        } else if session.readerChoice != .personal {
                            Text(session.readerChoice == .quick ? "28 clips · Corrections train Personal." : "TaL · Epoch 3 · Corrections train Personal.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let error = session.readerError {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
                if let access = cache.access {
                    if access.camera != .authorized || shortcut.localOnly || (autoInsert && !access.insertion) {
                        Divider()
                        if access.camera != .authorized {
                            permission("Camera", "Track your mouth during a hold.") {
                                if access.camera == .notDetermined {
                                    AVCaptureDevice.requestAccess(for: .video) { _ in }
                                } else { privacy("Camera") }
                            }
                        }
                        if shortcut.localOnly {
                            permission("Input Monitoring", "Use Right Option in other apps.", action: shortcut.requestMonitoring)
                        }
                        if autoInsert && !access.insertion {
                            permission("Accessibility", "Type into the focused text field.") {
                                TextDestination.requestAccess()
                                privacy("Accessibility")
                            }
                        }
                    }
                }
                if let error = shortcut.error, !shortcut.localOnly {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
                Button(action: learning) {
                    HStack(spacing: 9) {
                        if session.learning?.running == true {
                            ProgressView().controlSize(.small).frame(width: 17)
                        } else {
                            Image(systemName: session.learning?.retry == true ? "exclamationmark.circle" : "books.vertical")
                                .frame(width: 17)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("Learning").fontWeight(.medium)
                                Spacer()
                                if let state = session.learning {
                                    Text(state.running ? state.badge : state.title)
                                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            Text(session.learning?.detail ?? "Saved phrases and calibration")
                                .font(.caption).foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        }
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help("View saved corrections, calibration and training results")
                if let result = session.last {
                    Divider()
                    HStack {
                        Text(session.lastWasSample ? "Sample" : "Last phrase").font(.headline)
                        Spacer()
                        if session.lastWasSample && autoInsert && cache.access?.insertion == true {
                            Button("Test Insert") { session.trySample(insert: true) }
                                .disabled(session.busy).help("Replay the sample and insert it in the focused field when it finishes")
                        }
                        Button("Paste", action: session.pasteLast)
                            .disabled(session.busy).help("Paste into the currently focused field")
                        Button(copied ? "Copied" : "Copy") {
                            copyPhrase(result.text)
                            copied = true
                            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                        }
                    }.controlSize(.small)
                    Text(result.text).fixedSize(horizontal: false, vertical: true)
                    if !session.lastWasSample {
                        HStack {
                            if session.lastSaved {
                                Label("Saved for training", systemImage: "checkmark.circle.fill")
                                    .font(.callout).foregroundStyle(.secondary)
                            } else if session.canConfirm {
                                Button("Save as correct", systemImage: "checkmark", action: session.confirmLast)
                                    .help(saveCorrectHint)
                                    .accessibilityHint(saveCorrectHint)
                            }
                            Spacer()
                            Button("Correct…", systemImage: "pencil", action: session.editLast)
                                .help("Edit this phrase before saving it for local training")
                        }
                        .controlSize(.small)
                        .disabled(session.busy)
                    }
                    if let notice = session.insertionNotice {
                        Text(notice).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Divider()
                HStack {
                    Label("Camera off between holds", systemImage: "video.slash").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Quit LipSync") { NSApp.terminate(nil) }.buttonStyle(.plain).font(.callout)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { cache.resize($0) }
        }
        .scrollBounceBehavior(.basedOnSize)
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.12)).allowsHitTesting(false))
    }

    private func permission(_ title: String, _ subtitle: String, action: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).fontWeight(.medium)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Allow…") { cache.dismiss(); action() }.controlSize(.small)
        }
    }

    private func privacy(_ name: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + name) {
            NSWorkspace.shared.open(url)
        }
    }
}
