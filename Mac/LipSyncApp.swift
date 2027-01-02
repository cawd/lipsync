import AppKit
import SwiftUI

@main
struct LipSyncApp: App {
    @NSApplicationDelegateAdaptor(DesktopController.self) private var desktop

    var body: some Scene {
        Window("LipSync", id: "viewer") {
            ViewerScreen(desktop: desktop)
        }
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .windowResizability(.contentMinSize)
        .defaultSize(width: 860, height: 480)
        .commands {
            CommandGroup(replacing: .newItem) {
                NewShortcutCommand()
            }
        }
    }
}

private struct ViewerScreen: View {
    let desktop: DesktopController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @AppStorage("LipSync.sidebarVisible") private var sidebarVisible = true
    @State private var section = WorkspaceSection.history
    @State private var newShortcut = false
    @State private var previousNewest: UUID?
    @Namespace private var connectionMotion
    @State private var previewStarted = false
    /// A nearby pairing is under way, so finishing it earns a moment of success.
    @State private var awaitsPairing = false
    @State private var revealsWorkspace = false
    @State private var draftMemory = DraftMemory()

    private var viewer: Viewer { desktop.viewer }
    private var session: ReadingSession { viewer.reading }
    private var inSetup: Bool { viewer.showingSetup || !desktop.access.allowed || !ModelSetup.shared.isReady }

    /// Presentation only. Pairing has already finished underneath.
    private var celebrates: Bool { awaitsPairing && !inSetup && session.phase == .ready }
    private var showsSetup: Bool { inSetup || celebrates }
    private var usesNearbyPage: Bool {
        #if LIPSYNC_CLIP_PREVIEW
        false
        #else
        if !ModelSetup.shared.isReady { return viewer.findsNearby && !ConnectPage.hasClip }
        return celebrates || viewer.usesNearbySetup || (!viewer.showingSetup && viewer.findsNearby && !ConnectPage.hasClip)
        #endif
    }

    // Removing a row, switching sections and loading saved history should not
    // move the reading strip. A completion pushes the old newest row back.
    private var transfer: Animation? {
        let shown = shownHistory
        guard !reduceMotion, section == .history,
              let newest = shown.first, newest.id != previousNewest,
              shown.dropFirst().first?.id == previousNewest else { return nil }
        return PhraseLift.motion
    }

    private var firstUse: FirstUseStage? {
        guard section == .history, !showsSetup, !viewer.phonePaused, !session.historyUnreadable else { return nil }
        let phase: FirstUseStage.Phase = switch session.phase {
        case .ready: .ready
        case .recording: .holding
        case .finishing, .decoding: .finishing
        case .off, .preparing, .connecting, .pairing: .away
        }
        return .current(phase: phase, empty: session.history.isEmpty, celebrating: session.celebration != nil,
                        source: session.phoneStarted ? .phone : session.shortcutStarted ? .mac : .other)
    }

    private var heldPhrase: ReadingSession.HistoryEntry? { firstUse == .success ? session.celebration : nil }
    private var shownHistory: [ReadingSession.HistoryEntry] { heldPhrase == nil ? session.history : [] }

    var body: some View {
        ZStack {
            if showsSetup && usesNearbyPage {
                NearbySetupView(step: nearbyStep, access: desktop.access,
                                updater: desktop.updater, offersPhone: !session.remembersPhone,
                                notice: session.pairingNotice, macName: session.macIdentity.name,
                                shortcut: desktop.preferences.shortcutEnabled && desktop.preferences.shortcutError == nil
                                    ? desktop.preferences.shortcut.label : nil,
                                start: viewer.connect, cancel: { viewer.cancelSetup(dismiss: true) },
                                dismiss: { viewer.cancelSetup(dismiss: true) }, skipPhone: session.skipPhone)
                    .transition(.asymmetric(insertion: .opacity,
                                            removal: revealsWorkspace ? .opacity.animation(.easeOut(duration: 0.18)) : .opacity))
                    .zIndex(1)
            } else if !ModelSetup.shared.isReady {
                ModelSetupView(setup: ModelSetup.shared)
                    .transition(.opacity)
            } else if inSetup {
                ConnectPage(stage: setupStage, nearby: viewer.setupNearby,
                            motion: connectionMotion, previewStarted: previewStarted,
                            start: viewer.connect, cancel: { viewer.cancelSetup(dismiss: viewer.usesNearbySetup) },
                            dismiss: { viewer.cancelSetup(dismiss: true) },
                            confirm: approvePair, confirmed: session.approvedOnMac,
                            access: desktop.access, updater: desktop.updater,
                            findsNearby: findsNearby, notice: session.pairingNotice, skipPhone: session.skipPhone)
                    .transition(.opacity)
            } else {
                workspace
                    .transition(revealsWorkspace && !reduceMotion
                        ? .asymmetric(insertion: AnyTransition.modifier(active: FocusReveal(amount: 1),
                                                                        identity: FocusReveal(amount: 0))
                                        .animation(.easeOut(duration: 0.7).delay(0.14)),
                                      removal: .opacity)
                        : .opacity)
            }
        }
        .animation(reduceMotion ? nil : .timingCurve(0.37, 0, 0.27, 1, duration: showsSetup ? 0.48 : 0.38),
                   value: showsSetup)
        .onChange(of: pairingUnderWay, initial: true) { _, underWay in
            if underWay { awaitsPairing = true }
            else if !celebrates { awaitsPairing = false }
        }
        .onChange(of: session.phase) { _, phase in
            if !inSetup && phase != .ready { awaitsPairing = false }
        }
        .task(id: celebrates) {
            guard celebrates else { return }
            revealsWorkspace = true
            do { try await Task.sleep(for: .seconds(2.2)) } catch { return }
            awaitsPairing = false
        }
        .onChange(of: inSetup) { _, now in if now { revealsWorkspace = false } }
        #if LIPSYNC_CLIP_PREVIEW
        // The window owns the invitation. A fading page must never stop a
        // newly opened helper if Skip is followed immediately by Connect.
        .onChange(of: wantsPreview, initial: true) {
            if wantsPreview { ClipCode.preview.start() } else { ClipCode.preview.stop() }
            previewStarted = wantsPreview
        }
        .onChange(of: ClipCode.preview.destination) {
            if let destination = ClipCode.preview.destination, desktop.access.allowed {
                viewer.connectPreview(destination)
            }
        }
        #endif
        // A search accepts the iPhone's tap, so run it only while this page shows the code.
        .onChange(of: viewer.wantsSearch && desktop.access.allowed && ModelSetup.shared.isReady, initial: true) { _, wanted in
            if wanted { viewer.connect() }
        }
        // Keep the system window buttons on the unified toolbar's centerline.
        // The controls live in content to retain their flat, borderless styles.
        .toolbar {
            ToolbarItem(placement: .principal) { Spacer(minLength: 0).frame(width: 0) }
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: desktop.access.minimumSize.width, minHeight: desktop.access.minimumSize.height)
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        .background { ViewerWindowLevel(desktop: desktop).frame(width: 0, height: 0) }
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
            #if LIPSYNC_CLIP_PREVIEW
            previewStarted = false
            ClipCode.preview.stop()
            #endif
            if viewer.showingSetup { viewer.cancelSetup(dismiss: true) }
            desktop.setSetupVisible(false)
        }
        .onChange(of: inSetup) {
            desktop.setSetupVisible(inSetup)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            desktop.access.refresh()
            #if LIPSYNC_CLIP_PREVIEW
            if wantsPreview && ClipCode.preview.networkDenied { ClipCode.preview.start() }
            if desktop.access.allowed && !inSetup { viewer.reconnectPreview() }
            #endif
        }
        .onChange(of: shownHistory.first?.id, initial: true) { previousNewest = shownHistory.first?.id }
        // Leaving History skips the rest of the celebration.
        .onChange(of: session.celebration != nil && heldPhrase == nil, initial: true) { _, unseen in
            if unseen { session.endCelebration() }
        }
        .onChange(of: session.phase) { _, phase in
            if case .pairing = phase, section == .settings { section = .history }
            if phase == .recording, viewer.showingSetup, !viewer.searching {
                viewer.cancelSetup(dismiss: true)
            }
        }
        .focusedSceneValue(\.newTextShortcut, showsSetup || desktop.preferences.recordingShortcut ? nil : $newShortcut)
        .alert("iPhone pairing", isPresented: Binding(get: { session.pairingIssue != nil },
                                                     set: { if !$0 { session.pairingIssue = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(session.pairingIssue ?? "")
        }
        .onChange(of: newShortcut) { if newShortcut { section = .shortcuts } }
        .onChange(of: desktop.settingsRequest.pending, initial: true) { _, pending in
            guard pending else { return }
            desktop.settingsRequest.pending = false
            section = .settings
            // Setup covers Settings, so there is nothing to scroll to.
            if inSetup { desktop.settingsRequest.updates = false }
        }
    }

    #if LIPSYNC_CLIP_PREVIEW
    private var wantsPreview: Bool {
        viewer.showingSetup && desktop.access.allowed && !viewer.setupNearby &&
            (setupStage == .welcome || setupStage == .searching)
    }
    #endif

    private var pairingUnderWay: Bool {
        guard viewer.usesNearbySetup, viewer.searching else { return false }
        switch session.phase {
        case .pairing, .preparing, .connecting: return true
        default: return false
        }
    }

    private var nearbyStep: NearbySetupView.Step {
        if !ModelSetup.shared.isReady { return .models }
        if celebrates { return .connected }
        if !desktop.access.allowed { return .access }
        if viewer.wantsSearch { return .searching }
        switch setupStage {
        case .typing: return .access
        case .welcome: return findsNearby ? .searching : .another
        case .searching: return .searching
        case .found, .preparing: return .preparing
        case .pairing(let code): return .code(code)
        case .error(let message): return .failed(message)
        }
    }

    /// While another iPhone is connected, setup asks before replacing it.
    private var findsNearby: Bool {
        viewer.usesNearbySetup && (viewer.searching || session.phase == .off)
    }

    private var approvePair: (() -> Void)? {
        guard case let .pairing(code) = session.phase, viewer.nearby, !session.seeksPhone else { return nil }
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
        if findsNearby {
            if case .error(let issue) = viewer.link { return .error(issue) }
            // Looking for an iPhone is the welcome step and can be skipped.
            return .welcome
        }
        switch viewer.link {
        case .error(let issue): return .error(issue)
        case .waitingForConnect, .connected: return .found
        case .waitingForApp, .disconnected:
            return !viewer.setupNearby && ConnectPage.hasClip ? .welcome : .searching
        }
    }

    private var workspace: some View {
        GeometryReader { bounds in
            let width = min(156, max(140, (bounds.size.width * 0.2).rounded()))
            ZStack(alignment: .topLeading) {
                // Keep the navigation shortcuts registered in both layouts.
                WorkspaceSidebar(selected: section, select: { section = $0 })
                    .frame(width: width)
                    .offset(x: sidebarVisible ? 0 : -width)
                    .accessibilityHidden(!sidebarVisible)
                    .allowsHitTesting(sidebarVisible)
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background {
                        let radius: CGFloat = sidebarVisible ? 14 : 0
                        UnevenRoundedRectangle(topLeadingRadius: radius, bottomLeadingRadius: radius)
                            .fill(scheme == .dark ? Color(white: 0.145) : .white)
                            .shadow(color: .black.opacity(scheme == .dark ? 0.4 : 0.14), radius: 0.6, x: -0.5)
                    }
                    .modifier(SidebarInset(width: sidebarVisible ? width : 0))

                // Keep the toggle next to the window controls as the content moves.
                SidebarToggle(expanded: sidebarVisible) { sidebarVisible.toggle() }
                    .frame(height: ConnectPage.headerHeight)
                    .padding(.leading, 92)
            }
            .background(scheme == .dark ? Color(white: 0.105) : Color(white: 0.96))
            .clipped()
            .animation(reduceMotion ? nil : .timingCurve(0.32, 0, 0.21, 1, duration: 0.32),
                       value: sidebarVisible)
        }
    }

    private var detail: some View {
        VStack(spacing: 0) {
            Color.clear
                .frame(height: ConnectPage.headerHeight)
                .overlay(alignment: .trailing) {
                    HStack(spacing: 0) {
                        UpdateButton(updater: desktop.updater)
                        ConnectionControls(viewer: viewer)
                    }
                    .padding(.leading, 130)
                    .padding(.trailing, DesktopStyle.inset)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: desktop.updater.showsButton)
                }
            if section == .settings {
                PreferencesView(preferences: desktop.preferences, access: desktop.access, viewer: viewer,
                                updater: desktop.updater, request: desktop.settingsRequest)
            } else {
                GeometryReader { bounds in
                    let room = max(0, bounds.size.height - DesktopStyle.plateHeight
                                   - DesktopStyle.plateSpacing - DesktopStyle.inset)
                    let limit = StatusBoxLayout.limit(available: bounds.size.height)
                    VStack(spacing: DesktopStyle.plateSpacing) {
                        ReadingPanel(viewer: viewer, access: desktop.access, preferences: desktop.preferences,
                                     motion: connectionMotion,
                                     draftLimit: firstUse == nil ? limit : FirstUseMetrics.draftLimit(limit, room: room),
                                     memory: draftMemory, firstUse: firstUse, held: heldPhrase?.text,
                                     showSettings: { section = .settings })
                            .padding(.horizontal, DesktopStyle.inset)

                        Group {
                            if section == .history {
                                HistoryView(session: session, firstUse: firstUse,
                                            shortcut: desktop.preferences.shortcutEnabled && desktop.preferences.shortcutError == nil
                                                ? desktop.preferences.shortcut : nil,
                                            room: room)
                            } else if section == .learning {
                                LearningView(preferences: desktop.preferences, session: session)
                            } else {
                                ShortcutsView(preferences: desktop.preferences, newShortcut: $newShortcut)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
                        .environment(\.draftMemory, draftMemory)
                        // Content that can't shrink stays below a growing draft.
                        // Otherwise the mask leaves room above for an arriving phrase.
                        .mask {
                            Rectangle()
                                .padding(.horizontal, -DesktopStyle.inset)
                                .padding(.bottom, -DesktopStyle.inset)
                                .padding(.top, [.recording, .finishing, .decoding].contains(session.phase) || heldPhrase != nil
                                         ? -DesktopStyle.plateSpacing : -bounds.size.height)
                                .transaction { $0.animation = nil }
                        }
                        .padding(.horizontal, 2 * DesktopStyle.inset)
                        .padding(.bottom, DesktopStyle.inset)
                    }
                    .animation(transfer, value: shownHistory.first?.id)
                }
            }
        }
    }
}

// Lay out the text and its scroll mask at the same width on every frame.
private struct SidebarInset: ViewModifier, Animatable {
    nonisolated var width: CGFloat

    nonisolated var animatableData: CGFloat {
        get { width }
        set { width = newValue }
    }

    func body(content: Content) -> some View {
        content.padding(.leading, width)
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
            Text("\(code.prefix(code.count / 2)) \(code.suffix(code.count / 2))")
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

// Extend only the shaft so the tail and the label stay still.
private struct ConnectArrow: Shape {
    var extensionLength: CGFloat
    var animatableData: CGFloat {
        get { extensionLength }
        set { extensionLength = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let tip = CGPoint(x: rect.minX + 5 - extensionLength, y: rect.midY)
        return Path { path in
            path.move(to: CGPoint(x: rect.maxX - 1, y: tip.y))
            path.addLine(to: tip)
            path.move(to: CGPoint(x: tip.x + 4, y: tip.y - 4))
            path.addLine(to: tip)
            path.addLine(to: CGPoint(x: tip.x + 4, y: tip.y + 4))
        }
    }
}

private struct ReadingPanel: View {
    let viewer: Viewer
    let access: TypingAccess
    let preferences: LipPreferences
    let motion: Namespace.ID
    let draftLimit: CGFloat
    let memory: DraftMemory
    var firstUse: FirstUseStage? = nil
    /// A finished first phrase that stays in the box a moment longer.
    var held: String? = nil
    let showSettings: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveringConnect = false
    @State private var arrowReach: CGFloat = 0
    @State private var confirmingForget = false
    private var session: ReadingSession { viewer.reading }
    private var active: Bool {
        held != nil || [.recording, .finishing, .decoding].contains(session.phase)
    }
    /// Mirrors the conditions under which the panel says "Face your iPhone".
    private var seeking: Bool {
        !viewer.phonePaused && session.phase == .ready && session.review == nil
            && !session.canStart && !session.stoppedEarly
    }
    // Let the highlight leave with its phrase before the next
    // prompt fades in. No delay on first launch, cancellations or errors.
    private var promptTransition: AnyTransition {
        guard !reduceMotion, session.phase == .ready, !session.transcript.isEmpty else { return .identity }
        return .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.11).delay(0.27)),
                           removal: .identity)
    }

    /// A collapsing draft has no traveling outline, so the plate shrinks back itself.
    private var plateTransition: AnyTransition {
        guard !reduceMotion, session.phase == .ready, StatusBoxLayout.collapses(session.transcript) else {
            return promptTransition
        }
        return .asymmetric(insertion: .modifier(active: PlateShrink(extra: memory.height - DesktopStyle.plateHeight),
                                                identity: PlateShrink(extra: 0)),
                           removal: .identity)
    }

    var body: some View {
        HStack(spacing: 14) {
            if case let .pairing(code) = session.phase {
                PairingPrompt(session: session, code: code)
            } else if firstUse != nil {
                ZStack(alignment: .leading) {
                    if active {
                        draft.transition(FirstUseHint.swap)
                    } else {
                        StatusBoxRow(art: statusArt) { status }
                            .transition(FirstUseHint.swap)
                    }
                }
                // The first phrase leaves at once, carried into History.
                .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.25)), removal: .identity))
            } else if active {
                draft.transition(.identity)
            } else if viewer.phonePaused, viewer.idleConnection != nil {
                connection
            } else if viewer.phonePaused {
                connectButton
            } else if session.phase == .off, let refusal = session.updateRequired {
                Label(refusal.message, systemImage: "arrow.down.circle")
                Spacer(minLength: 0)
                if let link = refusal.appStore {
                    Link("App Store", destination: link).fixedSize()
                }
                Button("Try Again") { viewer.presentSetup() }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.tint)
                    .fixedSize()
            } else if session.phase == .off {
                connection
            } else {
                // Only the handoff from a completed draft should delay the
                // prompt. Keep its container mounted when tracking changes.
                StatusBoxRow(art: statusArt) { status }
                    .transition(promptTransition)
            }
        }
        .frame(maxWidth: .infinity, minHeight: DesktopStyle.plateHeight - 2 * DesktopStyle.rowPadding,
               alignment: .leading)
        .padding(.horizontal, DesktopStyle.inset)
        .padding(.vertical, DesktopStyle.rowPadding)
        .background {
            if firstUse != nil {
                ReadingPlate(shape: DesktopStyle.surface, active: active, seeking: seeking)
                    .animation(.easeInOut(duration: 0.25), value: active)
                    .animation(.easeInOut(duration: 0.3), value: seeking)
                    .matchedGeometryEffect(id: ConnectPage.Element.plate, in: motion)
                    .transition(.identity)
                Color.clear
                    .matchedGeometryEffect(id: ConnectPage.Element.symbol, in: motion)
                    .frame(width: DesktopStyle.plateHeight, height: DesktopStyle.plateHeight)
                    .allowsHitTesting(false)
            } else if active {
                ReadingPlate(shape: DesktopStyle.surface, active: true).transition(.identity)
            } else {
                ReadingPlate(shape: DesktopStyle.surface, active: false, seeking: seeking)
                    // A color change only, so it eases with Reduce Motion too.
                    .animation(.easeInOut(duration: 0.3), value: seeking)
                    .matchedGeometryEffect(id: ConnectPage.Element.plate, in: motion)
                    .transition(plateTransition)
                Color.clear
                    .matchedGeometryEffect(id: ConnectPage.Element.symbol, in: motion)
                    .frame(width: DesktopStyle.plateHeight, height: DesktopStyle.plateHeight)
                    .allowsHitTesting(false)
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
        } else {
            connectButton
        }
        #else
        if let idle = viewer.idleConnection {
            IdleConnectionCard(state: idle, viewer: viewer, confirmingForget: $confirmingForget)
                .forgetConfirmation(viewer, presented: $confirmingForget)
        } else if (!session.remembersPhone && viewer.link == .disconnected) ||
            (viewer.nearby && !session.reconnecting && viewer.link == .connected) {
            connectButton
            if let message = session.message, message != ReadingSession.connectionEnded {
                Text(message).foregroundStyle(.secondary)
            }
        } else {
            connectionHint
        }
        #endif
    }

    private var connectButton: some View {
        Button {
            if viewer.phonePaused { viewer.reconnectPhone() }
            else if !session.reconnecting { viewer.presentSetup() }
        } label: {
            HStack(spacing: 7) {
                ConnectionTitle(motion: motion, expanded: false)
                ConnectArrow(extensionLength: arrowReach)
                    .stroke(style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                    .frame(width: 19, height: 12)
                    .opacity(hoveringConnect ? 1 : 0.73)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: hoveringConnect)
                    .matchedGeometryEffect(id: ConnectPage.Element.arrow, in: motion, properties: .position)
                    .accessibilityHidden(true)
                    .task(id: hoveringConnect || reduceMotion) {
                        if reduceMotion { arrowReach = 0; return }
                        if hoveringConnect {
                            withAnimation(.smooth(duration: 0.2)) { arrowReach = 4 }
                            return
                        }
                        withAnimation(.easeOut(duration: 0.28)) { arrowReach = 0 }
                        do {
                            try await Task.sleep(for: .milliseconds(480))
                            while !Task.isCancelled {
                                withAnimation(.easeInOut(duration: 0.42)) { arrowReach = 4 }
                                try await Task.sleep(for: .milliseconds(420))
                                withAnimation(.easeInOut(duration: 0.55)) { arrowReach = 0 }
                                try await Task.sleep(for: .seconds(2))
                            }
                        } catch { return }
                    }
            }
            .frame(maxWidth: .infinity, minHeight: DesktopStyle.iconSize, alignment: .leading)
            .padding(DesktopStyle.rowPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(DesktopActionAppearance(idleColor: .primary.opacity(0.82)))
        .onHover { hoveringConnect = $0 }
        .padding(-DesktopStyle.rowPadding)
        .accessibilityLabel("Connect your iPhone")
        .contextMenu {
            if session.remembersPhone {
                if viewer.phonePaused {
                    Button("Pair Another iPhone", action: viewer.presentSetup)
                }
                Button("Forget iPhone") { confirmingForget = true }
            }
        }
        .forgetConfirmation(viewer, presented: $confirmingForget)
    }

    @ViewBuilder private var connectionHint: some View {
        switch viewer.link {
        case .waitingForApp where !viewer.nearby && ConnectPage.hasClip,
             .disconnected where !viewer.nearby && ConnectPage.hasClip:
            connectButton
        case .disconnected:
            Text("Open LipSync on your iPhone.")
        case .waitingForApp:
            Text("Open **\(PairingChannel.current.appName)** on your iPhone.")
        case .waitingForConnect:
            if session.reconnecting {
                Text("Reconnecting to iPhone")
            } else if viewer.findsNearby && viewer.nearby {
                Text("Open **\(PairingChannel.current.appName)** on your iPhone.")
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

    private func statusArt(_ narrow: Bool) -> StatusBoxArt {
        let connected = session.phase == .ready && !seeking
        if firstUse != nil { return StatusBoxArt(narrow: narrow, muted: seeking, wave: true) }
        return StatusBoxArt(narrow: narrow, muted: seeking, badge: connected ? "checkmark" : nil, connected: connected)
    }

    /// The first-use wording of `status`. Nil leaves the usual one.
    private var firstPrompt: FirstUsePrompt? {
        guard firstUse != nil, session.phase == .ready, session.review == nil else { return nil }
        if seeking { return .seeking }
        if let message = session.message, !message.isEmpty, viewer.link == .connected {
            return FirstUsePrompt(message: message)
        }
        return invites ? .invitation : nil
    }

    @ViewBuilder private var status: some View {
        if let firstPrompt {
            FirstUseHint(prompt: firstPrompt)
        } else if session.phase == .ready, session.review != nil {
            Label("Check the last phrase beside the pill.", systemImage: "questionmark.bubble")
        } else if seeking {
            Label("Face your iPhone", systemImage: "viewfinder")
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
            case .preparing, .connecting:
                ProgressView().controlSize(.small)
                Text(session.phase == .preparing ? "Preparing lip reading" : "Pairing with iPhone")
                Spacer(minLength: 0)
                Button("Cancel") { session.disable() }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            case .ready:
                ready
            case .off, .pairing, .recording, .finishing, .decoding: EmptyView()
            }
        }
    }

    /// Whether `status` reaches its plain ready prompt.
    private var invites: Bool {
        guard session.phase == .ready, session.review == nil, !seeking,
              session.message == nil || viewer.link != .connected else { return false }
        guard let issue = session.insertionIssue else { return true }
        return issue == CursorInsertion.permissionHint && access.allowed
    }

    private var ready: some View {
        ShortcutHint(shortcut: preferences.shortcutEnabled && preferences.shortcutError == nil ? preferences.shortcut : nil,
                     change: showSettings)
    }

    private var draft: some View {
        let text = held ?? session.transcript
        let swap: AnyTransition = firstUse == nil ? .identity : .opacity.animation(.easeInOut(duration: 0.2))
        return DraftText(transcript: text, limit: draftLimit, memory: memory)
        .overlay(alignment: .topLeading) {
            if firstUse != nil && text.isEmpty && session.message == nil {
                Text(session.phase == .recording ? "Speak silently…" : "One moment…")
                    .font(DesktopStyle.phrase)
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.2), value: session.phase == .recording)
                    .allowsHitTesting(false)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(.easeOut(duration: 0.1))))
            }
        }
        .padding(.trailing, DesktopStyle.actionWidth + DesktopStyle.actionMargin)
        .overlay(alignment: .topTrailing) {
            ZStack {
                if session.phase == .recording {
                    ReadingWaveform(viewer: viewer).transition(swap)
                } else if held == nil {
                    ProgressView("Transcribing").labelsHidden().controlSize(.small)
                        .frame(width: DesktopStyle.iconSize)
                        .transition(swap)
                }
            }
            // Level with the first line, where a saved phrase shows its time.
            .frame(height: 16)
        }
    }
}

/// Keep tracking updates local to the icon while the draft stays selectable.
private struct ReadingWaveform: View {
    let viewer: Viewer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion = LipMotion()

    var body: some View {
        let response = reduceMotion ? LipMotion.Response() : viewer.compactMotion ?? motion.response
        let level = response.activity
        let opening = Double(response.opening)
        let heights: [Double] = [
            4 + 3 * level, 8 + 5 * level, 12 + 5 * opening,
            7 + 3 * opening + 4 * level, 4 + 2 * level
        ]
        HStack(spacing: 2) {
            ForEach(heights.indices, id: \.self) { index in
                Capsule().frame(width: 2, height: heights[index])
            }
        }
        .foregroundStyle(.tint)
        .animation(reduceMotion ? nil : .smooth(duration: 0.12), value: response)
        .phaseAnimator([false, true], trigger: reduceMotion ? "" : viewer.reading.transcript) { bars, pulse in
            bars.scaleEffect(x: 1, y: pulse ? 1.13 : 1)
        } animation: { pulse in
            .easeOut(duration: pulse ? 0.09 : 0.18)
        }
        .frame(width: DesktopStyle.iconSize, height: DesktopStyle.iconSize)
        .onChange(of: reduceMotion || viewer.compactMotion != nil ? nil : viewer.frame.timestamp, initial: true) {
            if !reduceMotion, viewer.compactMotion == nil { motion.update(viewer.frame) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Reading")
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

    var body: some View {
        if connected {
            DisconnectButton(action: viewer.disconnectPhone)
                .accessibilityValue(viewer.nearby ? "Connected over Wi-Fi" : "Connected")
                .contextMenu {
                    #if !LIPSYNC_CLIP_PREVIEW
                    Button("iPhone Setup", action: viewer.presentSetup)
                        .disabled(viewer.reading.phase != .ready)
                    Divider()
                    #endif
                    if viewer.reading.remembersPhone {
                        Button("Forget iPhone") { confirmingForget = true }
                    } else {
                        Button("End Pairing", action: viewer.disconnectPhone)
                    }
                }
                .forgetConfirmation(viewer, presented: $confirmingForget)
        }
    }
}

private extension View {
    func forgetConfirmation(_ viewer: Viewer, presented: Binding<Bool>) -> some View {
        alert("Forget this iPhone?", isPresented: presented) {
            Button("Forget iPhone", role: .destructive) { viewer.forgetPhone() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You’ll need to pair again.")
        }
    }
}
