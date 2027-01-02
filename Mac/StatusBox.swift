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
                        .padding(.top, SilverPhone(width: w).clearance)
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

/// Everything the status box shows outside a reading.
struct StatusContent {
    struct Action {
        let title: String
        var quiet = false
        var label: String? = nil
        var help: String? = nil
        let run: () -> Void
    }
    var message: StatusMessage
    /// Shows the hold hint in place of `message`.
    var hint = false
    /// Leaves out the spinner of a brief wait.
    var quiet = false
    var actions = [Action]()
    /// Offers the pairing menu on right-click.
    var menu = false
}

/// The one layout of the status box: the iPhone, a line of text and any actions.
struct StatusBoxRow<Hint: View>: View {
    let content: StatusContent
    var wave = false
    var fades = false
    @ViewBuilder let hint: Hint
    @State private var narrow = false

    var body: some View {
        let tone = content.message.tone
        let busy = tone == .progress && !content.quiet
        HStack(spacing: 0) {
            StatusBoxArt(narrow: narrow, muted: tone == .attention || tone == .unavailable,
                         badge: content.hint ? "checkmark" : nil, connected: content.hint, wave: wave)
            let stacks = narrow && !content.actions.isEmpty
            let layout = stacks ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                ZStack(alignment: .leading) {
                    Group {
                        if content.hint { hint } else { text }
                    }
                    .id(content.message)
                    .transition(fades ? Self.swap : .identity)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if busy || !content.actions.isEmpty {
                    HStack(spacing: 8) {
                        if busy { ProgressView().controlSize(.small).accessibilityHidden(true) }
                        ForEach(content.actions, id: \.title) { action in
                            CardButton(action.title, quiet: action.quiet, action: action.run)
                                .accessibilityLabel(action.label ?? action.title)
                                .help(action.help ?? "")
                        }
                    }
                    .fixedSize()
                }
            }
            .font(.system(size: 14))
            .padding(.horizontal, narrow ? 12 : 16)
            .padding(.vertical, DesktopStyle.rowPadding)
        }
        .frame(maxWidth: .infinity, minHeight: DesktopStyle.plateHeight)
        .fixedSize(horizontal: false, vertical: true)
        .clipShape(DesktopStyle.surface)
        .contentShape(DesktopStyle.surface)
        .onGeometryChange(for: Bool.self) { $0.size.width < 440 } action: { narrow = $0 }
        // Fill the whole box, over the panel's own padding.
        .padding(.horizontal, -DesktopStyle.inset)
        .padding(.vertical, -DesktopStyle.rowPadding)
        .accessibilityElement(children: .contain)
    }

    private var text: some View {
        let m = content.message
        return HStack(spacing: 8) {
            if let symbol = m.symbol {
                Image(systemName: symbol).frame(width: 18).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: m.title).accessibilityLabel(m.spoken ?? m.title)
                if let detail = m.detail { Text(verbatim: detail).foregroundStyle(.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    /// The old content leaves before the new arrives, so text never overlaps.
    static var swap: AnyTransition {
        .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.22).delay(0.08)),
                    removal: .opacity.animation(.easeIn(duration: 0.12)))
    }
}

/// A smaller `SetupPrimaryButton` that leaves Return to the workspace.
struct CardButton: View {
    let title: String
    let quiet: Bool
    let action: () -> Void
    @State private var hovered = false
    @Environment(\.colorSchemeContrast) private var contrast

    init(_ title: String, quiet: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.quiet = quiet
        self.action = action
    }

    var body: some View {
        let fill = (contrast == .increased ? 0.16 : 0.07) + (hovered ? 0.05 : 0)
        Button {
            if let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount > 1 { return }
            action()
        } label: {
            Text(verbatim: title)
                .font(DesktopStyle.fieldLabel)
                .foregroundStyle(quiet ? Color.primary : Color(nsColor: .windowBackgroundColor))
                .padding(.horizontal, 16)
                .frame(height: 30)
                .background(Color.primary.opacity(quiet ? fill : hovered ? 0.85 : 1), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(SetupPressStyle())
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

/// "Hold [⌃⌥Space] or iPhone to read".
struct ShortcutHint: View {
    let shortcut: HoldShortcut?
    let change: () -> Void

    var body: some View {
        Group {
            if let shortcut {
                ViewThatFits(in: .horizontal) {
                    line(shortcut, tail: true).fixedSize()
                    // A narrow window wraps the rest below.
                    VStack(alignment: .leading, spacing: 4) {
                        line(shortcut, tail: false)
                        Text("or iPhone to read")
                    }
                }
            } else {
                Text("Hold the iPhone screen to read")
            }
        }
        .animation(nil, value: shortcut)
    }

    private func line(_ shortcut: HoldShortcut, tail: Bool) -> some View {
        HStack(spacing: 6) {
            Text("Hold")
            Button(action: change) {
                Text(shortcut.label).modifier(DesktopKeycap())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Change shortcut")
            .accessibilityValue(shortcut.label)
            .help("Change keyboard shortcut")
            if tail { Text("or iPhone to read") }
        }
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
