import AppKit
import SwiftUI

@main
struct LipSyncApp: App {
    @NSApplicationDelegateAdaptor(DesktopController.self) private var desktop

    var body: some Scene {
        Window("LipSync", id: "viewer") {
            ViewerScreen(desktop: desktop)
        }
        .windowToolbarStyle(.unified(showsTitle: false))
        .windowResizability(.contentMinSize)
        .defaultSize(width: 700, height: 480)
        .commands {
            CommandGroup(replacing: .newItem) {
                NewShortcutCommand()
            }
        }
    }
}

private struct ViewerScreen: View {
    enum Section { case history, shortcuts }
    let desktop: DesktopController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var section = Section.history
    @State private var settings = false
    @State private var newShortcut = false
    @State private var previousNewest: UUID?

    private var viewer: Viewer { desktop.viewer }
    private var session: ReadingSession { viewer.reading }
    private var inSetup: Bool { viewer.showingSetup || !desktop.access.allowed }

    // Removing a row, switching tabs and loading saved history should not
    // move the reading strip. A completion pushes the old newest row back.
    private var transfer: Animation? {
        guard !reduceMotion, section == .history,
              let newest = session.history.first, newest.id != previousNewest,
              session.history.dropFirst().first?.id == previousNewest else { return nil }
        return PhraseLift.motion
    }

    var body: some View {
        ZStack {
            if inSetup {
                ConnectPage(stage: setupStage, nearby: viewer.setupNearby,
                            start: viewer.connect, switchMode: {
                                viewer.setupNearby.toggle()
                                viewer.connect()
                            }, cancel: { viewer.cancelSetup(dismiss: false) },
                            dismiss: { viewer.cancelSetup(dismiss: true) },
                            confirm: approvePair, confirmed: session.approvedOnMac,
                            access: desktop.access)
                    .transition(.opacity)
            } else {
                workspace.transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: inSetup)
        #if LIPSYNC_CLIP_PREVIEW
        .onChange(of: ClipCode.preview.destination) {
            if let destination = ClipCode.preview.destination, desktop.access.allowed {
                viewer.connectPreview(destination)
            }
        }
        #endif
        // Keep the system window buttons on the unified toolbar's centerline.
        // The controls live in content to retain their flat, borderless styles.
        .toolbar {
            ToolbarItem(placement: .principal) { Spacer(minLength: 0).frame(width: 0) }
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 480, minHeight: 410)
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        .onAppear {
            desktop.attach { openWindow(id: "viewer") }
            desktop.access.refresh()
            desktop.setSetupVisible(inSetup)
        }
        .task(id: desktop.access.allowed) {
            while !desktop.access.allowed {
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                desktop.access.refresh()
            }
        }
        .onDisappear {
            if viewer.showingSetup { viewer.cancelSetup(dismiss: true) }
            desktop.setSetupVisible(false)
        }
        .onChange(of: inSetup) {
            desktop.setSetupVisible(inSetup)
            if inSetup { settings = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            desktop.access.refresh()
            #if LIPSYNC_CLIP_PREVIEW
            if desktop.access.allowed && !inSetup { viewer.reconnectPreview() }
            #endif
        }
        .onChange(of: session.history.first?.id, initial: true) { previousNewest = session.history.first?.id }
        .sheet(isPresented: $settings) {
            PreferencesView(preferences: desktop.preferences, access: desktop.access, viewer: viewer)
        }
        .onChange(of: session.phase) { _, phase in
            if case .pairing = phase { settings = false }
            if phase == .recording, viewer.showingSetup, !viewer.searching {
                viewer.cancelSetup(dismiss: true)
            }
        }
        .focusedSceneValue(\.newTextShortcut, settings || inSetup ? nil : $newShortcut)
        .alert("iPhone pairing", isPresented: Binding(get: { session.pairingIssue != nil },
                                                     set: { if !$0 { session.pairingIssue = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(session.pairingIssue ?? "")
        }
        .onChange(of: newShortcut) { if newShortcut { section = .shortcuts } }
    }

    private var approvePair: (() -> Void)? {
        guard case let .pairing(code) = session.phase, viewer.nearby else { return nil }
        return { session.approveNearby(code: code) }
    }

    private var setupStage: ConnectPage.Stage {
        if !viewer.showingSetup { return .typing }
        guard viewer.searching else { return .welcome }
        switch session.phase {
        case .preparing: return .preparing
        case .pairing(let code): return .pairing(code)
        case .connecting: return .found
        case .off: break
        default: return .preparing
        }
        if let message = session.message, message != ReadingSession.connectionEnded {
            return .error(message)
        }
        switch viewer.link {
        case .error(let issue): return .error(issue)
        case .waitingForConnect, .connected: return .found
        case .waitingForApp, .disconnected:
            return !viewer.setupNearby && ConnectPage.hasClip ? .welcome : .searching
        }
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            header
            VStack(spacing: DesktopStyle.plateSpacing) {
                ReadingPanel(viewer: viewer, access: desktop.access, preferences: desktop.preferences,
                             showSettings: { settings = true })
                    .padding(.horizontal, DesktopStyle.inset)

                Group {
                    switch section {
                    case .history:
                        HistoryView(session: session)
                    case .shortcuts:
                        ShortcutsView(preferences: desktop.preferences, newShortcut: $newShortcut)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 2 * DesktopStyle.inset)
                .padding(.bottom, DesktopStyle.inset)
            }
            .animation(transfer, value: session.history.first?.id)
        }
    }

    private var header: some View {
        ZStack(alignment: .trailing) {
            Picker("View", selection: $section) {
                Text("History").tag(Section.history)
                Text("Shortcuts").tag(Section.shortcuts)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .frame(maxWidth: .infinity)

            HStack(spacing: DesktopStyle.actionSpacing) {
                ConnectionControls(viewer: viewer)
                Button("Settings", systemImage: "gearshape") { settings = true }
                    .labelStyle(DesktopActionIcon())
                    .buttonStyle(.borderless)
                    .keyboardShortcut(",", modifiers: .command)
                    .help("Settings (⌘,)")
            }
            .padding(.trailing, DesktopStyle.inset)
        }
        .frame(height: 52)
    }
}

private extension FocusedValues {
    @Entry var newTextShortcut: Binding<Bool>?
}

private struct NewShortcutCommand: View {
    @FocusedValue(\.newTextShortcut) private var action

    var body: some View {
        Button("New Shortcut") { action?.wrappedValue = true }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(action == nil)
    }
}

// Keep per-frame mesh observation inside the opt-in Settings preview.
struct LiveMesh: View {
    let viewer: Viewer
    var body: some View {
        FaceMeshView(frame: viewer.frame, mirrored: true)
    }
}

struct PairingPrompt: View {
    let session: ReadingSession
    let code: String

    var body: some View {
        HStack(spacing: DesktopStyle.rowPadding) {
            Text("\(code.prefix(4)) \(code.suffix(4))")
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .monospacedDigit().tracking(1)
                .fixedSize()
                .accessibilityLabel("Pairing code \(code.map(String.init).joined(separator: " "))")
            Text("If the codes match, tap **Allow Lip Reading** on your iPhone.")
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button("Cancel") { session.disable() }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }
}

private struct ReadingPanel: View {
    let viewer: Viewer
    let access: TypingAccess
    let preferences: LipPreferences
    let showSettings: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draftHeight: CGFloat = 0
    private var session: ReadingSession { viewer.reading }
    private var active: Bool {
        [.recording, .finishing, .decoding].contains(session.phase)
    }
    // Let the highlight leave with its phrase before the next
    // prompt fades in. No delay on first launch, cancellations or errors.
    private var promptTransition: AnyTransition {
        guard !reduceMotion, session.phase == .ready, !session.transcript.isEmpty else { return .identity }
        return .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.11).delay(0.27)),
                           removal: .identity)
    }

    var body: some View {
        HStack(spacing: 14) {
            if case let .pairing(code) = session.phase {
                PairingPrompt(session: session, code: code)
            } else if active && !session.transcript.isEmpty {
                draft.transition(.identity)
            } else if session.phase == .off {
                connection
            } else {
                status.transition(promptTransition)
            }
        }
        .frame(maxWidth: .infinity, minHeight: DesktopStyle.plateHeight - 2 * DesktopStyle.rowPadding,
               alignment: .leading)
        .padding(.horizontal, DesktopStyle.inset)
        .padding(.vertical, DesktopStyle.rowPadding)
        .background {
            if active {
                ReadingPlate(shape: DesktopStyle.surface, active: true).transition(.identity)
            } else {
                ReadingPlate(shape: DesktopStyle.surface, active: false).transition(promptTransition)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var connection: some View {
        #if LIPSYNC_CLIP_PREVIEW
        if viewer.link == .error(NearbyReceiver.localNetworkDenied) {
            Text("Allow Local Network access to connect.")
            Spacer(minLength: 0)
            Button("Open Settings", action: ClipCode.preview.openSettings)
                .buttonStyle(.borderless)
                .fixedSize()
        } else if session.reconnecting {
            Text("Reconnecting to iPhone…")
        } else {
            if viewer.reconnectingPreview {
                Text("Reconnecting to iPhone…")
            } else {
                Text(session.remembersPhone ? "Open LipSync on your iPhone." : "Connect your iPhone to read.")
            }
            Spacer(minLength: 0)
            Button("Show QR Code", action: viewer.presentSetup)
                .buttonStyle(.borderless)
                .foregroundStyle(.tint)
                .font(DesktopStyle.fieldLabel)
        }
        #else
        if (!session.remembersPhone && viewer.link == .disconnected) ||
            (viewer.nearby && !session.reconnecting && viewer.link == .connected) {
            Text(session.message.flatMap { $0 == ReadingSession.connectionEnded ? nil : $0 }
                  ?? "Use your iPhone to read silent speech.")
            Spacer()
            Button("Connect iPhone", action: viewer.presentSetup)
                .buttonStyle(.borderless)
                .foregroundStyle(.tint)
                .font(DesktopStyle.fieldLabel)
                .fixedSize()
        } else {
            connectionHint
        }
        #endif
    }

    @ViewBuilder private var connectionHint: some View {
        switch viewer.link {
        case .waitingForApp where !viewer.nearby && ConnectPage.hasClip,
             .disconnected where !viewer.nearby && ConnectPage.hasClip:
            Text(viewer.link == .disconnected ? "Connect your iPhone by USB." : "Open LipSync on your iPhone.")
            Spacer()
            Button("Show QR Code", action: viewer.presentSetup)
                .buttonStyle(.borderless)
                .foregroundStyle(.tint)
                .font(DesktopStyle.fieldLabel)
                .fixedSize()
        case .disconnected:
            Text(viewer.nearby ? "Open LipSync on your iPhone." : "Connect your iPhone with a USB cable.")
        case .waitingForApp:
            Text("Open **LipSync** on your iPhone.")
        case .waitingForConnect:
            if session.reconnecting {
                Text("Reconnecting to iPhone")
            } else {
                Text("Tap **Connect to Mac** on your iPhone.")
            }
        case .error(let message):
            Label(message, systemImage: "exclamationmark.triangle")
        case .connected:
            let retry = session.message != nil && session.message != ReadingSession.connectionEnded
            if let message = session.message {
                Text(message)
            } else {
                Text("Images are shared only while reading.")
            }
            Spacer(minLength: 0)
            Button(retry ? "Try Again" : "Pair iPhone") { session.enable() }
                .buttonStyle(.borderless)
                .foregroundStyle(.tint)
                .font(DesktopStyle.fieldLabel)
                .fixedSize()
        }
    }

    @ViewBuilder private var status: some View {
        if session.phase == .ready, !session.canStart {
            Label("Face your iPhone to begin.", systemImage: "viewfinder")
        } else if let message = session.message, viewer.link == .connected {
            Label(message, systemImage: "info.circle")
        } else if session.phase == .ready, let issue = session.insertionIssue,
                  issue != CursorInsertion.permissionHint || !access.allowed {
            Label(issue, systemImage: "text.cursor")
            if issue == CursorInsertion.permissionHint {
                Spacer()
                Button("Settings", action: showSettings)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.tint)
                    .fixedSize()
            }
        } else {
            switch session.phase {
            case .preparing, .connecting, .decoding, .finishing:
                ProgressView().controlSize(.small)
                Text(progressLabel)
                if session.phase == .preparing || session.phase == .connecting {
                    Spacer(minLength: 0)
                    Button("Cancel") { session.disable() }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            case .recording:
                Label("Reading", systemImage: "waveform")
            case .ready:
                ready
            case .off, .pairing: EmptyView()
            }
        }
    }

    private var progressLabel: String {
        switch session.phase {
        case .preparing: "Preparing lip reading"
        case .connecting: "Pairing with iPhone"
        default: "Transcribing"
        }
    }

    private var ready: some View {
        HStack(spacing: 6) {
            if preferences.shortcutEnabled, preferences.shortcutError == nil {
                Text("Hold")
                Button(action: showSettings) {
                    Text(preferences.shortcut.label).modifier(DesktopKeycap())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Change shortcut")
                .accessibilityValue(preferences.shortcut.label)
                .help("Change keyboard shortcut")
                Text("or click the floating pill to read.")
            } else {
                Text("Click the pill or hold the iPhone screen to read.")
            }
        }
    }

    private var draft: some View {
        ScrollView {
            Text(verbatim: session.transcript)
                .font(DesktopStyle.phrase)
                .lineSpacing(2)
                .textSelection(.enabled)
                .accessibilityLabel("Live preview")
                .accessibilityValue(session.transcript)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { draftHeight = $0 }
        }
        .defaultScrollAnchor(.bottom)
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(DesktopStyle.draftTextHeight, max(22, draftHeight)))
        .padding(.trailing, DesktopStyle.actionWidth + DesktopStyle.actionMargin)
        .overlay(alignment: .trailing) {
            if session.phase == .recording {
                Image(systemName: "waveform")
                    .font(.title3)
                    .frame(width: DesktopStyle.iconSize)
                    .foregroundStyle(.tint)
                    .accessibilityLabel("Reading")
            } else {
                ProgressView("Transcribing").labelsHidden().controlSize(.small)
                    .frame(width: DesktopStyle.iconSize)
            }
        }
        .onDisappear { draftHeight = 0 }
    }
}

private struct ConnectionControls: View {
    let viewer: Viewer
    @State private var confirmingForget = false

    private var connected: Bool {
        switch viewer.reading.phase {
        case .ready, .recording, .finishing, .decoding: true
        case .off, .preparing, .connecting, .pairing: false
        }
    }

    @ViewBuilder var body: some View {
        // A saved phone can be forgotten even when it's no longer plugged in.
        if connected || (viewer.reading.phase == .off && viewer.reading.remembersPhone) {
            let title = connected ? "Paired" : "Offline"
            Menu(title) {
                #if LIPSYNC_CLIP_PREVIEW
                if !connected {
                    Button("Show QR Code", action: viewer.presentSetup)
                    Divider()
                }
                #else
                Button("iPhone Setup", action: viewer.presentSetup)
                    .disabled(![.ready, .off].contains(viewer.reading.phase))
                Divider()
                #endif
                if viewer.reading.remembersPhone {
                    Button("Forget iPhone") { confirmingForget = true }
                } else {
                    Button("End Pairing") { viewer.reading.disable() }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .modifier(DesktopActionAppearance())
            .accessibilityLabel("iPhone pairing")
            .accessibilityValue(title)
            .help(connected ? (viewer.nearby ? "iPhone paired over Wi-Fi" : "iPhone paired over USB") : "iPhone disconnected")
            .alert("Forget this iPhone?", isPresented: $confirmingForget) {
                Button("Forget iPhone", role: .destructive) { viewer.forgetPhone() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You’ll need to compare codes to pair again.")
            }
        }
    }
}
