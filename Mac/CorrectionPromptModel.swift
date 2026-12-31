import Foundation

enum CorrectionAnswer: Equatable, Sendable { case confirmed, corrected(String), dismissed, discarded }

/// One word span LipSync learned. An empty `heard` is a word it missed,
/// an empty `corrected` is a word it should leave out.
struct LearnedCorrection: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let heard: String
    let corrected: String
    let count: Int
}

extension LearnedCorrection {
    enum Kind: Equatable, Sendable { case replacement, addition, removal }

    var kind: Kind {
        if heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .addition }
        if corrected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .removal }
        return .replacement
    }

    var spokenDescription: String {
        let change = switch kind {
        case .replacement: "\(heard), corrected to \(corrected)"
        case .addition: "Add \(corrected)"
        case .removal: "Leave out \(heard)"
        }
        return count > 1 ? "\(change). Confirmed \(count) times" : change
    }

    static let pageSize = 8

    /// The engine may send only the newest entries.
    static func summary(shown: Int, total: Int) -> String {
        let all = max(shown, total)
        if shown < all { return "Newest \(shown) of \(all) corrections" }
        return all == 1 ? "1 correction" : "\(all) corrections"
    }
}

/// State of one prompt. Time is passed in so the countdown is deterministic.
struct CorrectionPromptModel: Equatable, Sendable {
    enum Phase: Equatable, Sendable { case reviewing, editing, finished(CorrectionAnswer) }
    enum Problem: Equatable, Sendable { case empty, tooLong }

    struct Word: Equatable, Sendable {
        let text: String
        /// UTF-16 range in `phrase`.
        let range: NSRange
    }

    static let maxBytes = 4096
    static let resumeGrace: TimeInterval = 4

    let phrase: String
    let lifetime: TimeInterval
    private(set) var phase = Phase.reviewing
    private(set) var draft: String
    private(set) var selection: NSRange?
    private(set) var hovering = false
    private var banked: TimeInterval
    private var runningSince: TimeInterval?

    init(phrase: String, now: TimeInterval, extended: Bool = false) {
        let clean = Self.normalized(phrase)
        self.phrase = clean
        draft = clean
        let words = Double(clean.split(separator: " ").count)
        let base = min(15, 7 + words * 0.35)
        lifetime = extended ? min(40, base * 3) : base
        banked = lifetime
        runningSince = now
    }

    /// One line without control characters, which cannot be typed at the cursor.
    static func normalized(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar.properties.generalCategory == .control || CharacterSet.newlines.contains(scalar) {
                scalars.append(" ")
            } else if !(0xF700...0xF8FF).contains(scalar.value) {
                scalars.append(scalar)
            }
        }
        return String(scalars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    var answer: CorrectionAnswer? {
        if case .finished(let answer) = phase { return answer }
        return nil
    }

    var isEditing: Bool { phase == .editing }
    var isCountingDown: Bool { runningSince != nil }

    var words: [Word] {
        var result: [Word] = []
        var offset = 0
        for part in phrase.split(separator: " ") {
            let length = part.utf16.count
            result.append(Word(text: String(part), range: NSRange(location: offset, length: length)))
            offset += length + 1
        }
        return result
    }

    var problem: Problem? {
        let text = Self.normalized(draft)
        if text.isEmpty { return .empty }
        return text.utf8.count > Self.maxBytes ? .tooLong : nil
    }

    var hasChanges: Bool { Self.normalized(draft) != phrase }

    /// UTF-16 ranges of words in `draft` that were not in `phrase`.
    var changedRanges: [NSRange] {
        var tokens: [(String, NSRange)] = []
        var start: String.Index?
        func close(_ end: String.Index) {
            guard let begin = start else { return }
            tokens.append((String(draft[begin..<end]), NSRange(begin..<end, in: draft)))
            start = nil
        }
        for index in draft.indices {
            if draft[index].isWhitespace { close(index) } else if start == nil { start = index }
        }
        close(draft.endIndex)
        guard tokens.count <= 200 else { return [] }
        let difference = tokens.map(\.0).difference(from: words.map(\.text))
        return difference.insertions.compactMap {
            if case .insert(let offset, _, _) = $0 { tokens[offset].1 } else { nil }
        }
    }

    // MARK: Countdown

    func remaining(at now: TimeInterval) -> TimeInterval {
        guard let runningSince else { return banked }
        return max(0, banked - max(0, now - runningSince))
    }

    func fraction(at now: TimeInterval) -> Double {
        lifetime > 0 ? min(1, remaining(at: now) / lifetime) : 0
    }

    mutating func tick(at now: TimeInterval) {
        if phase == .reviewing, isCountingDown, remaining(at: now) <= 0 { finish(.dismissed) }
    }

    mutating func setHovering(_ inside: Bool, at now: TimeInterval) {
        guard answer == nil, inside != hovering else { return }
        hovering = inside
        guard phase == .reviewing else { return }
        if inside { pause(at: now) } else { resume(at: now) }
    }

    private mutating func pause(at now: TimeInterval) {
        banked = remaining(at: now)
        runningSince = nil
    }

    private mutating func resume(at now: TimeInterval) {
        banked = max(banked, min(lifetime, Self.resumeGrace))
        runningSince = hovering ? nil : now
    }

    // MARK: Actions

    mutating func beginEditing(selecting range: NSRange? = nil, at now: TimeInterval) {
        guard phase == .reviewing else { return }
        pause(at: now)
        phase = .editing
        draft = phrase
        let length = phrase.utf16.count
        selection = range.flatMap { $0.location >= 0 && NSMaxRange($0) <= length ? $0 : nil }
    }

    mutating func update(_ text: String) {
        if isEditing { draft = text }
    }

    /// Back out of an edit with a fresh countdown.
    mutating func cancelEditing(at now: TimeInterval) {
        guard isEditing else { return }
        phase = .reviewing
        draft = phrase
        selection = nil
        banked = lifetime
        resume(at: now)
    }

    mutating func confirm() {
        if phase == .reviewing { finish(.confirmed) }
    }

    mutating func submit() {
        switch phase {
        case .reviewing: finish(.confirmed)
        case .editing:
            guard problem == nil else { return }
            let text = Self.normalized(draft)
            finish(text == phrase ? .confirmed : .corrected(text))
        case .finished: break
        }
    }

    mutating func escape(at now: TimeInterval) {
        if isEditing { cancelEditing(at: now) } else { dismiss() }
    }

    mutating func dismiss() { finish(.dismissed) }

    /// Throw the phrase away. Only offered while reviewing, so Delete in the
    /// editor keeps its usual meaning.
    mutating func discard() {
        if phase == .reviewing { finish(.discarded) }
    }

    private mutating func finish(_ answer: CorrectionAnswer) {
        guard self.answer == nil else { return }
        phase = .finished(answer)
        runningSince = nil
    }
}

extension CorrectionAnswer {
    /// Answers that may still change the editor after the prompt closes.
    var revises: Bool {
        switch self {
        case .corrected, .discarded: true
        case .confirmed, .dismissed: false
        }
    }
}

/// Holds the pending completion so every presentation answers exactly once,
/// even when a completion presents or dismisses again.
@MainActor
final class CorrectionPromptSession {
    private(set) var model: CorrectionPromptModel?
    private var completion: (@MainActor (CorrectionAnswer) -> Void)?
    private(set) var generation = 0

    var isPresented: Bool { completion != nil }

    /// Returns false when the phrase was blank or a replaced completion took over.
    @discardableResult
    func begin(phrase: String, now: TimeInterval, extended: Bool = false,
               completion: @escaping @MainActor (CorrectionAnswer) -> Void) -> Bool {
        generation += 1
        let mine = generation
        let previous = take()
        previous?(.dismissed)
        guard mine == generation else {
            completion(.dismissed)
            return false
        }
        let next = CorrectionPromptModel(phrase: phrase, now: now, extended: extended)
        guard !next.phrase.isEmpty else {
            completion(.dismissed)
            return false
        }
        model = next
        self.completion = completion
        return true
    }

    /// Applies a change. When it ends the prompt, `teardown` runs before the completion.
    func apply(teardown: (CorrectionAnswer) -> Void = { _ in },
               _ change: (inout CorrectionPromptModel) -> Void) {
        guard var current = model, isPresented else { return }
        change(&current)
        model = current
        guard let answer = current.answer, let done = take() else { return }
        teardown(answer)
        done(answer)
    }

    func dismiss(teardown: (CorrectionAnswer) -> Void = { _ in }) {
        apply(teardown: teardown) { $0.dismiss() }
    }

    private func take() -> (@MainActor (CorrectionAnswer) -> Void)? {
        defer { completion = nil }
        return completion
    }
}

/// Where the prompt sits beside the pill, in AppKit screen coordinates.
struct CorrectionPromptLayout: Equatable, Sendable {
    /// The side of the pill the card grows toward.
    enum Side: Equatable, Sendable { case above, below, right, left }

    static let gap: CGFloat = 12
    static let margin: CGFloat = 8
    static let tailInset: CGFloat = 30

    let side: Side
    let frame: CGRect
    let pill: CGRect
    /// Offset of the pointer along the card edge facing the pill, from the
    /// left for horizontal edges and from the top for vertical ones.
    let tail: CGFloat

    static func side(for pill: CGRect, in area: CGRect) -> Side {
        if pill.height > pill.width { return pill.midX < area.midX ? .right : .left }
        return pill.midY < area.midY ? .above : .below
    }

    init(pill: CGRect, size: CGSize, in area: CGRect) {
        let side = Self.side(for: pill, in: area)
        let safe = area.insetBy(dx: min(Self.margin, area.width / 2), dy: min(Self.margin, area.height / 2))
        let width = min(size.width, safe.width), height = min(size.height, safe.height)
        func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            max(low, min(high, value))
        }
        var x = pill.midX - width / 2, y = pill.midY - height / 2
        switch side {
        case .above: y = pill.maxY + Self.gap
        case .below: y = pill.minY - Self.gap - height
        case .right: x = pill.maxX + Self.gap
        case .left: x = pill.minX - Self.gap - width
        }
        x = clamp(x, safe.minX, safe.maxX - width)
        y = clamp(y, safe.minY, safe.maxY - height)
        self.side = side
        self.pill = pill
        frame = CGRect(x: x, y: y, width: width, height: height)
        switch side {
        case .above, .below:
            let inset = min(Self.tailInset, width / 2)
            tail = clamp(pill.midX - x, inset, width - inset)
        case .right, .left:
            let inset = min(Self.tailInset, height / 2)
            tail = clamp(y + height - pill.midY, inset, height - inset)
        }
    }

    /// Converts a screen rect into top-left coordinates inside `canvas`.
    static func local(_ rect: CGRect, in canvas: CGRect) -> CGRect {
        CGRect(x: rect.minX - canvas.minX, y: canvas.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    /// The surface between the pill (0) and the card (1), in top-left
    /// coordinates. The edge facing the pill pulls away first, opening a gap
    /// while the rest still grows. Overshoot swells the card slightly.
    static func morph(from pill: CGRect, to card: CGRect, side: Side, progress: CGFloat) -> CGRect {
        let p = max(0, progress)
        let t = min(1, p)
        let detach = 1 - pow(1 - min(1, t / 0.7), 2)
        func mix(_ a: CGFloat, _ b: CGFloat, _ k: CGFloat) -> CGFloat { a + (b - a) * k }
        let minX = mix(pill.minX, card.minX, side == .right ? detach : t)
        let maxX = mix(pill.maxX, card.maxX, side == .left ? detach : t)
        let minY = mix(pill.minY, card.minY, side == .below ? detach : t)
        let maxY = mix(pill.maxY, card.maxY, side == .above ? detach : t)
        let rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        let swell = max(0, p - 1) * 0.5
        return rect.insetBy(dx: -card.width * swell / 2, dy: -card.height * swell / 2)
    }
}
