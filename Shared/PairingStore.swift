import Foundation
import Security

/// Each installation remembers its last explicitly approved counterpart.
/// Keeping the store injectable also keeps tests out of the user's Keychain.
protocol PairingStore: Sendable {
    func load() throws -> Data?
    func save(_ credential: Data) throws
    func forget() throws
}

struct PairingKeychain: PairingStore {
    private let service: String

    init(service: String = (Bundle.main.bundleIdentifier ?? "LipSync") + ".reading-pair.v1") {
        self.service = service
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "LipSync USB pairing"]
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    func load() throws -> Data? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let value = result as? Data, value.count == 32 else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }

    func save(_ credential: Data) throws {
        guard credential.count == 32 else { throw CocoaError(.fileWriteUnknown) }
        var item = query
        item[kSecValueData as String] = credential
        #if os(iOS)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try check(SecItemUpdate(query as CFDictionary, [kSecValueData: credential] as CFDictionary))
        } else {
            try check(status)
        }
    }

    func forget() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }
}
