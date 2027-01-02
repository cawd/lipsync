import SwiftUI

/// The iPhone at the leading edge of the status box.
struct StatusBoxArt: View {
    var narrow = false
    var muted = false
    var badge: String? = nil
    var connected = false
    /// Shows the wave alone, before a first reading.
    var wave = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let palette = SetupPalette(scheme, contrast)
        let width: CGFloat = narrow ? 72 : 104
        let phone: CGFloat = narrow ? 48 : 60
        GeometryReader { bounds in
            let stage = bounds.size.height
            ZStack {
                if wave {
                    SetupSwarm(deepened: !palette.dark)
                        .frame(width: width * 0.54, height: width * 0.4)
                        .saturation(muted ? 0 : 1)
                        .opacity(muted ? 0.4 : 1)
                        .animation(.easeInOut(duration: 0.3), value: muted)
                } else {
                    PhoneArt(pose: PhonePose(width: phone, x: width / 2, top: 14), stage: stage,
                             tone: muted ? .muted : .vivid) { w, _ in
                        Group {
                            if muted {
                                SetupSwarm(ink: .primary.opacity(0.14)).frame(width: w * 0.68, height: w * 0.48)
                            } else {
                                SetupIcon(size: w * 0.5)
                            }
                        }
                        .frame(maxHeight: .infinity)
                        .padding(.top, 6)
                    }
                    if let badge {
                        SetupBadge(symbol: badge, tint: connected ? .green : nil)
                            .scaleEffect(0.7)
                            .position(x: width / 2 + phone / 2 - 2, y: stage - 20)
                            .transition(.opacity)
                    }
                }
            }
            .frame(width: width, height: stage)
        }
        .frame(width: width)
        .background(palette.stage)
        .clipped()
        .overlay(alignment: .trailing) { Rectangle().fill(palette.hairline).frame(width: 1) }
        .accessibilityHidden(true)
    }
}

/// Frames a connected or preparing status like the disconnected card.
struct StatusBoxRow<Content: View>: View {
    let art: (Bool) -> StatusBoxArt
    @ViewBuilder let content: Content
    @State private var narrow = false

    var body: some View {
        HStack(spacing: 0) {
            art(narrow)
            HStack(spacing: 14) { content }
                .font(.system(size: 14))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, narrow ? 12 : 16)
                .padding(.vertical, DesktopStyle.rowPadding)
        }
        .frame(maxWidth: .infinity, minHeight: DesktopStyle.plateHeight)
        .fixedSize(horizontal: false, vertical: true)
        .clipShape(DesktopStyle.surface)
        .onGeometryChange(for: Bool.self) { $0.size.width < 440 } action: { narrow = $0 }
        // Fill the whole box, over the panel's own padding.
        .padding(.horizontal, -DesktopStyle.inset)
        .padding(.vertical, -DesktopStyle.rowPadding)
    }
}

/// The status above the first-use cards.
struct FirstUseHint: View {
    let prompt: FirstUsePrompt
    var body: some View {
        ZStack(alignment: .leading) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: prompt.title).font(.system(size: 15, weight: .semibold))
                if let detail = prompt.detail {
                    Text(verbatim: detail).font(.system(size: 13)).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .id(prompt)
            .transition(Self.swap)
        }
    }

    /// The old content leaves before the new arrives, so text never overlaps.
    static var swap: AnyTransition {
        .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.22).delay(0.08)),
                    removal: .opacity.animation(.easeIn(duration: 0.12)))
    }
}

/// "Hold ⌃ ⌥ Space to start", with one key for each part of the shortcut.
struct ShortcutHint: View {
    let shortcut: HoldShortcut?
    let change: () -> Void

    var body: some View {
        Group {
            if let shortcut {
                ViewThatFits(in: .horizontal) {
                    line(shortcut, tail: true)
                    line(shortcut, tail: false)
                    line(shortcut, tail: false, joined: true)
                }
            } else {
                Text("Hold the iPhone screen to read")
            }
        }
        .font(.system(size: 15, weight: .medium))
        .animation(nil, value: shortcut)
    }

    private func line(_ shortcut: HoldShortcut, tail: Bool, joined: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text("Hold")
            Button(action: change) {
                HStack(spacing: 4) {
                    ForEach(Array((joined ? [shortcut.label] : Self.keys(shortcut)).enumerated()), id: \.offset) { _, key in
                        StatusKey(key: key)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(SetupPressStyle())
            .accessibilityLabel("Change shortcut")
            .accessibilityValue(shortcut.label)
            .help("Change keyboard shortcut")
            if tail { Text("to start") }
        }
        .fixedSize()
    }

    static func keys(_ shortcut: HoldShortcut) -> [String] {
        guard shortcut.loneModifier == nil else { return [shortcut.label] }
        let modifiers = shortcut.label.prefix { "⌃⌥⇧⌘".contains($0) }
        return modifiers.map(String.init) + [String(shortcut.label.dropFirst(modifiers.count))]
    }
}

private struct StatusKey: View {
    let key: String
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let dark = scheme == .dark
        Text(verbatim: key)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(minWidth: 30, minHeight: 30)
            .background(dark ? Color.white.opacity(0.1) : .white, in: shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.5 : 0.12), lineWidth: 1) }
            .background { shape.fill(Color.primary.opacity(dark ? 0 : 0.1)).offset(y: 1.5) }
    }
}

/// The live transcript. It fills the box from the top, grows with its
/// text up to `limit`, and only then scrolls.
struct DraftText: View {
    let transcript: String
    let limit: CGFloat
    let memory: DraftMemory
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measured: CGFloat = 0
    @State private var width: CGFloat = 0
    @State private var position = ScrollPosition()

    var body: some View {
        let bytes = StatusBoxLayout.bytes(width: width, limit: limit)
        let text = LongText.tail(transcript, minimum: bytes.minimum, maximum: bytes.maximum)
        // Crossfading a long draft costs more than a frame.
        let fade = !reduceMotion && text.utf8.count <= 400
        let height = StatusBoxLayout.text(measuring: measured, limit: limit)
        let scrolls = StatusBoxLayout.scrolls(measuring: measured, limit: limit)
        ScrollView {
            Text(verbatim: text)
                .font(DesktopStyle.phrase)
                .lineSpacing(2)
                .textSelection(.enabled)
                .contentTransition(fade ? .opacity : .identity)
                .animation(fade ? .easeOut(duration: 0.12) : nil, value: text)
                .accessibilityLabel("Live preview")
                .accessibilityValue(text)
                .accessibilityHidden(text.isEmpty)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    width = size.width
                    // Animate here so History moves down with the box.
                    withAnimation(reduceMotion || measured == 0 ? nil : .smooth(duration: 0.3)) {
                        measured = size.height
                    }
                }
                // Room for the scroller beside the text.
                .padding(.trailing, DesktopStyle.actionMargin)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.top, for: .initialOffset)
        .defaultScrollAnchor(scrolls ? .bottom : .top, for: .sizeChanges)
        .defaultScrollAnchor(.top, for: .alignment)
        .onChange(of: scrolls ? measured - height : 0) { _, overflow in
            position.scrollTo(y: max(0, overflow))
        }
        .scrollBounceBehavior(.basedOnSize)
        // The scroller would flash while the box catches up with new lines.
        .scrollIndicators(scrolls ? .automatic : .never)
        .scrollClipDisabled(!scrolls)
        .frame(height: height)
        // A new line may reach into the padding while the box grows to fit it.
        .mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: .bottom)
                    .frame(height: scrolls ? 8 : 0)
                Rectangle()
            }
            .padding(.horizontal, scrolls ? 0 : -4)
            .padding(.bottom, scrolls ? 0 : -(StatusBoxLayout.padding - 2))
        }
        .padding(.trailing, -DesktopStyle.actionMargin)
        .onChange(of: height, initial: true) { memory.height = StatusBoxLayout.box(text: height) }
    }
}
