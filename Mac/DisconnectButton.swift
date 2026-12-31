import SwiftUI

struct DisconnectButton: View {
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        let expanded = hovered || focused
        Button(action: action) {
            DisconnectMark(progress: expanded ? 1 : 0)
                .animation(reduceMotion ? nil : .linear(duration: expanded ? 0.30 : 0.22), value: expanded)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .focused($focused)
        .onHover { hovered = $0 }
        .accessibilityLabel("Disconnect iPhone")
    }
}

/// One reversible timeline keeps the mark and each letter together, even
/// when the pointer changes direction halfway through the word.
struct DisconnectMark: View, Animatable {
    var progress: CGFloat
    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    private static let font = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let letters = "Disconnect".map { character in
        let letter = String(character)
        return (text: letter, width: (letter as NSString).size(withAttributes: [.font: font]).width)
    }

    private func ease(_ value: CGFloat) -> CGFloat {
        let t = min(1, max(0, value))
        return t * t * (3 - 2 * t)
    }

    var body: some View {
        let morphEnd: CGFloat = 0.4
        let morph = ease(progress / morphEnd)
        let red = DesktopStyle.destructive
        let count = Self.letters.count
        let cursor = (progress - morphEnd) / (1 - morphEnd) * (CGFloat(count) + 1.5)
        // Overlap the strokes of successive letters. Each contributes its
        // own advance to the width, keeping the trailing edge stationary.
        let amounts = (0..<count).map { ease((cursor - CGFloat($0)) / 2.5) }
        let advance = amounts.indices.reduce(CGFloat.zero) { $0 + Self.letters[$1].width * amounts[$1] }
        let side = DesktopStyle.iconSize
        Canvas { context, size in
            let center = CGPoint(x: side / 2, y: size.height / 2)
            let ink = Color.green.mix(with: red, by: ease(morph * 2))
            let radius = 4.4 * morph
            var cross = Path()
            for sign: CGFloat in [-1, 1] {
                cross.move(to: CGPoint(x: center.x - radius, y: center.y - sign * radius))
                cross.addLine(to: CGPoint(x: center.x + radius, y: center.y + sign * radius))
            }
            if morph == 0 {
                context.fill(Path(ellipseIn: CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)),
                             with: .color(.green))
            } else {
                context.stroke(cross, with: .color(ink), style: .init(lineWidth: 8 - 6.25 * morph, lineCap: .round))
            }
            var x = side - 2
            for (index, letter) in Self.letters.enumerated() {
                let opacity = amounts[index]
                if opacity == 0 { break }
                context.opacity = opacity
                let glyph = Text(verbatim: letter.text).font(Font(Self.font)).foregroundColor(red)
                context.draw(glyph, at: CGPoint(x: x, y: center.y + 1.5 * (1 - opacity)), anchor: .leading)
                x += letter.width
            }
        }
        .frame(width: side + advance + 7 * amounts[0], height: side)
    }
}
