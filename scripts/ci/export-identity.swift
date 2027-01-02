// Exports one signing identity from the keychain as PKCS #12.
//   swift export-identity.swift <SHA-1> <output.p12>   (password on stdin)
// `security export` would export every identity in the keychain.
import CryptoKit
import Foundation
import Security

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count == 3, let password = readLine(), !password.isEmpty else {
    fail("usage: export-identity.swift SHA1 OUTPUT < password")
}
let wanted = arguments[1].uppercased()

let query: [String: Any] = [
    kSecClass as String: kSecClassIdentity,
    kSecMatchLimit as String: kSecMatchLimitAll,
    kSecReturnRef as String: true,
]
var found: CFTypeRef?
let status = SecItemCopyMatching(query as CFDictionary, &found)
guard status == errSecSuccess, let identities = found as? [SecIdentity] else {
    fail("No signing identities in the keychain (\(status))")
}

func fingerprint(_ identity: SecIdentity) -> String? {
    var certificate: SecCertificate?
    guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else { return nil }
    let data = SecCertificateCopyData(certificate) as Data
    return Insecure.SHA1.hash(data: data).map { String(format: "%02X", $0) }.joined()
}

guard let identity = identities.first(where: { fingerprint($0) == wanted }) else {
    fail("That signing identity is not in the keychain")
}

let passphrase = Unmanaged<CFTypeRef>.passRetained(password as CFString)
defer { passphrase.release() }
var parameters = SecItemImportExportKeyParameters()
parameters.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
parameters.passphrase = passphrase
var exported: CFData?
let result = SecItemExport(identity, .formatPKCS12, [], &parameters, &exported)
guard result == errSecSuccess, let data = exported as Data? else {
    fail("The keychain did not export the identity (\(result))")
}
guard FileManager.default.createFile(atPath: arguments[2], contents: data,
                                     attributes: [.posixPermissions: 0o600]) else {
    fail("Could not write the exported identity")
}
