import SwiftUI

/// Part of a Mac keyboard with the shortcut's keys raised.
struct KeyboardArt: View {
    let map: KeyboardMap
    let size: CGSize
    let down: Bool
    var staggered = false
    let still: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let palette = SetupPalette(scheme, contrast)
        let f = map.framing(in: size)
        let gap = max(3, f.unit * 0.11)
        func rect(_ key: KeyboardMap.Key) -> CGRect {
            CGRect(x: f.origin.x + key.frame.minX * f.unit, y: f.origin.y + key.frame.minY * f.unit,
                   width: key.frame.width * f.unit, height: key.frame.height * f.unit).insetBy(dx: gap / 2, dy: gap / 2)
        }
        let focus = map.focus
        let center = CGPoint(x: f.origin.x + focus.midX * f.unit, y: f.origin.y + focus.midY * f.unit)
        let reach = CGSize(width: max(size.width * 0.62, focus.width * f.unit * 0.75),
                           height: max(size.height * 0.75, focus.height * f.unit * 0.8))
        return ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                let ink = palette.dark ? Color.white : .black
                let radius = f.unit * 0.17
                for key in map.keys where key.order == nil && key.frame.intersects(f.visible) {
                    let r = rect(key)
                    let shape = Path(roundedRect: r, cornerRadius: radius, style: .continuous)
                    // Keys between those of the shortcut, like command, read more clearly.
                    let beside = map.pressed.filter { $0.frame.minY == key.frame.minY }
                    let between = beside.contains { $0.frame.maxX <= key.frame.minX }
                        && beside.contains { $0.frame.minX >= key.frame.maxX }
                    let lift = between ? 1.3 : 1.0
                    context.fill(shape, with: .color(ink.opacity((palette.dark ? 0.045 : 0.045) * lift)))
                    context.stroke(shape, with: .color(ink.opacity(palette.strong ? 0.3 : 0.08 * lift)), lineWidth: 0.75)
                    let legend: String
                    switch key.kind {
                    case .modifier(let symbol, _): legend = symbol
                    case .space: legend = ""
                    default: legend = key.label
                    }
                    guard !legend.isEmpty, f.unit >= 20, r.midX > 10, r.midX < size.width - 10 else { continue }
                    let text = Text(verbatim: legend).font(.system(size: f.unit * 0.27))
                        .foregroundStyle(ink.opacity(palette.strong ? 0.6 : between ? 0.42 : palette.dark ? 0.3 : 0.36))
                    context.draw(text, at: CGPoint(x: r.midX, y: r.midY))
                }
            }
            .mask {
                EllipticalGradient(stops: [.init(color: .black, location: 0.4), .init(color: .clear, location: 1)])
                    .frame(width: reach.width * 2, height: reach.height * 2)
                    .position(center)
            }
            ForEach(map.pressed) { key in
                let r = rect(key)
                let label = key.kind == .space ? map.spaceLabel(in: f.visible) * f.unit - gap / 2 : r.width / 2
                // A real press lands at once. Only the demonstration rolls through the keys.
                let delay = staggered ? 0.08 * Double(key.order ?? 0) : 0
                RaisedKey(key: key, unit: f.unit, size: r.size, labelX: label, down: down, still: still,
                          palette: palette)
                    .animation(still ? SetupMotion.fade
                               : down ? .spring(response: staggered ? 0.24 : 0.16, dampingFraction: 0.9).delay(delay)
                               : .spring(response: 0.3, dampingFraction: 0.8), value: down)
                    .position(x: r.midX, y: r.midY)
            }
        }
        .frame(width: size.width, height: size.height)
    }
}

private struct RaisedKey: View {
    let key: KeyboardMap.Key
    let unit: CGFloat
    let size: CGSize
    let labelX: CGFloat
    let down: Bool
    let still: Bool
    let palette: SetupPalette

    var body: some View {
        let dark = palette.dark
        let shape = RoundedRectangle(cornerRadius: unit * 0.18, style: .continuous)
        let sunk = down && !still
        let ink = dark ? Color.white : Color(white: 0.12)
        let lit = dark ? Color(red: 0.56, green: 0.74, blue: 1) : Color(red: 0.1, green: 0.4, blue: 0.95)
        ZStack {
            shape.fill(LinearGradient(colors: dark ? [Color(white: 0.24), Color(white: 0.19)]
                                                   : [.white, Color(white: 0.965)],
                                      startPoint: .top, endPoint: .bottom))
                .shadow(color: .black.opacity(dark ? 0.5 : 0.14), radius: sunk ? 0.5 : 1, y: sunk ? 0.25 : 1)
                .shadow(color: .black.opacity((dark ? 0.4 : 0.12) * (sunk ? 0.3 : 1)),
                        radius: unit * (sunk ? 0.04 : 0.14), y: unit * (sunk ? 0.02 : 0.1))
            // Pressed, the face sits a little deeper and takes a faint tint.
            ZStack {
                shape.fill(LinearGradient(colors: dark ? [Color(white: 0.18), Color(white: 0.2)]
                                                       : [Color(white: 0.925), Color(white: 0.95)],
                                          startPoint: .top, endPoint: .bottom))
                shape.fill(Color(red: 0.25, green: 0.52, blue: 1).opacity(dark ? 0.1 : 0.06))
            }
            .opacity(down ? 1 : 0)
            shape.strokeBorder(dark ? Color.white.opacity(palette.strong ? 0.5 : 0.1)
                                    : Color.black.opacity(palette.strong ? 0.5 : 0.12), lineWidth: 0.75)
            if dark {
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.14), .clear],
                                                  startPoint: .top, endPoint: .center), lineWidth: 1)
                    .opacity(down ? 0.4 : 1)
            }
            if palette.strong {
                shape.strokeBorder(lit, lineWidth: 1.5).opacity(down ? 1 : 0)
            }
            legend(ink).opacity(down ? 0 : 1)
            legend(lit).opacity(down ? 1 : 0)
        }
        .frame(width: size.width, height: size.height)
        // Sink by the same distance on every side, however wide the key.
        .scaleEffect(x: sunk ? 1 - inset / max(size.width, 1) : 1, y: sunk ? 1 - inset / max(size.height, 1) : 1)
        .offset(y: sunk ? max(1, unit * 0.03) : 0)
    }

    private var inset: CGFloat { max(1.5, unit * 0.05) }

    @ViewBuilder private func legend(_ ink: Color) -> some View {
        switch key.kind {
        case .modifier(let symbol, let name):
            let right = key.frame.minX > KeyboardMap.width / 2
            let named = unit >= 40
            ZStack {
                Text(verbatim: symbol)
                    .font(.system(size: unit * (named ? 0.3 : 0.4), weight: .medium))
                    .foregroundStyle(ink.opacity(0.92))
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: named ? (right ? .topLeading : .topTrailing) : .center)
                if named {
                    Text(verbatim: name)
                        .font(.system(size: max(8, unit * 0.165), weight: .medium))
                        .foregroundStyle(ink.opacity(0.72))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: right ? .bottomTrailing : .bottomLeading)
                }
            }
            .padding(.horizontal, unit * 0.1)
            .padding(.vertical, unit * 0.1)
        case .space:
            Text("space")
                .font(.system(size: max(9, unit * 0.24), weight: .medium))
                .foregroundStyle(ink.opacity(0.92))
                .fixedSize()
                .position(x: labelX, y: size.height / 2)
        default:
            Text(verbatim: key.label)
                .font(.system(size: max(9, unit * 0.36), weight: .medium))
                .foregroundStyle(ink.opacity(0.92))
        }
    }
}

/// The iPhone app's reading screen, with its soft light under a finger.
struct TouchArt: View {
    let metrics: FirstUseMetrics
    let down: Bool
    let moving: Bool
    let still: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var clock = WaveClock()
    @State private var ticking = false

    var body: some View {
        let palette = SetupPalette(scheme, contrast)
        let (w, top) = metrics.phone
        ZStack {
            let phone = SilverPhone(width: w)
            SilverPhoneFrame(phone: phone, palette: palette) {
                screen(phone, visible: max(0, min(phone.glass.height, metrics.stage.height - top - phone.inset)),
                       dark: palette.dark)
            }
            .position(x: metrics.stage.width / 2, y: top + phone.height / 2)
        }
        .frame(width: metrics.stage.width, height: metrics.stage.height)
        .task(id: moving) {
            clock.run(moving)
            if moving { ticking = true; return }
            // Keep drawing until the wave has coasted to a stop.
            do { try await Task.sleep(for: .seconds(WaveClock.ease)) } catch { return }
            ticking = false
        }
        .accessibilityHidden(true)
    }

    private func screen(_ phone: SilverPhone, visible: CGFloat, dark: Bool) -> some View {
        let w = phone.width, full = phone.glass, inner = full.width
        let touch = CGPoint(x: inner / 2, y: visible * 0.7)
        let wave = inner * 0.7
        return ZStack(alignment: .topLeading) {
            (dark ? Color.black : .white)
            TouchLight(level: down ? 1 : 0, rest: 0.45, screen: full, touch: touch, dark: dark, still: still)
                .animation(still ? SetupMotion.fade : .easeInOut(duration: down ? 0.5 : 0.6), value: down)
            if w >= 110 {
                HStack(spacing: w * 0.02) {
                    Image(systemName: "laptopcomputer")
                    Text("Connected")
                }
                .font(.system(size: w * 0.05, weight: .medium))
                .foregroundStyle((dark ? Color.white : Color(white: 0.12)).opacity(0.85))
                .position(x: inner / 2, y: w * 0.22)
            }
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !ticking)) { time in
                WaveArt(time: clock.time(at: time.date), energy: down ? 1 : 0, dark: dark)
                    .animation(still ? SetupMotion.fade : .easeInOut(duration: 0.5), value: down)
            }
            .frame(width: wave, height: wave * 0.36)
            .position(x: inner / 2, y: max(w * 0.42, visible * 0.36))
        }
        .frame(width: inner, height: visible, alignment: .topLeading)
    }
}

/// Keeps the wave where it stopped, and eases its speed in and out.
@MainActor private final class WaveClock {
    static let ease = 0.8
    private var banked = 2.0
    private var since = Date.now
    private var from = 0.0
    private var to = 0.0

    func run(_ on: Bool) {
        let target = on ? 1.0 : 0.0
        guard target != to else { return }
        let now = Date.now
        banked = time(at: now)
        from = speed(after: now.timeIntervalSince(since))
        to = target
        since = now
    }

    private var ramp: Double { Self.ease * abs(to - from) }

    private func speed(after t: Double) -> Double {
        ramp > 0 && t < ramp ? from + (to - from) * max(0, t) / ramp : to
    }

    func time(at date: Date) -> Double {
        let t = max(0, date.timeIntervalSince(since))
        let eased = min(t, ramp)
        return banked + eased * (from + speed(after: eased)) / 2 + (t - eased) * to
    }
}

/// The colors and falloff of the iPhone's reading light
/// (Mobile/src/theme/index.ts and Mobile/src/motion/light.ts).
private struct TouchLight: View, Animatable {
    nonisolated var level: Double
    let rest: Double
    let screen: CGSize
    let touch: CGPoint
    let dark: Bool
    let still: Bool

    nonisolated var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    private typealias Stop = (Double, Double, Double, Double, Double)
    private static let darkField: [Stop] = [(0, 0.21, 0.15, 0.46, 1), (0.22, 0.13, 0.09, 0.3, 1),
                                            (0.45, 0.04, 0.06, 0.17, 1), (0.68, 0.02, 0.03, 0.09, 1), (1, 0, 0, 0, 1)]
    private static let darkGlint: [Stop] = [(0, 0.26, 0.44, 0.79, 1), (0.23, 0.1, 0.36, 0.64, 0.89),
                                            (0.57, 0.05, 0.3, 0.61, 0.35), (1, 0.05, 0.3, 0.61, 0)]
    private static let lightField: [Stop] = [(0, 0.8, 0.74, 1, 1), (0.22, 0.86, 0.83, 1, 1),
                                             (0.45, 0.92, 0.92, 1, 1), (0.68, 0.96, 0.96, 1, 1), (1, 1, 1, 1, 1)]
    private static let lightGlint: [Stop] = [(0, 0.62, 0.82, 1, 1), (0.23, 0.7, 0.87, 1, 0.89),
                                             (0.57, 0.78, 0.91, 1, 0.35), (1, 0.78, 0.91, 1, 0)]

    var body: some View {
        let level = min(1, max(0, level))
        Canvas { context, size in
            let bounds = Path(CGRect(origin: .zero, size: size))
            func glow(_ gradient: Gradient, _ radius: CGFloat, _ opacity: Double) {
                var layer = context
                layer.opacity = opacity
                layer.fill(bounds, with: .radialGradient(gradient, center: touch, startRadius: 0, endRadius: radius))
            }
            func gradient(_ stops: [Stop]) -> Gradient {
                Gradient(stops: stops.map { .init(color: Color(red: $0.1, green: $0.2, blue: $0.3, opacity: $0.4),
                                                  location: $0.0) })
            }
            let strength = rest + (1 - rest) * level
            let reach = 0.16 * (still ? 1.5 : 1.1 + 0.8 * level)
            let radius = hypot(screen.width, screen.height) * 1.24 * reach
            glow(gradient(dark ? Self.darkField : Self.lightField), radius, strength)
            glow(gradient(dark ? Self.darkGlint : Self.lightGlint), radius * 0.62, strength * (1 - 0.44 * reach))

            // A soft pad of light with no hard edge.
            let core = dark ? Color(red: 0.42, green: 0.62, blue: 1) : Color(red: 0.36, green: 0.6, blue: 1)
            let r = screen.width * (still ? 0.13 : 0.1 + 0.05 * level)
            let peak = (dark ? 0.55 : 0.6) * (0.35 + 0.65 * level)
            let stops = (0...12).map { i -> Gradient.Stop in
                let u = Double(i) / 12 * 2.4
                let body = exp(-u * u * 1.3) * 0.9
                let bloom = dark ? 0 : exp(-u * u * 0.3) * 0.3
                let fade = i == 12 ? 0 : min(1, (2.4 - u) / 0.8)
                return .init(color: core.opacity(min(1, (body + bloom) * peak) * fade), location: Double(i) / 12)
            }
            glow(Gradient(stops: stops), r * 2.4, 1)
        }
    }
}

/// A small drawing of the iPhone's particle wave.
private struct WaveArt: View, Animatable {
    let time: Double
    nonisolated var energy: Double
    let dark: Bool

    nonisolated var animatableData: Double {
        get { energy }
        set { energy = newValue }
    }

    var body: some View {
        Canvas { context, size in
            let phase = 1.68 * time + 0.3 * sin(0.9 * time)
            let a = 0.1 + 0.18 * energy
            let k = size.width / 3.0
            let violet = dark ? (0.58, 0.43, 1.0) : (0.5, 0.4, 1.0)
            let ice = dark ? (0.18, 0.69, 1.0) : (0.3, 0.55, 1.0)
            let peach = dark ? (1.0, 0.45, 0.36) : (0.95, 0.45, 0.7)
            let core = dark ? (0.89, 0.98, 1.0) : (0.42, 0.4, 0.95)
            func mix(_ p: (Double, Double, Double), _ q: (Double, Double, Double), _ t: Double) -> (Double, Double, Double) {
                (p.0 + (q.0 - p.0) * t, p.1 + (q.1 - p.1) * t, p.2 + (q.2 - p.2) * t)
            }
            func smooth(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
                let t = min(1, max(0, (x - e0) / (e1 - e0)))
                return t * t * (3 - 2 * t)
            }
            if dark { context.blendMode = .plusLighter }
            let rows = 9, steps = 36
            for row in -rows...rows {
                let v = Double(row) / Double(rows)
                var strand = Path()
                var stops = [Gradient.Stop]()
                for step in 0...steps {
                    let u = Double(step) / Double(steps)
                    let x = -1.5 + 3 * u
                    let envelope = exp(-0.91 * x * 0.91 * x) * (1 - 0.71 * smooth(1.04, 1.66, abs(x)))
                    let crest = 4.1 * x - phase + 2.7 * v
                    let curl = 6.6 * x + 0.79 * phase - 3.8 * v
                    let y = envelope * ((0.2 + 0.18 * a) * v + (0.068 + 0.345 * a) * sin(crest)
                                        + (0.026 + 0.087 * a) * cos(curl))
                    let p = CGPoint(x: size.width / 2 + x * k, y: size.height / 2 + y * k * 1.1)
                    if step == 0 { strand.move(to: p) } else { strand.addLine(to: p) }
                    guard step % 3 == 0 else { continue }
                    let weight = (1 - smooth(0.6, 1.45, abs(x))) * (1 - 0.85 * smooth(0.4, 1.1, abs(v)))
                    let focus = (0.52 + 0.48 * cos(3.2 * x - 1.87 * v - 0.95 * phase)) * 0.51
                        + (0.5 + 0.5 * cos(crest)) * 0.49
                    var c = mix(violet, ice, 0.5 + 0.5 * sin(1.7 * x - 2.7 * v - 0.83 * phase))
                    c = mix(c, peach, smooth(0.87, 1, 0.5 + 0.5 * sin(2.5 * x + 2.8 * v + 0.52 * phase)))
                    c = mix(c, core, 0.85 * smooth(0.54, 1, focus))
                    let alpha = min(1, (0.3 + 0.6 * focus) * weight * (dark ? 0.75 : 1.15))
                    stops.append(.init(color: Color(red: c.0, green: c.1, blue: c.2, opacity: alpha), location: u))
                }
                let shading = GraphicsContext.Shading.linearGradient(Gradient(stops: stops), startPoint: .zero,
                                                                     endPoint: CGPoint(x: size.width, y: 0))
                let d = max(0.8, k * 0.035)
                context.stroke(strand, with: shading,
                               style: StrokeStyle(lineWidth: d, lineCap: .round, dash: [0.01, d * 1.7],
                                                  dashPhase: CGFloat(time * 6 * cos(2.45 * v) + Double(row))))
            }
        }
    }
}
