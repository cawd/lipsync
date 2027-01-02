import CoreGraphics

@main struct StatusBoxCheck {
    typealias L = StatusBoxLayout
    static func main() {
        // The default window leaves 440 pt under the toolbar.
        let limit = L.limit(available: 440)
        precondition(L.box(text: L.text(measuring: 0, limit: limit)) == 84)
        precondition(L.box(text: L.text(measuring: 16, limit: limit)) == 84)
        precondition(L.box(text: L.text(measuring: 200, limit: limit)) == 224)
        precondition(L.box(text: L.text(measuring: 5000, limit: limit)) == 440 - L.peek)
        precondition(L.limit(available: 0) == 60)
        // Lines that fit in the box get all of its room and never scroll.
        for lines in 1...3 {
            let text = CGFloat(lines * 18 - 2)
            precondition(L.text(measuring: text, limit: limit) == 60)
            precondition(!L.scrolls(measuring: text, limit: limit))
        }
        precondition(L.text(measuring: 70, limit: limit) == 70 && !L.scrolls(measuring: 70, limit: limit))
        precondition(!L.scrolls(measuring: limit, limit: limit) && L.scrolls(measuring: limit + 1, limit: limit))
        precondition(L.text(measuring: 100, limit: 10) == 60 && L.scrolls(measuring: 100, limit: 10))

        for (width, height) in [(300.0, 370.0), (600, 440), (1400, 1000), (2000, 1200)] {
            let limit = L.limit(available: height)
            let bytes = L.bytes(width: width, limit: limit)
            // About 6.5 pt per character and 18 pt per line.
            precondition(Double(bytes.minimum) > width / 6.5 * limit / 18, "\(bytes) for \(width)x\(height)")
            precondition(bytes.maximum > bytes.minimum)
        }

        precondition(!L.collapses(String(repeating: "a", count: 700)))
        precondition(L.collapses(String(repeating: "a", count: 701)))

        // Each handoff starts with the outline exactly over the box.
        for (draft, row) in [(84.0, 40.0), (84, 84), (150, 150), (150, 132), (120, 300), (300, 280), (300, 520)] {
            let h = L.Handoff(draft: draft, row: row)
            let top = draft + L.spacing - h.distance + h.hidden
            // A draft that fit starts with its first line exactly in place.
            if row <= draft { precondition(h.distance == draft + L.spacing) }
            let height = row - h.hidden + h.extra
            precondition(abs(top) < 0.01 && abs(height - draft) < 0.01, "\(draft) \(row) \(h)")
            // The mask covers the outline from start to finish.
            for step in 0...20 {
                let p = Double(step) / 20
                let edge = h.hidden * (1 - p)
                let bar = edge - h.stretch * p
                // The outline stays pinned to the top of the box.
                precondition(abs(bar - h.distance * (1 - p) + draft + L.spacing - top) < 0.01)
                precondition(bar > -h.above && h.extra * (1 - p) < h.below)
            }
        }
        print("Status box checks passed")
    }
}
