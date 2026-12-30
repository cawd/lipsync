import CryptoKit
import Foundation

/// Optional frozen readers stay outside the bundle. Only Personal accepts
/// projection updates from the live corrections worker.
enum MacReaderChoice: String, CaseIterable {
    case personal = "Personal", research = "Research", quick = "Quick"

    private static let preference = "macReaderChoice"
    static let preview = CommandLine.arguments.contains("--preview")
    static var selected: Self {
        get {
            let defaults = UserDefaults.standard
            return Self(rawValue: defaults.string(forKey: preference) ?? "")
                ?? (defaults.bool(forKey: "useResearchReader") ? .research : .personal)
        }
        set {
            guard !preview else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: preference)
        }
    }

    private var file: URL {
        let folder = URL.applicationSupportDirectory.appendingPathComponent("LipSync/Research")
        return folder.appendingPathComponent(self == .quick
            ? "quick-20261225/MacReader.safetensors" : "multiview3.safetensors")
    }
    static let available = allCases.filter { $0 == .personal || FileManager.default.fileExists(atPath: $0.file.path) }

    func verifiedURL() throws -> URL {
        let expected: String
        switch self {
        case .personal:
            guard let bundled = Bundle.main.url(forResource: "MacReader", withExtension: "safetensors")
            else { throw DecodeError.modelUnavailable }
            return bundled
        case .research: expected = "ed02f9e458031c8eb9051df66d9d7b6a8494b2c101b9a2aa8d7023818f1c8c76"
        case .quick: expected = "6ad300de65798805da154bf8071154a0706ae4717d8683df4d2a849193221219"
        }
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == expected else { throw DecodeError.invalidResponse }
        return file
    }
}
