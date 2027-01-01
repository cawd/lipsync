#if os(iOS)
import AVFoundation
import SwiftUI

@main
struct CaptureApp: App {
    var body: some Scene {
        WindowGroup {
            CaptureView().preferredColorScheme(.dark)
        }
    }
}
#endif

#if os(iOS)
private struct CaptureView: View {
    #if targetEnvironment(simulator)
    @State private var camera = Camera.preview ?? Camera()
    #else
    @State private var camera = Camera()
    #endif
    @State private var confirmForget = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 40

    private var showsControls: Bool {
        !camera.paired && !camera.waitingForSavedMac && !camera.canResumeSavedMac
    }

    var body: some View {
        GeometryReader { layout in
            let wide = layout.size.width > layout.size.height
            if typeSize.isAccessibilitySize && !camera.paired {
                ScrollView {
                    VStack(spacing: 28) {
                        connection
                        if !camera.confirming && camera.approvedCode == nil {
                            artwork().frame(minHeight: min(210, layout.size.height * 0.28))
                        }
                        if showsControls { controls }
                        privacy
                    }
                    .padding(.vertical, 16)
                    .frame(minHeight: layout.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                VStack(spacing: 0) {
                    connection.padding(.top, wide ? 4 : 12)
                    if wide {
                        HStack(spacing: 12) {
                            artwork()
                            if camera.paired {
                                VStack(spacing: 12) {
                                    LiveCaption(camera: camera, centered: true)
                                    ReadingGuide(camera: camera)
                                }
                                .padding(.bottom, 14)
                                .frame(maxWidth: .infinity)
                            } else if showsControls {
                                ScrollView { controls.padding(.vertical, 8) }
                                    .scrollBounceBehavior(.basedOnSize)
                                    .defaultScrollAnchor(.center, for: .alignment)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .padding(.horizontal, 16)
                    } else {
                        // The same Metal surface stays mounted through pairing,
                        // tracking changes and every revision of a phrase.
                        let center = layout.size.height * (typeSize.isAccessibilitySize ? 0.20 : 0.34)
                        artwork(centerY: center)
                            .overlay {
                                if camera.paired {
                                    LiveCaption(camera: camera)
                                        .padding(.top, center + min(layout.size.width * 0.19, 86))
                                }
                            }
                        if camera.paired {
                            ReadingGuide(camera: camera, availableHeight: layout.size.height)
                                .padding(.bottom, min(86, layout.size.height * 0.105))
                        } else if showsControls {
                            controls.padding(.bottom, min(80, layout.size.height * 0.09))
                        }
                    }
                    if !camera.paired { privacy.padding(.bottom, wide ? 4 : 18) }
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            }
        }
        .background {
            if camera.paired {
                ReadingTouch(mode: camera.input, onEvent: camera.handle)
                    .accessibilityHidden(true)
            }
        }
        .background { ReadingLight(phase: camera.light) }
        .task(id: phase == .active && camera.state == .idle) {
            if phase == .active && camera.state == .idle { camera.listen() }
        }
        #if APPCLIP
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            if activity.webpageURL?.scheme == "https" { camera.openClip() }
        }
        #endif
        .onChange(of: phase) { _, phase in
            if phase == .active {
                camera.resumeAfterPermission()
            } else if phase == .background {
                camera.stop()
            } else if phase == .inactive {
                camera.becameInactive()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // Scene activation can precede UIApplication's active state.
            camera.resumeAfterPermission()
        }
        .alert("Forget this Mac?", isPresented: $confirmForget) {
            Button("Forget Mac", role: .destructive) { camera.forgetMac() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You’ll need to pair again.")
        }
        .alert("Pairing", isPresented: Binding(get: { camera.storageIssue != nil },
                                               set: { if !$0 { camera.storageIssue = nil } })) {
            Button("OK") { camera.storageIssue = nil }
        } message: {
            Text(camera.storageIssue ?? "")
        }
        .sensoryFeedback(.start, trigger: camera.sharing) { _, sharing in sharing }
        .sensoryFeedback(.stop, trigger: camera.sharing) { _, sharing in !sharing }
    }

    private var privacy: some View {
        Label("No audio or video is stored", systemImage: "lock.fill")
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 20)
    }

    private var connectionTitle: String {
        if camera.paired { return "Connected" }
        if camera.discovering {
            if case .failed = camera.link { return "Connection unavailable" }
            if camera.prompt != nil && !camera.approvedPrompt { return "Mac found" }
            if camera.approvedPrompt { return "Waiting for Mac" }
            if camera.reconnecting && camera.tracking { return "Preparing to read" }
            return "Looking for Mac"
        }
        if case .updateRequired = camera.link { return "Update required" }
        if camera.waitingForSavedMac { return "Waiting for Mac" }
        if camera.scannedSetup {
            if case .failed = camera.link { return "Connection unavailable" }
            if camera.pendingApproval != nil { return "Connect to Mac" }
            return camera.tracking ? "Preparing to read" : "Connecting to Mac"
        }
        if camera.approvedCode != nil { return "Waiting for Mac" }
        if camera.reconnecting {
            return camera.tracking ? "Preparing to read" : "Connecting to Mac"
        }
        if camera.confirming || camera.link == .pairing { return "Pairing with Mac" }
        if camera.link.hasPeer { return "Mac available" }
        if case .failed = camera.link { return "Connection unavailable" }
        if camera.searching { return "Looking for Mac" }
        #if !APPCLIP
        if !camera.remembersMac { return "Not connected" }
        #endif
        return "Waiting for Mac"
    }

    private var canForget: Bool {
        camera.remembersMac && camera.state == .idle && !camera.reconnecting && !camera.searching
    }

    private var canDisconnect: Bool {
        camera.link == .reading(sharing: false) && camera.light == .idle
    }

    private var connectionLabel: some View {
        HStack(spacing: 6) {
            if camera.paired || camera.waitingForSavedMac {
                Image(systemName: "laptopcomputer")
                    .accessibilityHidden(true)
            }
            Text(connectionTitle)
                .accessibilityLabel(camera.paired ? "Connected to Mac" : connectionTitle)
        }
        .padding(.horizontal, 24)
        .overlay(alignment: .trailing) {
            if canDisconnect || canForget {
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 4)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 44)
    }

    private var connection: some View {
        Group {
            if camera.needsScan {
                Color.clear.frame(height: 44).accessibilityHidden(true)
            } else if camera.canResumeSavedMac {
                Button(action: camera.resumeSavedMac) {
                    Label("Connect", systemImage: "laptopcomputer")
                        .padding(.horizontal, 24)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Connect to Mac")
                .accessibilityAction(named: "Forget Mac") { confirmForget = true }
                #if !APPCLIP
                .accessibilityAction(named: "Pair with Another Mac") { camera.discoverMac() }
                #endif
                .contextMenu {
                    #if !APPCLIP
                    Button("Pair with Another Mac", action: camera.discoverMac)
                    #endif
                    Button("Forget Mac", role: .destructive) { confirmForget = true }
                }
            } else if canDisconnect || canForget {
                Menu {
                    if canDisconnect {
                        Button("Disconnect", action: camera.disconnect)
                    } else if camera.waitingForSavedMac {
                        Button("Stop Waiting", action: camera.disconnect)
                    }
                    if canForget {
                        #if !APPCLIP
                        Button("Pair with Another Mac", action: camera.discoverMac)
                        #endif
                        Button("Forget Mac", role: .destructive) { confirmForget = true }
                    }
                } label: {
                    connectionLabel.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .accessibilityHint(canDisconnect ? "Show the option to disconnect." : "Manage the saved pairing.")
            } else {
                // During hands-free reading a tap here should also stop.
                connectionLabel.allowsHitTesting(false)
            }
        }
        .font(.readingPrompt)
        .foregroundStyle(camera.link.hasPeer || camera.canResumeSavedMac ? .primary : .secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: camera.canResumeSavedMac)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: camera.waitingForSavedMac)
    }

    private func artwork(centerY: CGFloat? = nil) -> some View {
        SignalView(camera: camera, centerY: centerY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    #if !APPCLIP
    @ViewBuilder private func comparison(_ prompt: PairingPrompt) -> some View {
        VStack(spacing: 12) {
            Text(verbatim: "Connect to \(prompt.macName)?")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(3)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: "\(prompt.code.prefix(3)) \(prompt.code.suffix(3))")
                .font(.system(size: min(codeSize, 64), weight: .medium, design: .rounded))
                .monospacedDigit().tracking(1.5)
                .foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.35)
                .accessibilityLabel("Code \(prompt.code.map(String.init).joined(separator: " "))")
        }
        if camera.approvedPrompt {
            Text("Click Pair on your Mac to finish.")
            ProgressView().frame(minHeight: 44)
        } else {
            Text("Check that this code matches the one on your Mac.")
                .foregroundStyle(.white.opacity(0.85))
            Text("While connected, that Mac knows whether your face is in view. It receives images of your face and lips while you read, and your face’s shape if you open Face preview."
                 + (camera.remembersMac ? " This replaces the Mac you paired before." : ""))
                .font(.footnote)
            VStack(spacing: 4) {
                primary("Allow Lip Reading") { camera.allowPairing(prompt.request) }
                HStack(spacing: 28) {
                    Button("Not My Mac") { camera.declineMac(prompt.request) }
                        .frame(minHeight: 44)
                    Button("Cancel", action: camera.disconnect)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
            }
        }
    }
    #else
    @ViewBuilder private func confirmation(_ code: String, request: UUID? = nil) -> some View {
        VStack(spacing: 10) {
            Text(request == nil ? "Click Pair on your Mac if prompted" : "Match the code on your Mac")
                .font(.subheadline.weight(.medium))
            Text("\(code.prefix(4)) \(code.suffix(4))")
                .font(.system(size: min(codeSize, 64), weight: .medium, design: .rounded))
                .monospacedDigit().tracking(1.2)
                .foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.35)
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
        }
        Text("Your Mac receives face movement while connected and images only while reading.")
        if let request {
            primary("Allow Lip Reading") { camera.allowReading(request) }
        } else {
            ProgressView().frame(minHeight: 48)
        }
    }
    #endif

    private var controls: some View {
        VStack(spacing: 18) {
            switch camera.state {
            case .idle:
                #if !APPCLIP
                if let prompt = camera.prompt { comparison(prompt) } else { idleControls }
                #else
                idleControls
                #endif
            case .requesting:
                ProgressView()
            case .denied:
                #if APPCLIP
                Text("Camera access is off")
                #else
                Text("Camera access is off. \(PairingChannel.current.appName) needs the camera to read your lips.")
                #endif
                primary("Open Settings", action: openSettings)
                #if !APPCLIP
                Button("Not Now") { camera.disconnect() }
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                #endif
            case .unsupported:
                Text("A TrueDepth camera is required")
            case .failed(let message):
                Text(message)
                primary("Try Again", action: camera.start)
            case .interrupted:
                Text("Tracking interrupted")
                primary("Cancel", action: camera.disconnect)
            case .running:
                streamControls
                if camera.link.hasPeer && !camera.paired {
                    Button("Cancel", action: camera.disconnect)
                        .buttonStyle(.plain)
                        .frame(minHeight: 44)
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : 320)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var idleControls: some View {
        if let request = camera.pendingApproval {
            Text("Your Mac receives face movement while connected and images only while reading.")
            primary("Allow Lip Reading") { camera.approveSetup(request) }
            Button("Cancel", action: camera.disconnect)
                .buttonStyle(.plain)
                .frame(minHeight: 44)
        } else if camera.reconnecting {
            ProgressView()
        } else {
            connectionControls
        }
    }

    private func openSettings() {
        if let settings = URL(string: UIApplication.openSettingsURLString) {
            // Offer Connect again even if Settings only deactivates this scene.
            if camera.scannedSetup { camera.stop() } else { camera.disconnect() }
            UIApplication.shared.open(settings)
        }
    }

    @ViewBuilder private var connectionControls: some View {
        if case .updateRequired(let refusal) = camera.link {
            Text(refusal.message)
            if refusal.device == .phone {
                primary("Open App Store") {
                    UIApplication.shared.open(refusal.appStore ?? URL(string: "itms-apps://apps.apple.com")!)
                }
                Button("Try Again", action: camera.start)
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
            } else {
                primary("Try Again", action: camera.start)
            }
        } else if case .failed(let message) = camera.link {
            Text(message)
            if camera.nearby && message == StreamState.localNetworkDenied {
                primary("Open Settings", action: openSettings)
            } else if message != StreamState.setupFailed {
                primary("Try Again", action: camera.start)
            }
            #if !APPCLIP
            if camera.remembersMac && !camera.discovering && message != StreamState.localNetworkDenied {
                Button("Pair with Another Mac", action: camera.discoverMac)
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
            }
            #endif
        } else if camera.needsScan {
            Text("Scan the code on your Mac")
        } else {
            searchControls
        }
    }

    @ViewBuilder private var searchControls: some View {
        #if !APPCLIP
        if camera.discovering {
            Text(camera.skippedMac ? "Looking for another Mac…"
                 : "Open \(PairingChannel.current.appName) on your Mac. Keep Wi-Fi on for both devices.")
            ProgressView()
            Button("Cancel", action: camera.disconnect)
                .buttonStyle(.plain)
                .frame(minHeight: 44)
        } else {
            primary("Find My Mac", action: camera.discoverMac)
        }
        #else
        if camera.searching {
            primary("Cancel", action: camera.disconnect)
        } else {
            primary("Connect to Mac", action: camera.start)
        }
        #endif
    }

    @ViewBuilder private var streamControls: some View {
        switch camera.link {
        case .stopped, .listening:
            primary("Cancel", action: camera.disconnect)
        case .updateRequired(let refusal):
            Text(refusal.message)
        case .failed(let error):
            Text(error)
            primary("Try Again", action: camera.listen)
        case .compare(let prompt):
            #if !APPCLIP
            comparison(prompt)
            #else
            ProgressView()
            #endif
        #if !APPCLIP
        case .connected, .confirm:
            Text("This Mac isn’t paired with your iPhone.")
        case .pairing, .reconnecting, .restoring:
            ProgressView()
        #else
        case .connected:
            if camera.checkMac { Text("Check LipSync on your Mac, then try again.") }
            primary(camera.checkMac ? "Try Again" : "Pair with Mac", action: camera.pair)
        case .pairing, .reconnecting, .restoring:
            if let code = camera.approvedCode {
                confirmation(code)
            } else {
                ProgressView()
            }
        case .confirm(let code, let request):
            confirmation(code, request: request)
        #endif
        case .reading, .starting, .finishing:
            EmptyView()
        }
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.body.weight(.semibold))
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 142, minHeight: 34)
                .padding(.horizontal, 5)
                .foregroundStyle(.white)
        }
        .controlSize(.regular)
        .buttonBorderShape(.capsule)
        .modifier(NativeButton())
    }
}

private struct NativeButton: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.buttonStyle(.glass)
        } else {
            content.buttonStyle(.bordered).tint(.white)
        }
    }
}

/// Isolate camera-rate updates from the buttons and connection status.
private struct SignalView: View {
    let camera: Camera
    let centerY: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { layout in
            let side = min(layout.size.width * 0.38, layout.size.height * 0.65, 174)
            let y = min(centerY ?? layout.size.height / 2, layout.size.height - side * 0.65)
            SignalSwarm(motion: camera.motion, sharing: camera.sharing,
                      expanded: camera.paired && camera.tracked)
                .frame(width: 2 * side, height: side)
                .position(x: layout.size.width / 2, y: y)
                .animation(reduceMotion ? nil : .smooth(duration: 0.42), value: layout.size.height)
        }
    }
}
#endif
