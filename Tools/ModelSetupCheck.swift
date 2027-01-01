import CryptoKit
import Foundation

final class Log<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items = [T]()
    func add(_ item: T) { lock.withLock { items.append(item) } }
    var all: [T] { lock.withLock { items } }
}

func check(_ condition: Bool, _ message: String = "", line: Int = #line) {
    if !condition { fatalError("Check failed at line \(line) \(message)") }
}

@main struct ModelSetupCheck {
    static var fm: FileManager { .default }
    static let base = "http://127.0.0.1:\(CommandLine.arguments[1])/"
    static let work = URL(fileURLWithPath: CommandLine.arguments[2])
    static let exported = Data("converted weights".utf8)

    static func get(_ path: String) async throws -> Data {
        try await URLSession.shared.data(from: URL(string: base + path)!).0
    }
    static func mode(_ name: String) async throws { _ = try await get("mode/" + name) }
    static func requests() async throws -> [String] {
        try JSONDecoder().decode([String].self, from: try await get("log"))
    }
    static func folder() throws -> URL {
        let url = work.appending(path: UUID().uuidString)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    static func bytes(_ name: String) -> Data { try! Data(contentsOf: work.appending(path: "files/" + name)) }
    static func pin(_ name: String, _ data: Data, remote: String? = nil, prefix: String = "") -> ModelFile {
        var file = ModelFile(name: name, sha256: ModelDigest.hex(SHA256.hash(data: data)), size: Int64(data.count))
        if let remote {
            file.url = URL(string: base + prefix + remote)
            file.repo = "org/model"
            file.revision = "rev"
            file.remote = remote
        }
        return file
    }
    static var downloader: ModelDownloader {
        var d = ModelDownloader()
        d.allowInsecure = true
        d.attempts = 3
        d.backoff = { _ in .milliseconds(10) }
        return d
    }
    static let manifest = ModelManifest(
        id: "one",
        flare: .init(source: pin("source.pt", bytes("source.pt"), remote: "source.pt"),
                     exports: [pin("visual.safetensors", exported)]),
        files: [pin("qwen/config.json", bytes("config.json"), remote: "config.json"),
                pin("qwen/a.safetensors", bytes("a.safetensors"), remote: "a.safetensors", prefix: "redirect/")])
    static func installer(_ root: URL, conversions: Log<URL> = Log()) -> ModelInstaller {
        var i = ModelInstaller(manifest: manifest, root: root) { source, out, progress in
            conversions.add(source)
            progress(0.5)
            try exported.write(to: out.appending(path: "visual.safetensors"))
        }
        i.downloader = downloader
        i.freeSpace = { _ in nil }
        return i
    }
    static func fails(_ body: () async throws -> Void) async -> Bool {
        do { try await body(); return false } catch { return true }
    }

    static func downloads() async throws {
        let data = bytes("a.safetensors")
        let file = pin("a", data, remote: "a.safetensors")
        func fresh(_ prefix: Int = 0) throws -> URL {
            let part = try folder().appending(path: "x.part")
            if prefix > 0 { try data.prefix(prefix).write(to: part) }
            return part
        }
        func fetch(_ part: URL, _ file: ModelFile = file) async throws {
            try await downloader.fetch(file, to: part, progress: { _ in })
            check(try Data(contentsOf: part) == data)
        }

        try await mode("ok")
        try await fetch(try fresh())
        try await fetch(try fresh(data.count))
        check(try await requests() == ["a.safetensors@0"])

        try await mode("ok")
        try await fetch(try fresh(1000), pin("a", data, remote: "a.safetensors", prefix: "redirect/"))
        check(try await requests() == ["a.safetensors@1000"], "range survives redirects")

        try await mode("drop")
        try await fetch(try fresh())
        let log = try await requests()
        check(log.count == 2 && log[1] != "a.safetensors@0", "resumes after a drop: \(log)")

        for name in ["busy", "norange", "corrupt-once"] {
            try await mode(name)
            try await fetch(try fresh(500))
        }

        try await mode("corrupt")
        let bad = try fresh()
        check(await fails { try await fetch(bad) })
        check(!fm.fileExists(atPath: bad.path))

        try await mode("missing")
        check(await fails { try await fetch(try fresh()) })
        check(try await requests().count == 1)

        try await mode("down")
        let kept = try fresh(700)
        check(await fails { try await fetch(kept) })
        check(try await requests().count == 3)
        check(ModelDigest.size(kept) == 700)

        try await mode("slow")
        let paused = try fresh()
        let task = Task { try await downloader.fetch(file, to: paused, progress: { _ in }) }
        while (ModelDigest.size(paused) ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        check(await fails { try await task.value })
        let have = ModelDigest.size(paused)!
        try await mode("ok")
        try await fetch(paused)
        check(try await requests() == ["a.safetensors@\(have)"])

        var strict = downloader
        strict.allowInsecure = false
        check(await fails { try await strict.fetch(file, to: try fresh(), progress: { _ in }) })
    }

    static func installs() async throws {
        try await mode("ok")
        let root = try folder().appending(path: "Models")
        let conversions = Log<URL>()
        let first = installer(root, conversions: conversions)
        check(!first.isInstalled && first.remaining == manifest.downloadSize)
        check(await fails { try await first.install(allowDownload: false) { _ in } })
        check(try await requests().isEmpty)

        var tight = first
        tight.freeSpace = { _ in 1000 }
        check(await fails { try await tight.install { _ in } })
        check(try await requests().isEmpty)

        let seen = Log<ModelProgress>()
        async let one: Void = first.install { seen.add($0) }
        async let two: Void = first.install { seen.add($0) }
        _ = try await (one, two)
        check(first.isInstalled)
        check(try await requests().count == 3, "concurrent installs download once")
        check(conversions.all.count == 1)
        check(seen.all.contains { $0.stage == .downloading && $0.done == $0.total })
        check(!fm.fileExists(atPath: root.appending(path: ".downloads").path))
        check(!fm.fileExists(atPath: root.appending(path: "source.pt").path))

        // A stray shard and a damaged file are repaired; good files are kept.
        try await mode("ok")
        try Data("x".utf8).write(to: root.appending(path: "qwen/extra.safetensors"))
        check(!first.isInstalled)
        var damaged = bytes("a.safetensors")
        damaged[10] ^= 1
        try damaged.write(to: root.appending(path: "qwen/a.safetensors"))
        try await first.install { _ in }
        check(first.isInstalled)
        check(try await requests() == ["a.safetensors@0"])

        // Reuse from another folder and from a Hugging Face cache.
        try await mode("ok")
        let other = try folder()
        try exported.write(to: other.appending(path: "visual.safetensors"))
        try bytes("config.json").write(to: other.appending(path: "config.json"))
        let cache = try folder()
        let blobs = cache.appending(path: "models--org--model/blobs")
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        let blob = blobs.appending(path: manifest.files[1].sha256)
        try bytes("a.safetensors").write(to: blob)
        chmod(blob.path, 0o444)
        var reuse = installer(try folder())
        reuse.sources = [other]
        reuse.caches = [cache]
        check(reuse.remaining == 0)
        try await reuse.install(allowDownload: false) { _ in }
        check(reuse.isInstalled)
        check(try await requests().isEmpty)

        // An existing source archive is converted in place and left alone.
        let archive = try folder()
        try bytes("source.pt").write(to: archive.appending(path: "source.pt"))
        try damaged.write(to: archive.appending(path: "a.safetensors"))
        let used = Log<URL>()
        var partial = installer(try folder(), conversions: used)
        partial.sources = [archive]
        try await partial.install { _ in }
        check(used.all.first?.path.hasPrefix(archive.resolvingSymlinksInPath().path) == true)
        check(fm.fileExists(atPath: archive.appending(path: "source.pt").path))
        check(try await requests() == ["config.json@0", "a.safetensors@0"])

        // A bad conversion is never published.
        let wrong = try folder()
        var broken = ModelInstaller(manifest: manifest, root: wrong) { _, out, _ in
            try Data("converted weightz".utf8).write(to: out.appending(path: "visual.safetensors"))
        }
        broken.downloader = downloader
        broken.freeSpace = { _ in nil }
        check(await fails { try await broken.install { _ in } })
        check(!broken.isInstalled && broken.hasPartialDownload)
        check(!fm.fileExists(atPath: wrong.appending(path: "visual.safetensors").path))
    }

    static func converter() async throws {
        let engine = try folder()
        try fm.createDirectory(at: engine.appending(path: ".venv/bin"), withIntermediateDirectories: true)
        let python = engine.appending(path: ".venv/bin/python")
        try Data("#!/bin/sh\necho 0.5\necho 1.0\n[ \"$6\" = /ok ] || exit 3\n".utf8).write(to: python)
        chmod(python.path, 0o700)
        let run = ModelInstaller.converter(engine: engine)
        let seen = Log<Double>()
        try await run(URL(fileURLWithPath: "/ok"), engine) { seen.add($0) }
        check(seen.all == [0.5, 1.0])
        check(await fails { try await run(URL(fileURLWithPath: "/no"), engine) { _ in } })
    }

    @MainActor static func settle(_ setup: ModelSetup) async throws {
        while case .working = setup.state { try await Task.sleep(for: .milliseconds(10)) }
    }

    @MainActor static func flow() async throws {
        let suite = "lipsync-model-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var launched = 0
        ModelSetup(installer: nil, defaults: defaults).begin { launched += 1 }
        check(launched == 1)

        try await mode("missing")
        let target = installer(try folder())
        let setup = ModelSetup(installer: target, defaults: defaults)
        setup.begin { launched += 1 }
        check(setup.state == .needed && launched == 1)
        setup.reuse(try folder())
        check(setup.hint != nil)
        setup.start()
        try await settle(setup)
        guard case .failed = setup.state else { fatalError("Expected failure") }

        try await mode("slow")
        setup.start()
        while !target.hasPartialDownload { try await Task.sleep(for: .milliseconds(10)) }
        setup.pause()
        try await settle(setup)
        check(setup.state == .needed && setup.resumable)

        try await mode("ok")
        setup.start()
        try await settle(setup)
        check(setup.isReady && launched == 2)

        var again = installer(try folder())
        again.sources = [target.root]
        let adopted = ModelSetup(installer: again, defaults: defaults)
        adopted.begin { launched += 1 }
        try await settle(adopted)
        check(adopted.isReady && launched == 3)
    }

    static func main() async throws {
        let real = try JSONDecoder().decode(ModelManifest.self,
                                            from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3])))
        check(real.installed.count == 7 && real.downloadSize > 10_000_000_000)
        try await downloads()
        try await installs()
        try await converter()
        try await flow()
        print("Model setup checks passed")
    }
}
