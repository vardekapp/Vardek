import Foundation
import Security
import VardekIPC

// Prints the API keys that Vardek 1.0.28 and earlier stored, as JSON on standard output, for the
// daemon to move (LegacyKeyMigration, ADR 0004). The Keychain gives those items only to the code
// identity that made them, "EdgeDaemon", which the daemon no longer has. The release signs this
// program with that identity and with a launch constraint, so the kernel kills it unless its
// parent is the current daemon. It only reads; it takes no arguments and never logs a key.
// Remove it, with the migration, once updates from 1.0.28 no longer matter.

// Only the kernel's launch check keeps other programs from starting this one.
guard SupportedMacOS.includesThisMac else { exit(EXIT_FAILURE) }

// A locked Keychain must fail, not put a password window on the user's screen.
SecKeychainSetUserInteractionAllowed(false)

var status = stat()
guard fstat(STDOUT_FILENO, &status) == 0, (status.st_mode & S_IFMT) == S_IFIFO else { exit(EXIT_FAILURE) }

var found: CFTypeRef?
let query: [CFString: Any] = [
    kSecClass: kSecClassGenericPassword, kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll,
]
let listing = SecItemCopyMatching(query as CFDictionary, &found)
guard listing == errSecSuccess || listing == errSecItemNotFound else { exit(EXIT_FAILURE) }

let keys = (found as? [[CFString: Any]] ?? []).compactMap { item -> LegacyKey? in
    guard let service = item[kSecAttrService] as? String, service.hasPrefix(LegacyKey.servicePrefix),
          let account = item[kSecAttrAccount] as? String else { return nil }
    let one: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
        kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
    ]
    var data: CFTypeRef?
    // A key that cannot be read is left out, so the daemon leaves it where it is.
    guard SecItemCopyMatching(one as CFDictionary, &data) == errSecSuccess, let data = data as? Data,
          let value = String(data: data, encoding: .utf8) else { return nil }
    return LegacyKey(namespace: String(service.dropFirst(LegacyKey.servicePrefix.count)), key: account, value: value)
}
try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(keys))
