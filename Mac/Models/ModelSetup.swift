import Foundation
import Observation

/// First-run model setup for packaged builds.
@MainActor @Observable
final class ModelSetup {
    enum State: Equatable {
        case ready
        case needed
        case working(ModelProgress)
        case failed(String)
    }

    static let shared = ModelSetup()

    private(set) var state = State.ready
    private(set) var remaining: Int64 = 0
    private(set) var resumable = false
    private(set) var hint: String?
    @ObservationIgnored private var installer: ModelInstaller?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var onReady: (() -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    private static let startedKey = "LipSync.modelDownloadStarted"

    var isReady: Bool { state == .ready }
    var licenses: URL? { engine?.appending(path: "MODEL-LICENSES.txt") }
    @ObservationIgnored private let engine: URL?

    init(installer: ModelInstaller?, engine: URL? = nil, defaults: UserDefaults = .standard) {
        self.installer = installer
        self.engine = engine
        self.defaults = defaults
        if let installer, !installer.isInstalled {
            state = .needed
            refresh()
        }
    }

    convenience init() {
        let found = Self.locate()
        self.init(installer: found?.installer, engine: found?.engine)
    }

    /// Mirrors the packaged engine's lookup. Plain Xcode builds and custom
    /// model folders manage their own files.
    static func locate(bundle: Bundle = .main,
                       environment: [String: String] = ProcessInfo.processInfo.environment)
        -> (installer: ModelInstaller, engine: URL)? {
        func info(_ key: String) -> String? {
            (bundle.object(forInfoDictionaryKey: key) as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let channel = info("LipSyncChannel"),
              let engine = bundle.resourceURL?.appending(path: "Engine"),
              FileManager.default.fileExists(atPath: engine.appending(path: "runner.py").path),
              let data = try? Data(contentsOf: engine.appending(path: "models.json")),
              let manifest = try? JSONDecoder().decode(ModelManifest.self, from: data) else { return nil }
        if channel != "release", environment["LIPSYNC_ENGINE"] != nil
            || environment["LIPSYNC_MODELS"] != nil || info("LipSyncDevModels") != nil { return nil }
        let installer = ModelInstaller(
            manifest: manifest,
            root: URL.applicationSupportDirectory.appending(path: "LipSync/Models"),
            sources: ModelInstaller.defaultSources(for: manifest), caches: ModelInstaller.defaultCaches(),
            convert: ModelInstaller.converter(engine: engine))
        return (installer, engine)
    }

    /// Calls `action` once the models are in place.
    func begin(then action: @escaping () -> Void) {
        guard !isReady else { return action() }
        onReady = action
        // Continue a download the user already approved, or adopt local files.
        if defaults.bool(forKey: Self.startedKey) { start() }
        else if remaining == 0 { run(allowDownload: false) }
    }

    func start() { run(allowDownload: true) }

    private func run(allowDownload: Bool) {
        guard let installer, task == nil, !isReady else { return }
        hint = nil
        if allowDownload { defaults.set(true, forKey: Self.startedKey) }
        state = .working(ModelProgress(stage: .checking))
        let (updates, sink) = AsyncStream<ModelProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watcher = Task { [weak self] in
            for await update in updates {
                guard let self, case .working = self.state else { continue }
                self.state = .working(update)
            }
        }
        task = Task {
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Downloading models")
            let work = Task.detached(priority: .userInitiated) {
                try await installer.install(allowDownload: allowDownload) { sink.yield($0) }
            }
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            ProcessInfo.processInfo.endActivity(activity)
            sink.finish()
            await watcher.value
            task = nil
            switch result {
            case .success:
                defaults.removeObject(forKey: Self.startedKey)
                state = .ready
                let action = onReady
                onReady = nil
                action?()
            case .failure(let required as ModelDownloadRequired):
                // Files of the right size had the wrong contents.
                refresh()
                remaining = required.bytes
                state = .needed
            case .failure(let error):
                refresh()
                state = Task.isCancelled ? .needed : .failed(ModelDownloader.describe(error).message)
            }
        }
    }

    func pause() {
        defaults.removeObject(forKey: Self.startedKey)
        task?.cancel()
    }

    /// Look for existing model files in a folder the user chose.
    func reuse(_ folder: URL) {
        guard installer != nil, task == nil else { return }
        let before = remaining
        installer?.sources.insert(folder, at: 0)
        refresh()
        if remaining == 0 { return run(allowDownload: false) }
        if remaining == before { hint = "No matching model files were found in that folder." }
        else { hint = "Found some of the files. The rest will be downloaded." }
    }

    private func refresh() {
        remaining = installer?.remaining ?? 0
        resumable = installer?.hasPartialDownload ?? false
    }
}
