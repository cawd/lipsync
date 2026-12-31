import Darwin
import Foundation

/// Small, durable mailbox. Only the App Group contains the data. Notifications are
/// best-effort wakeups and may be coalesced, so clients also poll the mailbox.
public final class SharedIPC: Sendable {
    private struct Mailbox: Codable, Equatable {
        var status: SessionStatus?
        var commands: [CaptureCommand] = []
        var transcripts: [Transcript] = []
    }

    private let mailboxURL: URL
    private let lockURL: URL

    public convenience init() throws {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "LipSyncAppGroup") as? String,
              group.hasPrefix("group."),
              let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else {
            throw NSError(domain: "LipSyncShared", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Check the LipSync App Group and keyboard Full Access."
            ])
        }
        try self.init(directory: directory)
    }

    init(directory: URL) throws {
        var folder = directory.appendingPathComponent("LipSyncIPC-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        mailboxURL = folder.appendingPathComponent("mailbox.json")
        lockURL = folder.appendingPathComponent("mailbox.lock")
    }

    public func send(_ command: CaptureCommand) throws {
        try update { mailbox in
            // Remove the previous draft even if the app is slow to acknowledge.
            if command.kind == .stop || command.kind == .begin ||
                (command.kind == .cancel && mailbox.status?.requestID == command.requestID) {
                mailbox.status?.preview = nil
            }
            mailbox.commands.append(command)
            if mailbox.commands.count > 32 { mailbox.commands.removeFirst() }
        }
        ChangeObserver.post()
    }

    public func drainCommands() throws -> [CaptureCommand] {
        try update { mailbox in
            defer { mailbox.commands.removeAll() }
            return mailbox.commands
        }
    }

    public func publish(_ status: SessionStatus) throws {
        try update { $0.status = status }
        ChangeObserver.post()
    }

    public func status() throws -> SessionStatus? {
        // Atomic replacement makes a read-only snapshot safe without a lock.
        try read().status
    }

    public func publish(_ transcript: Transcript) throws {
        try update { mailbox in
            if mailbox.status?.requestID == transcript.requestID { mailbox.status?.preview = nil }
            mailbox.transcripts.removeAll { $0.requestID == transcript.requestID }
            mailbox.transcripts.append(transcript)
            if mailbox.transcripts.count > 8 { mailbox.transcripts.removeFirst() }
        }
        ChangeObserver.post()
    }

    public func takeTranscript(for requestID: UUID) throws -> Transcript? {
        try update { mailbox in
            guard let index = mailbox.transcripts.firstIndex(where: { $0.requestID == requestID })
            else { return nil }
            return mailbox.transcripts.remove(at: index)
        }
    }

    /// Retain the returned token for as long as the handler should receive wakeups.
    public func observe(_ handler: @escaping () -> Void) -> AnyObject {
        ChangeObserver(handler)
    }

    private func read() throws -> Mailbox {
        do {
            return try JSONDecoder().decode(Mailbox.self, from: Data(contentsOf: mailboxURL))
        } catch CocoaError.fileReadNoSuchFile {
            return Mailbox()
        }
    }

    // The lock is on a separate, stable inode. Never wait indefinitely for a
    // suspended process, and never hold it across a callback, async task or ML work.
    private func update<T>(_ mutate: (inout Mailbox) -> T) throws -> T {
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let deadline = DispatchTime.now() + .milliseconds(40)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK, DispatchTime.now() < deadline else {
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            usleep(500)
        }

        let original = try read()
        var mailbox = original
        // Clear abandoned requests and unclaimed results on the next heartbeat.
        if mailbox.status?.isFresh == false { mailbox.status?.preview = nil }
        mailbox.commands.removeAll { abs($0.createdAt.timeIntervalSinceNow) > 10 }
        mailbox.transcripts.removeAll { abs($0.createdAt.timeIntervalSinceNow) > 60 }
        let result = mutate(&mailbox)
        if mailbox != original {
            var options: Data.WritingOptions = [.atomic]
            #if os(iOS)
            options.insert(.completeFileProtection)
            #endif
            try JSONEncoder().encode(mailbox).write(to: mailboxURL, options: options)
        }
        return result
    }
}

/// A single process-lifetime Darwin registration avoids passing unretained Swift
/// object pointers into callbacks racing with keyboard dismissal.
private final class ChangeObserver {
    private static let name = (Bundle.main.object(forInfoDictionaryKey: "LipSyncAppGroup") as? String
                               ?? "LipSyncShared.tests") + ".mailbox.v1"
    private static let registration: Void = {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .init(ChangeObserver.name), object: nil)
                }
            },
            name as CFString, nil, .deliverImmediately
        )
    }()

    static func post() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, false
        )
    }

    private let token: NSObjectProtocol

    init(_ handler: @escaping () -> Void) {
        _ = Self.registration
        token = NotificationCenter.default.addObserver(
            forName: .init(Self.name), object: nil, queue: nil
        ) { _ in handler() }
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}
