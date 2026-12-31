#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import LipSyncShared

/// Keep the keyboard host in the foreground so Simulator can test the real
/// App Group transport without relying on background camera privileges.
struct SimulatorTestView: View {
    @ObservedObject var session: SessionCoordinator
    @State private var draft = ""
    @GestureState private var pressed = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Label("Simulator · Recorded sample", systemImage: "film")
                        .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    if let clip = session.sample {
                        SamplePreview(clip: clip, playing: session.phase == .recording)
                    }
                    if session.running {
                        Text(session.phase == .decoding ? "Reading lips…" : session.recordingHere ? "Release to decode" : "Hold to test")
                            .font(.headline)
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .frame(maxWidth: .infinity, minHeight: 56)
                            .background(Color.primary.opacity(pressed ? 0.65 : 1), in: Capsule())
                            .contentShape(Capsule())
                            .gesture(DragGesture(minimumDistance: 0).updating($pressed) { _, value, _ in value = true })
                            .onChange(of: pressed) { _, down in
                                if down { session.hold() } else { session.release() }
                            }
                        CaptureHint(session: session, idle: session.usesMac
                                    ? "Hold to preview. Release to send the sample to your Mac."
                                    : "Hold to preview. Release to read the sample on device.")
                    } else {
                        Button("Load sample", action: session.startSample).buttonStyle(SolidAction())
                    }
                    if let message = session.message { Text(message).font(.callout) }
                    if let result = session.result {
                        Text(result.text).font(.title3.weight(.medium)).textSelection(.enabled)
                        ForEach(result.alternatives, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary) }
                    }
                    Divider()
                    TextField("Try the LipSync keyboard here", text: $draft, axis: .vertical)
                        .padding().background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                    Text("Enable LipSync and Full Access in Simulator Settings, then switch keyboards in this field.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Divider()
                    MacTestingSwitch(session: session)
                    if session.usesMac {
                        NavigationLink(destination: ServerSettingsView()) {
                            Label("Server", systemImage: "network")
                        }
                        .disabled(session.running)
                    }
                }.padding(24)
            }
            .navigationTitle("LipSync")
            .toolbar {
                if session.running {
                    Button("Stop") { session.stop() }
                }
            }
        }
        .onAppear { session.startSample() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { session.startSample() }
        }
    }

    @Environment(\.scenePhase) private var scenePhase
}

private struct SamplePreview: View {
    let clip: MouthClip
    let playing: Bool
    @State private var start = Date()

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.04, paused: !playing)) { tick in
            let elapsed = max(0, tick.date.timeIntervalSince(start))
            let index = playing ? Int(elapsed * 25) % clip.frames.count : 0
            if let provider = CGDataProvider(data: clip.frames[index] as CFData),
               let image = CGImage(width: 88, height: 88, bitsPerComponent: 8, bitsPerPixel: 8,
                                   bytesPerRow: 88, space: CGColorSpaceCreateDeviceGray(),
                                   bitmapInfo: [], provider: provider, decode: nil,
                                   shouldInterpolate: true, intent: .defaultIntent) {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .frame(height: 180).clipShape(RoundedRectangle(cornerRadius: 24))
                    .frame(maxWidth: .infinity)
            }
        }
        .onChange(of: playing) { _, _ in start = Date() }
    }
}
#endif
