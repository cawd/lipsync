// xcrun swiftc -swift-version 6 Shared/ReadingWire.swift Mac/WindowJoiner.swift Tools/WindowJoinerCheck.swift -o .build/joiner-check
import Foundation

@main struct WindowJoinerCheck {
    static let size = ReadingWire.cropBytes
    static let full = WindowJoiner.windowFrames
    static let overlap = WindowJoiner.overlapFrames

    static func video(_ count: Int) -> Data {
        var data = Data(count: count * size)
        for i in 0..<count {
            data[i * size] = UInt8(i & 0xFF)
            data[i * size + 1] = UInt8(i >> 8)
        }
        return data
    }

    static func index(_ frames: Data, _ i: Int) -> Int { Int(frames[i * size]) | Int(frames[i * size + 1]) << 8 }

    static func window(_ start: Int, _ count: Int, shared: Int = 50, last: Bool = false) -> WindowJoiner.Window {
        WindowJoiner.Window(frames: Data(count: count * size), start: start, shared: shared, joined: true, endsRun: last)
    }

    static func main() {
        // A run that fits in one window passes through untouched.
        var joiner = WindowJoiner()
        let short = video(WindowJoiner.limitFrames)
        let whole = joiner.remaining(short)
        precondition(whole.count == 1 && !whole[0].joined && whole[0].frames == short && whole[0].start == 0)
        precondition(joiner.add("  two  spaces ", for: whole[0]).text == "two  spaces" && joiner.text == "two  spaces")

        // Longer runs are covered completely, in order, with shared frames.
        let due = WindowJoiner.limitFrames + 1
        for length in [due, 400, 517, 700, 1003] {
            joiner = WindowJoiner()
            let windows = joiner.remaining(video(length))
            precondition(windows.count >= 2 && windows[0].start == 0 && windows[0].shared == 0)
            var end = 0
            for (n, w) in windows.enumerated() {
                precondition(w.joined && w.endsRun == (n == windows.count - 1))
                precondition(index(w.frames, 0) == w.start && index(w.frames, w.count - 1) == w.start + w.count - 1)
                precondition(w.start + w.shared == end && index(w.fresh, 0) == end)
                precondition(w.count <= WindowJoiner.limitFrames)
                if n > 0 { precondition(w.shared >= overlap && w.count >= WindowJoiner.tailFrames) }
                if !w.endsRun { precondition(w.count == full) }
                end = w.start + w.count
            }
            precondition(end == length)
            // The next run starts afresh.
            precondition(!joiner.remaining(video(20))[0].joined)
        }

        joiner = WindowJoiner()
        precondition(joiner.draftInterval(after: 184) == 10 && joiner.draftInterval(after: 185) == 25)
        var ahead = video(due)
        _ = joiner.next(&ahead)
        precondition(joiner.draftInterval(after: 20) == 25)

        // Live layout matches the layout planned for leftover video.
        joiner = WindowJoiner()
        let stream = video(900)
        var fresh = Data(), live = [WindowJoiner.Window]()
        for i in 0..<900 {
            fresh.append(stream[(i * size)..<((i + 1) * size)])
            if joiner.isDue(fresh) {
                live.append(joiner.next(&fresh))
                precondition(joiner.draft(fresh).start == live.last!.start + full - overlap)
            }
        }
        live.append(joiner.last(fresh))
        let planned = joiner.remaining(stream)
        precondition(live.map(\.start) == planned.map(\.start) && live.map(\.frames) == planned.map(\.frames))

        // Shared words appear once, even when the windows disagree at the edges.
        joiner = WindowJoiner()
        let a = window(0, 200, shared: 0), b = window(150, 200), c = window(300, 100, last: true)
        var part = joiner.add("we should meet at the old brige", times: [20, 60, 100, 155, 170, 185, 197], for: a)
        precondition(part.kept == 0..<7 && part.previousEnd == nil && joiner.text == "we should meet at the old brige")
        let draft = joiner.preview("at the old bridge tomorrow morning", for: b)
        precondition(draft.hasPrefix("we should meet at the old") && draft.hasSuffix("tomorrow morning"))
        precondition(joiner.text.hasSuffix("brige"))
        part = joiner.add("ad the old bridge tomorrow after", times: [4, 21, 36, 50, 100, 180], for: b)
        precondition(joiner.text == "we should meet at the old bridge tomorrow after", joiner.text)
        precondition(part.previousEnd == 5 && part.kept == 2..<6 && part.fresh == "bridge tomorrow after")
        part = joiner.add("after lunch", times: [31, 70], for: c)
        precondition(joiner.text == "we should meet at the old bridge tomorrow after lunch", joiner.text)
        precondition(part.kept == 0..<2 && part.previousEnd == 5)

        // Without a shared word, each window keeps its own half.
        joiner = WindowJoiner()
        joiner.add("one two three", times: [50, 160, 190], for: a)
        joiner.add("uno dos four", times: [10, 40, 100], for: b)
        precondition(joiner.text == "one two dos four")

        // The same word far apart is two words.
        let seam = WindowJoiner.seam(["go", "now"], [100, 160], ["go", "home"], [195, 260], from: 150, to: 200)
        precondition(seam == (2, 0))

        // An empty window on either side loses nothing.
        joiner = WindowJoiner()
        joiner.add("one two", times: [50, 195], for: a)
        joiner.add("", times: [], for: b)
        joiner.add("three", times: [5], for: c)
        precondition(joiner.text == "one two three")

        // Missing or unusable times fall back to spreading words evenly.
        for bad in [nil, [1.0], [90, 10], [10, 500], [10, .nan]] as [[Double]?] {
            precondition(WindowJoiner.place(["abc", "def"], times: bad, count: 100) == [25, 75])
        }
        joiner = WindowJoiner()
        joiner.add("aaaa bbbb cccc dddd", for: window(0, 200, shared: 0))
        joiner.add("dddd eeee ffff gggg", for: window(150, 200))
        precondition(joiner.text == "aaaa bbbb cccc dddd eeee ffff gggg")

        // Separate runs are never joined.
        joiner = WindowJoiner()
        joiner.add("same words", times: [5, 15], for: window(0, 200, shared: 0))
        part = joiner.add("same words", times: [5, 15], for: window(0, 200, shared: 0))
        precondition(joiner.text == "same words same words" && part.previousEnd == nil)
        joiner.close()
        joiner.add("more", for: window(150, 100))
        precondition(joiner.text == "same words same words more")

        // A long stream of known words comes back exactly.
        joiner = WindowJoiner()
        let spoken = stride(from: 7, to: 3000, by: 9).map { (word: "w\($0 % 97)", at: $0) }
        for w in joiner.remaining(video(3000)) {
            let seen = spoken.filter { $0.at >= w.start && $0.at < w.start + w.count }
            let jitter = w.start % 3
            joiner.add(seen.map(\.word).joined(separator: " "),
                       times: seen.map { Double(min($0.at - w.start + jitter, w.count)) }, for: w)
        }
        precondition(joiner.text == spoken.map(\.word).joined(separator: " "))
        print("Window layout, joining, fallbacks and run boundaries passed")
    }
}
