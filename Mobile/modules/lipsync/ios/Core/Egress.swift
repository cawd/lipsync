import Foundation

/// Enforces BridgeEgress for every URL session in release builds.
@objc(LSEgress)
final class Egress: NSObject {
    static let policy: BridgeEgress = {
        var feed: URL?
        if let path = Bundle.main.url(forResource: "Expo", withExtension: "plist"),
           let plist = NSDictionary(contentsOf: path), plist["EXUpdatesEnabled"] as? Bool != false,
           let text = plist["EXUpdatesURL"] as? String {
            feed = URL(string: text)
        }
        return BridgeEgress(updateFeed: feed)
    }()

    @objc static func install() {
        #if !DEBUG
        LSEgressHooks.installProtocol(
            EgressProtocol.self,
            webSocketAllowed: { policy.allowsWebSocket($0) },
            mediaAllowed: { BridgeEgress().allows($0) },
            linkAllowed: { url in
                guard let url, BridgeEgress.isLink(url) else { return false }
                return interacted()
            },
            shareAllowed: { interacted() })
        #endif
    }

    private static func interacted() -> Bool {
        if Thread.isMainThread { return MainActor.assumeIsolated { CoreController.shared.interacted } }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { CoreController.shared.interacted } }
    }
}

final class EgressProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        !Egress.policy.allows(request.url, method: request.httpMethod)
    }
    override class func canInit(with task: URLSessionTask) -> Bool {
        guard let request = task.currentRequest ?? task.originalRequest else { return false }
        return canInit(with: request)
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.noPermissionsToReadFile, userInfo: [
            NSLocalizedDescriptionKey: "LipSync blocks network access to this host.",
        ]))
    }
    override func stopLoading() {}
}
