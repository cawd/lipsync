import Foundation

/// Which network requests script in a release build may make.
struct BridgeEgress: Sendable {
    static let hosts: Set<String> = ["cawd.dev", "www.cawd.dev"]

    /// Where signed updates come from. expo-updates shares the process's URL loading.
    var updateFeed: URL?

    func allows(_ url: URL?, method: String? = "GET") -> Bool {
        guard let url, let scheme = url.scheme?.lowercased() else { return false }
        if ["file", "data", "blob", "about"].contains(scheme) { return true }
        if allowsUpdate(url, method: method ?? "GET") { return true }
        guard scheme == "https", let host = url.host()?.lowercased(), url.user() == nil,
              url.port == nil || url.port == 443 else { return false }
        return Self.hosts.contains(host)
    }

    /// Links that may be handed to Safari after a touch.
    static func isLink(_ url: URL) -> Bool {
        url.absoluteString.utf8.count <= 2048 && url.scheme?.lowercased() == "https" && url.host() != nil
    }

    func allowsWebSocket(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "wss", let host = url.host()?.lowercased(),
              url.user() == nil, url.port == nil || url.port == 443 else { return false }
        return Self.hosts.contains(host)
    }

    /// Only plain downloads from the feed's own release area.
    private func allowsUpdate(_ url: URL, method: String) -> Bool {
        guard let feed = updateFeed, method.uppercased() == "GET",
              let host = url.host()?.lowercased(), let feedHost = feed.host()?.lowercased(),
              url.scheme?.lowercased() == feed.scheme?.lowercased() else { return false }
        if feedHost == "github.com" {
            guard url.port == nil, url.user() == nil else { return false }
            if host == "release-assets.githubusercontent.com" || host == "objects.githubusercontent.com" {
                return url.standardized.path.hasPrefix("/github-production-release-asset")
            }
            // /<owner>/<repo>/releases/download/<tag>/<file>
            let parts = feed.path.split(separator: "/")
            guard host == feedHost, parts.count >= 5, url.query() == nil, url.port == nil else { return false }
            let target = url.standardized.path.split(separator: "/")
            return target.count == 6 && Array(target.prefix(5)) == Array(parts.prefix(5))
        }
        return host == feedHost && url.port == feed.port && url.query() == nil
    }
}
