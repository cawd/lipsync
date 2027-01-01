import SwiftUI

/// Use the same matte fill and outline before and during the handoff.
struct ReadingPlate<Contour: Shape>: View {
    let shape: Contour
    let active: Bool
    /// Waiting for a face. Uses the active strength in red.
    var seeking = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let lit = active || seeking
        let tint: Color = active ? .accentColor : seeking ? .red : .primary
        let edge = contrast == .increased ? 0.45 : (lit ? 0.20 : 0.09)
        shape.fill(tint.opacity(lit ? 0.055 : 0.025))
            .overlay {
                shape.stroke(tint.opacity(edge), style: StrokeStyle(lineWidth: DesktopStyle.borderWidth,
                                                                    lineJoin: .round))
            }
    }
}

/// The row and the contour share the insertion animation. Only the
/// background stretches, so the text stays sharp throughout the lift.
struct PhraseLift: ViewModifier {
    static let duration = 0.38
    static let motion = Animation.timingCurve(0.32, 0.03, 0.22, 1, duration: duration)
    let landing: Bool
    @State private var lifted = false

    func body(content: Content) -> some View {
        let p: CGFloat = landing && !lifted ? 0 : 1
        content
            .mask { DraftWindow(progress: p) }
            .background {
                if landing {
                    ArrivingPlate(progress: p)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .visualEffect { source, proxy in
                // Start at the reading bar, keeping the last visible
                // baseline aligned for a multi-line draft.
                let extra = max(0, DesktopStyle.plateHeight - proxy.size.height)
                let distance = DesktopStyle.plateSpacing + proxy.size.height + extra / 2
                return source.offset(y: -(1 - p) * distance)
            }
            .onAppear {
                if landing { withAnimation(Self.motion) { lifted = true } }
            }
    }
}

/// Long drafts show the last few lines. Uncover the beginning only as
/// the previous rows move down and make space for it.
private struct DraftWindow: View, Animatable {
    nonisolated var progress: CGFloat
    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    nonisolated static func visibleRect(in rect: CGRect, progress: CGFloat) -> CGRect {
        let hidden = max(0, rect.height - DesktopStyle.maxDraftHeight) * (1 - progress)
        return CGRect(x: rect.minX, y: rect.minY + hidden, width: rect.width, height: rect.height - hidden)
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            if size.height > DesktopStyle.maxDraftHeight, progress < 1 {
                let window = Self.visibleRect(in: CGRect(origin: .zero, size: size), progress: progress)
                let inset = DesktopStyle.rowPadding + 3 * (1 - progress)
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: .bottom)
                        .frame(height: 5)
                    Rectangle()
                }
                .padding(.top, window.minY + inset - 5)
            } else {
                Rectangle()
            }
        }
    }
}

private struct ArrivingPlate: View, Animatable {
    nonisolated var progress: CGFloat
    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let p = min(1, max(0, progress))
        let release = min(1, max(0, (p - 0.92) / 0.08))
        let overflow = DesktopStyle.plateHeight + DesktopStyle.plateSpacing + 6
        GeometryReader { proxy in
            let rect = CGRect(origin: .zero, size: proxy.size)
            let window = DraftWindow.visibleRect(in: rect, progress: p)
            ReadingPlate(shape: Separation(progress: p).path(in: window), active: true)
        }
        // Fade the returning prompt independently of the traveling phrase.
        .mask {
            GeometryReader { proxy in
                let height = proxy.size.height
                let hidden = max(0, height - overflow - 8 - DesktopStyle.maxDraftHeight) * (1 - p)
                let split = (overflow + hidden - 10) / height
                LinearGradient(colors: [.white.opacity(1 - release), .white],
                               startPoint: UnitPoint(x: 0.5, y: split - 0.005),
                               endPoint: UnitPoint(x: 0.5, y: split + 0.005))
            }
            .padding(.top, -overflow)
            .padding(.bottom, -8)
        }
    }
}

private struct Separation: Shape {
    let progress: CGFloat

    func path(in rect: CGRect) -> Path {
        let p = progress
        let extra = max(0, DesktopStyle.plateHeight - rect.height) * (1 - p)
        let pinch: CGFloat = 0.80
        let recoil = min(1, max(0, (p - pinch) / 0.15))
        let strain = p < pinch ? p * 2.4 : 1.92 * (1 - recoil) * cos(recoil * .pi * 1.45)
        let phrase = rect.insetBy(dx: max(DesktopStyle.borderWidth / 2, 1.1 * strain),
                                   dy: -(extra + strain) / 2)
        var outline = Path(roundedRect: phrase, cornerRadius: DesktopStyle.plateRadius, style: .continuous)
        guard p > 0, p < 1 else { return outline }

        // Stretch from the bar at the top as the phrase falls into history.
        let lift = (DesktopStyle.plateSpacing + DesktopStyle.plateHeight) * p
        // Stretch as a single surface before the two sides pull inward.
        let opening = min(1, max(0, (p - 0.10) / 0.20))
        let gap = (DesktopStyle.plateSpacing * p + 8 * sin(p * .pi)) * opening
        if gap < 0.5 {
            let stretched = CGRect(x: phrase.minX, y: phrase.minY - lift, width: phrase.width,
                                   height: phrase.height + lift)
            return Path(roundedRect: stretched, cornerRadius: DesktopStyle.plateRadius, style: .continuous)
        }
        let height = lift - gap + (DesktopStyle.plateHeight - lift + gap) * recoil
        let bar = CGRect(x: rect.minX + DesktopStyle.borderWidth / 2, y: phrase.minY - lift + strain / 2,
                           width: rect.width - DesktopStyle.borderWidth, height: height)
        let radius = min(DesktopStyle.plateRadius, height / 2)
        outline.addRoundedRect(in: bar, cornerSize: CGSize(width: radius, height: radius), style: .continuous)

        let center = rect.midX
        // A small overlap keeps the union seamless at subpixel positions.
        let phraseY = phrase.minY + 0.25
        let barY = bar.maxY - 0.25
        let tension = min(1, p / pinch)
        let pull = max(0, rect.width / 2 - 48) * pow(1 - opening, 2)
        let waist = pull + (6 + 14 * pow(1 - tension, 2)) * min(1, (1 - tension) * 9)
        let spread = waist + 18
        let split = phraseY + (barY - phraseY) * 0.60
        if recoil >= 1 { return outline }

        // Two tangent curves meet at the thinnest part. Once the neck
        // breaks the tips round over and retract into their own edges.
        var neck = Path()
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: center + x, y: y)
        }
        if recoil == 0 {
            neck.move(to: point(-spread, phraseY))
            neck.addCurve(to: point(-waist, split), control1: point(-waist - 7, phraseY),
                          control2: point(-waist, phraseY + (split - phraseY) * 0.55))
            neck.addCurve(to: point(-spread, barY), control1: point(-waist, barY + (split - barY) * 0.55),
                          control2: point(-waist - 7, barY))
            neck.addLine(to: point(spread, barY))
            neck.addCurve(to: point(waist, split), control1: point(waist + 7, barY),
                          control2: point(waist, barY + (split - barY) * 0.55))
            neck.addCurve(to: point(spread, phraseY), control1: point(waist, phraseY + (split - phraseY) * 0.55),
                          control2: point(waist + 7, phraseY))
            neck.closeSubpath()
        } else {
            lobe(from: phraseY)
            lobe(from: barY)
        }
        func lobe(from y: CGFloat) {
            let tip = y + (split - y) * (1 - recoil)
            let handle = min(7, 16 * recoil)
            neck.move(to: point(-spread, y))
            neck.addCurve(to: point(0, tip), control1: point(-7, y), control2: point(-handle, tip))
            neck.addCurve(to: point(spread, y), control1: point(handle, tip), control2: point(7, y))
            neck.closeSubpath()
        }
        return outline.union(neck, eoFill: true)
    }
}
