import CoreGraphics

/// Sizes of the status box above History.
enum StatusBoxLayout {
    /// Every state is at least this tall.
    static let minimum: CGFloat = 84
    static let padding: CGFloat = 12
    static let spacing: CGFloat = 12
    /// Left below a full draft, so the next History row still peeks in.
    static let peek: CGFloat = 56

    /// The room for text in a box at its minimum height.
    static let resting = minimum - 2 * padding

    /// The tallest a draft's text gets in a column of `available` height.
    static func limit(available: CGFloat) -> CGFloat {
        max(resting, (available - peek - 2 * padding).rounded(.down))
    }

    /// The height given to draft text measuring `text`. It always fills
    /// the box, so lines that fit are never clipped.
    static func text(measuring text: CGFloat, limit: CGFloat) -> CGFloat {
        max(resting, min(limit, text))
    }

    /// Text starts at the top and moves only once the box is full.
    static func scrolls(measuring text: CGFloat, limit: CGFloat) -> Bool {
        text > max(resting, limit)
    }

    static func box(text: CGFloat) -> CGFloat { max(minimum, text + 2 * padding) }

    /// How many trailing bytes of a draft to lay out. Enough to fill the
    /// box at this width, with room to scroll back a little.
    static func bytes(width: CGFloat, limit: CGFloat) -> (minimum: Int, maximum: Int) {
        let visible = Int(max(200, width) / 6 * limit / 18)
        let minimum = min(24_000, max(1500, visible * 3 / 2))
        return (minimum, minimum + minimum / 2)
    }

    /// A long draft lands as a shorter preview. Its box then simply
    /// shrinks back, and the preview fades in below.
    static func collapses(_ text: String) -> Bool { text.utf8.count > previewLimit }
    static let previewLimit = 700

    /// Where a finished phrase starts on its way into History. `draft` is
    /// the box's height when the reading ended and `row` the History row's.
    struct Handoff: Equatable {
        /// How far above its resting place the row starts.
        var distance: CGFloat
        /// The top of the row hidden at the start.
        var hidden: CGFloat = 0
        /// Extra height of the outline below a short row.
        var extra: CGFloat = 0

        /// How far the top of the box ends up above the outline.
        var stretch: CGFloat { distance - hidden }
        /// Room the outline needs above and below the row throughout the handoff.
        var above: CGFloat { stretch + 6 }
        var below: CGFloat { extra + 8 }

        init(draft: CGFloat, row: CGFloat) {
            let draft = max(minimum, draft)
            // Text starts at the top of the box, as it does in a row.
            // A scrolled draft showed its last lines.
            extra = max(0, draft - row)
            hidden = max(0, row - draft)
            distance = spacing + row + extra
        }
    }
}
