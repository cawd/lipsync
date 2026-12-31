#if LIPSYNC_CLIP_PREVIEW
import SwiftUI
import Network
import dnssd

/// Opt-in Xcode preview only. No helper or launch capability ships in the app.
@MainActor @Observable
final class ClipPreview {
    struct Destination: Equatable {
        let host: String
        let port: UInt16
        let setupKey: Data?

        init(host: String, port: UInt16, setupKey: Data? = nil) {
            self.host = host
            self.port = port
            self.setupKey = setupKey
        }
    }

    private(set) var symbol: ClipCode.Symbol?
    private(set) var destination: Destination?
    private(set) var failed = false
    private(set) var networkDenied = false
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var process: Process?

    var instruction: String {
        if destination != nil { return "Connecting over Wi-Fi…" }
        if networkDenied { return "Allow LipSync in Local Network." }
        if failed { return "Try again for a new code." }
        if symbol == nil { return "Looking for your iPhone…" }
        return "Scan the code and tap Open."
    }

    func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
    }

    func start() {
        stop()
        failed = false
        networkDenied = false
        symbol = nil
        // macOS has no synchronous Local Network permission query. Start the
        // same browse used by the companion, without selecting any results.
        let check = NWBrowser(for: .bonjour(type: "_lipsync._tcp", domain: "local."), using: .tcp)
        browser = check
        check.stateUpdateHandler = { [weak self, weak check] state in
            Task { @MainActor in
                guard let self, let check, self.browser === check else { return }
                switch state {
                case .ready:
                    self.browser = nil
                    check.cancel()
                    self.networkDenied = false
                    self.runHelper()
                case .waiting(let error), .failed(let error):
                    self.networkDenied = error == .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)) ||
                        error == .dns(DNSServiceErrorType(kDNSServiceErr_NotPermitted)) ||
                        error == .posix(.EACCES) || error == .posix(.EPERM)
                    self.failed = true
                default: break
                }
            }
        }
        check.start(queue: .main)
    }

    private func runHelper() {
        failed = false
        let helper = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Tools/ClipPreview.py")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = ["-I", "-B", helper.path, "--qr", "--setup-key"]
        let pipe = Pipe()
        task.standardOutput = pipe
        do { try task.run() } catch { failed = true; return }
        process = task
        Task {
            do {
                for try await line in pipe.fileHandleForReading.bytes.lines {
                    guard process === task else { return }
                    let fields = line.split(separator: " ")
                    if fields.count == 4, fields[0] == "opened",
                       let port = UInt16(fields[2]), port >= 49152,
                       NearbyReceiver.isPrivateHost(String(fields[1])),
                       let key = SetupKey.decode(String(fields[3])) {
                        destination = Destination(host: String(fields[1]), port: port, setupKey: key)
                    } else if line.hasPrefix("http://") {
                        symbol = ClipCode.render(line)
                    }
                }
            } catch {}
            guard process === task else { return }
            process = nil
            if destination == nil {
                failed = true
                symbol = nil
            }
        }
    }

    func stop() {
        destination = nil
        browser?.cancel()
        browser = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
    }
}
#endif
