import SwiftUI
import AVFoundation

@main
struct LipSyncApp: App {
    @StateObject private var session = SessionCoordinator()
    @AppStorage("onboarded") private var onboarded = false
    @Environment(\.scenePhase) private var scene
    @State private var confirmStart = false
    @State private var calibrateOnOpen = false

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG && targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains("-LipSyncSample") {
                    SimulatorTestView(session: session)
                } else {
                    mainScreen
                }
                #else
                mainScreen
                #endif
            }
            .tint(.primary)
            .onAppear { handleShortcut() }
            .onReceive(NotificationCenter.default.publisher(for: .lipSyncStartRequested)) { _ in handleShortcut() }
            .onOpenURL { url in
                // Any app can issue a custom-scheme link. Require a local tap.
                if url.scheme == "lipsync", url.host == "start", onboarded, !session.running {
                    confirmStart = true
                }
            }
            .alert("Start LipSync?", isPresented: $confirmStart) {
                Button("Start") { session.start() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(session.whisper ? "Turn on the front camera and microphone?" : "Turn on the front camera?")
            }
            .onChange(of: scene) { _, newPhase in session.sceneChanged(newPhase) }
            .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.wasInterruptedNotification,
                                                              object: session.camera.session).receive(on: RunLoop.main)) { _ in
                session.stop(reason: "Camera interrupted. Return to LipSync to restart.")
            }
            .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.runtimeErrorNotification,
                                                              object: session.camera.session).receive(on: RunLoop.main)) { _ in
                session.stop(reason: "The camera stopped. Try starting again.")
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                session.stop()
            }
        }
    }

    @ViewBuilder
    private var mainScreen: some View {
        if onboarded {
            HomeView(session: session)
                .onAppear {
                    if calibrateOnOpen {
                        calibrateOnOpen = false
                        session.start(calibration: true)
                    }
                }
        } else {
            OnboardingView(session: session) { calibrate in
                calibrateOnOpen = calibrate
                onboarded = true
            }
        }
    }

    private func handleShortcut() {
        let defaults = UserDefaults.standard
        guard let requested = defaults.object(forKey: "lipSyncStartRequested") as? Date else { return }
        defaults.removeObject(forKey: "lipSyncStartRequested")
        // A request left behind by a terminated launch must not start a later session.
        if onboarded && abs(requested.timeIntervalSinceNow) < 15 { session.start() }
    }
}

struct SolidAction: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 56)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .background(Color.primary, in: Capsule())
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

struct WhisperSwitch: View {
    @ObservedObject var session: SessionCoordinator

    var body: some View {
        Toggle(isOn: Binding(get: { session.whisper }, set: { enabled in
            Task { await session.setWhisper(enabled) }
        })) {
            Label("Whisper", systemImage: session.whisper ? "mic" : "mic.slash")
        }
        .disabled(session.running)
        .tint(.gray)
    }
}
