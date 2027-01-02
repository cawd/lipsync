import Foundation
import Observation

/// One final window from the reader. The extra fields exist only when the
/// request asked to learn or to time its words and the engine supplied them.
struct ScoredReading: Equatable, Sendable {
    var text: String
    var confidence: Double? = nil
    var low = false
    var reading: String? = nil
    /// The frame within the window at which each word falls.
    var times: [Double]? = nil
}

enum ReadingFeedback: Equatable, Sendable {
    case confirm
    case correct(String)
}

/// A remembered example of how the user mouths a short span. An empty `heard`
/// is a word LipSync missed, an empty `corrected` is one it added by mistake.
struct CorrectionRecord: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let heard: String
    let corrected: String
    /// The first correction plus each later correction or confirmation.
    let count: Int
    var before: String? = nil
    var after: String? = nil
    var cutBefore: Bool? = nil
    var cutAfter: Bool? = nil

    private enum CodingKeys: String, CodingKey {
        case id, heard, corrected, count, before, after
        case cutBefore = "cut_before", cutAfter = "cut_after"
    }
}

extension CorrectionRecord {
    /// The words around the span, ready to show with the span between them.
    struct Sentence: Equatable {
        var lead: String
        var span: String
        var trail: String
        var text: String { lead + span + trail }
    }

    var isExtra: Bool { corrected.isEmpty }

    var title: String { isExtra ? "Extra “\(heard)”" : corrected }

    var origin: String {
        if isExtra { return "You removed it" }
        return heard.isEmpty ? "Missed earlier" : "Misread as “\(heard)”"
    }

    var taught: String? { count > 1 ? "Taught \(count)×" : nil }

    var sentence: Sentence? {
        var lead = (before ?? "").split(separator: " ")
        let right = after ?? ""
        guard !lead.isEmpty || !right.isEmpty else { return nil }
        // Keep the span inside the first lines of a long sentence.
        let trimmed = lead.count > 8
        if trimmed { lead = Array(lead.suffix(6)) }
        let left = lead.joined(separator: " ")
        let start = (trimmed || cutBefore == true ? "…" : "") + left
        let end = right + (cutAfter == true ? "…" : "")
        if isExtra {
            return Sentence(lead: start, span: "", trail: (left.isEmpty || right.isEmpty ? "" : " ") + end)
        }
        return Sentence(lead: left.isEmpty ? start : start + " ", span: corrected,
                        trail: right.isEmpty ? end : " " + end)
    }

    var spokenDescription: String {
        var parts = [isExtra ? "Extra \(heard), which you removed" : "\(corrected). \(origin)"]
        if let sentence { parts.append("From \(sentence.text.replacingOccurrences(of: "…", with: ""))") }
        if count > 1 { parts.append("Taught \(count) times") }
        return parts.joined(separator: ". ")
    }

    static func summary(_ count: Int) -> String {
        count == 1 ? "1 example" : "\(count) examples"
    }
}

enum ReviewLimits {
    static let maxReadings = 8
    static let rememberedReadings = 16
    static let maxIDLength = 16
    static let maxBytes = 4096

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= maxIDLength
    }

    /// A single line the cursor insertion path accepts.
    static func clean(_ text: String) -> String {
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
}

/// The final windows that contributed words to one phrase.
struct ReviewEvidence {
    private(set) var readings = [String]()
    private(set) var confidence = 1.0
    private(set) var low = false
    private var complete = true
    private var windows = 0
    // Parallel to `readings`: the words each window contributed.
    private var spans = [(kept: Range<Int>, total: Int)]()
    private var latestContributed = false

    /// Word ranges to send with feedback, or empty when every window is whole.
    var kept: [[Int]] {
        spans.allSatisfy { $0.kept == 0..<$0.total } ? [] : spans.map { [$0.kept.lowerBound, $0.kept.upperBound] }
    }

    /// A later, overlapping window replaced the end of the latest one.
    mutating func trimLatest(to end: Int) {
        guard latestContributed, let span = spans.last else { return }
        let start = min(span.kept.lowerBound, end)
        if start == end {
            readings.removeLast()
            spans.removeLast()
            latestContributed = false
        } else {
            spans[spans.count - 1].kept = start..<end
        }
    }

    mutating func add(_ window: ScoredReading, silent: Bool = false, kept: Range<Int>? = nil, total: Int = 0) {
        latestContributed = false
        // Silence before the first words need not be remembered.
        guard complete, !(silent && readings.isEmpty) else { return }
        windows += 1
        // The engine forgets its oldest readings during a very long hold.
        if windows > ReviewLimits.rememberedReadings { return drop() }
        if silent { return }
        guard let id = window.reading, ReviewLimits.validID(id),
              let score = window.confidence, score.isFinite,
              readings.count < ReviewLimits.maxReadings else { return drop() }
        readings.append(id)
        spans.append((kept ?? 0..<total, total))
        latestContributed = true
        confidence = min(confidence, min(max(score, 0), 1))
        low = low || window.low
    }

    /// A restarted engine no longer knows the windows read so far.
    mutating func forget() {
        if !readings.isEmpty { drop() }
    }

    private mutating func drop() {
        complete = false
        readings = []
        spans = []
        latestContributed = false
    }

    func reviewable(_ phrase: String) -> Bool {
        complete && low && (1...ReviewLimits.maxReadings).contains(readings.count)
            && !phrase.isEmpty && phrase.utf8.count <= ReviewLimits.maxBytes
    }
}

/// A finished phrase the user may confirm, correct or discard.
struct PhraseReview: Identifiable, Equatable {
    enum Answer: Equatable {
        case confirmed, corrected(String), dismissed, discarded
    }
    let id: UUID
    let phrase: String
    let confidence: Double
    let readings: [String]
    var kept = [[Int]]()
}

/// What became of a phrase typed while Self improvement is on.
struct Delivery {
    enum Outcome { case revised, untouched, uncertain }
    var issue: String?
    /// False only when nothing can have reached the editor.
    var mayHaveTyped = false
    /// Replaces the typed text, or removes it for an empty string.
    var revise: (@MainActor (String) async -> Outcome)?
    /// Told whether a later hold is waiting for this revision.
    var holdWaiting: (@MainActor (Bool) -> Void)?

    /// LipSync itself was in front, so there was nowhere to type.
    static let inFront = "Click where you want to type."
    static let keptInHistory = "Couldn’t update the text field. Your correction is in History."
    static let notRemoved = "Couldn’t remove the phrase from the text field. Delete it there."
    static let unconfirmed = "Couldn’t confirm the change. Check the text field."
    static let earlier = "The previous phrase wasn’t fully updated. Check the text field and History."
}

/// The corrections list shown in Learning. Commands run one at a time and
/// each change is followed by a fresh listing.
@MainActor @Observable
final class CorrectionLibrary {
    struct Source {
        var list: @MainActor () async throws -> [CorrectionRecord]
        var remove: @MainActor (String) async throws -> Void
        var clear: @MainActor () async throws -> Void
    }

    private(set) var entries = [CorrectionRecord]()
    private(set) var loading = false
    private(set) var loaded = false
    private(set) var error: String?
    @ObservationIgnored private let source: Source
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var pending = 0

    init(_ source: Source) { self.source = source }

    @discardableResult func refresh() -> Task<Void, Never> { run(nil) }

    @discardableResult func remove(_ id: String) -> Task<Void, Never> {
        entries.removeAll { $0.id == id }
        return run { [source] in try await source.remove(id) }
    }

    @discardableResult func clear() -> Task<Void, Never> {
        entries = []
        return run { [source] in try await source.clear() }
    }

    private func run(_ change: (@MainActor () async throws -> Void)?) -> Task<Void, Never> {
        let previous = queue
        pending += 1
        loading = true
        let task = Task {
            await previous?.value
            var failure: String?
            do { try await change?() } catch { failure = "Couldn’t update what LipSync learned. Try again." }
            do {
                let listed = try await source.list()
                // A later command will publish the settled list.
                if pending == 1 {
                    entries = listed
                    loaded = true
                }
            } catch {
                failure = failure ?? "Couldn’t load what LipSync learned. Try again."
            }
            self.error = failure
            pending -= 1
            if pending == 0 {
                loading = false
                queue = nil
            }
        }
        queue = task
        return task
    }
}
