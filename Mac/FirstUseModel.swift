import CoreGraphics
import Foundation

/// What the first-use cards show for the state of a reading.
enum FirstUseStage: Equatable {
    enum Source: Equatable { case mac, phone, other }
    case idle
    case reading(Source, held: Bool)
    case success

    enum Phase { case away, ready, holding, finishing }

    /// Nil when the cards don't belong on screen.
    static func current(phase: Phase, empty: Bool, celebrating: Bool, source: Source) -> FirstUseStage? {
        if celebrating { return .success }
        guard empty else { return nil }
        switch phase {
        case .away: return nil
        case .ready: return .idle
        case .holding: return .reading(source, held: true)
        case .finishing: return .reading(source, held: false)
        }
    }

    var source: Source? {
        if case .reading(let source, _) = self { source } else { nil }
    }

    /// "or" offers a choice, so it leaves once a reading starts.
    var offersChoice: Bool { self == .idle }

    func holds(_ device: Source) -> Bool { self == .reading(device, held: true) }

    /// The card for the other device steps back during a reading.
    func dims(_ device: Source) -> Bool {
        guard let source, source != .other else { return false }
        return source != device
    }
}

/// The two lines above the first-use cards.
struct FirstUsePrompt: Hashable {
    static let how = "Hold, speak silently, then release"
    static let invitation = FirstUsePrompt(title: "Try your first phrase", detail: how)
    static let seeking = FirstUsePrompt(title: "Face your iPhone", detail: "Keep your face in view of its camera")

    let title: String
    let detail: String?

    init(title: String, detail: String? = nil) {
        self.title = title
        self.detail = detail
    }

    /// Splits what a reading left behind into a headline and what to do next.
    init(message: String) {
        let retry = "Hold and try again when you’re ready"
        switch message {
        case "No words recognized.": self.init(title: "No words recognized", detail: retry)
        case "Try a slightly longer phrase.": self.init(title: "Try a slightly longer phrase", detail: Self.how)
        case "Phrase discarded.": self.init(title: "Phrase discarded", detail: retry)
        default:
            let text = message.hasSuffix(".") ? String(message.dropLast()) : message
            if let cut = text.range(of: ". "), cut.upperBound < text.endIndex {
                let next = String(text[cut.upperBound...])
                self.init(title: String(text[..<cut.lowerBound]),
                          detail: next == "Try again" || next == "Please try again" ? retry : next)
            } else {
                self.init(title: text, detail: retry)
            }
        }
    }
}

/// Sizes of the cards in the space under the status box.
struct FirstUseMetrics: Equatable {
    static let gap: CGFloat = 12
    let size: CGSize
    let cards: Int
    /// The height before a draft grew, so captions keep their size.
    var resting: CGFloat = 0

    /// The cards give way to a growing draft until they get too short.
    /// Then they keep their height and slide down.
    static func height(available: CGFloat, room: CGFloat) -> CGFloat {
        max(available, min(room, shortest))
    }
    static let shortest: CGFloat = 220

    /// A first draft stops growing early enough to leave the cards in view.
    static func draftLimit(_ limit: CGFloat, room: CGFloat) -> CGFloat {
        min(limit, max(60, room - shortest + 60))
    }

    /// The cards fill a usual window and stop growing in a large one.
    var width: CGFloat { min(size.width, cards == 1 ? 420 : 880) }
    var height: CGFloat { min(size.height, 440) }
    var card: CGFloat { max(0, (width - Self.gap * CGFloat(cards - 1)) / CGFloat(cards)) }
    var compact: Bool { card < 240 || max(height, resting) < 290 }
    var caption: CGFloat { compact ? 64 : 78 }
    var stage: CGSize { CGSize(width: card, height: max(0, height - caption)) }
    var badge: CGFloat { compact ? 28 : 34 }

    /// The iPhone rises from behind the caption.
    var phone: (width: CGFloat, top: CGFloat) {
        let top = max(12, stage.height * 0.12)
        let width = min(190, max(60, min(card * 0.62, (stage.height - top) / 1.5)))
        return (width, top)
    }
}

/// The silver iPhone 17 Pro, front view. Measurements are in millimeters
/// from Apple's published dimensional drawings.
struct SilverPhone: Equatable {
    struct Button: Equatable {
        let frame: CGRect
        let left: Bool
    }

    private enum MM {
        static let width: CGFloat = 71.85, height: CGFloat = 150.01
        static let rim: CGFloat = 1.2, inset: CGFloat = 2.64, protrusion: CGFloat = 0.45
        static let island = CGSize(width: 20.76, height: 6.07)
        /// Gap between the top of the screen and the island.
        static let islandTop: CGFloat = 7.99 - 2.64 - 6.07 / 2
    }

    /// Outer width of the body.
    let width: CGFloat
    /// 0 is the iPhone. At 1 its frame has folded away into the app icon's tile.
    var tile: CGFloat = 0

    /// How much of the frame remains while folding.
    var presence: CGFloat { 1 - min(1, max(0, tile)) }

    /// Height over width of the whole iPhone.
    static let aspect: CGFloat = MM.height / MM.width

    /// Points per millimeter.
    var millimeter: CGFloat { width / MM.width }

    /// 1 for a phone large enough to show true proportions and fine detail.
    /// Small drawings ease toward a thicker rim, bezel and buttons.
    var detail: CGFloat {
        let t = min(1, max(0, (width - 60) / 50))
        return t * t * (3 - 2 * t)
    }
    private func blend(_ small: CGFloat, _ full: CGFloat) -> CGFloat { (small + (full - small) * detail) * millimeter }

    var rim: CGFloat { max(1.25, blend(2.1, MM.rim)) * presence }
    var inset: CGFloat { max(2.75, blend(4.3, MM.inset)) * presence }
    var height: CGFloat {
        // Fold the height early so the lower edge clears the stage.
        let rest = presence
        return width * (Self.aspect - (Self.aspect - 1) * (1 - rest * rest * rest * rest))
    }
    var glass: CGSize { CGSize(width: width - 2 * inset, height: height - 2 * inset) }

    /// Points per millimeter of the corner curve, which grows as the phone folds.
    private var cornerScale: CGFloat { millimeter * (1 + (0.23 * MM.width / Self.cornerRadius - 1) * (1 - presence)) }
    /// The circular radius that meets the corner curve on the diagonal.
    private static let cornerRadius: CGFloat = 3.8 / (1 - 0.5.squareRoot())
    /// Inner outlines scale the corner about this point to stay concentric.
    private static let cornerCenter: CGFloat = 16

    var radius: CGFloat { Self.cornerRadius * cornerScale }
    var bezelRadius: CGFloat { radius(inset: rim) }
    var glassRadius: CGFloat { radius(inset: inset) }
    private func radius(inset d: CGFloat) -> CGFloat {
        max(0, radius * (1 - d / (Self.cornerCenter * cornerScale)))
    }

    /// How far along each edge the corner curve of an outline inset by `d` starts.
    func cornerExtent(inset d: CGFloat) -> CGFloat { Self.corner[0].x * cornerUnit(inset: d) }
    private func cornerUnit(inset d: CGFloat) -> CGFloat {
        max(0, cornerScale - d / Self.cornerCenter)
    }

    /// Half of a corner, from the top edge to the diagonal, as a cubic curve.
    private static let corner = [CGPoint(x: 19.43, y: 0), CGPoint(x: 11.7257, y: 0),
                                 CGPoint(x: 7.5998, y: 0.0002), CGPoint(x: 3.8, y: 3.8)]

    /// The outline of the body inset by `d`, filling `rect`.
    func outline(in rect: CGRect, inset d: CGFloat) -> CGPath {
        let unit = min(cornerUnit(inset: d), max(0, min(rect.width, rect.height)) / 2 / Self.corner[0].x)
        let half = Self.corner.map { CGPoint(x: $0.x * unit, y: $0.y * unit) }
        let curve = half + half.dropLast().reversed().map { CGPoint(x: $0.y, y: $0.x) }
        let path = CGMutablePath()
        // Clockwise from the top right corner.
        let corners = [(rect.maxX, rect.minY, -1.0, 1.0), (rect.maxX, rect.maxY, -1.0, -1.0),
                       (rect.minX, rect.maxY, 1.0, -1.0), (rect.minX, rect.minY, 1.0, 1.0)]
        for (index, (x, y, sx, sy)) in corners.enumerated() {
            let points = curve.map { CGPoint(x: x + sx * $0.x, y: y + sy * $0.y) }
            let p = index.isMultiple(of: 2) ? points : points.reversed()
            if index == 0 { path.move(to: p[0]) } else { path.addLine(to: p[0]) }
            path.addCurve(to: p[3], control1: p[1], control2: p[2])
            path.addCurve(to: p[6], control1: p[4], control2: p[5])
        }
        path.closeSubpath()
        return path
    }

    /// In the coordinates of the glass.
    var island: CGRect {
        let w = MM.island.width * millimeter
        return CGRect(x: (glass.width - w) / 2, y: MM.islandTop * millimeter,
                      width: w, height: MM.island.height * millimeter)
    }
    /// Where content can start below the island, measured inside the glass.
    var clearance: CGFloat { island.maxY * presence }
    /// The same per point of width, measured from the top of the body.
    static let contentTop: CGFloat = (MM.inset + MM.islandTop + MM.island.height) / MM.width
    /// One unit of the drop shadow, where the phone is about 290 wide.
    var pixel: CGFloat { width / 290 }

    private func span(_ center: CGFloat, _ length: CGFloat) -> (y: CGFloat, height: CGFloat) {
        ((center - length / 2) * millimeter, length * millimeter)
    }

    /// How far the buttons stand out from the body.
    var protrusion: CGFloat { max(0.9, blend(1.1, MM.protrusion)) * presence }

    /// Action and volume on the left, the side button on the right.
    /// Each reaches a little way under the rim.
    var buttons: [Button] {
        let out = protrusion, thick = out + blend(0.6, 0.3) * presence
        func button(_ left: Bool, _ center: CGFloat, _ length: CGFloat) -> Button {
            let (y, h) = span(center, length)
            return Button(frame: CGRect(x: left ? -out : width + out - thick, y: y, width: thick, height: h), left: left)
        }
        return [button(true, 34.28, 6.9), button(true, 48.43, 11.2), button(true, 62.63, 11.2),
                button(false, 55.53, 17.7)]
    }

    /// Camera Control sits flush with the body, so only a seam shows on the rim.
    var cameraControl: CGRect {
        let (y, h) = span(98.40, 17.1), seam = rim * 0.35
        return CGRect(x: width - seam, y: y, width: seam, height: h)
    }
}

/// A Mac keyboard in key units, and the part of it that shows a shortcut.
struct KeyboardMap: Equatable {
    enum Kind: Equatable {
        case character, space, modifier(symbol: String, name: String), other
    }

    struct Key: Equatable, Identifiable {
        let id: Int
        var code: UInt16?
        var kind: Kind
        var label: String
        var frame: CGRect
        /// Position in the order the shortcut's keys go down.
        var order: Int?
    }

    static let width: CGFloat = 14.5
    static let rows: CGFloat = 5
    private(set) var keys = [Key]()
    /// The keys of the shortcut, in pressing order.
    private(set) var pressed = [Key]()

    private static let control: UInt16 = 59, rightControl: UInt16 = 62
    private static let twins: [UInt16: UInt16] = [58: 61, 56: 60, 55: 54]

    /// `codes` are virtual key codes, modifiers first. `name` labels the last
    /// one. `legend` names the other keys.
    init(codes: [UInt16], name: String, legend: (UInt16) -> String? = { _ in nil }) {
        typealias Spec = (UInt16?, CGFloat, Kind, String)
        func chars(_ list: [(UInt16, String)]) -> [Spec] {
            list.map { ($0.0, 1, .character, legend($0.0) ?? $0.1) }
        }
        func mod(_ code: UInt16, _ w: CGFloat, _ symbol: String, _ name: String) -> Spec {
            (code, w, .modifier(symbol: symbol, name: name), name)
        }
        // MacBooks have no right control key, so it appears only when bound.
        let extra = codes.contains(Self.rightControl)
        let layout: [[Spec]] = [
            chars([(50, "`"), (18, "1"), (19, "2"), (20, "3"), (21, "4"), (23, "5"), (22, "6"),
                   (26, "7"), (28, "8"), (25, "9"), (29, "0"), (27, "-"), (24, "=")]) + [(nil, 1.5, .other, "")],
            [(nil, 1.5, .other, "")] + chars([(12, "Q"), (13, "W"), (14, "E"), (15, "R"), (17, "T"), (16, "Y"),
                   (32, "U"), (34, "I"), (31, "O"), (35, "P"), (33, "["), (30, "]"), (42, "\\")]),
            [(nil, 1.75, .other, "")] + chars([(0, "A"), (1, "S"), (2, "D"), (3, "F"), (5, "G"), (4, "H"),
                   (38, "J"), (40, "K"), (37, "L"), (41, ";"), (39, "'")]) + [(nil, 1.75, .other, "")],
            [mod(56, 2.25, "⇧", "shift")] + chars([(6, "Z"), (7, "X"), (8, "C"), (9, "V"), (11, "B"),
                   (45, "N"), (46, "M"), (43, ","), (47, "."), (44, "/")]) + [mod(60, 2.25, "⇧", "shift")],
            [(nil, 1, .other, "fn"), mod(59, 1, "⌃", "control"), mod(58, 1, "⌥", "option"),
             mod(55, 1.25, "⌘", "command"), (49, 5, .space, "space"), mod(54, 1.25, "⌘", "command"),
             mod(61, 1, "⌥", "option")]
                + (extra ? [mod(62, 1, "⌃", "control"), (nil, 2, .other, "")] : [(nil, 3, .other, "")])
        ]
        for (row, specs) in layout.enumerated() {
            var x: CGFloat = 0
            for (code, w, kind, label) in specs {
                keys.append(Key(id: keys.count, code: code, kind: kind, label: label,
                                frame: CGRect(x: x, y: CGFloat(row), width: w, height: 1)))
                x += w
            }
        }
        guard let last = codes.last else { return }

        if !keys.contains(where: { $0.code == last }) {
            // A key this layout lacks, such as one on the keypad, takes the
            // place of a neighbor of the modifiers.
            let index = keys.firstIndex { $0.code == 9 }!
            keys[index].code = last
        }
        var chosen = codes
        if codes.count > 1, !codes.contains(Self.control) {
            let mirrored = codes.dropLast().map { Self.twins[$0] ?? $0 } + [last]
            if span(chosen).width > 6, span(mirrored).width < span(chosen).width - 2 { chosen = mirrored }
        }
        for (order, code) in chosen.enumerated() {
            guard let index = keys.firstIndex(where: { $0.code == code }) else { continue }
            keys[index].order = order
            if keys[index].kind == .character { keys[index].label = name }
            pressed.append(keys[index])
        }
    }

    /// The area the keys cover. Only part of the space bar needs to show.
    private func span(_ codes: [UInt16]) -> CGRect {
        let found = codes.compactMap { code in keys.first { $0.code == code } }
        return Self.span(found)
    }

    private static func span(_ found: [Key]) -> CGRect {
        let others = found.filter { $0.kind != .space }.map(\.frame)
        var frames = others
        if let space = found.first(where: { $0.kind == .space })?.frame {
            let part: CGFloat = others.isEmpty ? 2.4 : 1.7
            let fromRight = !others.isEmpty && others.allSatisfy { $0.minX >= space.maxX }
            frames.append(CGRect(x: fromRight ? space.maxX - part : space.minX, y: space.minY,
                                 width: part, height: 1))
        }
        return frames.dropFirst().reduce(frames.first ?? .zero) { $0.union($1) }
    }

    var focus: CGRect { Self.span(pressed) }

    /// Where the label of the space bar sits, in key units from its left edge.
    func spaceLabel(in view: CGRect) -> CGFloat {
        guard let space = keys.first(where: { $0.kind == .space })?.frame else { return 0 }
        let shown = space.intersection(view)
        guard !shown.isNull, shown.width > 0 else { return space.width / 2 }
        return shown.midX - space.minX
    }

    struct Framing: Equatable {
        /// Points per key.
        var unit: CGFloat
        /// Where the keyboard's top left corner falls in the stage.
        var origin: CGPoint
        /// The visible part, in key units.
        var visible: CGRect
    }

    /// Frames the shortcut's keys with the space bar along the bottom.
    func framing(in stage: CGSize) -> Framing {
        let focus = self.focus
        let width = max(1, stage.width), height = max(1, stage.height)
        let margin = min(28, max(14, height * 0.1))
        let side = min(26, max(12, width * 0.08))
        let usual = min(60, max(30, min(width / 6.6, height / 4.6)))
        // The space bar may run off the edge.
        let trailing = pressed.contains { $0.kind == .space && $0.frame.maxX > focus.maxX } ? 0 : side
        let fits = min((width - side - trailing) / max(1, focus.width),
                       (height - margin - 10) / max(1, Self.rows - focus.minY))
        let unit = max(8, min(usual, fits))
        let across = width / unit
        var left = focus.midX - across / 2 - (side - trailing) / 2 / unit
        // Keep the keyboard's edges near the edges of the stage.
        let slack = side / unit
        if across - 2 * slack >= Self.width { left = (Self.width - across) / 2 }
        else { left = min(max(left, -slack), Self.width - across + slack) }
        let origin = CGPoint(x: -left * unit, y: height - margin - Self.rows * unit)
        return Framing(unit: unit, origin: origin,
                       visible: CGRect(x: left, y: -origin.y / unit, width: across, height: height / unit))
    }
}
