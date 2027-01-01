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
        #expect(configuration(["LipSyncChannel": "lab"]).checkInterval < config.checkInterval)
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
}

@MainActor
private final class Harness {
    let backend = FakeBackend()
    let updater: AppUpdater
    var reading = false
    var choices = [AppUpdater.Choice]()

    init() {
        updater = AppUpdater(configuration: UpdateConfiguration(info: info), backend: backend)
        updater.timing = .init(poll: .milliseconds(5), settle: .milliseconds(40), hold: .seconds(5))
        updater.isReading = { [unowned self] in self.reading }
        updater.start()
    }

    func offer(_ update: AvailableUpdate = next) {
        updater.found(update) { self.choices.append($0) }
        updater.cycleEnded()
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
}
