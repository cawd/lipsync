import SwiftUI

/// The touch surface reports points inside the safe area. The light itself
/// continues under the status bar and home indicator.
struct ReadingLight: View {
    enum Phase: Equatable {
        case idle
        case holding(at: CGPoint, progress: CGFloat)
        case locked
    }

    let phase: Phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var center = UnitPoint.bottom
    @State private var reach: CGFloat = 0

    private let settled = UnitPoint(x: 0.70, y: 0.79)
    private static let contact: CGFloat = 0.16

    var body: some View {
        GeometryReader { bounds in
            ZStack {
                Color.black
                if reduceMotion {
                    // Only cross-fade between contact and the settled field.
                    switch phase {
                    case .idle: EmptyView()
                    case let .holding(point, _): Field(center: anchor(point, in: bounds), reach: Self.contact)
                    case .locked: Field(center: settled, reach: 1)
                    }
                } else {
                    Field(center: center, reach: reach)
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.14) : nil, value: phase == .locked)
            .animation(reduceMotion ? .easeOut(duration: 0.14) : nil, value: phase == .idle)
            .ignoresSafeArea()
            .onChange(of: phase, initial: true) { old, new in
                follow(from: old, to: new, in: bounds)
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func follow(from old: Phase, to new: Phase, in bounds: GeometryProxy) {
        switch new {
        case .idle:
            let fall = old == .locked
            withAnimation(.smooth(duration: fall ? 0.54 : 0.24)) {
                if fall { center = .bottom }
                reach = 0
            }
        case let .holding(point, progress):
            // Follow the finger directly. Only the initial touch eases in.
            center = anchor(point, in: bounds)
            withAnimation(old == .idle ? .easeOut(duration: 0.14) : nil) {
                let lift = min(1, max(0, progress))
                reach = Self.contact + 0.62 * lift * lift
            }
        case .locked:
            withAnimation(.smooth(duration: 0.44)) {
                center = settled
                reach = 1
            }
        }
    }

    private func anchor(_ point: CGPoint, in bounds: GeometryProxy) -> UnitPoint {
        let insets = bounds.safeAreaInsets
        return UnitPoint(
            x: (point.x + insets.leading) / max(1, bounds.size.width + insets.leading + insets.trailing),
            y: (point.y + insets.top) / max(1, bounds.size.height + insets.top + insets.bottom)
        )
    }

    /// Split the cool highlight away from the iris as the light spreads.
    /// Both gradients settle completely when the gesture ends.
    @Animatable fileprivate struct Field: View {
        var center: UnitPoint
        var reach: CGFloat

        var body: some View {
            if reach > 0 {
                GeometryReader { bounds in
                    let diagonal = hypot(bounds.size.width, bounds.size.height)
                    let radius = diagonal * 1.24 * reach
                    let lift = max(0, (reach - contact) / (1 - contact))
                    let spread = lift * lift
                    let glint = UnitPoint(x: center.x * (1 - spread), y: center.y + 0.20 * spread)
                    let visibility = min(1, reach / contact)

                    RadialGradient(stops: [
                        .init(color: Color(red: 0.21, green: 0.15, blue: 0.46), location: 0),
                        .init(color: Color(red: 0.13, green: 0.09, blue: 0.30), location: 0.22),
                        .init(color: Color(red: 0.04, green: 0.06, blue: 0.17), location: 0.45),
                        .init(color: Color(red: 0.02, green: 0.03, blue: 0.09), location: 0.68),
                        .init(color: .black, location: 1)
                    ], center: center, startRadius: 0, endRadius: radius)
                    .opacity(visibility)

                    RadialGradient(stops: [
                        .init(color: Color(red: 0.26, green: 0.44, blue: 0.79), location: 0),
                        .init(color: Color(red: 0.10, green: 0.36, blue: 0.64).opacity(0.89), location: 0.23),
                        .init(color: Color(red: 0.05, green: 0.30, blue: 0.61).opacity(0.35), location: 0.57),
                        .init(color: .clear, location: 1)
                    ], center: glint, startRadius: 0, endRadius: radius * 0.53)
                    .opacity(visibility * (1 - 0.44 * reach))
                }
            }
        }
    }
}
