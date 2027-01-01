import AppKit
import SwiftUI

/// First-run model download on its own. Nearby setup hosts the same pieces
/// in `NearbySetupView`, so one illustration carries through.
struct ModelSetupView: View {
    let setup: ModelSetup
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let content = ModelSetupContent(setup: setup)
        SetupLayout { m in
            MacArt(width: 250 * m.scale, tone: content.tone, drifts: content.phase == .working) {
                ModelMacScreen(content: content, width: 250 * m.scale)
            }
            .position(x: m.size.width / 2, y: m.middle)
        } header: {
            EmptyView()
        } title: {
            SetupTitle(content.title).id(content.title).transition(SetupMotion.text(reduceMotion))
        } detail: {
            content.block(reduceMotion).id(content.phase).transition(SetupMotion.text(reduceMotion, delay: 0.22))
        } footer: {
            content.footer
        }
        .animation(reduceMotion ? SetupMotion.fade : SetupMotion.move, value: content.phase)
    }
}

/// What the Mac on the stage shows during the download.
struct ModelMacScreen: View {
    let content: ModelSetupContent
    let width: CGFloat

    var body: some View {
        let progress = content.progress
        let fill: Double = switch progress?.stage {
        case nil: content.phase == .failed ? 0 : 1
        case .downloading, .retrying: progress?.fraction ?? 0
        case .converting: 1
        case .waiting, .checking: 0
        }
        SetupSwarm(moving: content.phase == .working && progress?.stage != .retrying, fill: fill)
            .frame(width: width * 0.56, height: width * 0.4)
    }
}

@MainActor struct ModelSetupContent {
    let setup: ModelSetup

    enum Phase: Hashable { case needed, working, failed }
    var phase: Phase {
        switch setup.state {
        case .ready, .needed: .needed
        case .working: .working
        case .failed: .failed
        }
    }
    var progress: ModelProgress? {
        if case .working(let progress) = setup.state { progress } else { nil }
    }
    var tone: SetupTone { phase == .failed ? .muted : .deep }

    func block(_ reduceMotion: Bool) -> some View {
        SetupBlock {
            ZStack(alignment: .top) {
                SetupDetail(verbatim: detail).id(detail).transition(SetupMotion.text(reduceMotion))
            }
        } actions: { actions }
        .animation(reduceMotion ? SetupMotion.fade : SetupMotion.move, value: detail)
    }

    var footer: some View {
        HStack(spacing: 12) {
            Label("Lip reading runs entirely on your Mac", systemImage: "lock.fill")
            if let licenses = setup.licenses {
                Button("Model Licenses") { NSWorkspace.shared.open(licenses) }
                    .buttonStyle(.link)
            }
        }
    }

    var title: String {
        switch setup.state {
        case .ready, .needed: "Setup \(PairingChannel.current.appName)"
        case .failed: "Download stopped"
        case .working(let progress):
            switch progress.stage {
            case .downloading, .retrying: "Downloading models"
            case .waiting, .checking, .converting: "Preparing lip reading"
            }
        }
    }

    var detail: String {
        switch setup.state {
        case .ready, .needed:
            setup.hint ?? "Needs a one-time \(bytes(setup.remaining)) download from HuggingFace"
        case .failed(let message):
            setup.hint ?? message
        case .working(let progress):
            switch progress.stage {
            case .waiting: "Waiting for another copy of LipSync to finish setup"
            case .checking: "Checking for models on this Mac"
            case .downloading: "You can keep using your Mac. Setup resumes if it’s interrupted."
            case .retrying: "The connection dropped. Trying again…"
            case .converting: "Getting the models ready for this Mac"
            }
        }
    }

    @ViewBuilder var actions: some View {
        switch setup.state {
        case .ready:
            EmptyView()
        case .needed:
            HStack(spacing: 12) {
                SetupPrimaryButton(setup.resumable ? "Resume Download" : "Download", action: setup.start)
                SetupSecondaryButton("Use Existing Files…", action: chooseFolder)
            }
        case .failed:
            HStack(spacing: 12) {
                SetupPrimaryButton("Try Again", action: setup.start)
                SetupSecondaryButton("Use Existing Files…", action: chooseFolder)
            }
        case .working(let progress):
            HStack(spacing: 12) {
                meter(progress)
                SetupSecondaryButton("Pause", action: setup.pause)
            }
        }
    }

    private func meter(_ progress: ModelProgress) -> some View {
        let counted = progress.stage == .downloading || progress.stage == .retrying
        // Stages alternate during one download, so the bar keeps its place
        // and swaps without a transition.
        return VStack(spacing: 6) {
            ZStack {
                if progress.total > 0 {
                    ProgressView(value: progress.fraction)
                        .accessibilityLabel(title)
                        .id(counted)
                } else {
                    ProgressView().progressViewStyle(.linear)
                        .accessibilityLabel(title)
                }
            }
            .frame(height: 12)
            Text(counted ? "\(bytes(progress.done)) of \(bytes(progress.total))" : " ")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .accessibilityHidden(!counted)
        }
        .frame(width: 240)
        .transaction { $0.animation = nil }
    }

    private func bytes(_ count: Int64) -> String {
        count >= 1_000_000_000 ? String(format: "%.1f GB", Double(count) / 1e9)
            : String(format: "%.0f MB", (Double(count) / 1e6).rounded(.up))
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use Folder"
        panel.message = "Choose a folder that contains LipSync’s model files."
        if panel.runModal() == .OK, let url = panel.url { setup.reuse(url) }
    }
}
