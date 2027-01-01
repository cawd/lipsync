import AppKit
import SwiftUI

struct ModelSetupView: View {
    let setup: ModelSetup
    /// Lets a new user install the iPhone app during the download.
    var offersPhone = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 40)
            if offersPhone && Viewer.defaultFindsNearby {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 48) {
                        models.frame(width: 340)
                        InstallPhonePanel()
                    }
                    VStack(spacing: 12) {
                        models
                        InstallPhonePanel(compact: true)
                    }
                }
            } else {
                models
            }
            Spacer(minLength: 0)
            footer
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var models: some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.system(size: 26, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 12)
            Text(detail)
                .font(.system(size: 14))
                .lineSpacing(3)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380, minHeight: 40, alignment: .top)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 8) {
                switch setup.state {
                case .ready:
                    EmptyView()
                case .needed:
                    primary(setup.resumable ? "Resume Download" : "Download", setup.start)
                    secondary("Use Existing Files…", chooseFolder)
                case .failed:
                    primary("Try Again", setup.start)
                    secondary("Use Existing Files…", chooseFolder)
                case .working(let progress):
                    meter(progress)
                    secondary("Pause", setup.pause)
                }
            }
            .frame(minHeight: 110, alignment: .top)
            .padding(.top, 20)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Label("Lip reading runs entirely on your Mac", systemImage: "lock.fill")
            if let licenses = setup.licenses {
                Button("Model Licenses") { NSWorkspace.shared.open(licenses) }
                    .buttonStyle(.link)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(height: 42)
    }

    private var title: String {
        switch setup.state {
        case .ready, .needed: "Set up lip reading"
        case .failed: "Download stopped"
        case .working(let progress):
            switch progress.stage {
            case .downloading, .retrying: "Downloading models"
            case .waiting, .checking, .converting: "Preparing lip reading"
            }
        }
    }

    private var detail: String {
        switch setup.state {
        case .ready, .needed:
            setup.hint ?? "LipSync needs a one-time \(bytes(setup.remaining)) download\nof its models from Hugging Face."
        case .failed(let message):
            setup.hint ?? message
        case .working(let progress):
            switch progress.stage {
            case .waiting: "Waiting for another copy of LipSync to finish setup."
            case .checking: "Checking for models on this Mac."
            case .downloading: "You can keep using your Mac. Setup resumes if it’s interrupted."
            case .retrying: "The connection dropped. Trying again…"
            case .converting: "Getting the models ready for this Mac."
            }
        }
    }

    @ViewBuilder private func meter(_ progress: ModelProgress) -> some View {
        VStack(spacing: 8) {
            if progress.total > 0 {
                ProgressView(value: progress.fraction)
                    .accessibilityLabel(title)
            } else {
                ProgressView().progressViewStyle(.linear)
                    .accessibilityLabel(title)
            }
            Text(progress.stage == .downloading || progress.stage == .retrying
                 ? "\(bytes(progress.done)) of \(bytes(progress.total))" : " ")
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .frame(width: 320)
    }

    private func bytes(_ count: Int64) -> String {
        count >= 1_000_000_000 ? String(format: "%.1f GB", Double(count) / 1e9)
            : String(format: "%.0f MB", (Double(count) / 1e6).rounded(.up))
    }

    private func primary(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(DesktopStyle.fieldLabel)
                .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                .frame(minWidth: 160, minHeight: 36)
                .background(.primary, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.defaultAction)
    }

    private func secondary(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).padding(6).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(DesktopActionAppearance())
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
