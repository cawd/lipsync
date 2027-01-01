import AppKit
import Network
import os
import Sparkle

extension AppUpdater {
    /// Reads the feed stamped into Info.plist. Sparkle is only created for
    /// builds that have one.
    static func sparkle(bundle: Bundle = .main) -> AppUpdater {
        let configuration = UpdateConfiguration(info: bundle.infoDictionary ?? [:])
        guard let feed = configuration.feed else { return AppUpdater(configuration: configuration) }
        let backend = SparkleBackend(bundle: bundle, configuration: configuration, feed: feed.url)
        let updater = AppUpdater(configuration: configuration, backend: backend)
        updater.openPage = { NSWorkspace.shared.open($0) }
        backend.model = updater
        return updater
    }
}

/// Connects Sparkle to `AppUpdater` without any of Sparkle's windows.
@MainActor
final class SparkleBackend: NSObject, UpdateBackend, SPUUserDriver, SPUUpdaterDelegate {
    weak var model: AppUpdater?
    private let bundle: Bundle
    private let configuration: UpdateConfiguration
    private let feed: URL
    private var updater: SPUUpdater?
    private var downloadingArchive = false
    private let log = Logger(subsystem: "LipSync", category: "Updates")
    private let network = NWPathMonitor()
    private var startedAt = ContinuousClock.now

    init(bundle: Bundle, configuration: UpdateConfiguration, feed: URL) {
        self.bundle = bundle
        self.configuration = configuration
        self.feed = feed
    }

    func start() throws {
        // Registered defaults apply only until the user or the build chooses.
        let info = bundle.infoDictionary ?? [:]
        var fallback: [String: Any] = ["SUEnableAutomaticChecks": true,
                                       "SUScheduledCheckInterval": configuration.checkInterval]
        fallback = fallback.filter { info[$0.key] == nil }
        UserDefaults.standard.register(defaults: fallback)

        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: self, delegate: self)
        do {
            try updater.start()
        } catch {
            log.error("Updater unavailable: \(error.localizedDescription, privacy: .public)")
            throw error
        }
        self.updater = updater
        network.start(queue: .global(qos: .utility))
        if updater.automaticallyDownloadsUpdates { updater.automaticallyDownloadsUpdates = false }
        if updater.sendsSystemProfile { updater.sendsSystemProfile = false }
        // The offer lives in memory, so look again on every launch.
        if updater.automaticallyChecksForUpdates { updater.checkForUpdatesInBackground() }
    }

    var automaticallyChecks: Bool {
        get { updater?.automaticallyChecksForUpdates ?? false }
        set { updater?.automaticallyChecksForUpdates = newValue }
    }

    var canCheck: Bool {
        guard let updater else { return false }
        return updater.canCheckForUpdates && !updater.sessionInProgress
    }

    func check() { updater?.checkForUpdates() }

    func checkInBackground() {
        guard let updater, !updater.sessionInProgress, updater.automaticallyChecksForUpdates else { return }
        updater.checkForUpdatesInBackground()
    }

    var canPrepareAhead: Bool {
        let path = network.currentPath
        return !path.isExpensive && !path.isConstrained && Self.canReplace(bundle.bundleURL)
    }

    /// Mirrors Sparkle's test for installing without an administrator prompt.
    private static func canReplace(_ app: URL) -> Bool {
        let files = FileManager.default
        let app = app.resolvingSymlinksInPath()
        guard geteuid() != 0, files.isWritableFile(atPath: app.path),
              files.isWritableFile(atPath: app.deletingLastPathComponent().path) else { return false }
        var info = stat()
        guard stat(app.path, &info) == 0, info.st_uid == geteuid() else { return false }
        let probe = files.temporaryDirectory.appending(path: "lipsync-\(UUID().uuidString)").path
        guard files.createFile(atPath: probe, contents: nil) else { return false }
        defer { try? files.removeItem(atPath: probe) }
        return chown(probe, info.st_uid, info.st_gid) == 0
    }

    func newestBuild() async -> String? {
        let request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 1_000_000 else { return nil }
        return UpdateFeed.newestBuild(in: data)
    }

    private func elapsed() -> String {
        let now = ContinuousClock.now
        defer { startedAt = now }
        let (seconds, attoseconds) = (now - startedAt).components
        return String(format: "%.2fs", Double(seconds) + Double(attoseconds) / 1e18)
    }

    // MARK: SPUUpdaterDelegate

    // Always the stamped feed, even if a stray value sits in user defaults.
    func feedURLString(for updater: SPUUpdater) -> String? { feed.absoluteString }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        configuration.channel.map { [$0] } ?? []
    }

    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool { false }

    func allowedSystemProfileKeys(for updater: SPUUpdater) -> [String]? { [] }

    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate updateItem: SUAppcastItem) -> Bool {
        false
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate updateItem: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        guard updateItem.installationType == "application" else {
            throw NSError(domain: SUSparkleErrorDomain, code: Int(SUError.noUpdateError.rawValue))
        }
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        startedAt = .now
        log.notice("Downloading update \(item.versionString, privacy: .public), \(item.contentLength) bytes")
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        log.notice("Downloaded update in \(self.elapsed(), privacy: .public)")
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        model?.notFound(note: Self.note(for: error as NSError))
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        model?.postponeRelaunch(installHandler) ?? false
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        let failure = error.flatMap { Self.failure(for: $0 as NSError, downloading: downloadingArchive) }
        downloadingArchive = false
        model?.cycleEnded(failure: failure)
    }

    // MARK: SPUUserDriver

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, automaticUpdateDownloading: false,
                                         sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard let model else { return reply(.dismiss) }
        let stage: AvailableUpdate.Stage = switch state.stage {
        case .downloaded: .downloaded
        case .installing: .installing
        default: .notDownloaded
        }
        let update = AvailableUpdate(version: appcastItem.displayVersionString, build: appcastItem.versionString,
                                     stage: stage, page: appcastItem.isInformationOnlyUpdate ? appcastItem.infoURL : nil,
                                     informational: appcastItem.isInformationOnlyUpdate)
        model.found(update) { reply($0 == .install ? .install : .dismiss) }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        model?.notFound(note: Self.note(for: error as NSError))
        acknowledgement()
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        model?.failed(Self.failure(for: error as NSError, downloading: downloadingArchive) ?? .other)
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        downloadingArchive = true
        model?.downloadStarted(cancel: cancellation)
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        model?.downloadExpects(expectedContentLength)
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) { model?.downloadReceived(length) }
    func showDownloadDidStartExtractingUpdate() { model?.preparing() }
    func showExtractionReceivedProgress(_ progress: Double) {}

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard let model else { return reply(.dismiss) }
        log.notice("Prepared update in \(self.elapsed(), privacy: .public)")
        model.readyToRelaunch {
            switch $0 {
            case .install: reply(.install)
            case .later: reply(.dismiss)
            case .discard: reply(.skip)
            }
        }
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {}

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    // The model keeps its own state across sessions.
    func dismissUpdateInstallation() {}

    // MARK: Errors

    private static func note(for error: NSError) -> String? {
        guard let raw = (error.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)?.int32Value,
              let reason = SPUNoUpdateFoundReason(rawValue: raw) else { return nil }
        switch reason {
        case .systemIsTooOld: return "A newer version needs a newer macOS."
        case .systemIsTooNew, .hardwareDoesNotSupportARM64: return "A newer version doesn’t support this Mac."
        default: return nil
        }
    }

    /// Nil for outcomes that are not failures.
    private static func failure(for error: NSError, downloading: Bool) -> UpdateFailure? {
        var chain = [error]
        while chain.count < 8, let next = chain.last?.userInfo[NSUnderlyingErrorKey] as? NSError {
            chain.append(next)
        }
        let offline: Set<Int> = [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
                                 NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff]
        if chain.contains(where: { $0.domain == NSURLErrorDomain && offline.contains($0.code) }) { return .offline }
        let codes = chain.filter { $0.domain == SUSparkleErrorDomain }.compactMap { SUError(rawValue: OSStatus($0.code)) }
        if codes.contains(.signatureError) || codes.contains(.validationError) { return .unverified }
        guard let code = codes.first else {
            return chain.contains { $0.domain == NSURLErrorDomain } ? (downloading ? .download : .unreachable) : .other
        }
        switch code {
        case .noUpdateError, .installationCanceledError, .installationAuthorizeLaterError: return nil
        case .runningFromDiskImageError, .runningTranslocated: return .wrongLocation
        case .appcastParseError, .appcastError: return .unreadableFeed
        case .downloadError: return downloading ? .download : .unreachable
        case .installationWriteNoPermissionError, .authenticationFailure: return .permission
        case .unarchivingError, .temporaryDirectoryError: return .install
        default: return (4000..<5000).contains(error.code) ? .install : .other
        }
    }
}
