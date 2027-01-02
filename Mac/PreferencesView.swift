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
    @FocusState private var shortcutFocused: Bool

    private var canClearHistory: Bool {
        !viewer.reading.history.isEmpty || viewer.reading.historyError != nil
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                controls
                    .padding(.horizontal, DesktopStyle.inset)
                    .padding(.top, DesktopStyle.rowPadding)
                    .padding(.bottom, DesktopStyle.inset)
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
        VStack(alignment: .leading, spacing: SettingsMetrics.groupSpacing) {
            SettingsGroup(title: "Reading") {
                keyboard
                SettingsDivider()
                typing
                SettingsDivider()
                preview
            }
            SettingsGroup(title: "History") { history }
            UpdateSettings(updater: updater).id("updates")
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
        let hint = keyboardHint
        return SettingsRow {
            SettingsSwitchLabel(title: "Hold to read", isOn: $preferences.shortcutEnabled)
            if let hint { SettingsNote(text: hint.text, warning: hint.warning) }
        } controls: {
            if preferences.shortcutEnabled {
                if preferences.shortcut != .defaultValue && !preferences.recordingShortcut {
                    Button("Restore Default", systemImage: "arrow.counterclockwise") {
                        save(.defaultValue)
                    }
                    .labelStyle(DesktopActionIcon())
                    .buttonStyle(.borderless)
                    .padding(.horizontal, -6)
                    .help("Restore \(HoldShortcut.defaultValue.label)")
                    .accessibilityLabel("Restore default shortcut, \(HoldShortcut.defaultValue.label)")
                }
                shortcutButton.fixedSize()
            }
            Toggle("Hold to read", isOn: $preferences.shortcutEnabled)
                .labelsHidden()
                .help(shortcutPurpose)
                .accessibilityHint(hint?.text ?? shortcutPurpose)
                .onChange(of: preferences.shortcutEnabled) { stopRecording() }
        }
    }

    private var shortcutPurpose: String {
        preferences.shortcutEnabled ? "Hold the shortcut to read in any app. Release to finish."
            : "Off. Hold the iPhone screen to read."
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
                                                  highlightColor: recording ? .accentColor : nil,
                                                  idleColor: Color(nsColor: .labelColor)))
                .overlay {
                    if recording {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1)
                    }
                }
        }
        .focused($shortcutFocused)
        .buttonStyle(.plain)
        .accessibilityLabel(recording ? "Cancel recording shortcut" : "Change keyboard shortcut")
        .accessibilityValue(label)
        .accessibilityHint(keyboardHint?.text ?? "")
        .help(recording ? "Cancel recording" : "Change keyboard shortcut")
    }

    /// Only recording and problems need explaining.
    private var keyboardHint: (text: String, warning: Bool)? {
        guard preferences.shortcutEnabled else { return nil }
        if preferences.recordingShortcut {
            return invalidShortcut ? ("Try one modifier alone, or another key with ⌃, ⌥ or ⌘. Esc cancels.", true)
                : ("Press and release one modifier, or hold ⌃, ⌥ or ⌘ with a key. Esc cancels.", false)
        }
        return preferences.shortcutError.map { ($0, true) }
    }

    @ViewBuilder private var typing: some View {
        if access.allowed {
            Button(action: openTypingSettings) {
                SettingsRow {
                    Text("Type at cursor")
                    if let error = access.settingsError { SettingsNote(text: error, warning: true) }
                } controls: {
                    Text("Allowed").foregroundStyle(.secondary)
                    SettingsChevron()
                }
            }
            .buttonStyle(SettingsRowButton())
            .help("Open \(TypingAccess.pane) in System Settings")
            .accessibilityLabel("Type at cursor")
            .accessibilityValue(access.settingsError.map { "Allowed. \($0)" } ?? "Allowed")
            .accessibilityHint("Opens \(TypingAccess.pane) in System Settings.")
        } else {
            SettingsRow {
                Text("Type at cursor")
                SettingsNote(text: access.settingsError ?? "Needs access in \(TypingAccess.pane).",
                             warning: access.settingsError != nil)
            } controls: {
                HStack(spacing: 2) {
                    Button("Allow…", action: openTypingSettings)
                        .buttonStyle(SettingsButton())
                        .help("Open \(TypingAccess.pane) in System Settings")
                        .accessibilityLabel("Allow typing at cursor")
                        .accessibilityHint("Opens \(TypingAccess.pane) in System Settings.")
                    Menu {
                        Button("Open System Settings", action: openTypingSettings)
                        Button("Show in Finder", action: revealApp)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(SettingsButton(padding: 7))
                    .help("More options")
                    .accessibilityLabel("More typing access options")
                }
                .fixedSize()
            }
            .contentShape(Rectangle())
            .contextMenu {
                Button("Open System Settings", action: openTypingSettings)
                Button("Show in Finder", action: revealApp)
            }
        }
    }

    private func openTypingSettings() {
        stopRecording()
        access.openSettings()
    }

    private func revealApp() {
        stopRecording()
        access.revealApp()
    }

    private var history: some View {
        SettingsRow {
            Text("Saved phrases")
        } controls: {
            Button("Clear…", role: .destructive) {
                stopRecording()
                confirmingClear = true
            }
            .buttonStyle(SettingsButton(kind: .destructive))
            .fixedSize()
            .disabled(!canClearHistory)
            .accessibilityLabel("Clear history")
        }
    }

    private var preview: some View {
        VStack(spacing: 0) {
            Button {
                showingFace.toggle()
            } label: {
                SettingsRow {
                    Text("Face preview")
                } controls: {
                    SettingsChevron(expanded: showingFace)
                }
            }
            .buttonStyle(SettingsRowButton())
            .accessibilityLabel("Face preview")
            .accessibilityValue(showingFace ? "Expanded" : "Collapsed")
            .accessibilityHint("Shows a live face mesh here until you close Settings.")
            // A closed disclosure shouldn't observe the camera stream.
            if showingFace {
                previewContent
                    .padding([.horizontal, .bottom], DesktopStyle.inset)
            }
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
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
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
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: "Shortcut saved, \(shortcut.label)", .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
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
