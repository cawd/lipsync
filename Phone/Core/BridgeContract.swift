import Foundation

/// Version of the native interface in Mobile/modules/lipsync/src/contract.ts.
enum BridgeContract {
    static let apiVersion = 1
    static let capabilities = ["core.policy", "core.share", "core.haptics", "ui.appearance", "core.touch", "core.macs"]
}
