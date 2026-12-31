import Foundation

/// Bounded excerpts of long transcripts. Sizes are UTF-8 bytes, so the cost
/// of a live excerpt depends only on the excerpt.
enum LongText {
    /// Return `text` whole up to `maximum` bytes. Beyond that, return "…" and
    /// between `minimum` and `maximum` trailing bytes. The cut follows the
    /// content, so it holds still while text is appended, even when `text`
    /// is itself a sliding window.
    static func tail(_ text: String, minimum: Int, maximum: Int) -> String {
        let bytes = text.utf8
        guard bytes.count > maximum else { return text }
        let window = Array(bytes.suffix(maximum))
        let span = maximum - minimum
        let spacing = UInt64(max(1, span / 10))
        var cut: Int?
        var fallback: (index: Int, score: UInt64)?
        for index in 1..<max(1, span) where window[index - 1] == 0x20 && window[index] != 0x20 {
            let score = hash(window[index..<min(window.count, index + 24)])
            if score % spacing == 0 { cut = index; break }
            if fallback == nil || score < fallback!.score { fallback = (index, score) }
        }
        var start = cut ?? fallback?.index ?? 0
        while start < window.count && window[start] & 0xC0 == 0x80 { start += 1 }
        return "…" + String(decoding: window[start...], as: UTF8.self)
    }

    /// The opening of a long text, or nil when it is short enough to show whole.
    static func preview(_ text: String, limit: Int, keep: Int) -> String? {
        guard text.utf8.count > limit else { return nil }
        let head = text[..<boundary(in: text, from: text.startIndex, bytes: keep)]
        return head.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// Consecutive blocks of about `size` bytes, split between words.
    static func blocks(_ text: String, size: Int) -> [Substring] {
        var result = [Substring]()
        var start = text.startIndex
        while start < text.endIndex {
            let end = boundary(in: text, from: start, bytes: size)
            var trimmed = end
            if end < text.endIndex {
                while trimmed > start, text[text.index(before: trimmed)].isWhitespace {
                    trimmed = text.index(before: trimmed)
                }
            }
            if trimmed > start { result.append(text[start..<trimmed]) }
            start = end
        }
        return result
    }

    private static func boundary(in text: String, from start: String.Index, bytes: Int) -> String.Index {
        guard let limit = text.utf8.index(start, offsetBy: bytes, limitedBy: text.endIndex),
              limit < text.endIndex else { return text.endIndex }
        var index = start
        var wordEnd: String.Index?
        var count = 0
        while index < limit {
            let character = text[index]
            let next = text.index(after: index)
            if character.isWhitespace, count > bytes / 2 { wordEnd = next }
            if next > limit && index > start { break }
            count += character.utf8.count
            index = next
        }
        return wordEnd ?? index
    }

    private static func hash(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        var value: UInt64 = 0xcbf29ce484222325
        for byte in bytes { value = (value ^ UInt64(byte)) &* 0x100000001b3 }
        value ^= value >> 33
        value = value &* 0xff51afd7ed558ccd
        return value ^ (value >> 33)
    }
}
