import AppKit
import SwiftUI

@MainActor
struct PreferencesView: View {
    let preferences: LipPreferences
    let access: TypingAccess
    let viewer: Viewer

    let dismiss: () -> Void
    @State private var contentHeight: CGFloat?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingFace = false
    @State private var confirmingClear = false
    @State private var monitor: Any?
    @State private var heldKeys = ""
    @State private var invalidShortcut = false
    @State private var savedShortcut = false
    @FocusState private var shortcutFocused: Bool

    private static let version: String = {
        let info = Bundle.main.infoDictionary
        guard let version = info?["CFBundleShortVersionString"] as? String else { return "LipSync" }
        let build = info?["CFBundleVersion"] as? String
        return "LipSync \(version)" + (build.map { " (\($0))" } ?? "")
    }()

    private var canClearHistory: Bool {
        !viewer.reading.history.isEmpty || viewer.reading.historyError != nil
    }

    var body: some View {
        ScrollView {
            controls
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: DesktopStyle.sheetWidth)
        .frame(maxHeight: contentHeight)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(DesktopStyle.surface)
        .overlay { DesktopStyle.surface.strokeBorder(.primary.opacity(0.12), lineWidth: DesktopStyle.borderWidth) }
        .shadow(color: .black.opacity(0.13), radius: 12, y: 4)
        .contentShape(DesktopStyle.surface)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if !confirmingClear { dismiss() }
        }
        .background {
            Button("Close Settings", action: dismiss)
                .keyboardShortcut(.cancelAction)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 15) {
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
                DesktopStyle.separator
                preview
            }
            Text(Self.version)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .toggleStyle(PreferenceSwitch())
        .padding(DesktopStyle.sheetInset)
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
                Text("Keyboard shortcut")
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
                    shortcutButton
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
            Text("Click the pill or hold the iPhone screen to read.")
        } else if preferences.recordingShortcut {
            Text(invalidShortcut ? "Try another key with ⌃, ⌥ or ⌘. Esc cancels." : "Press ⌃, ⌥ or ⌘ with a key. Esc cancels.")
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
                Text("Type at cursor").font(DesktopStyle.fieldLabel)
                if access.allowed {
                    Label("Allowed", systemImage: "checkmark")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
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
                .modifier(DesktopActionAppearance())
                .help("Open " + TypingAccess.pane)
            }
            if let error = access.settingsError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary)
            } else if !access.allowed {
                Text("Allow LipSync in \(TypingAccess.pane).")
                    .font(.callout).foregroundStyle(.secondary)
            }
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
        case .waitingForConnect: "Tap Connect to Mac on your iPhone."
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
                heldKeys = HoldShortcut.modifierLabel(event.modifierFlags)
                return event
            }
            if event.isARepeat { return nil }
            if event.keyCode == 53 {
                stopRecording()
            } else if let shortcut = HoldShortcut(event: event) {
                preferences.shortcut = shortcut
                stopRecording()
                savedShortcut = true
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

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        heldKeys = ""
        invalidShortcut = false
        preferences.recordingShortcut = false
    }
}

private struct PreferenceSwitch: ToggleStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let off = Color(white: scheme == .dark ? 0.32 : 0.91)
        Button { configuration.isOn.toggle() } label: {
            Capsule()
                .fill(configuration.isOn ? Color.blue : off)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle().fill(.white).frame(width: 16, height: 16).padding(2)
                }
                .overlay {
                    if contrast == .increased {
                        Capsule().strokeBorder(.primary.opacity(0.65), lineWidth: 1)
                    }
                }
                .frame(width: 32, height: 20)
                .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: configuration.isOn)
                .frame(height: DesktopStyle.iconSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(configuration).toggleStyle(.switch) }
    }
}
