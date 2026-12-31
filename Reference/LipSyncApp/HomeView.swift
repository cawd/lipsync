import SwiftUI
import LipSyncShared

struct HomeView: View {
    @ObservedObject var session: SessionCoordinator
    @AppStorage("calibrationCount") private var progress = 0
    @AppStorage("macAddress") private var address = ""
    @AppStorage("onboarded") private var onboarded = false
    @AppStorage("localContext") private var localContext = false
    @GestureState private var holding = false
    @State private var copied = false
    @State private var correcting = false
    @State private var draft = ""
    @FocusState private var editingPhrase: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    preview
                    controls
                    if let result = session.result {
                        transcript(result)
                    }
                    if let message = session.message {
                        Text(message).font(.callout).multilineTextAlignment(.center)
                    }
                    settings
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
            }
            .navigationTitle("LipSync")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Setup", systemImage: "questionmark.circle") { onboarded = false }
                        .disabled(session.running)
                }
            }
            .sheet(isPresented: $session.calibrating, onDismiss: session.closeCalibration) {
                CalibrationView(camera: session.camera, begin: session.beginCalibration, finish: session.finishCalibration, cancel: session.cancelCalibration)
            }
        }
        .onChange(of: session.phase) { _, phase in
            if phase == .recording { copied = false }
        }
        .onChange(of: session.canCorrect) { _, available in
            if !available { closeEditor() }
        }
    }

    private var preview: some View {
        ZStack {
            CameraPreview(camera: session.camera, picture: session.picture,
                          enabled: session.running && session.phase != .starting && !session.calibrating,
                          recording: session.phase == .recording, whisper: session.usesMac && session.whisper)
            if !session.running || session.phase == .starting {
                Color(uiColor: .secondarySystemBackground)
                VStack(spacing: 16) {
                    if session.phase == .starting {
                        ProgressView()
                    } else {
                        Image(systemName: "waveform")
                            .font(.system(size: 48, weight: .light))
                    }
                    Text(session.phase == .starting ? "Starting camera" : "Camera off")
                        .font(.subheadline.weight(.medium))
                }
            } else if session.floatingAvailable {
                Button("Start Picture in Picture", systemImage: "pip.enter", action: session.picture.start)
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.54), in: Circle())
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .frame(height: 262)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    @ViewBuilder
    private var controls: some View {
        if session.running {
            HStack(spacing: 12) {
                if session.phase != .starting {
                    captureBar
                }
                Button { session.stop() } label: {
                    Image(systemName: "stop.fill")
                        .frame(width: 56, height: 56)
                        .background(Color(uiColor: .secondarySystemBackground), in: Circle())
                }
                .accessibilityLabel("Stop camera")
            }
            CaptureHint(session: session, idle: session.floatingAvailable
                        ? "Keep the floating camera visible and switch to LipSync in your chat."
                        : "Mouth a short phrase, then copy the result into your chat.")
        } else if session.cameraDenied {
            Button("Allow camera in Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }.buttonStyle(SolidAction())
        } else if session.usesMac && address.isEmpty {
            NavigationLink("Connect your Mac") { ServerSettingsView() }
                .buttonStyle(SolidAction())
        } else if !session.usesMac && !session.localModelInstalled {
            Label("This build is missing the on-device lip-reading model.", systemImage: "exclamationmark.circle")
                .font(.callout)
        } else {
            Button("Start") { session.start() }.buttonStyle(SolidAction())
            Text(session.usesMac ? "Your Mac reads each clip. The camera sleeps after three idle minutes."
                 : "LipSync reads your lips on this iPhone. The camera sleeps after three idle minutes.")
                .font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var captureBar: some View {
        Text(captureLabel)
            .font(.headline)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(Color.primary.opacity(session.recordingHere ? 0.68 : 1), in: Capsule())
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0).updating($holding) { _, state, _ in state = true })
            .onChange(of: holding) { _, pressed in
                if pressed { session.hold() } else { session.release() }
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                if session.recordingHere { session.release() } else { session.hold() }
            }
    }

    private var captureLabel: String {
        switch session.phase {
        case .recording: return session.recordingHere ? "Release to decode" : "Recording"
        case .decoding: return "Decoding…"
        default: return "Hold to mouth"
        }
    }

    @ViewBuilder private func transcript(_ result: DecodeResult) -> some View {
        if correcting && session.canCorrect {
            correctionEditor
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(result.text).font(.title3).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if session.canCorrect {
                    Button("Correct") {
                        copied = false
                        draft = result.text
                        correcting = true
                    }
                    .frame(minHeight: 44)
                }
                Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    UIPasteboard.general.string = result.text
                    copied = true
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
            }
        }
    }

    private var correctionEditor: some View {
        let length = draft.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count
        let valid = (1...240).contains(length)
        return VStack(alignment: .leading, spacing: 12) {
            TextField("What did you mouth?", text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .font(.title3)
                .padding(14)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                .focused($editingPhrase)
                .onAppear { editingPhrase = true }
            Text(length > 240 ? "Shorten the phrase to 240 characters." : correctionHint)
                .font(.footnote).foregroundStyle(.secondary)
            HStack(spacing: 20) {
                Button("Cancel", action: closeEditor)
                Button(session.savingCorrection ? "Saving…" : (session.usesMac ? "Save & learn" : "Save correction")) {
                    editingPhrase = false
                    session.correct(draft)
                }
                .buttonStyle(SolidAction())
                .disabled(!valid)
                .opacity(valid ? 1 : 0.45)
            }
        }
        .disabled(session.savingCorrection)
    }

    private var correctionHint: String {
        session.usesMac
            ? "Your Mac will save the silent mouth clip, the original guess and your correction for training."
            : "Only the original guess and your correction are saved on this iPhone."
    }

    private func closeEditor() {
        editingPhrase = false
        correcting = false
        draft = ""
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 16) {
            Divider()
            NavigationLink {
                VocabularyView()
            } label: {
                HStack {
                    Label("Vocabulary", systemImage: "book")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                }
                .frame(minHeight: 44)
            }
            .disabled(session.running)
            Divider()
            if !session.usesMac {
                LabeledContent {
                    Text(LocalCleanup.isAvailable ? "Apple Intelligence" : "Basic")
                } label: {
                    Label("On-device cleanup", systemImage: "textformat")
                }
                if LocalCleanup.isAvailable {
                    Toggle(isOn: $localContext) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Include recent text")
                            Text("Use up to 240 characters before the cursor for cleanup on this iPhone only.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .tint(.gray)
                }
                Divider()
            }
            MacTestingSwitch(session: session)
            if session.usesMac { macSettings }
            if !session.keyboardConnected {
                Text("App Group unavailable. Check signing to use the keyboard.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var macSettings: some View {
        NavigationLink {
            ServerSettingsView()
        } label: {
            HStack {
                Label("Server", systemImage: "network")
                Spacer()
                Text(address.isEmpty ? "Set up" : "Configured").foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption)
            }
            .frame(minHeight: 44)
        }
        .disabled(session.running)
        Divider()
        WhisperSwitch(session: session)
        if session.whisper {
            Text("The microphone stays on with the camera. Audio is sent only with a recording.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        Divider()
        Button {
            session.start(calibration: true)
        } label: {
            HStack {
                Label("Calibration", systemImage: "viewfinder")
                Spacer()
                Text("\(progress) / 24").monospacedDigit().foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption)
            }
            .frame(minHeight: 44)
        }
        .disabled(address.isEmpty || (session.running && session.phase != .ready))
    }
}

struct MacTestingSwitch: View {
    @ObservedObject var session: SessionCoordinator

    var body: some View {
        Toggle(isOn: Binding(get: { session.usesMac }, set: session.setMacMode)) {
            Label("Use Mac for testing", systemImage: "desktopcomputer")
        }
        .disabled(session.running)
        .tint(.gray)
    }
}

/// Keep tentative text out of the result, clipboard and editable fields.
struct CaptureHint: View {
    @ObservedObject var session: SessionCoordinator
    let idle: String

    var body: some View {
        Group {
            if session.phase == .recording || session.phase == .decoding {
                if let preview = session.preview, !preview.isEmpty {
                    VStack(spacing: 4) {
                        Text("Draft").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        Text(preview).font(.title3.weight(.medium)).lineLimit(2).truncationMode(.head)
                    }
                } else {
                    Text(session.phase == .recording ? "Mouth your words at a natural pace." : "Finishing your phrase…")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Text(idle).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 64)
        .multilineTextAlignment(.center)
    }
}
