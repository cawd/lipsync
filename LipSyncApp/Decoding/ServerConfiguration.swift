import Foundation
import Security

struct ServerConfiguration: Sendable {
    let url: URL
    let token: String
    let includeContext: Bool

    init(address: String, token: String, includeContext: Bool) throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: address),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              (1...65535).contains(parts.port ?? 80), let url = parts.url else {
            throw DecodeError.invalidServer
        }
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw DecodeError.unauthorized }
        self.url = url
        self.token = token
        self.includeContext = includeContext
    }

    static var address: String { UserDefaults.standard.string(forKey: "macAddress") ?? "" }
    static var contextEnabled: Bool { UserDefaults.standard.bool(forKey: "includeContext") }

    static func current() throws -> Self {
        try Self(address: address, token: storedToken(), includeContext: contextEnabled)
    }

    // Store credentials per origin so changing the server never forwards a saved secret.
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "LipSync") + ".server",
         kSecAttrAccount as String: account]
    }

    static func storedToken() throws -> String {
        guard !address.isEmpty else { return "" }
        var request = query(address)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = result as? Data else { throw DecodeError.keychain(status) }
        return String(decoding: data, as: UTF8.self)
    }

    func save() throws {
        let address = url.absoluteString
        let request = Self.query(address)
        if token.isEmpty {
            let status = SecItemDelete(request as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw DecodeError.keychain(status) }
        } else {
            let attributes: [String: Any] = [
                kSecValueData as String: Data(token.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            ]
            var status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(request.merging(attributes) { _, new in new } as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw DecodeError.keychain(status) }
        }
        if address != Self.address { UserDefaults.standard.set(0, forKey: "calibrationCount") }
        UserDefaults.standard.set(address, forKey: "macAddress")
        UserDefaults.standard.set(includeContext, forKey: "includeContext")
    }
}
