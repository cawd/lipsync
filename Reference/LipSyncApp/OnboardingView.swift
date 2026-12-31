import SwiftUI

struct OnboardingView: View {
    @ObservedObject var session: SessionCoordinator
    let finish: (Bool) -> Void
    @AppStorage("macAddress") private var address = ""
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("Type without speaking.")
                        .font(.largeTitle.bold()).tracking(-0.8)
                    Text(session.usesMac
                         ? "Hold the bar, mouth a message and release. In testing mode, your Mac reads each mouth clip."
                         : "Hold the bar, mouth a message and release. Your iPhone reads your lips offline, with the microphone off.")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 16) {
                        Text("1   Camera").font(.headline)
                        if session.cameraAllowed {
                            Label("Camera allowed", systemImage: "checkmark.circle.fill")
                        } else if session.cameraDenied {
                            Button("Open Settings to allow camera", action: openSettings).underline()
                        } else {
                            Button("Allow camera access") { Task { await session.allowCamera() } }.underline()
                        }
                        if session.usesMac {
                            WhisperSwitch(session: session)
                            Text("Optional. Whisper keeps the microphone on with the camera and includes audio in each clip.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if let message = session.message { Text(message).font(.callout) }
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 12) {
                        Text("2   Keyboard").font(.headline)
                        Text("In Settings → General → Keyboard → Keyboards, tap Add New Keyboard and choose LipSync. Select it again and turn on Allow Full Access.")
                        Text("Full Access lets the keyboard exchange requests and results with LipSync. You can also try it here without the keyboard.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("Open Settings", action: openSettings).underline()
                    }
                    if session.usesMac {
                        macSetup
                    } else {
                        Button("Continue") { finish(false) }.buttonStyle(SolidAction())
                    }
                }
                .padding(24)
            }
            .navigationTitle("LipSync")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder private var macSetup: some View {
        Divider()
        NavigationLink {
            ServerSettingsView()
        } label: {
            HStack {
                Text("3   Connect your Mac").font(.headline)
                Spacer()
                if !address.isEmpty { Image(systemName: "checkmark.circle.fill") }
                Image(systemName: "chevron.right").font(.footnote)
            }
        }
        Divider()
        Text("4   Calibrate").font(.headline)
        Text("Record 24 sentences across three lighting setups. Allow 5–8 minutes. Your Mac saves these clips to learn how you move your lips.")
            .foregroundStyle(.secondary)
        if session.cameraAllowed && !address.isEmpty {
            Button("Start calibration") { finish(true) }.buttonStyle(SolidAction())
        }
        Button("Continue without calibration") { finish(false) }
            .font(.callout.weight(.medium)).frame(maxWidth: .infinity, minHeight: 44)
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }
}
