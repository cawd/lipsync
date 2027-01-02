import SwiftUI

/// The empty History while an iPhone is connected: two ways to start.
struct FirstUseView: View {
    let stage: FirstUseStage
    /// Nil leaves only the iPhone.
    let shortcut: HoldShortcut?
    /// Height under a resting status box. The cards keep it while a draft grows.
    let room: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var shown = false
    @State private var demo: FirstUseStage.Source?
    @State private var map: KeyboardMap?
    @State private var rested = false
    @State private var tried = false

    private var succeeded: Bool { stage == .success }

    var body: some View {
        GeometryReader { bounds in
            let m = FirstUseMetrics(size: CGSize(width: bounds.size.width, height: FirstUseMetrics.height(available: bounds.size.height, room: room)),
                                    cards: shortcut == nil ? 1 : 2, resting: room)
            ZStack(alignment: .top) {
                HStack(spacing: FirstUseMetrics.gap) {
                    if let shortcut {
                        card(.mac, m, title: "Hold on your Mac", detail: "Works in any app",
                             spoken: "Hold \(shortcut.label) on your Mac. Works in any app.") {
                            if let map {
                                KeyboardArt(map: map, size: m.stage,
                                            down: stage.holds(.mac) || (demo == .mac && stage == .idle),
                                            staggered: stage == .idle, still: reduceMotion)
                            }
                        }
                        .modifier(entrance(0))
                    }
                    card(.phone, m, title: "Hold on your iPhone", detail: "Press anywhere on the screen",
                         spoken: "Hold on your iPhone. Press anywhere on the screen.") {
                        TouchArt(metrics: m, down: stage.holds(.phone) || (demo == .phone && stage == .idle),
                                 moving: !reduceMotion && !(stage == .idle && rested), still: reduceMotion)
                    }
                    .modifier(entrance(shortcut == nil ? 0 : 0.1))
                }
                .compositingGroup()
                .blur(radius: succeeded && !reduceMotion ? 5 : 0)
                .opacity(succeeded ? (shortcut == nil || reduceMotion ? 0.2 : scheme == .dark ? 0.4 : 0.45) : 1)
                .accessibilityHidden(succeeded)

                ZStack {
                    if shortcut != nil {
                        ChoiceBadge(size: m.badge, shown: stage.offersChoice)
                            .modifier(entrance(0.25))
                    }
                    SuccessBadge(size: m.badge, succeeded: succeeded)
                }
                .position(x: m.width / 2, y: m.stage.height / 2)
            }
            .frame(width: m.width, height: m.height)
            .padding(.top, max(0, (max(room, bounds.size.height) - m.height) / 2))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .animation(reduceMotion ? SetupMotion.fade : .easeOut(duration: 0.3), value: stage)
        .onAppear { shown = true }
        .onChange(of: succeeded) {
            if succeeded { AccessibilityNotification.Announcement("Success").post() }
        }
        .onChange(of: shortcut, initial: true) {
            map = shortcut.map { KeyboardMap(codes: $0.keys, name: $0.keyName, legend: HoldShortcut.legend) }
        }
        .task(id: DemoRun(on: stage == .idle && !reduceMotion, keys: shortcut != nil)) {
            demo = nil
            rested = false
            if stage != .idle { tried = true }
            guard stage == .idle, !reduceMotion else { return }
            do {
                // After a failed try, leave time to read what happened.
                try await Task.sleep(for: .seconds(tried ? 2.5 : 1.1))
                // A few rounds teach the gesture. Then the cards rest.
                for _ in 0..<3 {
                    for device in shortcut == nil ? [.phone] : [FirstUseStage.Source.mac, .phone] {
                        demo = device
                        try await Task.sleep(for: .seconds(1.3))
                        demo = nil
                        try await Task.sleep(for: .seconds(0.5))
                    }
                    try await Task.sleep(for: .seconds(2.4))
                }
                rested = true
            } catch {}
        }
    }

    private struct DemoRun: Equatable { let on: Bool, keys: Bool }

    private func entrance(_ delay: Double) -> Entrance {
        Entrance(shown: shown, delay: delay, still: reduceMotion)
    }

    private func card(_ device: FirstUseStage.Source, _ m: FirstUseMetrics, title: String, detail: String,
                      spoken: String, @ViewBuilder art: () -> some View) -> some View {
        let palette = SetupPalette(scheme, contrast)
        let lit = stage.source == device
        return VStack(spacing: 0) {
            ZStack {
                palette.stage
                EllipticalGradient(colors: [Color.primary.opacity(palette.dark ? 0.04 : 0.025), .clear],
                                   center: UnitPoint(x: 0.5, y: 0.6), endRadiusFraction: 0.7)
                art()
            }
            .frame(width: m.stage.width, height: m.stage.height)
            .clipped()
            VStack(spacing: 3) {
                Text(verbatim: title)
                    .font(.system(size: m.compact ? 13 : 15, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(verbatim: detail)
                    .font(.system(size: m.compact ? 11.5 : 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, m.compact ? 8 : 12)
            .frame(width: m.card, height: m.caption)
            .background(palette.panel)
            .overlay(alignment: .top) { Rectangle().fill(palette.hairline).frame(height: 1) }
        }
        .clipShape(DesktopStyle.surface)
        .overlay {
            DesktopStyle.surface.strokeBorder(Color.primary.opacity(palette.strong ? 0.45 : 0.1),
                                              lineWidth: DesktopStyle.borderWidth)
            DesktopStyle.surface.strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1.25)
                .opacity(lit ? 1 : 0)
        }
        .compositingGroup()
        .opacity(stage.dims(device) ? 0.4 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }
}

private struct Entrance: ViewModifier {
    let shown: Bool
    let delay: Double
    let still: Bool
    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || still ? 0 : 10)
            .animation(still ? SetupMotion.fade : .easeOut(duration: 0.55).delay(0.2 + delay), value: shown)
    }
}

/// "or" between the cards, until a reading starts.
private struct ChoiceBadge: View {
    let size: CGFloat
    let shown: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let palette = SetupPalette(scheme, contrast)
        ZStack {
            Circle().fill(palette.stage).padding(-4)
            Circle().fill(palette.dark ? Color(white: 0.18) : .white)
            Circle().strokeBorder(Color.primary.opacity(palette.strong ? 0.45 : 0.12), lineWidth: 0.75)
            Text("or").font(.system(size: size * 0.36)).foregroundStyle(.secondary)
        }
        .frame(width: size, height: size)
        .compositingGroup()
        .scaleEffect(shown || reduceMotion ? 1 : 0.7)
        .opacity(shown ? 1 : 0)
        // Leave quickly, and return once the cards have settled.
        .animation(reduceMotion ? SetupMotion.fade
                   : shown ? .easeOut(duration: 0.3).delay(0.15) : .easeOut(duration: 0.15), value: shown)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("or")
        .accessibilityHidden(!shown)
    }
}

/// A check in the same spot after the first phrase.
private struct SuccessBadge: View {
    let size: CGFloat
    let succeeded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let full = size * 1.5
        let side = succeeded || reduceMotion ? full : size
        let green = Color(red: 0.19, green: 0.78, blue: 0.35)
        ZStack {
            Circle().fill(green)
            CheckMark()
                .trim(from: 0, to: succeeded || reduceMotion ? 1 : 0)
                .stroke(.white, style: StrokeStyle(lineWidth: side * 0.085, lineCap: .round, lineJoin: .round))
                .frame(width: side * 0.42, height: side * 0.42)
                .opacity(succeeded ? 1 : 0)
                .animation(reduceMotion ? SetupMotion.fade : .easeOut(duration: 0.35).delay(0.12), value: succeeded)
        }
        .frame(width: side, height: side)
        .background {
            Circle().fill(green.opacity(scheme == .dark ? 0.35 : 0.25)).blur(radius: 14)
        }
        .opacity(succeeded ? 1 : 0)
        .animation(reduceMotion ? SetupMotion.fade : .easeOut(duration: 0.15), value: succeeded)
        .overlay(alignment: .top) {
            Text("Success")
                .font(.system(size: size < 34 ? 14 : 16, weight: .semibold))
                .fixedSize()
                .offset(y: side + 12 + (succeeded || reduceMotion ? 0 : 6))
                .opacity(succeeded ? 1 : 0)
                .animation(reduceMotion ? SetupMotion.fade : .easeOut(duration: 0.3).delay(0.15), value: succeeded)
        }
        .animation(reduceMotion ? SetupMotion.fade : .spring(response: 0.4, dampingFraction: 0.68), value: succeeded)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Success")
        .accessibilityHidden(!succeeded)
    }
}

private struct CheckMark: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.minX + r.width * 0.06, y: r.minY + r.height * 0.54))
            p.addLine(to: CGPoint(x: r.minX + r.width * 0.37, y: r.minY + r.height * 0.84))
            p.addLine(to: CGPoint(x: r.minX + r.width * 0.95, y: r.minY + r.height * 0.18))
        }
    }
}
