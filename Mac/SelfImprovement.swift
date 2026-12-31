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

struct CorrectionRecord: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let heard: String
    let corrected: String
    let count: Int
}

struct CorrectionPage: Equatable, Sendable {
    var entries: [CorrectionRecord]
    var total: Int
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

    static let keptInHistory = "Couldn’t update the text field. Your correction is in History."
    static let notRemoved = "Couldn’t remove the phrase from the text field. Delete it there."
    static let unconfirmed = "Couldn’t confirm the change. Check the text field."
    static let earlier = "The previous phrase wasn’t fully updated. Check the text field and History."
}

/// The corrections list shown in Settings. Commands run one at a time and
/// each change is followed by a fresh listing.
@MainActor @Observable
final class CorrectionLibrary {
    struct Source {
        var list: @MainActor () async throws -> CorrectionPage
        var remove: @MainActor (String) async throws -> Void
        var clear: @MainActor () async throws -> Void
    }

    private(set) var entries = [CorrectionRecord]()
    private(set) var total = 0
    private(set) var loading = false
    private(set) var loaded = false
    private(set) var error: String?
    @ObservationIgnored private let source: Source
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var pending = 0

    init(_ source: Source) { self.source = source }

    @discardableResult func refresh() -> Task<Void, Never> { run(nil) }

    @discardableResult func remove(_ id: String) -> Task<Void, Never> {
        if let index = entries.firstIndex(where: { $0.id == id }) {
            entries.remove(at: index)
            total = max(entries.count, total - 1)
        }
        return run { [source] in try await source.remove(id) }
    }

    @discardableResult func clear() -> Task<Void, Never> {
        entries = []
        total = 0
        return run { [source] in try await source.clear() }
    }

    private func run(_ change: (@MainActor () async throws -> Void)?) -> Task<Void, Never> {
        let previous = queue
        pending += 1
        loading = true
        let task = Task {
            await previous?.value
            var failure: String?
            do { try await change?() } catch { failure = "Couldn’t update corrections. Try again." }
            do {
                let page = try await source.list()
                // A later command will publish the settled list.
                if pending == 1 {
                    entries = page.entries
                    total = max(page.total, page.entries.count)
                    loaded = true
                }
            } catch {
                failure = failure ?? "Couldn’t load corrections. Try again."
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
