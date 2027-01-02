import AppKit
import SwiftUI

@MainActor
struct PreferencesView: View {
    let preferences: LipPreferences
    let access: TypingAccess
    let viewer: Viewer
    let updater: AppUpdater
    var request: SettingsRequest? = nil

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingFace = false
    @State private var confirmingClear = false
    @State private var monitor: Any?
    @State private var heldKeys = ""
    @State private var lone = LoneModifier()
    @State private var invalidShortcut = false
    @State private var savedShortcut = false
    @FocusState private var shortcutFocused: Bool

    private var canClearHistory: Bool {
        !viewer.reading.history.isEmpty || viewer.reading.historyError != nil
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                controls
                    .padding(.horizontal, 2 * DesktopStyle.inset)
                    .padding(.top, DesktopStyle.rowPadding)
                    .padding(.bottom, 2 * DesktopStyle.inset)
            }
            .scrollBounceBehavior(.basedOnSize)
            .task(id: request?.updates == true) {
                guard let request, request.updates else { return }
                // Wait for the first layout.
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                scroll.scrollTo("updates", anchor: .bottom)
                request.updates = false
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 16) {
                keyboard
                DesktopStyle.separator
                typing
                DesktopStyle.separator
                HStack {
                    Text("History").font(DesktopStyle.fieldLabel)
                    Spacer()
                    Button("Clear History", role: .destructive) {
                        stopRecording()
                        confirmingClear = true
                    }
                    .buttonStyle(.plain)
                    .modifier(DesktopActionAppearance(highlightColor: DesktopStyle.destructive,
                                                      idleColor: DesktopStyle.destructive.opacity(0.82)))
                    .disabled(!canClearHistory)
                }
                .frame(minHeight: DesktopStyle.iconSize)
                DesktopStyle.separator
                preview
                DesktopStyle.separator
                UpdateSettings(updater: updater).id("updates")
            }
        }
        .toggleStyle(PreferenceSwitch())
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { access.refresh() }
        .alert("Clear history?", isPresented: $confirmingClear) {
            Button("Clear History", role: .destructive) { viewer.reading.clearHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently removes all saved phrases from this Mac.")
        }
        .onDisappear {
            stopRecording()
            viewer.previewRequested = false
            showingFace = false
        }
        .onChange(of: shortcutFocused) { _, focused in
            if !focused { stopRecording() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            stopRecording()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            access.refresh()
        }
    }

    private var keyboard: some View {
        @Bindable var preferences = preferences
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: DesktopStyle.actionSpacing) {
                ViewThatFits(in: .horizontal) {
                    Text("Keyboard shortcut")
                    Text("Shortcut")
                }
                .font(DesktopStyle.fieldLabel)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { preferences.shortcutEnabled.toggle() }
                .accessibilityHidden(true)
                if preferences.shortcutEnabled {
                    if preferences.shortcut != .defaultValue && !preferences.recordingShortcut {
                        Button("Restore Default", systemImage: "arrow.counterclockwise") {
                            preferences.shortcut = .defaultValue
                            savedShortcut = true
                        }
                        .labelStyle(DesktopActionIcon())
                        .buttonStyle(.borderless)
                        .help("Restore \(HoldShortcut.defaultValue.label)")
                        .accessibilityLabel("Restore default shortcut, \(HoldShortcut.defaultValue.label)")
                    }
                    shortcutButton.fixedSize()
                }
                Toggle("Keyboard shortcut", isOn: $preferences.shortcutEnabled)
                    .labelsHidden()
                    .onChange(of: preferences.shortcutEnabled) {
                        stopRecording()
                        savedShortcut = false
                    }
            }
            keyboardHint
                .font(.callout)
                .foregroundStyle(.secondary)
                .task(id: savedShortcut) {
                    guard savedShortcut else { return }
                    do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                    savedShortcut = false
                }
        }
    }

    private var shortcutButton: some View {
        let recording = preferences.recordingShortcut
        let label = recording ? (heldKeys.isEmpty ? "Press keys" : heldKeys) : preferences.shortcut.label
        return Button {
            if recording { stopRecording() }
            else { recordShortcut() }
        } label: {
            Text(label)
                .modifier(DesktopKeycap())
                .modifier(DesktopActionAppearance(highlighted: recording || shortcutFocused,
                                                  highlightColor: recording ? .accentColor : nil))
        }
        .focused($shortcutFocused)
        .buttonStyle(.plain)
        .accessibilityLabel(recording ? "Cancel recording shortcut" : "Change keyboard shortcut")
        .accessibilityValue(label)
        .help(recording ? "Cancel recording" : "Change keyboard shortcut")
    }

    @ViewBuilder private var keyboardHint: some View {
        if !preferences.shortcutEnabled {
            Text("Hold the iPhone screen to read.")
        } else if preferences.recordingShortcut {
            Text(invalidShortcut ? "Try one modifier alone, or another key with ⌃, ⌥ or ⌘. Esc cancels."
                 : "Press and release one modifier, or hold ⌃, ⌥ or ⌘ with a key. Esc cancels.")
        } else if let error = preferences.shortcutError {
            Label(error, systemImage: "exclamationmark.triangle")
        } else if savedShortcut {
            Label("Shortcut saved", systemImage: "checkmark")
        } else {
            Text("Hold to read in any app. Release to finish.")
        }
    }

    private var typing: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: DesktopStyle.actionSpacing) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DesktopStyle.actionSpacing) { typingStatus }
                    VStack(alignment: .leading, spacing: 6) { typingStatus }
                }
                Spacer(minLength: 0)
                Group {
                    if access.allowed {
                        Button("System Settings", action: openTypingSettings)
                    } else {
                        Menu("System Settings") {
                            Button("Show LipSync in Finder") {
                                stopRecording()
                                access.revealApp()
                            }
                        } primaryAction: {
                            openTypingSettings()
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }
                }
                .buttonStyle(.plain)
                .fixedSize()
                .modifier(DesktopActionAppearance())
                .help("Open " + TypingAccess.pane)
            }
            .frame(minHeight: DesktopStyle.iconSize)
            if let error = access.settingsError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary)
            } else if !access.allowed {
                Text("Allow LipSync in \(TypingAccess.pane).")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var typingStatus: some View {
        Text("Type at cursor").font(DesktopStyle.fieldLabel)
        if access.allowed {
            Label("Allowed", systemImage: "checkmark")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func openTypingSettings() {
        stopRecording()
        access.openSettings()
    }

    private var preview: some View {
        VStack(spacing: 8) {
            Button {
                showingFace.toggle()
            } label: {
                HStack {
                    Text("Face preview").font(DesktopStyle.fieldLabel)
                    Spacer()
                    Label("Face preview", systemImage: "chevron.right")
                        .labelStyle(DesktopActionIcon())
                        .rotationEffect(.degrees(showingFace ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Face preview")
            .accessibilityValue(showingFace ? "Expanded" : "Collapsed")
            .accessibilityHint("Shows a live face mesh here until you close Settings.")
            // A closed disclosure shouldn't observe the camera stream.
            if showingFace { previewContent }
        }
        .onChange(of: showingFace) {
            stopRecording()
            viewer.previewRequested = showingFace
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: showingFace)
    }

    private var previewContent: some View {
        Group {
            if viewer.link == .connected && viewer.tracked {
                LiveMesh(viewer: viewer)
                    .accessibilityLabel("Live face mesh")
            } else {
                Text(connectionHint)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.primary.opacity(0.8))
                    .padding()
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 134)
        // Metal clears to transparent, so a theme change also repaints a still frame.
        .background(scheme == .dark ? Color(white: 0.10) : .white)
        .clipShape(DesktopStyle.surface)
    }

    private var connectionHint: String {
        switch viewer.link {
        case .disconnected: "Connect your iPhone to use the preview."
        case .waitingForApp: "Open LipSync on your iPhone."
        case .waitingForConnect: viewer.findsNearby && viewer.nearby ? "Open LipSync on your iPhone." : "Tap Connect to Mac on your iPhone."
        case .connected: "Face your iPhone"
        case .error(let message): message
        }
    }

    private func recordShortcut() {
        guard monitor == nil else { return }
        shortcutFocused = true
        savedShortcut = false
        preferences.recordingShortcut = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            guard preferences.shortcutEnabled else { stopRecording(); return event }
            if event.type == .flagsChanged {
                guard ModifierKey(code: event.keyCode) != nil else {
                    lone.spoil()
                    return event
                }
                // Save a lone modifier on release, so it can still begin a combination.
                let (step, key) = lone.update(ModifierKey.held(in: event), busy: event.modifierFlags.contains(.function))
                if step == .ended, let key {
                    save(HoldShortcut(alone: key))
                } else {
                    heldKeys = lone.isClean ? key?.label ?? "" : HoldShortcut.modifierLabel(event.modifierFlags)
                }
                return event
            }
            lone.spoil()
            if event.isARepeat { return nil }
            if event.keyCode == 53 {
                stopRecording()
            } else if let shortcut = HoldShortcut(event: event) {
                save(shortcut)
            } else if event.keyCode == 48 {
                stopRecording()
                return event
            } else {
                invalidShortcut = true
            }
            return nil
        }
        if monitor == nil { stopRecording() }
    }

    private func save(_ shortcut: HoldShortcut) {
        preferences.shortcut = shortcut
        stopRecording()
        savedShortcut = true
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        lone = LoneModifier()
        heldKeys = ""
        invalidShortcut = false
        preferences.recordingShortcut = false
    }
}
