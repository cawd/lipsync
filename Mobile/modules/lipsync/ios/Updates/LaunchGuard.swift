import Foundation

/// Decides whether a downloaded update is healthy. Pure state; the caller
/// persists `record` after every change and performs the returned action.
///
/// A new update gets little benefit of the doubt. One that has passed a trial
/// is retried and given up only after repeated failures.
struct LaunchGuard {
    static let healthyAfter: TimeInterval = 5
    static let defaultDeadline: TimeInterval = 20
    /// Consecutive missed deadlines or deaths a new update survives.
    static let strikesAllowed = 2
    /// Failures within `failureWindow` that end a proven update.
    static let failuresAllowed = 3
    static let failureWindow: TimeInterval = 24 * 3600
    static let remembered = 50
    static let provenRemembered = 10

    struct Trial: Codable, Equatable {
        var id: String
        var strikes = 0
        var lastStrike: Date?
        var foreground: Bool
        var since: Date
    }

    struct Record: Codable, Equatable {
        var trial: Trial?
        var quarantined: [String] = []
        var rolledBackFrom: String?
        var proven: [String] = []
        var failures: [String: [Date]] = [:]

        init() {}

        // Every field is optional on disk so that older and newer records still load.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            trial = try? c.decodeIfPresent(Trial.self, forKey: .trial)
            quarantined = (try? c.decodeIfPresent([String].self, forKey: .quarantined)) ?? []
            rolledBackFrom = try? c.decodeIfPresent(String.self, forKey: .rolledBackFrom)
            proven = (try? c.decodeIfPresent([String].self, forKey: .proven)) ?? []
            failures = (try? c.decodeIfPresent([String: [Date]].self, forKey: .failures)) ?? [:]
        }
    }

    enum Action: Equatable {
        case none
        case retry
        case quarantine(String)
        case fallback
    }

    var deadline = LaunchGuard.defaultDeadline
    private(set) var record: Record
    private(set) var current: String?
    private(set) var embedded = true
    private(set) var failed = false
    /// The update this launch replaced after it failed.
    private(set) var rolledBackFrom: String?
    private var healthy = false
    private var waited: TimeInterval = 0
    private var survived: TimeInterval = 0

    init(record: Record = Record()) { self.record = record }

    private var isProven: Bool { current.map(record.proven.contains) ?? false }

    private static func recent(_ date: Date, _ now: Date) -> Bool {
        abs(now.timeIntervalSince(date)) < failureWindow
    }

    /// Call before expo-updates picks an update. Returns an update to quarantine.
    mutating func recoverFromPreviousProcess(now: Date = Date()) -> String? {
        guard var trial = record.trial else { return nil }
        guard trial.foreground, Self.recent(trial.since, now) else {
            if trial.foreground { record.trial = nil }
            return nil
        }
        trial.foreground = false
        record.trial = trial
        if case .quarantine(let id) = strike(&trial, died: true, now: now) { return id }
        return nil
    }

    mutating func launch(id: String, embedded: Bool, foreground: Bool, now: Date = Date()) {
        current = id
        self.embedded = embedded
        failed = false
        healthy = false
        waited = 0
        survived = 0
        rolledBackFrom = record.rolledBackFrom
        if embedded {
            record.trial = nil
            record.rolledBackFrom = nil
            return
        }
        var trial = Trial(id: id, foreground: foreground, since: now)
        if let old = record.trial, old.id == id, let last = old.lastStrike, Self.recent(last, now) {
            trial.strikes = old.strikes
            trial.lastStrike = last
        }
        record.trial = trial
    }

    mutating func markHealthy() {
        guard !failed else { return }
        healthy = true
    }

    /// Advances by time spent in the foreground.
    mutating func tick(_ seconds: TimeInterval, now: Date = Date()) -> Action {
        guard !failed, !embedded, var trial = record.trial else { return .none }
        if healthy {
            survived += seconds
            if survived >= Self.healthyAfter { pass() }
            return .none
        }
        waited += seconds
        guard waited >= deadline else { return .none }
        failed = true
        trial.foreground = false
        return strike(&trial, died: false, now: now)
    }

    mutating func enteredForeground() {
        if !failed { record.trial?.foreground = true }
    }

    mutating func enteredBackground() {
        guard record.trial != nil, !failed else { return }
        if healthy { pass() } else { record.trial?.foreground = false }
    }

    /// A fatal error in the running bundle.
    mutating func fail(now: Date = Date()) -> Action {
        guard let current, !failed else { return .none }
        failed = true
        if embedded {
            let key = "embedded"
            // A bundle that never came up, or keeps failing, needs the fallback screen.
            if !healthy || tooManyFailures(key, now: now) {
                record.failures[key] = nil
                return .fallback
            }
            return .retry
        }
        if isProven, !tooManyFailures(current, now: now) {
            record.trial?.foreground = false
            return .retry
        }
        return quarantine(current)
    }

    private mutating func strike(_ trial: inout Trial, died: Bool, now: Date) -> Action {
        let proven = record.proven.contains(trial.id)
        if let last = trial.lastStrike, !Self.recent(last, now) { trial.strikes = 0 }
        trial.strikes += 1
        trial.lastStrike = now
        record.trial = trial
        if proven {
            // Apps die for many reasons, so only repeated deaths count against a proven update.
            if died {
                guard trial.strikes >= Self.strikesAllowed else { return .retry }
                record.trial?.strikes = 0
            }
            return tooManyFailures(trial.id, now: now) ? quarantine(trial.id) : .retry
        }
        return trial.strikes >= Self.strikesAllowed ? quarantine(trial.id) : .retry
    }

    private mutating func tooManyFailures(_ key: String, now: Date) -> Bool {
        var list = (record.failures[key] ?? []).filter { Self.recent($0, now) }
        list.append(now)
        record.failures[key] = list
        return list.count >= Self.failuresAllowed
    }

    private mutating func pass() {
        record.trial = nil
        record.rolledBackFrom = nil
        guard let current else { return }
        record.proven.removeAll { $0 == current }
        record.proven.append(current)
        record.proven = Array(record.proven.suffix(Self.provenRemembered))
        let kept = Set(record.proven + ["embedded"])
        record.failures = record.failures.filter { kept.contains($0.key) }
    }

    @discardableResult
    private mutating func quarantine(_ id: String) -> Action {
        record.trial = nil
        record.rolledBackFrom = id
        record.proven.removeAll { $0 == id }
        record.failures[id] = nil
        if !record.quarantined.contains(id) { record.quarantined.append(id) }
        record.quarantined = Array(record.quarantined.suffix(Self.remembered))
        return .quarantine(id)
    }
}

/// When to look for updates and when to apply one.
struct UpdateSchedule {
    static let checkEvery: TimeInterval = 15 * 60
    static let applyAfter: TimeInterval = 30

    var lastCheck: Date?
    var backgrounded: Date?
    var applyAfter = UpdateSchedule.applyAfter

    func shouldCheck(now: Date) -> Bool {
        guard let lastCheck else { return true }
        let age = now.timeIntervalSince(lastCheck)
        return age >= Self.checkEvery || age < 0
    }

    /// Consumes the time spent away and says whether a waiting update may apply.
    mutating func returned(now: Date) -> Bool {
        defer { backgrounded = nil }
        guard let backgrounded else { return false }
        return now.timeIntervalSince(backgrounded) >= applyAfter
    }
}
