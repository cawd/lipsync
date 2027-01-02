import AppKit
import CryptoKit
import Foundation

// Driven by Tools/test-updater.sh. Signs test archives with a throwaway key
// and runs the real updater inside a disposable app.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    exit(1)
}

func sign(_ arguments: [String]) throws -> Never {
    let keyFile = URL(fileURLWithPath: arguments[0])
    if arguments.count == 1 {
        let key = Curve25519.Signing.PrivateKey()
        try key.rawRepresentation.write(to: keyFile)
        print(key.publicKey.rawRepresentation.base64EncodedString())
    } else {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(contentsOf: keyFile))
        let data = try Data(contentsOf: URL(fileURLWithPath: arguments[1]))
        print(try key.signature(for: data).base64EncodedString())
    }
    exit(0)
}

@MainActor
final class Driver: NSObject, NSApplicationDelegate {
    let info = Bundle.main.infoDictionary ?? [:]
    lazy var work = URL(fileURLWithPath: info["CheckFolder"] as! String)
    lazy var build = info["CFBundleVersion"] as! String
    let updater = AppUpdater.sparkle()
    var reading = false

    func record(_ line: String) {
        let url = work.appending(path: "log")
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? (old + "\(build): \(line)\n").write(to: url, atomically: true, encoding: .utf8)
    }

    func check(_ condition: Bool, _ what: String) {
        guard condition else {
            record("FAIL \(what) [\(updater.phase)]")
            exit(1)
        }
        record("ok \(what)")
    }

    func serve(_ feed: String) {
        let data = try! Data(contentsOf: work.appending(path: "\(feed).xml"))
        try! data.write(to: work.appending(path: "www/appcast.xml"))
    }

    func wait(_ what: String, until done: () -> Bool) async {
        for _ in 0..<600 {
            if done() { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        check(false, what)
    }

    func pause(_ seconds: Double = 0.5) async { try? await Task.sleep(for: .seconds(seconds)) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Task { await run() }
    }

    func run() async {
        check(updater.isAvailable, "configured")
        updater.isReading = { [unowned self] in self.reading }
        updater.timing.settle = .milliseconds(500)
        updater.timing.recheck = .milliseconds(300)
        updater.timing.discard = .seconds(1)
        // Hold back background preparation until the test is ready.
        reading = true
        updater.start()
        await wait("background check") { self.updater.phase != .idle }
        switch build {
        case "1": await onDemand()
        case "2": await prepared()
        default:
            check(updater.phase == .upToDate(nil), "relaunched and up to date")
            updater.setAutomaticallyChecks(false)
            check(!updater.automaticallyChecks, "automatic checks off")
            record("done")
            exit(0)
        }
    }

    func finish() async -> Never {
        await wait("gate") { self.updater.phase == .waitingForReading || self.updater.failure != nil }
        check(updater.phase == .waitingForReading, "relaunch waits for reading")
        await pause(1)
        check(updater.phase == .waitingForReading, "still waiting")
        serve("newer")
        record("reading ended")
        reading = false
        await pause(60)
        check(false, "relaunch")
        exit(1)
    }

    /// Failures, then an update downloaded after the click.
    func onDemand() async {
        check(updater.automaticallyChecks, "automatic checks on by default")
        check(updater.phase == .available && updater.updateLabel == "2.0.0", "found update in background")
        reading = false
        await pause(4)
        check(updater.phase == .available && !updater.isPrepared, "forged update rejected quietly")

        serve("broken")
        updater.checkForUpdates()
        check(updater.phase == .checking, "manual check started")
        await wait("broken feed") { !self.updater.isWorking }
        check(updater.failure == UpdateFailure.unreadableFeed.message(installing: false), "broken feed reported")
        await pause()

        try? FileManager.default.removeItem(at: work.appending(path: "www/appcast.xml"))
        updater.checkForUpdates()
        await wait("missing feed") { !self.updater.isWorking }
        check(updater.failure == UpdateFailure.unreachable.message(installing: false), "missing feed reported")
        await pause()

        serve("forged")
        updater.install()
        await wait("forged update") { !self.updater.isWorking }
        check(updater.failure == UpdateFailure.unverified.message(installing: true), "forged signature rejected")
        await pause()

        serve("good")
        reading = true
        updater.install()
        await finish()
    }

    /// An update prepared in the background before the click.
    func prepared() async {
        check(updater.phase == .available && updater.updateLabel == "3.0.0", "relaunched and found next update")
        await pause(1)
        check(!updater.isPrepared, "preparation waits for reading")
        reading = false
        await wait("preparation") { self.updater.isPrepared }
        check(updater.phase == .available, "prepared in background")

        // A changed feed discards the prepared update and checks again.
        serve("good")
        await wait("withdrawal") { self.updater.phase == .upToDate(nil) }
        check(!updater.showsButton, "withdrawn update discarded")
        await pause()

        serve("newer")
        updater.checkSoon()
        await pause(1)
        check(updater.phase == .upToDate(nil), "returning check is throttled")
        updater.timing.throttle = .zero
        updater.checkSoon()
        await wait("second preparation") { self.updater.isPrepared }
        check(updater.phase == .available, "found and prepared on returning")
        updater.checkSoon()
        await pause(1)
        check(updater.isPrepared, "returning keeps the prepared update")
        reading = true
        updater.install()
        check(updater.phase == .waitingForReading, "prepared update installs without downloading")
        await finish()
    }

    func applicationWillTerminate(_ notification: Notification) {
        record("terminating")
    }
}

@main
enum UpdaterLiveCheck {
    @MainActor static func main() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "sign" { try sign(Array(arguments.dropFirst())) }
        let driver = Driver()
        NSApplication.shared.delegate = driver
        NSApplication.shared.run()
    }
}
