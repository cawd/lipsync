import Testing
@testable import LipSyncCore

struct LongTextTests {
    private let prose: String = {
        let words = ["we", "should", "meet", "on", "thursday", "afternoon", "to", "review", "the", "plan", "again"]
        var seed: UInt64 = 42
        return (0..<6000).map { _ in
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return words[Int(seed >> 33) % words.count]
        }.joined(separator: " ")
    }()

    @Test func shortTextIsUnchanged() {
        let text = String(repeating: "a", count: 2000)
        #expect(LongText.tail(text, minimum: 1200, maximum: 2000) == text)
        #expect(LongText.tail("", minimum: 1200, maximum: 2000) == "")
        #expect(LongText.preview("a short phrase", limit: 700, keep: 450) == nil)
    }

    @Test func tailIsBoundedAndHoldsStill() {
        var previous = ""
        var moves = 0
        for length in stride(from: 2100, to: 20_000, by: 30) {
            let text = String(prose.prefix(length))
            let tail = LongText.tail(text, minimum: 1200, maximum: 2000)
            let body = String(tail.dropFirst())
            #expect(tail.first == "…")
            #expect((1200...2000).contains(body.utf8.count))
            #expect(text.hasSuffix(body))
            #expect(text.dropLast(body.count).last == " ")
            if body.prefix(40) != previous.prefix(40) { moves += 1 }
            previous = body
            // The phone receives only a sliding 4 KB window.
            if length > 5000 {
                let window = "…" + String(text.suffix(4093))
                #expect(LongText.tail(window, minimum: 1200, maximum: 2000) == tail)
            }
        }
        #expect(moves < 80)
    }

    @Test func tailWithoutSpacesKeepsScalars() {
        let tail = LongText.tail(String(repeating: "世", count: 3000), minimum: 1200, maximum: 2000)
        #expect(tail.dropFirst().allSatisfy { $0 == "世" })
        #expect(tail.utf8.count <= 2003)
    }

    @Test func previewEndsOnAWord() throws {
        let preview = try #require(LongText.preview(prose, limit: 700, keep: 450))
        let head = String(preview.dropLast())
        #expect(preview.last == "…")
        #expect(head.utf8.count <= 450)
        #expect(prose.hasPrefix(head + " "))
    }

    @Test func blocksKeepEveryWord() {
        let blocks = LongText.blocks(prose, size: 1500)
        #expect(blocks.count > 10)
        #expect(blocks.allSatisfy { $0.utf8.count <= 1500 && $0.last != " " })
        #expect(blocks.joined(separator: " ") == prose)
        let solid = String(repeating: "👩🏾‍💻", count: 500)
        #expect(LongText.blocks(solid, size: 1000).joined() == solid)
        #expect(LongText.blocks("", size: 1000).isEmpty)
    }
}
