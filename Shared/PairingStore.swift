import Foundation
import Security
import Synchronization

/// Each installation remembers its last explicitly approved counterpart.
/// Keeping the store injectable also keeps tests out of the user's Keychain.
protocol PairingStore: Sendable {
    func load() throws -> Data?
    func save(_ credential: Data) throws
    func forget() throws
    /// Saves a new pairing under the name its Mac gave.
    func save(_ credential: Data, name: String?) throws
    /// Records the name a paired Mac reports.
    func rename(_ credential: Data, to name: String) throws
}

extension PairingStore {
    func save(_ credential: Data, name: String?) throws { try save(credential) }
    func rename(_ credential: Data, to name: String) throws {}
}

struct PairingKeychain: PairingStore {
    private let service: String

    init(service: String? = nil) {
        var identifier = Bundle.main.bundleIdentifier ?? "LipSync"
        #if APPCLIP
        // iOS can migrate the item to the full app. Keep its lookup key stable.
        if identifier.hasSuffix(".Clip") { identifier.removeLast(".Clip".count) }
        #endif
        self.service = service ?? identifier + ".reading-pair.v1"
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

/// Where `SavedMacs` keeps its list.
protocol SavedMacsStorage: Sendable {
    func read() throws -> Data?
    func write(_ data: Data?) throws
}

struct SavedMacsKeychain: SavedMacsStorage {
    private let service = (Bundle.main.bundleIdentifier ?? "LipSync") + ".saved-macs.v1"

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "LipSync saved Macs"]
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    func read() throws -> Data? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let value = result as? Data else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }

    func write(_ data: Data?) throws {
        guard let data else {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
            return
        }
        var item = query
        item[kSecValueData as String] = data
        #if os(iOS)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try check(SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary))
        } else {
            try check(status)
        }
    }
}

final class SavedMacsMemory: SavedMacsStorage {
    private let data = Mutex<Data?>(nil)
    func read() -> Data? { data.withLock { $0 } }
    func write(_ next: Data?) { data.withLock { $0 = next } }
}

/// Every Mac this iPhone has paired with, oldest use first. The stream sees only the selected one.
final class SavedMacs: PairingStore {
    struct Mac: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var credential: Data
    }
    private struct List: Codable {
        var macs: [Mac] = []
    }

    private let storage: any SavedMacsStorage
    private let earlier: (any PairingStore)?
    private let lock = Mutex(())

    init(storage: any SavedMacsStorage = SavedMacsKeychain(), earlier: (any PairingStore)? = PairingKeychain()) {
        self.storage = storage
        self.earlier = earlier
    }

    private func read() throws -> [Mac] {
        var macs: [Mac] = []
        if let data = try storage.read() {
            macs = try JSONDecoder().decode(List.self, from: data).macs
            guard macs.allSatisfy({ $0.credential.count == 32 }) else { throw CocoaError(.fileReadCorruptFile) }
        }
        // Earlier builds kept one pairing and no name.
        if let credential = try earlier?.load() {
            if !macs.contains(where: { $0.credential == credential }) {
                macs.append(Mac(id: UUID().uuidString, name: "Mac", credential: credential))
                try write(macs)
            }
            try earlier?.forget()
        }
        return macs
    }

    private func write(_ macs: [Mac]) throws {
        try storage.write(macs.isEmpty ? nil : JSONEncoder().encode(List(macs: macs)))
    }

    private func change<T>(_ work: (inout [Mac]) -> T) throws -> T {
        try lock.withLock { _ in
            var macs = try read()
            let before = macs
            let result = work(&macs)
            if macs != before { try write(macs) }
            return result
        }
    }

    func all() throws -> [Mac] { try lock.withLock { _ in try read() } }
    func selected() throws -> Mac? { try all().last }
    func load() throws -> Data? { try selected()?.credential }

    func save(_ credential: Data) throws { try save(credential, name: nil) }

    /// A Mac keeps one pairing, so pairing again under the same name replaces the old one.
    func save(_ credential: Data, name: String?) throws {
        guard credential.count == 32 else { throw CocoaError(.fileWriteUnknown) }
        let name = name ?? "Mac"
        try change { macs in
            let id = macs.first { $0.name == name }?.id ?? UUID().uuidString
            macs.removeAll { $0.id == id }
            macs.append(Mac(id: id, name: name, credential: credential))
        }
    }

    func rename(_ credential: Data, to name: String) throws {
        try change { macs in
            if let index = macs.firstIndex(where: { $0.credential == credential }) { macs[index].name = name }
        }
    }

    /// Makes this the Mac to connect to.
    func select(_ id: String) throws -> Bool {
        try change { macs in
            guard let index = macs.firstIndex(where: { $0.id == id }) else { return false }
            macs.append(macs.remove(at: index))
            return true
        }
    }

    func forget(_ id: String) throws { try change { $0.removeAll { $0.id == id } } }

    func forget() throws { try change { _ = $0.popLast() } }
}
