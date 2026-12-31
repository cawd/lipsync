import Darwin
import Foundation
import notify

/// Shared only between this keyboard and its containing app. A separate file
/// keeps approved words out of capture commands, transcripts and diagnostics.
public struct KeyboardVocabulary: Sendable {
    public static let limit = 24
    private let directory: URL
    private let notification: String
    private var file: URL { directory.appendingPathComponent("approved.json") }

    public init() throws {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "LipSyncAppGroup") as? String,
              group.hasPrefix("group."),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { throw Failure.noGroup }
        self.init(directory: container, notification: group + ".vocabulary.v1")
    }

    init(directory: URL, notification: String = "LipSyncShared.tests.vocabulary") {
        self.directory = directory.appendingPathComponent("LipSyncVocabulary", isDirectory: true)
        self.notification = notification
    }

    /// Keep English words and short phrases. Never turn line breaks, URLs or
    /// phone numbers into seemingly valid words by deleting their separators.
    public static func normalized(_ value: String) -> String? {
        guard value.utf8.count <= 256 else { return nil }
        let parts = value.replacingOccurrences(of: "’", with: "'").split(separator: " ")
        guard (1...6).contains(parts.count) else { return nil }
        for part in parts {
            var needsLetter = true
            for byte in part.utf8 {
                switch byte {
                case 65...90, 97...122: needsLetter = false
                case 39, 45:
                    guard !needsLetter else { return nil }
                    needsLetter = true
                default: return nil
                }
            }
            guard !needsLetter else { return nil }
        }
        let result = parts.joined(separator: " ")
        return result.count <= 64 ? result : nil
    }

    private static func validated(_ words: [String]) throws -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for word in words {
            guard let clean = normalized(word) else { throw Failure.invalid }
            if seen.insert(clean.lowercased()).inserted { result.append(clean) }
            guard result.count <= limit else { throw Failure.tooMany }
        }
        return result
    }

    public func load() throws -> [String] {
        do {
            let data = try Data(contentsOf: file)
            return try Self.validated(JSONDecoder().decode([String].self, from: data))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    public func save(_ words: [String]) throws {
        try update { $0 = words }
    }

    /// Lock the read and edit together so imports never overwrite concurrent
    /// manual edits in the app. The body should only modify the supplied array.
    @discardableResult
    public func update(_ body: (inout [String]) throws -> Void) throws -> [String] {
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try folder.setResourceValues(resources)
        let lock = open(folder.appendingPathComponent("words.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Failure.unavailable }
        defer { close(lock) }
        let deadline = DispatchTime.now() + .milliseconds(50)
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, DispatchTime.now() < deadline else { throw Failure.unavailable }
            usleep(500)
        }

        let before = try load()
        var edited = before
        try body(&edited)
        let approved = try Self.validated(edited)
        guard approved != before else { return before }
        if approved.isEmpty {
            try FileManager.default.removeItem(at: file)
        } else {
            var options: Data.WritingOptions = .atomic
            #if os(iOS)
            options.insert(.completeFileProtection)
            #endif
            try JSONEncoder().encode(approved).write(to: file, options: options)
        }
        notify_post(notification)
        return approved
    }

    /// Keep the returned token alive. Notifications contain no vocabulary.
    public func observe(_ handler: @escaping () -> Void) -> AnyObject {
        Observer(notification, handler: handler)
    }

    private final class Observer {
        var token: Int32 = -1
        init(_ name: String, handler: @escaping () -> Void) {
            notify_register_dispatch(name, &token, .main) { _ in handler() }
        }
        deinit { if token != -1 { notify_cancel(token) } }
    }

    private enum Failure: LocalizedError {
        case noGroup, invalid, tooMany, unavailable
        var errorDescription: String? {
            switch self {
            case .noGroup: return "Check the App Group and keyboard Full Access."
            case .invalid: return "Use up to six English words and 64 characters. Apostrophes and hyphens are allowed."
            case .tooMany: return "Save up to 24 entries. Remove an entry before adding another."
            case .unavailable: return "Vocabulary is unavailable. Try again."
            }
        }
    }
}
