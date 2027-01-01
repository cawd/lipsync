import Foundation

/// The version and update feed baked into Info.plist at build time.
struct UpdateConfiguration: Equatable, Sendable {
    struct Feed: Equatable, Sendable {
        let url: URL
        let publicKey: String
    }

    let name: String
    let version: String?
    let build: String?
    let channel: String?
    /// Nil when this build has no usable feed and signing key.
    let feed: Feed?

    init(info: [String: Any]) {
        func value(_ key: String) -> String? {
            guard let text = (info[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, !text.contains("$(") else { return nil }
            return text
        }
        channel = value("LipSyncChannel")?.lowercased()
        name = channel == "lab" ? "LipSync Lab" : "LipSync"
        version = value("CFBundleShortVersionString")
        build = value("CFBundleVersion")
        if let address = value("SUFeedURL"), let url = Self.allowedURL(address),
           let key = value("SUPublicEDKey"), Data(base64Encoded: key)?.count == 32 {
            feed = Feed(url: url, publicKey: key)
        } else {
            feed = nil
        }
    }

    /// HTTPS anywhere, or plain HTTP on this Mac for a local test feed.
    static func allowedURL(_ address: String) -> URL? {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        switch scheme {
        case "https": return url
        case "http": return ["localhost", "127.0.0.1", "::1"].contains(host) ? url : nil
        default: return nil
        }
    }

    var versionLabel: String {
        guard let version else { return name }
        return "\(name) \(version)" + (build.map { " (\($0))" } ?? "")
    }

    /// How often to look for updates. Development builds arrive more often.
    var checkInterval: TimeInterval { channel == "lab" ? 3600 : 6 * 3600 }
}

/// One release offered by the feed.
struct AvailableUpdate: Equatable, Sendable {
    enum Stage: Sendable { case notDownloaded, downloaded, installing }

    let version: String
    let build: String
    var stage = Stage.notDownloaded
    /// Set for a release that can only be fetched from a web page.
    var page: URL?
    var informational = false

    func label(replacing current: UpdateConfiguration) -> String {
        version == current.version && build != version ? "\(version) (\(build))" : version
    }
}

enum UpdateFailure: Equatable, Sendable {
    case offline, unreachable, unreadableFeed, wrongLocation, download, unverified, permission, install, other

    func message(installing: Bool) -> String {
        switch self {
        case .offline: "You’re offline. Connect to the internet and try again."
        case .unreachable: "Couldn’t reach the update server. Try again later."
        case .unreadableFeed: "Couldn’t read the update information. Try again later."
        case .wrongLocation: "Move LipSync to your Applications folder and reopen it to update."
        case .download: "Couldn’t download the update. Try again."
        case .unverified: "The update couldn’t be verified, so it wasn’t installed."
        case .permission: "LipSync doesn’t have permission to replace itself in this folder."
        case .install: "Couldn’t install the update. Try again."
        case .other: installing ? "Couldn’t install the update. Try again." : "Couldn’t check for updates. Try again."
        }
    }
}
