import Foundation

/// Divides a long run of video into overlapping windows and joins their
/// text. Neighboring windows share a stretch of video, so no word has to be
/// read across a cut. Holds only the frames a later window may reuse and the
/// words of the latest window, however long the reading lasts.
struct WindowJoiner {
    /// Twelve-second windows share two seconds. The last window of a run
    /// gets at least seven seconds of context.
    static let windowFrames = 300
    static let overlapFrames = 50
    static let tailFrames = 175
    /// A full window waits until this many frames follow it.
    static let lookaheadFrames = 10
    static let minimumFrames = 10
    /// The longest window this layout produces.
    static let limitFrames = windowFrames + lookaheadFrames - 1

    struct Window: Sendable {
        let frames: Data
        /// Position of the first frame within its run.
        let start: Int
        /// Leading frames that an earlier window already covered.
        let shared: Int
        /// Whether this window is joined with a neighbor.
        let joined: Bool
        let endsRun: Bool

        var count: Int { frames.count / ReadingWire.cropBytes }
        var fresh: Data { Data(frames.dropFirst(shared * ReadingWire.cropBytes)) }
    }

    /// The words one window contributes. `kept` indexes its own words.
    struct Contribution: Equatable {
        var text: String
        var kept: Range<Int>
        var total: Int
        /// Words spoken in the frames no earlier window covered.
        var fresh: String
        /// How many words the previous window keeps after this join.
        var previousEnd: Int?
    }

    // MARK: Layout

    private var history = Data()
    private var covered = 0

    private static func count(_ frames: Data) -> Int { frames.count / ReadingWire.cropBytes }

    /// Whether enough new video has arrived to decode another full window.
    func isDue(_ fresh: Data) -> Bool {
        let shared = covered > 0 ? Self.overlapFrames : 0
        return shared + Self.count(fresh) >= Self.windowFrames + Self.lookaheadFrames
    }

    /// Take the next full window, removing the frames it consumes from `fresh`.
    mutating func next(_ fresh: inout Data) -> Window {
        let size = ReadingWire.cropBytes
        let shared = covered > 0 ? Self.overlapFrames : 0
        let used = (Self.windowFrames - shared) * size
        let frames = Data(history.suffix(shared * size)) + fresh.prefix(used)
        fresh = Data(fresh.dropFirst(used))
        let window = Window(frames: frames, start: covered - shared, shared: shared, joined: true, endsRun: false)
        covered += Self.windowFrames - shared
        history = Data(frames.suffix(max(Self.overlapFrames, Self.tailFrames) * size))
        return window
    }

    /// The window that finishes the run. A short tail borrows earlier frames.
    mutating func last(_ fresh: Data) -> Window {
        defer { endRun() }
        return tail(fresh, borrow: true)
    }

    /// New frames to wait between drafts. The first 7.4 s keep 400 ms. After
    /// that drafts cover longer video, so they slow to once a second.
    func draftInterval(after fresh: Int) -> Int {
        covered == 0 && fresh < 185 ? 10 : 25
    }

    /// A draft of the next window, starting where that window will.
    func draft(_ fresh: Data) -> Window { tail(fresh, borrow: false) }

    private func tail(_ fresh: Data, borrow: Bool) -> Window {
        let count = Self.count(fresh)
        guard covered > 0 else {
            return Window(frames: fresh, start: 0, shared: 0, joined: false, endsRun: true)
        }
        let wanted = borrow ? max(Self.overlapFrames, Self.tailFrames - count) : Self.overlapFrames
        let shared = min(wanted, Self.count(history))
        let frames = Data(history.suffix(shared * ReadingWire.cropBytes)) + fresh
        return Window(frames: frames, start: covered - shared, shared: shared, joined: true, endsRun: true)
    }

    mutating func endRun() {
        history = Data()
        covered = 0
    }

    /// Every window left in a run whose end is known.
    mutating func remaining(_ fresh: Data) -> [Window] {
        var fresh = fresh
        var windows = [Window]()
        while isDue(fresh) { windows.append(next(&fresh)) }
        if Self.count(fresh) >= Self.minimumFrames {
            windows.append(last(fresh))
        } else {
            endRun()
        }
        return windows
    }

    // MARK: Joining

    private struct Open {
        var words: [String]
        var times: [Double]
        var first: Int
        var end: Int
    }

    private var settled = ""
    private var open: Open?

    /// Everything read so far, including words a later join may replace.
    var text: String {
        guard let open else { return settled }
        return Self.join(settled, open.words[open.first...].joined(separator: " "))
    }

    static func join(_ a: String, _ b: String) -> String {
        a.isEmpty ? b : b.isEmpty ? a : a + " " + b
    }

    /// Settle the latest window, so nothing later is joined with it.
    mutating func close() {
        settled = text
        open = nil
    }

    @discardableResult
    mutating func add(_ reply: String, times: [Double]? = nil, for window: Window) -> Contribution {
        let reply = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = reply.split(whereSeparator: \.isWhitespace).map(String.init)
        guard window.joined else {
            close()
            settled = Self.join(settled, reply)
            return Contribution(text: reply, kept: 0..<words.count, total: words.count, fresh: reply)
        }
        // Only the first window of a run shares nothing with its predecessor.
        if window.shared == 0 { close() }
        let offset = Double(window.start)
        let placed = Self.place(words, times: times, count: window.count).map { $0 + offset }
        var first = 0
        var previousEnd: Int?
        if let open {
            var end = open.words.count
            let before = Array(open.words[open.first...]), beforeTimes = Array(open.times[open.first...])
            if window.start < open.end, !before.isEmpty, !words.isEmpty {
                let seam = Self.seam(before, beforeTimes, words, placed,
                                     from: offset, to: Double(open.end))
                end = open.first + seam.0
                first = seam.1
            }
            previousEnd = end
            settled = Self.join(settled, open.words[open.first..<end].joined(separator: " "))
        }
        open = Open(words: words, times: placed, first: first, end: window.start + window.count)
        if window.endsRun { close() }
        let boundary = Double(window.start + window.shared)
        let fresh = window.shared == 0 ? reply
            : words.indices.filter { $0 >= first && placed[$0] >= boundary }.map { words[$0] }
                .joined(separator: " ")
        let kept = first == 0 ? reply : words[first...].joined(separator: " ")
        return Contribution(text: kept, kept: first..<words.count, total: words.count,
                            fresh: fresh, previousEnd: previousEnd)
    }

    /// What `text` would become with this draft.
    func preview(_ reply: String, for window: Window) -> String {
        var copy = self
        copy.add(reply, for: window)
        return copy.text
    }

    /// One frame per word. Without usable times, spread words by length.
    static func place(_ words: [String], times: [Double]?, count: Int) -> [Double] {
        let length = Double(count)
        if let times, times.count == words.count,
           times.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= length }),
           zip(times, times.dropFirst()).allSatisfy({ $0 <= $1 }) {
            return times
        }
        let total = Double(words.reduce(0) { $0 + $1.count + 1 })
        var used = 0.0
        return words.map { word in
            let width = Double(word.count + 1)
            defer { used += width }
            return (used + width / 2) / total * length
        }
    }

    /// Where to leave `a` and enter `b` inside their shared frames. Equal
    /// words spoken at about the same time anchor the seam nearest the
    /// middle. With no anchor, each side keeps the words on its half.
    static func seam(_ a: [String], _ ta: [Double], _ b: [String], _ tb: [Double],
                     from low: Double, to high: Double) -> (Int, Int) {
        let slack = 12.0, tolerance = 15.0
        let middle = (low + high) / 2
        let ia = ta.indices.filter { ta[$0] >= low - slack }
        let ib = tb.indices.filter { tb[$0] <= high + slack }
        let width = ib.count + 1
        var score = [Double](repeating: 0, count: (ia.count + 1) * width)
        var step = [UInt8](repeating: 0, count: score.count)  // 0 up, 1 left, 2 match
        for u in stride(from: 1, through: ia.count, by: 1) {
            for v in stride(from: 1, through: ib.count, by: 1) {
                let i = ia[u - 1], j = ib[v - 1]
                var best = score[(u - 1) * width + v], move: UInt8 = 0
                if score[u * width + v - 1] > best { (best, move) = (score[u * width + v - 1], 1) }
                let distance = abs(ta[i] - tb[j])
                if distance <= tolerance, a[i] == b[j] {
                    let value = score[(u - 1) * width + v - 1] + 2 - 0.5 * distance / tolerance
                    if value > best { (best, move) = (value, 2) }
                }
                score[u * width + v] = best
                step[u * width + v] = move
            }
        }
        func edge(_ t: [Double], _ i: Int) -> Double {
            i <= 0 ? t[0] - 4 : i >= t.count ? t[t.count - 1] + 4 : (t[i - 1] + t[i]) / 2
        }
        var choice: (cost: Double, i: Int, j: Int)?
        var (u, v) = (ia.count, ib.count)
        while u > 0 && v > 0 {
            switch step[u * width + v] {
            case 0: u -= 1
            case 1: v -= 1
            default:
                u -= 1
                v -= 1
                for o in 0...1 {
                    let i = ia[u] + o, j = ib[v] + o
                    let cost = abs((edge(ta, i) + edge(tb, j)) / 2 - middle)
                    if choice.map({ (cost, i, j) < ($0.cost, $0.i, $0.j) }) ?? true { choice = (cost, i, j) }
                }
            }
        }
        if let choice { return (choice.i, choice.j) }
        return (ta.firstIndex { $0 >= middle } ?? ta.count, tb.firstIndex { $0 >= middle } ?? tb.count)
    }
}
