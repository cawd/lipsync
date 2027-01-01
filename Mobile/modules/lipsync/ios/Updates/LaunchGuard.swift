import Foundation

/// Decides whether a downloaded update is healthy. Pure state; the caller
/// persists `record` after every change and performs the returned action.
struct LaunchGuard {
    static let healthyAfter: TimeInterval = 5
    static let deadline: TimeInterval = 10
    static let deathsAllowed = 2
    static let remembered = 50

    struct Trial: Codable, Equatable {
        var id: String
        var deaths: Int
        var foreground: Bool
    }

    struct Record: Codable, Equatable {
        var trial: Trial?
        var quarantined: [String] = []
        var rolledBackFrom: String?
    }

    enum Action: Equatable {
        case none
        case quarantine(String)
        case fallback
    }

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

    /// Call before expo-updates picks an update. Returns an update to quarantine.
    mutating func recoverFromPreviousProcess() -> String? {
        guard var trial = record.trial, trial.foreground else { return nil }
        trial.deaths += 1
        trial.foreground = false
        record.trial = trial
        guard trial.deaths >= Self.deathsAllowed else { return nil }
        quarantine(trial.id)
        return trial.id
    }

    mutating func launch(id: String, embedded: Bool, foreground: Bool) {
        current = id
        rolledBackFrom = record.rolledBackFrom
        if embedded { record.rolledBackFrom = nil }
        self.embedded = embedded
        failed = false
        healthy = false
        waited = 0
        survived = 0
        if embedded {
            record.trial = nil
            return
        }
        let deaths = record.trial?.id == id ? record.trial!.deaths : 0
        record.trial = Trial(id: id, deaths: deaths, foreground: foreground)
    }

    mutating func markHealthy() {
        guard !failed else { return }
        healthy = true
    }

    /// Advances by time spent in the foreground.
    mutating func tick(_ seconds: TimeInterval) -> Action {
        guard !failed, !embedded, record.trial != nil else { return .none }
        if healthy {
            survived += seconds
            if survived >= Self.healthyAfter { pass() }
            return .none
        }
        waited += seconds
        return waited >= Self.deadline ? fail() : .none
    }

    mutating func enteredForeground() {
        if !failed { record.trial?.foreground = true }
    }

    mutating func enteredBackground() {
        guard record.trial != nil, !failed else { return }
        if healthy { pass() } else { record.trial?.foreground = false }
    }

    mutating func fail() -> Action {
        guard let current, !failed else { return .none }
        failed = true
        if embedded { return .fallback }
        quarantine(current)
        return .quarantine(current)
    }

    private mutating func pass() {
        record.trial = nil
        record.rolledBackFrom = nil
    }

    private mutating func quarantine(_ id: String) {
        record.trial = nil
        record.rolledBackFrom = id
        if !record.quarantined.contains(id) { record.quarantined.append(id) }
        record.quarantined = Array(record.quarantined.suffix(Self.remembered))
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
