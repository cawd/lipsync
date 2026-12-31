import Foundation
import Synchronization

/// Survives a simulated relaunch without touching the actual device pairing.
final class TestPairingStore: PairingStore {
    private let credential = Mutex<Data?>(nil)
    func load() -> Data? { credential.withLock { $0 } }
    func save(_ value: Data) { credential.withLock { $0 = value } }
    func forget() { credential.withLock { $0 = nil } }
}
