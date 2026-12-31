import SwiftUI

let saveCorrectHint = "Save this phrase and its mouth video on this Mac for training."

@MainActor
func copyPhrase(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

private final class Overlay: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class PillHost: NSHostingView<PillView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class PillPanel: ObservableObject {
    enum Phase { case starting, tracking, live, finishing, inserted, copy, error }
    enum Confirmation { case hidden, available, saving, saved }
    @Published var levels = [0.0, 0.0, 0.0]
    @Published private(set) var text = ""
    @Published private(set) var phase = Phase.starting
    @Published private(set) var confirmation = Confirmation.hidden
    @Published private(set) var fitsConfirmation = false
    private var hide: Task<Void, Never>?
    var onCancel: () -> Void = {}
    var onEdit: () -> Void = {}
    var onPaste: () -> Void = {}
    var onConfirm: () -> Void = {}
    var editable = false
    var display: NSScreen?
    private var peakWidth: CGFloat = 0
    private(set) var stableCharacters = 0

    private let panel = Overlay(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)

    init() {
        panel.animationBehavior = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.isFloatingPanel = true
        panel.hasShadow = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let view = PillHost(rootView: PillView(model: self))
        view.sizingOptions = []
        panel.contentView = view
    }

    func setConfirmation(canConfirm: Bool, saved: Bool) {
        confirmation = saved ? .saved : (canConfirm ? .available : .hidden)
    }

    func confirm() {
        guard editable, fitsConfirmation, confirmation == .available,
              phase == .copy || phase == .inserted else { return }
        confirmation = .saving
        onConfirm()
    }

    func copy() {
        copyPhrase(text)
        editable = false
        confirmation = .hidden
        show(.inserted, "Copied")
    }

    func show(_ stage: Phase, _ words: String) {
        guard stage != phase || text != words || !panel.isVisible else { return }
        hide?.cancel()
        // Brighten only whole words shared by consecutive reads. The rest
        // remains provisional, and the final line always renders at full contrast.
        stableCharacters = 0
        if phase == .live && stage == .live {
            var shared = 0
            for (a, b) in zip(text.split(separator: " "), words.split(separator: " ")) {
                guard a == b else { break }
                shared += b.count + 1
            }
            stableCharacters = min(shared, words.count)
        }
        phase = stage
        text = words
        if stage == .starting { display = NSScreen.main; peakWidth = 0 }
        guard let screen = NSScreen.screens.first(where: { $0 == display }) ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let frame = screen.visibleFrame
        let top = min(frame.maxY, screen.frame.maxY - screen.safeAreaInsets.top)
        let measured = (words as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium)]).width
        let limit = min(frame.width - 16, 620)
        let base = ceil(measured) + (stage == .copy ? (editable ? 226 : 193) : 100)
        // Only offer one-click training when the entire phrase can be reviewed.
        // Longer results remain available in full in the menu.
        fitsConfirmation = editable && (stage == .copy || stage == .inserted)
            && confirmation != .hidden && base + 86 <= limit && !words.contains(where: \.isNewline)
        var width = min(limit, max(196, base + (fitsConfirmation ? 86 : 0)))
        if stage == .live || stage == .tracking || stage == .finishing {
            // Keep the center stable when a rolling draft gets shorter.
            peakWidth = min(frame.width - 16, 620, max(peakWidth, ceil(width / 32) * 32))
            width = peakWidth
        }
        let rect = NSRect(x: round(frame.midX - width / 2), y: top - 60, width: width, height: 48)
        if panel.frame != rect { panel.setFrame(rect, display: false) }
        if !panel.isVisible { panel.orderFrontRegardless() }
        switch stage {
        case .inserted, .error, .copy:
            let seconds = stage == .inserted ? (fitsConfirmation ? 4.0 : 1.6) : 7.0
            hide = Task {
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled { dismiss() }
            }
        default: break
        }
    }

    func dismiss() {
        hide?.cancel()
        panel.orderOut(nil)
        text = ""
    }
}

private struct PillView: View {
    @ObservedObject var model: PillPanel

    private var caption: AttributedString {
        var line = AttributedString(model.text)
        if model.phase == .live, model.stableCharacters > 0, model.stableCharacters < model.text.count {
            let offset = line.characters.index(line.startIndex, offsetBy: model.stableCharacters)
            line[offset...].foregroundColor = .white.opacity(0.72)
        }
        return line
    }

    private var editButton: some View {
        Button {
            model.dismiss()
            model.onEdit()
        } label: {
            Image(systemName: "pencil").frame(width: 21, height: 21)
        }.help("Correct and learn").accessibilityLabel("Correct and learn")
    }

    @ViewBuilder private var confirmationButton: some View {
        if model.fitsConfirmation && model.confirmation != .hidden {
            let saved = model.confirmation == .saved
            Button(action: model.confirm) {
                HStack(spacing: 4) {
                    Image(systemName: saved ? "checkmark.circle.fill" : "checkmark")
                    Text(saved ? "Saved" : model.confirmation == .saving ? "Saving" : "Save")
                }
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 74, height: 26)
                .overlay(Capsule().strokeBorder(.white.opacity(saved ? 0 : 0.32)))
                .contentShape(Capsule())
            }
            .disabled(model.confirmation != .available)
            .help(saved ? "Saved for training on this Mac" : saveCorrectHint)
            .accessibilityLabel(saved ? "Saved for training" : "Save as correct for local training")
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Group {
                switch model.phase {
                case .inserted: Image(systemName: model.fitsConfirmation ? "text.cursor" : "checkmark")
                case .error: Image(systemName: "exclamationmark.circle")
                case .starting, .finishing: ProgressView().controlSize(.small)
                case .tracking: Image(systemName: "viewfinder")
                case .copy: Image(nsImage: lipMark)
                case .live:
                    HStack(spacing: 3) {
                        ForEach(0..<3, id: \.self) { i in
                            Capsule().frame(width: 3, height: (i == 1 ? 7 : 4) + 13 * model.levels[i])
                        }
                    }.animation(.easeOut(duration: 0.1), value: model.levels)
                        .accessibilityLabel("Visible mouth movement")
                }
            }.frame(width: 22)
            Text(caption).font(.system(size: 15, weight: .medium))
                .lineLimit(1).truncationMode(model.phase == .live || model.phase == .finishing ? .head : .tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(model.text)
            if model.phase == .copy {
                confirmationButton
                if model.editable { editButton }
                Button("Paste", action: model.onPaste)
                    .font(.system(size: 12, weight: .semibold)).help("Paste into the currently focused field")
                Button("Copy", action: model.copy)
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 11).padding(.vertical, 6).background(.white.opacity(0.16), in: Capsule())
            } else if model.phase == .inserted && model.editable {
                confirmationButton
                editButton
            } else if model.phase != .inserted {
                Button(action: model.onCancel) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.7)).frame(width: 21, height: 21)
                        .background(.white.opacity(0.12), in: Circle())
                }.accessibilityLabel("Dismiss")
            }
        }
        .buttonStyle(.plain).padding(.leading, 17).padding(.trailing, 13)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.white).background(Color(white: 0.055), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.18)))
        .environment(\.colorScheme, .dark)
    }
}
