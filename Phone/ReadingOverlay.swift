import SwiftUI

/// Stay legible even if the thumb covers the gesture hint.
struct SharingStatus: View {
    let camera: Camera

    var body: some View {
        HStack(spacing: 6) {
            if camera.sharing {
                Circle().fill(Color(red: 1, green: 0.48, blue: 0.4))
                    .frame(width: 6, height: 6)
            }
            Text(camera.sharing ? "Sharing images" : "Image sharing paused")
                .font(.footnote)
                .foregroundStyle(.white.opacity(camera.sharing ? 0.88 : 0.62))
        }
        .allowsHitTesting(false)
    }
}

/// The reader revises a full draft at a time. Keep the start just below
/// the wave for short phrases and follow the latest line as they grow.
struct LiveCaption: View {
    let camera: Camera
    var centered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            Text(verbatim: camera.caption)
                .font(.title2.weight(.medium))
                .lineSpacing(3)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 28)
                .padding(.vertical, 12)
                .contentTransition(.identity)
                .opacity(camera.caption.isEmpty ? 0 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: camera.caption.isEmpty)
        }
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(centered ? .center : .top, for: .alignment)
        .scrollIndicators(.hidden)
        .scrollDisabled(true)
        .mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: .bottom).frame(height: 12)
                Color.white
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(camera.caption.isEmpty)
    }
}

struct ReadingGuide: View {
    let camera: Camera
    var availableHeight: CGFloat = 0
    @State private var raised = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    private var title: String {
        if camera.link == .finishing { return "Transcribing…" }
        if !camera.tracked { return "Face the camera" }
        switch camera.input {
        case .idle: return "Hold anywhere to read"
        case .holding: return "Slide up to lock"
        case .locked: return "Tap anywhere to stop"
        case .disabled: return "Finishing…"
        }
    }

    private var lift: CGFloat {
        if case .holding(_, let progress) = camera.light { return progress }
        return 0
    }

    var body: some View {
        VStack(spacing: 11) {
            Group {
                switch camera.input {
                case .holding:
                    Image(systemName: "chevron.up")
                        .offset(y: reduceMotion ? 0 : -12 * lift)
                case .locked: Image(systemName: "lock.fill")
                default: Color.clear.frame(width: 1, height: 1)
                }
            }
            .frame(height: 20)
            .font(.body.weight(.semibold))
            .accessibilityHidden(true)
            Text(title)
                .font(.body.weight(.medium))
                .contentTransition(.identity)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white.opacity(camera.input == .idle ? 0.78 : 0.96))
        }
        .frame(minHeight: 56)
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
        .padding(.bottom, raised ? min(108, availableHeight * 0.14) : 0)
        .animation(reduceMotion ? nil : .smooth(duration: 0.20), value: raised)
        .onChange(of: camera.input) { _, mode in
            // If the thumb lands on the hint, lift it clear once. Keep
            // that position through the swipe so it never chases a finger.
            if mode == .holding, case .holding(let point, _) = camera.light {
                raised = availableHeight > 0 && point.y > availableHeight - 178
            } else {
                raised = false
            }
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: camera.input) { old, new in
            old == .holding && new == .locked
        }
        .allowsHitTesting(voiceOver)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(camera.input == .idle ? "Start hands-free reading" :
                            camera.input == .locked ? "Stop reading" : title)
        .accessibilityAddTraits(camera.input == .disabled ? [] : .isButton)
        .accessibilityAction { camera.toggleHandsFree() }
    }
}
