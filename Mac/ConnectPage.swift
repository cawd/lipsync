import SwiftUI

struct ConnectPage: View {
    enum Stage: Hashable {
        case welcome, searching, found, preparing, pairing(String), error(String), typing
    }

    let stage: Stage
    let nearby: Bool
    let start: () -> Void
    let switchMode: () -> Void
    let cancel: () -> Void
    let dismiss: () -> Void
    var confirm: (() -> Void)? = nil
    var confirmed = false
    var access: TypingAccess? = nil
    private var needsAccess: Bool { access?.allowed == false }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                if !needsAccess && (stage == .welcome || failed) {
                    Button(action: dismiss) {
                        Text("Skip").padding(8).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(DesktopActionAppearance())
                    .padding(.trailing, DesktopStyle.inset)
                    .help("Continue to LipSync without connecting an iPhone")
                }
            }
            .frame(height: 42)

            Spacer(minLength: 0)
            hero
                .frame(width: 324, height: showsClip ? ClipCode.size : 96)
            VStack(spacing: 0) {
                Text(title)
                    .font(.system(size: 26, weight: .semibold))
                    .padding(.top, showsClip ? 18 : 12)
                    .accessibilityAddTraits(.isHeader)
                detail
                    .font(.system(size: 14))
                    .lineSpacing(3)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 380, minHeight: showsClip ? 18 : 40, alignment: .top)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 9)
                VStack(spacing: 8) {
                    if let access, needsAccess, stage == .typing || showsClip {
                        primary(access.openedSettings ? "Open Settings" : "Allow Typing", access.openSettings)
                            .help("Allow LipSync to type at the cursor in other apps")
                            .keyboardShortcut(.defaultAction)
                        if access.openedSettings {
                            Button("Show LipSync in Finder", action: access.revealApp)
                                .buttonStyle(.plain).modifier(DesktopActionAppearance())
                        }
                    }
                    if stage != .typing { actions }
                }
                .frame(minHeight: showsClip ? 28 : 68, alignment: .top)
                .padding(.top, showsClip ? 12 : 20)
            }
            .id(confirmed)
            .id(stage)
            .transition(replace)
            Spacer(minLength: 0)
            Label("No audio or video is stored", systemImage: "lock.fill")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(height: 42)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .smooth(duration: 0.42), value: stage)
        .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: confirmed)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: needsAccess)
        #if LIPSYNC_CLIP_PREVIEW
        .onChange(of: showsClip && !needsAccess, initial: true) {
            if showsClip && !needsAccess { ClipCode.preview.start() } else { ClipCode.preview.stop() }
        }
        .onDisappear { ClipCode.preview.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if showsClip && !needsAccess && ClipCode.preview.networkDenied { ClipCode.preview.start() }
        }
        #endif
    }

    private var replace: AnyTransition {
        guard !reduceMotion else { return .identity }
        let entering = AnyTransition.opacity.combined(with: .offset(y: 5))
        let gathering = !nearby && Self.hasClip && (stage == .found || stage == .preparing)
        return .asymmetric(insertion: entering.animation(.easeOut(duration: 0.26).delay(gathering ? 0.29 : 0.13)),
                           removal: .opacity.animation(.easeIn(duration: 0.13)))
    }

    private var hero: some View {
        ZStack {
            if case let .pairing(code) = stage {
                Text(verbatim: "\(code.prefix(4))  \(code.suffix(4))")
                    .font(.system(size: 34, weight: .medium, design: .rounded))
                    .monospacedDigit().tracking(1)
                    .accessibilityLabel("Pairing code \(code.map(String.init).joined(separator: " "))")
                    .transition(replace)
            } else {
                let color = stage == .found || stage == .preparing || stage == .typing
                ConnectWave(reveal: color ? 1 : 0, gather: displayingCode ? 0 : 1)
                    .frame(width: 324, height: ClipCode.size)
                    .animation(reduceMotion ? nil : .timingCurve(0.38, 0, 0.26, 1, duration: 0.66),
                               value: displayingCode)
                    .transition(replace)
            }
        }
    }

    static var hasClip: Bool { ClipCode.available }

    private var displayingCode: Bool {
        #if LIPSYNC_CLIP_PREVIEW
        showsClip && !needsAccess && ClipCode.preview.symbol != nil && ClipCode.preview.destination == nil
        #else
        showsClip
        #endif
    }

    private var showsClip: Bool {
        !nearby && (stage == .welcome || stage == .searching) && Self.hasClip
    }

    private var failed: Bool { if case .error = stage { true } else { false } }

    private var title: String {
        switch stage {
        case .typing: "Type at cursor"
        case .welcome where showsClip: needsAccess ? "Type at cursor" : "Connect your iPhone"
        case .welcome: "LipSync"
        case .searching: nearby ? "Looking for your iPhone" : "Connect your iPhone"
        case .found: "iPhone found"
        case .pairing where nearby && confirmed: "Finish on your iPhone"
        case .pairing: "Check the code"
        case .preparing: "Preparing lip reading"
        case .error: "Unable to connect"
        }
    }

    private var detail: Text {
        switch stage {
        case .typing:
            Text(access?.settingsError ?? "Allow LipSync in \(TypingAccess.pane)\nto type in other apps.")
        case .welcome where showsClip, .searching where showsClip:
            #if LIPSYNC_CLIP_PREVIEW
            Text(needsAccess ? "Allow LipSync to type in other apps." : ClipCode.preview.instruction)
            #else
            Text("Plug in via USB, then scan and tap **Open**.")
            #endif
        case .welcome:
            Text("Turn silent speech into text on your Mac.\nOpen **LipSync** on your iPhone to begin.")
        case .searching where nearby:
            #if LIPSYNC_CLIP_PREVIEW
            Text("Connecting over Wi-Fi…")
            #else
            Text("Open LipSync and tap **Connect to Mac**.")
            #endif
        case .searching:
            Text("Plug your iPhone into this Mac.\nTap **Use USB** if shown, then **Connect to Mac**.")
        case .found where !nearby && Self.hasClip:
            Text("Allow camera access on your iPhone.\nTap **Connect to Mac** if shown.")
        case .found:
            #if LIPSYNC_CLIP_PREVIEW
            Text("Keep LipSync open on your iPhone.")
            #else
            Text("Open LipSync on your iPhone\nand tap **Connect to Mac**.")
            #endif
        case .pairing where nearby && confirm != nil && !confirmed:
            Text("If the codes match, click **Pair** on this Mac and\ntap **Allow Lip Reading** on your iPhone.")
        case .pairing where nearby && confirmed:
            Text("Tap **Allow Lip Reading** to pair with this Mac.")
        case .pairing:
            Text("If the codes match, tap\n**Allow Lip Reading** on your iPhone.")
        case .preparing:
            Text("Keep LipSync open on your iPhone\nwhile your Mac gets ready.")
        case let .error(message):
            Text(verbatim: message)
        }
    }

    @ViewBuilder private var actions: some View {
        if showsClip {
            #if LIPSYNC_CLIP_PREVIEW
            if !needsAccess && ClipCode.preview.networkDenied {
                primary("Open Settings", ClipCode.preview.openSettings)
            } else if !needsAccess && ClipCode.preview.failed {
                primary("Try Again", ClipCode.preview.start)
            }
            #else
            if !needsAccess {
                alternate.help("Wi-Fi requires the full iPhone app")
            }
            #endif
        } else if stage == .welcome || failed {
            VStack(spacing: 10) {
                primary(failed ? "Try Again" : (nearby ? "Connect Wirelessly" : "Connect via USB"), start)
                    .keyboardShortcut(.defaultAction)
                #if !LIPSYNC_CLIP_PREVIEW
                alternate
                #endif
            }
        } else if case .pairing = stage, nearby, let confirm, !confirmed {
            VStack(spacing: 5) {
                primary("Pair", confirm)
                cancelButton
            }
        } else {
            // Keep Cancel below the old primary target, avoiding accidental
            // cancellation on the second click of a double-click.
            HStack(spacing: 12) {
                cancelButton
                #if !LIPSYNC_CLIP_PREVIEW
                if stage == .searching { alternate }
                #endif
            }
            .frame(height: 68, alignment: .bottom)
        }
    }

    private func primary(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button {
            // A nearby phone might already be waiting for approval when the
            // user double-clicks Connect. Require a fresh click to pair.
            if let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount > 1 { return }
            action()
        } label: {
            Text(title)
                .font(DesktopStyle.fieldLabel)
                .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                .frame(minWidth: 160, minHeight: 36)
                .background(.primary, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var cancelButton: some View {
        Button(action: cancel) {
            Text("Cancel").padding(6).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(DesktopActionAppearance())
        .keyboardShortcut(.cancelAction)
    }

    private var alternate: some View {
        Button(action: switchMode) {
            Text(nearby ? "Use USB" : showsClip ? "Use Wi-Fi with the full app" : "Use Wi-Fi")
                .padding(.horizontal, 6)
                .frame(height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(DesktopActionAppearance())
    }
}

// Keep the moving type on one wave as the devices find each other. A pairing
// code replaces the wave so only the digits to compare are visible.
private struct ConnectWave: View, Animatable {
    nonisolated var reveal: Double
    nonisolated var gather: Double
    nonisolated var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(reveal, gather) }
        set { reveal = newValue.first; gather = newValue.second }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var start = Date.now

    var body: some View {
        ZStack {
            ClipCode()
                .opacity(max(0, 1 - gather / 0.25))
                .accessibilityHidden(gather > 0)
            let seeds = gather > 0 && gather < 1 ? ClipCode.points : []
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || gather == 0)) { clock in
                let time = reduceMotion ? 0 : clock.date.timeIntervalSince(start)
                Canvas { context, size in
                    context.translateBy(x: size.width * 0.5, y: size.height * 0.5)
                    if !seeds.isEmpty { collect(seeds, in: context, time: time) }
                    if gather > 0.45 {
                        if reveal < 1 { digits(in: &context, time: time) }
                        if reveal > 0 { particles(in: &context, time: time) }
                    }
                }
            }
            .accessibilityHidden(true)
        }
        .allowsHitTesting(false)
    }

    private func collect(_ points: [CGPoint], in context: GraphicsContext, time: Double) {
        let dark = scheme == .dark
        let ink = dark ? Color(white: 0.91) : Color(white: 0.15)
        let blue = Color(red: dark ? 0.42 : 0.13, green: dark ? 0.74 : 0.46, blue: 0.94)
        let iris = Color(red: dark ? 0.78 : 0.46, green: dark ? 0.65 : 0.32, blue: 0.94)
        let tint = Gradient(colors: [blue, iris, blue])
        let size = ClipCode.size
        var dots = Path()
        for (index, pixel) in points.enumerated() {
            let u = pixel.x - 0.5, v = pixel.y - 0.5
            let noise = sin(Double(index) * 23.71)
            let progress = max(0, min(1, (gather - 0.18 - 0.04 * noise) / 0.76))
            let arc = progress * (1 - progress)
            let x = 2.34 * u
            let y = 8 * wave(x, time) + (v * 44 + noise * 3) * (1 - x * x)
            let center = CGPoint(x: u * size + (126 * x - u * size) * progress + arc * 32 * v,
                                 y: v * size + (y - v * size) * progress + arc * 32 * sin(6 * x))
            let radius = 1.95 - 1.19 * progress
            dots.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                        width: radius * 2, height: radius * 2))
        }
        var draw = context
        let color = min(1, max(0, (gather - 0.21) * 2.5)) * reveal
        let visibility = min(1, gather / 0.24, (1 - gather) / 0.44)
        draw.opacity = visibility * (1 - color)
        draw.fill(dots, with: .color(ink))
        draw.opacity = visibility * color
        draw.fill(dots, with: .linearGradient(tint, startPoint: CGPoint(x: -100, y: 0),
                                             endPoint: CGPoint(x: 100, y: 0)))
    }

    private var fieldOpacity: Double { min(1, max(0, (gather - 0.45) / 0.52)) }

    private func wave(_ x: Double, _ time: Double) -> Double {
        let phase = 5.2 * x - 1.45 * time + 0.36 * sin(time)
        return (sin(phase) + 0.36 * cos(8.8 * x + 1.2 * time)) * (1 - x * x)
    }

    private func digits(in context: inout GraphicsContext, time: Double) {
        let glyphs = ["0", "1", "8"].map {
            context.resolve(Text(verbatim: $0).font(.system(size: 8, weight: .medium, design: .monospaced)))
        }
        for row in -6...6 {
            let v = Double(row)
            let travel = time * (2.3 * cos(v * 0.61) + 0.4) + 0.4 * sin(1.4 * time + v)
            for column in -21...20 {
                let cell = Double(column) - floor(travel)
                let u = cell + travel
                let x = u / 21
                let seed = sin(cell * 12.9898 + v * 78.233) * 43758.545
                let grain = seed - floor(seed)
                let phase = 6 * x - 1.28 * time
                let envelope = 1 - x * x
                let width = 0.36 + 2.21 * envelope * envelope * (1 + 0.18 * sin(phase * 1.27))
                let band = v / width
                let energy = envelope * exp(-band * band) * (0.76 + 0.2 * grain + 0.21 * cos(phase + v))
                let fringe = grain > 0.78 ? 0.17 * exp(-0.19 * v * v) * envelope : 0
                let opacity = max(energy, fringe)
                guard opacity > 0.02 else { continue }
                let collapse = min(1, max(0, reveal * 1.4 + 0.4 * grain - 0.4))
                let y = (10 * wave(x, time) + v * 7.7 + grain) * (1 - 0.36 * collapse)
                let position = CGPoint(x: u * 6.7 * (1 - 0.09 * collapse), y: y)
                context.opacity = opacity * (1 - collapse) * fieldOpacity
                context.draw(glyphs[grain > 0.89 ? 2 : (grain > 0.45 ? 1 : 0)], at: position)
            }
        }
    }

    private func particles(in context: inout GraphicsContext, time: Double) {
        let dark = scheme == .dark
        let iris = Color(red: dark ? 0.72 : 0.4, green: dark ? 0.67 : 0.25, blue: 1)
        let blue = Color(red: dark ? 0.31 : 0, green: dark ? 0.84 : 0.52, blue: 1)
        let coral = Color(red: 1, green: dark ? 0.66 : 0.39, blue: 0.49)
        for row in -13...13 {
            var points = Path()
            let v = Double(row) / 13
            let travel = time * 3.4 * cos(v * 2.45) + v * 2.57
            for column in -42...41 {
                let u = Double(column) + travel - floor(travel)
                let x = u / 42
                let envelope = 1 - x * x
                let y = 8 * wave(x, time) + (v * 16 + 5 * sin(v * 2.8 + 5 * x - 1.3 * time)) * envelope
                let radius = (0.72 + 0.36 * cos(6.4 * x + v * 4 - time)) * sqrt(envelope)
                let point = CGPoint(x: u * 3.05, y: y)
                points.addEllipse(in: CGRect(x: point.x - radius, y: point.y - radius,
                                            width: radius * 2, height: radius * 2))
            }
            let center = 26 * sin(0.8 * time + v * 2)
            let tint = Gradient(colors: [iris.opacity(0), blue, iris, coral, blue, iris.opacity(0)])
            context.opacity = reveal * (1 - v * v) * fieldOpacity
            context.fill(points, with: .linearGradient(tint, startPoint: CGPoint(x: center - 125, y: 0),
                                                       endPoint: CGPoint(x: center + 125, y: 0)))
        }
    }
}
