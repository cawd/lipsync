import CryptoKit
import Darwin
import Foundation

struct ModelFailure: LocalizedError {
    let message: String
    var retryable = false
    init(_ message: String, retryable: Bool = false) {
        self.message = message
        self.retryable = retryable
    }
    var errorDescription: String? { message }
}

/// One pinned file. `name` is relative to the models folder.
struct ModelFile: Codable, Sendable, Equatable {
    let name: String
    let sha256: String
    let size: Int64
    var url: URL? = nil
    var repo: String? = nil
    var revision: String? = nil
    var remote: String? = nil
}

enum ModelDigest {
    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Feed a file into `hasher`, honoring cancellation.
    static func update(_ hasher: inout SHA256, from url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            try Task.checkCancellation()
            let more = try autoreleasepool {
                guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
                hasher.update(data: chunk)
                return true
            }
            if !more { return }
        }
    }

    static func of(_ url: URL) throws -> String {
        var hasher = SHA256()
        try update(&hasher, from: url)
        return hex(hasher.finalize())
    }

    static func size(_ url: URL) -> Int64? {
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Int64(info.st_size)
    }

    static func matches(_ url: URL, _ file: ModelFile) throws -> Bool {
        guard size(url) == file.size else { return false }
        do { return try of(url) == file.sha256 } catch is CancellationError { throw CancellationError() }
        catch { return false }
    }
}

/// Downloads one file into a resumable partial file and verifies it.
struct ModelDownloader: Sendable {
    var configuration: @Sendable () -> URLSessionConfiguration = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 7 * 24 * 3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpAdditionalHeaders = ["User-Agent": "LipSync"]
        return config
    }
    /// Consecutive attempts that make no progress before giving up.
    var attempts = 6
    var backoff: @Sendable (Int) -> Duration = { .seconds(min(30, 1 << min($0, 5))) }
    var allowInsecure = false

    /// Leaves verified bytes at `part`. `progress` receives the bytes on disk.
    func fetch(_ file: ModelFile, to part: URL,
               progress: @escaping @Sendable (Int64) -> Void,
               retrying: @escaping @Sendable () -> Void = {}) async throws {
        guard let url = file.url, url.scheme == "https" || allowInsecure else {
            throw ModelFailure("This download address isn’t secure.")
        }
        var failures = 0
        var mismatches = 0
        while true {
            try Task.checkCancellation()
            var have = ModelDigest.size(part) ?? 0
            if have > file.size {
                try? FileManager.default.removeItem(at: part)
                have = 0
            }
            var hasher = SHA256()
            if have > 0 { try ModelDigest.update(&hasher, from: part) }
            progress(have)
            if have < file.size {
                let transfer = try Transfer(file: file, part: part, offset: have, hasher: hasher,
                                            allowInsecure: allowInsecure, progress: progress)
                do {
                    hasher = try await transfer.run(url, configuration: configuration())
                } catch {
                    try Task.checkCancellation()
                    let now = ModelDigest.size(part) ?? 0
                    if now > have { failures = 0 }
                    failures += 1
                    let failure = Self.describe(error)
                    guard failure.retryable, failures < attempts else { throw failure }
                    retrying()
                    try await Task.sleep(for: backoff(failures))
                    continue
                }
            }
            if ModelDigest.hex(hasher.finalize()) == file.sha256 { return }
            try? FileManager.default.removeItem(at: part)
            mismatches += 1
            guard mismatches < 2 else {
                throw ModelFailure("A downloaded file didn’t pass verification. Try again later.")
            }
            retrying()
        }
    }

    static func describe(_ error: any Error) -> ModelFailure {
        if let failure = error as? ModelFailure { return failure }
        let nsError = error as NSError
        let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        if (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError)
            || [nsError, underlying].contains(where: { $0?.domain == NSPOSIXErrorDomain && $0?.code == Int(ENOSPC) }) {
            return ModelFailure("Your Mac ran out of storage. Free up space and try again.")
        }
        if nsError.domain == NSURLErrorDomain {
            return ModelFailure("Couldn’t reach the download server. Check your internet connection and try again.",
                                retryable: true)
        }
        return ModelFailure("Couldn’t save the download. \(error.localizedDescription)")
    }
}

/// A single HTTP request appending to the partial file.
private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let file: ModelFile
    private let part: URL
    private let handle: FileHandle
    private let allowInsecure: Bool
    private let progress: @Sendable (Int64) -> Void
    // Touched only on the session's serial delegate queue once started.
    private var offset: Int64
    private var hasher: SHA256
    private var failure: (any Error)?
    private var continuation: CheckedContinuation<SHA256, any Error>?

    init(file: ModelFile, part: URL, offset: Int64, hasher: SHA256, allowInsecure: Bool,
         progress: @escaping @Sendable (Int64) -> Void) throws {
        self.file = file
        self.part = part
        self.offset = offset
        self.hasher = hasher
        self.allowInsecure = allowInsecure
        self.progress = progress
        let fd = open(part.path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.truncate(atOffset: UInt64(offset))
        try handle.seek(toOffset: UInt64(offset))
    }

    func run(_ url: URL, configuration: URLSessionConfiguration) async throws -> SHA256 {
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func restart() throws {
        try handle.truncate(atOffset: 0)
        offset = 0
        hasher = SHA256()
        progress(0)
    }

    private func accept(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw ModelFailure("The download server sent an unexpected reply.", retryable: true)
        }
        switch http.statusCode {
        case 200:
            // The server ignored the range and is sending the whole file.
            if offset > 0 { try restart() }
        case 206:
            let range = http.value(forHTTPHeaderField: "Content-Range") ?? ""
            guard range.hasPrefix("bytes \(offset)-"),
                  range.hasSuffix("/\(file.size)") || range.hasSuffix("/*") else {
                try restart()
                throw ModelFailure("The download couldn’t resume.", retryable: true)
            }
        case 416:
            try restart()
            throw ModelFailure("The download couldn’t resume.", retryable: true)
        case 408, 425, 429, 500...599:
            throw ModelFailure("The download server is busy. Try again in a few minutes.", retryable: true)
        default:
            throw ModelFailure("The models aren’t available from the download server (error \(http.statusCode)).")
        }
        if http.expectedContentLength >= 0, http.expectedContentLength != file.size - offset {
            throw ModelFailure("The download server sent an unexpected file.", retryable: true)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        do {
            try accept(response)
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard offset + Int64(data.count) <= file.size else {
                try restart()
                throw ModelFailure("The download server sent an unexpected file.", retryable: true)
            }
            try handle.write(contentsOf: data)
            hasher.update(data: data)
            offset += Int64(data.count)
            progress(offset)
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard allowInsecure || request.url?.scheme == "https" else {
            failure = ModelFailure("This download address isn’t secure.")
            return completionHandler(nil)
        }
        var next = request
        next.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { next.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        try? handle.close()
        var result = failure ?? error
        if result == nil, offset != file.size {
            result = ModelFailure("The download was interrupted. Check your internet connection and try again.",
                                  retryable: true)
        }
        if let result { continuation?.resume(throwing: result) } else { continuation?.resume(returning: hasher) }
        continuation = nil
    }
}
