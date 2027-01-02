import Foundation
import Testing
@testable import LipSyncUpdates

private let key = Data(repeating: 7, count: 32).base64EncodedString()
private let info: [String: String] = [
    "CFBundleShortVersionString": "1.2.0", "CFBundleVersion": "40", "LipSyncChannel": "release",
    "SUFeedURL": "https://example.com/appcast.xml", "SUPublicEDKey": key
]
private let next = AvailableUpdate(version: "1.3.0", build: "41")

struct UpdateConfigurationTests {
    private func configuration(_ changes: [String: String?]) -> UpdateConfiguration {
        var values = info
        for (name, value) in changes { values[name] = value }
        return UpdateConfiguration(info: values)
    }

    @Test func readsStampedValues() {
        let config = UpdateConfiguration(info: info)
        #expect(config.feed?.url.absoluteString == "https://example.com/appcast.xml")
        #expect(config.feed?.publicKey == key)
        #expect(config.versionLabel == "LipSync 1.2.0 (40)")
        #expect(configuration(["LipSyncChannel": "lab"]).versionLabel == "LipSync Lab 1.2.0 (40)")
        #expect(config.checkInterval == 3600)
        #expect(configuration(["LipSyncChannel": "lab"]).checkInterval == 3600)
    }

    @Test func missingOrInvalidValuesLeaveNoFeed() {
        #expect(UpdateConfiguration(info: [:]).feed == nil)
        #expect(UpdateConfiguration(info: [:]).versionLabel == "LipSync")
        for feed in [nil, "", "  ", "$(LIPSYNC_FEED_URL)", "appcast.xml", "http://example.com/a.xml",
                     "file:///tmp/a.xml", "https://"] {
            #expect(configuration(["SUFeedURL": feed]).feed == nil)
        }
        for bad in [nil, "", "$(KEY)", "not base64", Data(count: 16).base64EncodedString()] {
            #expect(configuration(["SUPublicEDKey": bad]).feed == nil)
        }
    }

    @Test func plainHTTPIsOnlyForThisMac() {
        #expect(configuration(["SUFeedURL": "http://127.0.0.1:8000/appcast.xml"]).feed != nil)
        #expect(configuration(["SUFeedURL": "http://localhost/appcast.xml"]).feed != nil)
        #expect(configuration(["SUFeedURL": "http://localhost.example.com/a.xml"]).feed == nil)
    }

    @Test func readsNewestBuildFromFeed() {
        func feed(_ items: String) -> Data {
            Data("""
            <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>\(items)</channel></rss>
            """.utf8)
        }
        let items = "<item><sparkle:version>99</sparkle:version></item><item><sparkle:version> 100 </sparkle:version></item>"
        #expect(UpdateFeed.newestBuild(in: feed(items)) == "100")
        #expect(UpdateFeed.newestBuild(in: feed("<version>5</version>")) == nil)
        #expect(UpdateFeed.newestBuild(in: Data("<html".utf8)) == nil)
    }

    @Test func shortVersionLeavesOutNameAndBuild() {
        let config = UpdateConfiguration(info: info)
        #expect(config.shortVersion == "Version 1.2.0")
        #expect(config.versionDetail == "Version 1.2.0, build 40")
        #expect(configuration(["CFBundleVersion": nil]).versionDetail == "Version 1.2.0")
        #expect(configuration(["CFBundleShortVersionString": nil]).shortVersion == "Version 40")
        #expect(configuration(["CFBundleShortVersionString": nil]).versionDetail == "Build 40")
        #expect(UpdateConfiguration(info: [:]).shortVersion == "Version unknown")
    }

    @Test func sameVersionShowsBuild() {
        let config = UpdateConfiguration(info: info)
        #expect(next.label(replacing: config) == "1.3.0")
        #expect(AvailableUpdate(version: "1.2.0", build: "41").label(replacing: config) == "1.2.0 (41)")
    }
}

@MainActor
private final class FakeBackend: UpdateBackend {
    var automaticallyChecks = true
    var canCheck = true
    var checks = 0
    var broken = false
    func start() throws { if broken { throw CocoaError(.featureUnsupported) } }
    func check() { checks += 1 }
    var backgroundChecks = 0
    var canPrepareAhead = false
    var newest: String?
    func checkInBackground() { backgroundChecks += 1 }
    func newestBuild() async -> String? { newest }
}

@MainActor
private final class Harness {
    let backend = FakeBackend()
    let updater: AppUpdater
    var reading = false
    var clock = ContinuousClock.now
    var choices = [AppUpdater.Choice]()

    init() {
        updater = AppUpdater(configuration: UpdateConfiguration(info: info), backend: backend)
        updater.timing = .init(poll: .milliseconds(5), settle: .milliseconds(40), hold: .seconds(5), discard: .milliseconds(10))
        updater.isReading = { [unowned self] in self.reading }
        updater.timing.afterWake = .milliseconds(10)
        updater.now = { [unowned self] in self.clock }
        updater.start()
    }

    func advance(_ seconds: Int = 301) { clock += .seconds(seconds) }

    func offer(_ update: AvailableUpdate = next) {
        updater.found(update) { self.choices.append($0) }
        updater.cycleEnded()
    }

    func offerAhead(_ update: AvailableUpdate = next) {
        backend.canPrepareAhead = true
        backend.canCheck = false
        updater.found(update) { self.choices.append($0) }
    }

    func ready() { updater.readyToRelaunch { self.choices.append($0) } }

    func beginInstall() {
        offer()
        updater.install()
        updater.found(next) { self.choices.append($0) }
        choices = []
    }

    func wait(until done: () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

@MainActor
struct AppUpdaterTests {
    @Test func unconfiguredStaysInactive() {
        let backend = FakeBackend()
        let updater = AppUpdater(configuration: UpdateConfiguration(info: [:]), backend: backend)
        updater.start()
        updater.checkForUpdates()
        updater.install()
        updater.setAutomaticallyChecks(true)
        #expect(updater.phase == .unavailable)
        #expect(!updater.showsButton && !updater.automaticallyChecks)
        #expect(backend.checks == 0)
        #expect(updater.status == "Updates aren’t available in this build.")
    }

    @Test func startFailureStaysInactive() {
        let backend = FakeBackend()
        backend.broken = true
        let updater = AppUpdater(configuration: UpdateConfiguration(info: info), backend: backend)
        updater.start()
        updater.checkForUpdates()
        #expect(updater.phase == .unavailable && backend.checks == 0)
    }

    @Test func togglesAutomaticChecks() {
        let h = Harness()
        #expect(h.updater.automaticallyChecks)
        h.updater.setAutomaticallyChecks(false)
        #expect(!h.backend.automaticallyChecks && !h.updater.automaticallyChecks)
        #expect(h.updater.status == "Automatic checks are off.")
    }

    @Test func backgroundOfferWaitsForTheUser() {
        let h = Harness()
        h.offer()
        #expect(h.choices == [.later])
        #expect(h.updater.phase == .available && h.updater.showsButton)
        #expect(h.updater.status == "Version 1.3.0 is available.")
        h.offer(AvailableUpdate(version: "1.4.0", build: "42"))
        #expect(h.updater.updateLabel == "1.4.0")
        h.updater.notFound(note: nil)
        #expect(!h.updater.showsButton)
    }

    @Test func backgroundFailureIsSilent() {
        let h = Harness()
        h.updater.cycleEnded(failure: .offline)
        #expect(h.updater.phase == .idle)
        h.offer()
        h.updater.cycleEnded(failure: .offline)
        #expect(h.updater.phase == .available)
    }

    @Test func manualCheckReportsResult() {
        let h = Harness()
        h.updater.checkForUpdates()
        h.updater.checkForUpdates()
        #expect(h.backend.checks == 1 && h.updater.phase == .checking)
        h.updater.notFound(note: nil)
        h.updater.cycleEnded()
        #expect(h.updater.status == "LipSync is up to date.")

        h.updater.checkForUpdates()
        h.updater.notFound(note: "A newer version needs a newer macOS.")
        #expect(h.updater.status == "A newer version needs a newer macOS.")

        h.updater.checkForUpdates()
        h.updater.failed(.other)
        h.updater.cycleEnded(failure: .other)
        #expect(h.updater.failure == "Couldn’t check for updates. Try again.")

        h.updater.checkForUpdates()
        h.offer()
        #expect(h.choices == [.later] && h.updater.phase == .available)
    }

    @Test func oneClickDownloadsAndRelaunches() {
        let h = Harness()
        h.offer()
        h.updater.install()
        h.updater.install()
        #expect(h.backend.checks == 1)
        h.updater.found(next) { h.choices.append($0) }
        #expect(h.choices == [.later, .install])
        h.updater.downloadStarted()
        h.updater.downloadExpects(200)
        h.updater.downloadReceived(50)
        #expect(h.updater.phase == .downloading(0.25))
        #expect(h.updater.status == "Downloading 1.3.0… 25%")
        h.updater.downloadReceived(500)
        #expect(h.updater.phase == .downloading(1))
        h.updater.preparing()
        #expect(h.updater.phase == .preparing && !h.updater.holdsReadings)
        h.ready()
        #expect(h.choices.last == .install)
        #expect(h.updater.phase == .relaunching && h.updater.holdsReadings)
        #expect(!h.updater.postponeRelaunch {})
    }

    @Test func relaunchWaitsForReading() async {
        let h = Harness()
        h.beginInstall()
        h.reading = true
        h.ready()
        #expect(h.updater.phase == .waitingForReading && !h.updater.holdsReadings)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(h.choices.isEmpty)
        let ended = ContinuousClock.now
        h.reading = false
        await h.wait { !h.choices.isEmpty }
        #expect(ContinuousClock.now - ended >= .milliseconds(40))
        #expect(h.choices == [.install] && h.updater.phase == .relaunching)
    }

    @Test func resumedInstallAndLateReadingAlsoWait() async {
        let h = Harness()
        var resumed = next
        resumed.stage = .installing
        h.offer(resumed)
        h.choices = []
        h.reading = true
        h.updater.install()
        h.updater.found(resumed) { h.choices.append($0) }
        #expect(h.choices.isEmpty && h.updater.phase == .waitingForReading)
        h.reading = false
        await h.wait { !h.choices.isEmpty }
        #expect(h.choices == [.install])

        h.reading = true
        var proceeded = false
        #expect(h.updater.postponeRelaunch { proceeded = true })
        #expect(!proceeded && !h.updater.holdsReadings)
        h.reading = false
        await h.wait { proceeded }
        #expect(proceeded)
    }

    @Test func endedCycleCancelsWaitingRelaunch() async {
        let h = Harness()
        h.beginInstall()
        h.reading = true
        h.ready()
        h.updater.cycleEnded(failure: .install)
        h.reading = false
        try? await Task.sleep(for: .milliseconds(100))
        #expect(h.choices.isEmpty)
        #expect(h.updater.failure == "Couldn’t install the update. Try again.")
    }

    @Test func neverRelaunchesUnasked() {
        let h = Harness()
        h.ready()
        #expect(h.choices == [.later])
    }

    @Test func failedInstallCanBeRetried() {
        let h = Harness()
        h.beginInstall()
        h.updater.failed(.unverified)
        h.updater.cycleEnded(failure: .unverified)
        #expect(h.updater.showsButton && h.updater.failure != nil)
        h.updater.install()
        #expect(h.backend.checks == 2)
        h.updater.cycleEnded()
        #expect(h.updater.phase == .available)
    }

    @Test func requestDuringBackgroundCheckIsKept() async {
        let h = Harness()
        h.backend.canCheck = false
        h.updater.checkForUpdates()
        #expect(h.backend.checks == 0 && h.updater.phase == .checking)
        h.backend.canCheck = true
        await h.wait { h.backend.checks == 1 }
        #expect(h.backend.checks == 1)
        h.offer()

        h.choices = []
        h.backend.canCheck = false
        h.updater.install()
        h.updater.found(next) { h.choices.append($0) }
        #expect(h.choices == [.install])
    }

    @Test func informationalUpdateOpensItsPage() {
        let h = Harness()
        var opened = [URL]()
        h.updater.openPage = { opened.append($0) }
        let page = URL(string: "https://example.com/update")!
        h.offer(AvailableUpdate(version: "2.0.0", build: "50", page: page, informational: true))
        h.updater.install()
        #expect(opened == [page] && h.backend.checks == 0)
        h.offer(AvailableUpdate(version: "2.0.0", build: "50", page: URL(string: "file:///etc"), informational: true))
        #expect(!h.updater.showsButton)
    }

    @Test func preparedUpdateRelaunchesAtOnce() {
        let h = Harness()
        h.offerAhead()
        #expect(h.choices == [.install] && h.updater.phase == .available)
        h.updater.downloadStarted()
        h.updater.downloadExpects(100)
        h.updater.downloadReceived(50)
        h.updater.preparing()
        #expect(h.updater.phase == .available && !h.updater.isPrepared)
        h.ready()
        #expect(h.choices == [.install] && h.updater.isPrepared && !h.updater.holdsReadings)
        #expect(h.updater.status == "Version 1.3.0 is ready to install.")
        h.updater.install()
        #expect(h.choices == [.install, .install] && h.backend.checks == 0)
        #expect(h.updater.phase == .relaunching)
    }

    @Test func preparedUpdateWaitsForReading() async {
        let h = Harness()
        h.offerAhead()
        h.ready()
        h.reading = true
        h.updater.install()
        #expect(h.updater.phase == .waitingForReading && h.choices == [.install])
        h.reading = false
        await h.wait { h.choices.count == 2 }
        #expect(h.choices == [.install, .install])
    }

    @Test func clickJoinsPreparationInProgress() {
        let h = Harness()
        h.offerAhead()
        h.updater.downloadStarted()
        h.updater.downloadExpects(100)
        h.updater.downloadReceived(40)
        h.updater.install()
        #expect(h.updater.phase == .downloading(0.4) && h.backend.checks == 0)
        h.updater.downloadReceived(20)
        #expect(h.updater.phase == .downloading(0.6))
        h.updater.preparing()
        h.ready()
        #expect(h.choices == [.install, .install])
    }

    @Test func preparationWaitsForReadingToEnd() async {
        let h = Harness()
        h.reading = true
        h.offerAhead()
        #expect(h.choices.isEmpty && h.updater.phase == .available)
        h.reading = false
        await h.wait { !h.choices.isEmpty }
        #expect(h.choices == [.install])
    }

    @Test func failedPreparationIsQuietAndNotRepeated() {
        let h = Harness()
        h.offerAhead()
        h.updater.failed(.download)
        h.backend.canCheck = true
        h.updater.cycleEnded(failure: .download)
        #expect(h.updater.phase == .available && h.updater.failure == nil)
        h.offer()
        #expect(h.choices == [.install, .later])
        h.updater.install()
        #expect(h.backend.checks == 1)
    }

    @Test func newerBuildReplacesPreparedOne() async {
        let h = Harness()
        h.updater.timing.recheck = .milliseconds(10)
        h.backend.newest = "41"
        h.offerAhead()
        h.ready()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(h.choices == [.install])
        h.backend.newest = "42"
        await h.wait { h.choices.count == 2 }
        #expect(h.choices == [.install, .discard] && !h.updater.isPrepared)
        h.backend.canCheck = true
        h.updater.cycleEnded()
        await h.wait { h.backend.backgroundChecks == 1 }
        #expect(h.backend.backgroundChecks == 1)
        // The engine kept the same build, so don't discard it again.
        h.offerAhead()
        h.ready()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(h.choices == [.install, .discard, .install])
    }

    @Test func turningChecksOffDiscardsPreparation() async {
        let h = Harness()
        h.offerAhead()
        var cancelled = false
        h.updater.downloadStarted { cancelled = true }
        h.updater.setAutomaticallyChecks(false)
        #expect(cancelled)
        h.backend.canCheck = true
        h.updater.cycleEnded()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(h.updater.phase == .available && h.backend.backgroundChecks == 0)

        h.updater.setAutomaticallyChecks(true)
        h.offerAhead()
        h.updater.preparing()
        h.updater.setAutomaticallyChecks(false)
        h.updater.install()
        h.ready()
        #expect(h.choices.last == .discard)
        h.backend.canCheck = true
        h.updater.cycleEnded()
        await h.wait { h.backend.checks == 1 }
        #expect(h.backend.checks == 1)
    }

    @Test func returningChecksAtMostEveryFiveMinutes() {
        let h = Harness()
        h.updater.checkSoon()
        h.advance(299)
        h.updater.checkSoon()
        #expect(h.backend.backgroundChecks == 0)
        h.advance(1)
        h.updater.checkSoon()
        h.updater.checkSoon()
        #expect(h.backend.backgroundChecks == 1 && h.backend.checks == 0)
        #expect(h.updater.phase == .idle)

        h.advance(100)
        h.updater.cycleEnded(failure: .offline)
        h.advance(250)
        h.updater.checkSoon()
        #expect(h.backend.backgroundChecks == 1 && h.updater.failure == nil)
        h.advance(60)
        h.updater.checkSoon()
        #expect(h.backend.backgroundChecks == 2)
        h.offer()
        #expect(h.updater.showsButton)
    }

    @Test func returningRespectsSettingsAndBusyEngine() {
        let unconfigured = AppUpdater(configuration: UpdateConfiguration(info: [:]))
        unconfigured.checkSoon()
        #expect(unconfigured.phase == .unavailable)

        let h = Harness()
        h.advance()
        h.updater.setAutomaticallyChecks(false)
        h.updater.checkSoon()
        h.updater.setAutomaticallyChecks(true)
        h.backend.canCheck = false
        h.updater.checkSoon()
        h.backend.canCheck = true
        #expect(h.backend.backgroundChecks == 0)
        h.updater.checkSoon()
        #expect(h.backend.backgroundChecks == 1)
    }

    @Test func returningLeavesPreparedUpdateAlone() {
        let h = Harness()
        h.offerAhead()
        h.backend.canCheck = true
        h.advance()
        h.updater.checkSoon()
        h.ready()
        h.updater.checkSoon()
        #expect(h.backend.backgroundChecks == 0)
        #expect(h.choices == [.install] && h.updater.isPrepared)
    }

    @Test func returningWaitsForReading() async {
        let h = Harness()
        h.advance()
        h.reading = true
        h.updater.checkSoon()
        h.updater.checkSoon()
        try? await Task.sleep(for: .milliseconds(40))
        #expect(h.backend.backgroundChecks == 0)
        h.reading = false
        await h.wait { h.backend.backgroundChecks > 0 }
        #expect(h.backend.backgroundChecks == 1)
    }

    @Test func wakingChecksAfterADelay() async {
        let h = Harness()
        h.advance()
        h.updater.checkSoon(afterWake: true)
        #expect(h.backend.backgroundChecks == 0)
        await h.wait { h.backend.backgroundChecks > 0 }
        #expect(h.backend.backgroundChecks == 1)
    }

    @Test func wakeRetriesACheckThatFailedOnWaking() async {
        let h = Harness()
        h.advance()
        h.updater.cycleEnded(failure: .offline)
        h.updater.checkSoon(afterWake: true)
        await h.wait { h.backend.backgroundChecks > 0 }
        #expect(h.backend.backgroundChecks == 1)
        // The retry is the only one.
        h.updater.cycleEnded(failure: .offline)
        h.updater.checkSoon()
        try? await Task.sleep(for: .milliseconds(40))
        #expect(h.backend.backgroundChecks == 1)
    }

    @Test func wakeFoldsInActivationAndWaitsForRunningCheck() async {
        let h = Harness()
        h.advance()
        h.updater.timing.afterWake = .milliseconds(30)
        h.updater.checkSoon(afterWake: true)
        h.updater.checkSoon()
        #expect(h.backend.backgroundChecks == 0)
        h.backend.canCheck = false
        try? await Task.sleep(for: .milliseconds(80))
        #expect(h.backend.backgroundChecks == 0)
        h.backend.canCheck = true
        h.updater.cycleEnded(failure: .unreachable)
        await h.wait { h.backend.backgroundChecks > 0 }
        #expect(h.backend.backgroundChecks == 1)
    }

    @Test func wakeKeepsThrottleAfterSuccessOrOldFailure() async {
        let h = Harness()
        h.advance()
        h.updater.cycleEnded(failure: .offline)
        h.advance(120)
        h.updater.checkSoon(afterWake: true)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(h.backend.backgroundChecks == 0)

        h.advance()
        h.backend.canCheck = false
        h.updater.checkSoon(afterWake: true)
        try? await Task.sleep(for: .milliseconds(40))
        h.backend.canCheck = true
        h.updater.cycleEnded()
        try? await Task.sleep(for: .milliseconds(60))
        #expect(h.backend.backgroundChecks == 0)
        h.advance()
        h.updater.checkSoon()
        #expect(h.backend.backgroundChecks == 1)
    }

    @Test func summaryFollowsACheck() {
        let off = AppUpdater(configuration: UpdateConfiguration(info: [:])).summary
        #expect(off.status == "Unavailable in this build" && off.action == "Check Now")

        let h = Harness()
        #expect(h.updater.summary == UpdateSummary())
        h.updater.checkForUpdates()
        #expect(h.updater.summary.status == "Checking…" && h.updater.summary.mark == .working)
        h.updater.notFound(note: nil)
        h.updater.cycleEnded()
        #expect(h.updater.summary.status == "Up to date" && h.updater.summary.mark == .done)

        h.updater.checkForUpdates()
        h.updater.notFound(note: "A newer version needs a newer macOS.")
        h.updater.cycleEnded()
        #expect(h.updater.summary.status == nil && h.updater.summary.detail == "A newer version needs a newer macOS.")

        h.updater.checkForUpdates()
        h.updater.cycleEnded(failure: .offline)
        let failed = h.updater.summary
        #expect(failed.failed && failed.detail == h.updater.failure && failed.action == "Try Again")
    }

    @Test func summaryFollowsAnInstall() async {
        let h = Harness()
        h.offer(AvailableUpdate(version: "2.0.0", build: "50", page: URL(string: "https://example.com/update"),
                                informational: true))
        #expect(h.updater.summary.action == "View Update")
        h.offer()
        #expect(h.updater.summary.status == "1.3.0 available")
        #expect(h.updater.summary.action == "Install" && h.updater.summary.prominent)
        h.updater.install()
        #expect(h.updater.summary.status == "Downloading…" && h.updater.summary.mark == .working)
        h.updater.found(next) { h.choices.append($0) }
        h.updater.downloadStarted()
        h.updater.downloadExpects(200)
        h.updater.downloadReceived(50)
        #expect(h.updater.summary.status == "Downloading 25%" && h.updater.summary.mark == .progress(0.25))
        h.updater.preparing()
        #expect(h.updater.summary.status == "Preparing…")
        h.reading = true
        h.ready()
        #expect(h.updater.summary.status == "Relaunches after this reading" && h.updater.summary.mark == .paused)
        h.reading = false
        await h.wait { !h.choices.isEmpty && h.updater.phase == .relaunching }
        #expect(h.updater.summary.status == "Relaunching…")

        let ahead = Harness()
        ahead.offerAhead()
        ahead.ready()
        #expect(ahead.updater.summary.status == "1.3.0 ready")
    }
}
