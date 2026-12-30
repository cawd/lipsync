import SwiftUI
import UIKit

struct CalibrationView: View {
    let camera: CameraEngine
    let begin: () -> Void
    let finish: () async throws -> MouthClip
    let cancel: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("calibrationCount") private var count = 0
    @State private var recording = false
    @State private var saving = false
    @State private var error: String?
    @State private var submission: Task<Void, Never>?
    @State private var confirmRestart = false
    @State private var preparedSet: Int?
    @State private var status: CalibrationStatus?
    @State private var hasModel = false
    @State private var retake: Int?
    @State private var refreshID = 0
    @State private var checking = true
    @State private var syncError: String?

    init(camera: CameraEngine, begin: @escaping () -> Void, finish: @escaping () async throws -> MouthClip, cancel: @escaping () -> Void) {
        self.camera = camera
        self.begin = begin
        self.finish = finish
        self.cancel = cancel
    }

    private static let lighting = [
        "Face a window or a soft light. Keep your phone at a comfortable reading distance.",
        "Move to a different room or turn slightly so the light comes from one side.",
        "Try softer light, or return to the first spot. Keep both lips clearly visible."
    ]
    private static let prompts: [String] = {
        guard let url = Bundle.main.url(forResource: "prompts", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let prompts = try? JSONDecoder().decode([String].self, from: data), prompts.count == 24
        else { return [] }
        return prompts
    }()

    private var index: Int? {
        if let retake { return retake }
        if let status { return status.nextIndex }
        return Self.prompts.indices.contains(count) ? count : nil
    }
    private var setIndex: Int { (index ?? 0) / 8 }
    private var training: Bool { status?.running == true }
    private var canTrain: Bool { hasModel && status != nil && status?.result == nil && !training }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                ProgressView(value: Double(count), total: Double(max(1, Self.prompts.count)))
                    .tint(.primary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if Self.prompts.isEmpty {
                            Text("The calibration prompts are missing. Rebuild the app with XcodeGen.")
                        } else if let syncError {
                            Text(syncError)
                        } else if checking {
                            ProgressView("Checking saved clips…")
                        } else if let index, !training {
                            CameraPreview(camera: camera, recording: recording)
                                .frame(height: 196)
                                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                            instructions(index)
                        } else {
                            trainingSummary
                        }
                        if let error {
                            Text(error).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
                controls
            }
            .padding(24)
            .navigationTitle("Calibration")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if count > 0 && !checking && syncError == nil && !training {
                    ToolbarItem(placement: .primaryAction) {
                        retakeControl.disabled(recording || saving)
                    }
                }
            }
            .confirmationDialog("New clips will replace the saved sentences on your Mac.", isPresented: $confirmRestart, titleVisibility: .visible) {
                Button("Start over", role: .destructive) {
                    count = 0
                    preparedSet = nil
                    error = nil
                }
            }
        }
        .tint(.primary)
        .interactiveDismissDisabled(recording || saving)
        .task(id: refreshID) { await refresh() }
        .task(id: recording) {
            guard recording else { return }
            do {
                try await Task.sleep(for: .seconds(15))
                recording = false
                cancel()
                error = "Keep each recording under 15 seconds. Hold to retry."
            } catch { /* The user released the bar or left the screen. */ }
        }
        .onDisappear {
            submission?.cancel()
            cancel()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active && recording {
                recording = false
                cancel()
                error = "Recording interrupted. Try this sentence again."
            }
        }
    }

    @ViewBuilder private func instructions(_ index: Int) -> some View {
        if preparedSet != setIndex {
            Text("Lighting \(setIndex + 1) of 3").font(.largeTitle.bold())
            Text(Self.lighting[setIndex])
            Text("Mouth each sentence silently at a natural pace. Your Mac saves the mouth crops for training. You can pause and return at any time.")
                .foregroundStyle(.secondary)
        } else {
            Text("Sentence \(index + 1) of \(Self.prompts.count)")
                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            Text(Self.prompts[index]).font(.largeTitle.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            if retake != nil {
                Text("Recording again replaces this clip on your Mac.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var retakeControl: some View {
        if let status {
            if retake != nil {
                Button("Cancel retake") { retake = nil; error = nil }
            } else {
                Menu("Retake") {
                    ForEach(status.saved.sorted(), id: \.self) { slot in
                        Button("\(slot + 1). \(Self.prompts[slot])") { retake = slot; error = nil }
                    }
                }
            }
        } else {
            Button("Restart") { confirmRestart = true }
        }
    }

    @ViewBuilder private var trainingSummary: some View {
        Text("24 clips saved").font(.largeTitle.bold())
        if training {
            ProgressView()
            Text(status?.message ?? "Training on your Mac").font(.headline)
            Text("You can close this screen. Your Mac will keep working.").foregroundStyle(.secondary)
        } else if let result = status?.result {
            Text(result.title).font(.headline)
            Text("Word errors across \(result.words) words in six test sentences. Lower is better.")
                .foregroundStyle(.secondary)
            VStack(spacing: 12) {
                LabeledContent("Stock", value: String(result.stock))
                LabeledContent("New", value: String(result.candidate))
                Divider()
                LabeledContent("Active", value: String(result.active)).bold()
            }
            .monospacedDigit()
        } else {
            if let message = status?.message, !message.isEmpty {
                Text(message).font(.callout)
            }
            Text("Your Mac trains on 18 clips and checks the other six. LipSync keeps the new model only if it makes fewer word errors.")
            if !canTrain {
                Text("With the visual model configured, run this command in the server folder on your Mac.")
                Text(".venv/bin/python train.py").font(.body.monospaced()).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var controls: some View {
        if Self.prompts.isEmpty {
            action("Close") { dismiss() }
        } else if syncError != nil {
            action("Check again") { requestRefresh() }
        } else if !checking {
            if training || (index == nil && !canTrain) {
                action("Done") { dismiss() }
            } else if index == nil {
                action(saving ? "Starting…" : "Train on Mac", run: train).disabled(saving)
            } else if preparedSet != setIndex {
                action("I’m ready") { preparedSet = setIndex }
            } else {
                captureBar
            }
        }
    }

    private func action(_ title: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Text(title).frame(maxWidth: .infinity, minHeight: 56)
        }
        .buttonStyle(.plain)
        .font(.headline)
        .foregroundStyle(Color(uiColor: .systemBackground))
        .background(Color.primary, in: Capsule())
    }

    private var captureBar: some View {
        Text(saving ? "Saving…" : recording ? "Release to save" : "Hold to record")
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 64)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .background(Color.primary.opacity(recording ? 0.72 : 1), in: Capsule())
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in start() }
                .onEnded { _ in submit() })
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if recording { submit() } else { start() } }
    }

    private func requestRefresh() {
        checking = true
        syncError = nil
        refreshID += 1
    }

    @MainActor private func refresh() async {
        guard !Self.prompts.isEmpty else { return }
        let server = ServerDecoder()
        do {
            if status == nil {
                let health = try await server.checkConnection()
                hasModel = !health.mock
                // Without authentication the Mac offers upload only, with local progress.
                if try ServerConfiguration.current().token.isEmpty {
                    checking = false
                    return
                }
            }
            repeat {
                let current = try await server.calibrationStatus(matching: Self.prompts)
                try Task.checkCancellation()
                status = current
                count = current.saved.count
                checking = false
                if !current.running { return }
                try await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled
        } catch {
            guard !Task.isCancelled else { return }
            syncError = error.localizedDescription
            checking = false
        }
    }

    private func train() {
        guard canTrain, index == nil, !saving else { return }
        saving = true
        error = nil
        submission = Task { @MainActor in
            defer { saving = false }
            do { try await ServerDecoder().trainOnMac() }
            catch { self.error = error.localizedDescription }
            // Reconcile even if the request timed out after the Mac started training.
            if !Task.isCancelled { requestRefresh() }
        }
    }

    private func start() {
        guard !recording, !saving, index != nil, !training, !checking, scenePhase == .active else { return }
        error = nil
        begin()
        recording = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func submit() {
        guard recording, let index else { return }
        recording = false
        saving = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        submission = Task { @MainActor in
            defer { saving = false }
            do {
                let clip = try await finish()
                try Task.checkCancellation()
                let server = ServerDecoder()
                if status != nil {
                    // Another client, including Safari, can fill this slot while the sheet is open.
                    let latest = try await server.calibrationStatus(matching: Self.prompts)
                    if latest.running || (latest.saved.contains(index) && retake != index) {
                        retake = nil
                        requestRefresh()
                        return
                    }
                }
                // Calibration trains the visual encoder only. Never upload mic samples here.
                try await server.calibrate(MouthClip(frames: clip.frames), index: index, phrase: Self.prompts[index])
                try Task.checkCancellation()
                retake = nil
                if status == nil { count = index + 1 }
                else { requestRefresh() }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = "\(error.localizedDescription) Hold to retry."
                if status != nil { requestRefresh() }
            }
        }
    }
}
