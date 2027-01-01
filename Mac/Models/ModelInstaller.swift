import Darwin
import Foundation

/// Pinned in Engine/models.json, generated from Engine/prepare.py.
struct ModelManifest: Codable, Sendable {
    struct Flare: Codable, Sendable {
        let source: ModelFile
        let exports: [ModelFile]
    }
    let id: String
    let flare: Flare
    let files: [ModelFile]

    var installed: [ModelFile] { flare.exports + files }
    var downloadSize: Int64 { ([flare.source] + files).reduce(0) { $0 + $1.size } }
}

struct ModelProgress: Sendable, Equatable {
    enum Stage: Sendable { case waiting, checking, downloading, retrying, converting }
    var stage: Stage
    var done: Int64 = 0
    var total: Int64 = 0
    var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
}

/// Local files fell short and downloading wasn't approved.
struct ModelDownloadRequired: Error { let bytes: Int64 }

/// Installs the pinned models. Files appear under their final names only
/// after their SHA-256 matches, and a receipt marks a complete set.
struct ModelInstaller: Sendable {
    typealias Convert = @Sendable (_ source: URL, _ folder: URL,
                                   _ progress: @escaping @Sendable (Double) -> Void) async throws -> Void

    let manifest: ModelManifest
    let root: URL
    /// Folders that may already hold some of these files. Never modified.
    var sources: [URL] = []
    var caches: [URL] = []
    var downloader = ModelDownloader()
    var freeSpace: @Sendable (URL) -> Int64? = { url in
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
    var reserve: Int64 = 500_000_000
    let convert: Convert

    private var scratch: URL { root.appending(path: ".downloads") }
    private var receiptURL: URL { root.appending(path: ".installed.json") }
    private func target(_ file: ModelFile) -> URL { root.appending(path: file.name) }
    private func part(_ file: ModelFile) -> URL { scratch.appending(path: file.sha256 + ".part") }

    // MARK: Receipt

    private struct Receipt: Codable, Equatable {
        struct Stamp: Codable, Equatable { let size: Int64; let modified: Int64 }
        let id: String
        let files: [String: Stamp]
    }

    private func currentReceipt() -> Receipt? {
        var stamps = [String: Receipt.Stamp]()
        for file in manifest.installed {
            var info = stat()
            guard stat(target(file).path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  Int64(info.st_size) == file.size else { return nil }
            stamps[file.name] = .init(size: file.size,
                                      modified: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000
                                          + Int64(info.st_mtimespec.tv_nsec))
        }
        return Receipt(id: manifest.id, files: stamps)
    }

    /// Cheap launch check. Any change to a file forces full verification.
    var isInstalled: Bool {
        guard let data = try? Data(contentsOf: receiptURL),
              let saved = try? JSONDecoder().decode(Receipt.self, from: data),
              let now = currentReceipt() else { return false }
        return saved == now && strayShards().isEmpty
    }

    // MARK: Reuse

    static func defaultCaches(home: URL = .homeDirectory,
                              environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        var caches = [URL]()
        if let path = environment["HF_HUB_CACHE"], !path.isEmpty { caches.append(URL(fileURLWithPath: path)) }
        if let path = environment["HF_HOME"], !path.isEmpty {
            caches.append(URL(fileURLWithPath: path).appending(path: "hub"))
        }
        caches.append(home.appending(path: ".cache/huggingface/hub"))
        return caches
    }

    static func defaultSources(for manifest: ModelManifest, home: URL = .homeDirectory) -> [URL] {
        let repos = Set(([manifest.flare.source] + manifest.files).compactMap(\.repo))
        return [".lmstudio/models", ".cache/lm-studio/models"].flatMap { base in
            repos.sorted().map { home.appending(path: "\(base)/\($0)") }
        }
    }

    private func candidates(_ file: ModelFile) -> [URL] {
        let base = (file.name as NSString).lastPathComponent
        var found = [URL]()
        if let repo = file.repo, let revision = file.revision, let remote = file.remote {
            let folder = "models--" + repo.replacingOccurrences(of: "/", with: "--")
            for cache in caches {
                found.append(cache.appending(path: "\(folder)/blobs/\(file.sha256)"))
                found.append(cache.appending(path: "\(folder)/snapshots/\(revision)/\(remote)"))
            }
        }
        for source in sources {
            for folder in [source, source.appending(path: "models"), source.appending(path: "Engine/models")] {
                found.append(folder.appending(path: file.name))
                if let remote = file.remote {
                    found.append(folder.appending(path: remote))
                    found.append(folder.appending(path: (remote as NSString).lastPathComponent))
                }
                found.append(folder.appending(path: base))
            }
        }
        var seen = Set<String>()
        let own = target(file).resolvingSymlinksInPath().path
        return found.map { $0.resolvingSymlinksInPath() }.filter {
            $0.path != own && seen.insert($0.path).inserted && ModelDigest.size($0) == file.size
        }
    }

    private func available(_ file: ModelFile) -> Bool {
        ModelDigest.size(target(file)) == file.size || !candidates(file).isEmpty
    }

    private var exportsAvailable: Bool { manifest.flare.exports.allSatisfy(available) }

    /// Bytes still to fetch, judging local files by size alone.
    var remaining: Int64 {
        var needed = manifest.files
        if !exportsAvailable { needed.append(manifest.flare.source) }
        return needed.filter { !available($0) }
            .reduce(0) { $0 + max(0, $1.size - (ModelDigest.size(part($1)) ?? 0)) }
    }

    var hasPartialDownload: Bool {
        ([manifest.flare.source] + manifest.files).contains { (ModelDigest.size(part($0)) ?? 0) > 0 }
    }

    // MARK: Install

    func install(allowDownload: Bool = true, progress report: @escaping @Sendable (ModelProgress) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var excluded = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)

        let lock = try await acquireLock(report)
        defer { close(lock) }
        if isInstalled { return }
        try? fm.removeItem(at: receiptURL)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)

        report(ModelProgress(stage: .checking))
        var missing = [ModelFile]()
        for file in manifest.files where try !adopt(file) { missing.append(file) }

        var needFlare = false
        for file in manifest.flare.exports where try !adopt(file) { needFlare = true }
        var source: URL?
        if needFlare {
            // The 4.85 GB archive is read in place when one already exists.
            let pinned = manifest.flare.source
            for candidate in [target(pinned)] + candidates(pinned)
            where try ModelDigest.matches(candidate, pinned) {
                source = candidate
                break
            }
            if source == nil { missing.insert(pinned, at: 0) }
        }

        let total = missing.reduce(0) { $0 + $1.size }
        func owed(_ file: ModelFile) -> Int64 { max(0, file.size - (ModelDigest.size(part(file)) ?? 0)) }
        let pending = missing.reduce(0) { $0 + owed($1) }
        guard allowDownload || missing.isEmpty else { throw ModelDownloadRequired(bytes: max(pending, 1)) }
        // The archive is converted and deleted before the other downloads.
        let extra = needFlare ? manifest.flare.exports.reduce(0) { $0 + $1.size } : 0
        let archive = manifest.flare.source
        let peak = missing.first == archive
            ? max(owed(archive) + extra, pending - archive.size + extra) : pending + extra
        try checkSpace(peak)

        if let source { try await export(from: source, report) }

        var finished: Int64 = 0
        for file in missing {
            let before = finished
            let throttle = Throttle()
            let stage = part(file)
            report(ModelProgress(stage: .downloading, done: before, total: total))
            try await downloader.fetch(file, to: stage, progress: { bytes in
                if throttle.ready() || bytes == file.size {
                    report(ModelProgress(stage: .downloading, done: before + bytes, total: total))
                }
            }, retrying: { [self] in
                report(ModelProgress(stage: .retrying, done: before + (ModelDigest.size(part(file)) ?? 0),
                                     total: total))
            })
            finished += file.size
            if file == manifest.flare.source {
                // Convert first so the archive's space is freed early.
                try await export(from: stage, report)
                try? fm.removeItem(at: stage)
            } else {
                try publish(stage, as: file)
            }
        }

        for stray in strayShards() { try fm.removeItem(at: stray) }
        guard let receipt = currentReceipt() else {
            throw ModelFailure("Some model files are missing. Try again.")
        }
        try JSONEncoder().encode(receipt).write(to: receiptURL, options: .atomic)
        try? fm.removeItem(at: scratch)
    }

    private func checkSpace(_ bytes: Int64) throws {
        guard bytes > 0, let free = freeSpace(root), free > 0, free < bytes + reserve else { return }
        let needed = ByteCountFormatter.string(fromByteCount: bytes + reserve, countStyle: .file)
        throw ModelFailure("LipSync needs \(needed) of free storage. Free up space and try again.")
    }

    /// True when a verified copy is in place without downloading.
    private func adopt(_ file: ModelFile) throws -> Bool {
        let destination = target(file)
        if try ModelDigest.matches(destination, file) { return true }
        for candidate in candidates(file) {
            let copy = scratch.appending(path: "reuse")
            try? FileManager.default.removeItem(at: copy)
            defer { try? FileManager.default.removeItem(at: copy) }
            // An APFS clone shares storage and stays independent of the original.
            if clonefile(candidate.path, copy.path, 0) != 0 {
                guard try ModelDigest.matches(candidate, file) else { continue }
                try checkSpace(file.size)
                do { try FileManager.default.copyItem(at: candidate, to: copy) } catch { continue }
            }
            // Verify the copy itself, so a changing original can't slip through.
            guard try ModelDigest.matches(copy, file) else { continue }
            chmod(copy.path, 0o600)
            try publish(copy, as: file)
            return true
        }
        return false
    }

    private func publish(_ staged: URL, as file: ModelFile) throws {
        let destination = target(file)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        guard rename(staged.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func export(from source: URL, _ report: @escaping @Sendable (ModelProgress) -> Void) async throws {
        let folder = scratch.appending(path: "convert")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        report(ModelProgress(stage: .converting, done: 0, total: 1000))
        try await convert(source, folder) { fraction in
            report(ModelProgress(stage: .converting, done: Int64(max(0, min(1, fraction)) * 1000), total: 1000))
        }
        for file in manifest.flare.exports {
            guard try ModelDigest.matches(folder.appending(path: file.name), file) else {
                throw ModelFailure("The prepared model didn’t pass verification. Try again.")
            }
        }
        for file in manifest.flare.exports { try publish(folder.appending(path: file.name), as: file) }
    }

    /// The reader loads every shard in a folder, so unknown ones must go.
    private func strayShards() -> [URL] {
        let folders = Set(manifest.files.map { ($0.name as NSString).deletingLastPathComponent })
        let known = Set(manifest.files.map(\.name))
        return folders.filter { !$0.isEmpty }.flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: folder).path)) ?? [])
                .filter { $0.hasSuffix(".safetensors") && !known.contains("\(folder)/\($0)") }
                .map { root.appending(path: "\(folder)/\($0)") }
        }
    }

    /// Both release channels share this folder.
    private func acquireLock(_ report: @Sendable (ModelProgress) -> Void) async throws -> Int32 {
        let fd = open(root.appending(path: ".lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            report(ModelProgress(stage: .waiting))
            do { try await Task.sleep(for: .milliseconds(500)) } catch {
                close(fd)
                throw error
            }
        }
        return fd
    }
}

private final class Throttle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ContinuousClock.now - .seconds(1)
    func ready() -> Bool {
        lock.withLock {
            guard last.duration(to: .now) > .milliseconds(100) else { return false }
            last = .now
            return true
        }
    }
}

extension ModelInstaller {
    /// Runs Engine/install.py with the bundled interpreter.
    static func converter(engine: URL) -> Convert {
        { source, folder, progress in
            let process = Process()
            process.executableURL = engine.appending(path: ".venv/bin/python")
            // -B keeps Python from writing into the signed bundle.
            process.arguments = ["-E", "-s", "-B", "-u", engine.appending(path: "install.py").path,
                                 source.path, folder.path]
            process.currentDirectoryURL = folder
            process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin",
                                   "TMPDIR": NSTemporaryDirectory()]
            let output = Pipe()
            process.standardOutput = output
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.standardError
            let box = ProcessBox(process)
            let failure = ModelFailure("Couldn’t prepare the lip reading model. Try again.")
            let status: Int32 = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        do { try box.start() } catch { return continuation.resume(throwing: failure) }
                        var buffer = Data()
                        while true {
                            let chunk = output.fileHandleForReading.availableData
                            if chunk.isEmpty { break }
                            buffer.append(chunk)
                            while let end = buffer.firstIndex(of: 10) {
                                if let value = Double(String(decoding: buffer[..<end], as: UTF8.self)) {
                                    progress(value)
                                }
                                buffer.removeSubrange(...end)
                            }
                        }
                        continuation.resume(returning: box.wait())
                    }
                }
            } onCancel: {
                box.stop()
            }
            try Task.checkCancellation()
            guard status == 0 else { throw failure }
        }
    }
}

private final class ProcessBox: @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var stopped = false
    init(_ process: Process) { self.process = process }

    func start() throws {
        try lock.withLock {
            if stopped { throw CancellationError() }
            try process.run()
        }
    }

    func stop() {
        lock.withLock {
            stopped = true
            if process.isRunning { process.terminate() }
        }
    }

    func wait() -> Int32 {
        process.waitUntilExit()
        return process.terminationStatus
    }
}
