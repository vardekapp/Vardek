import Foundation
import Security
import VardekIPC

/// Moves the API keys that Vardek 1.0.28 and earlier stored to items only the current daemon can
/// read, then deletes the old ones (ADR 0004).
///
/// Those versions signed the daemon as "EdgeDaemon". The Keychain ties an item to the identity that
/// made it, so this daemon cannot read what they wrote: `LegacyKeyReader`, which carries the old
/// identity, does that part.
public enum LegacyKeyMigration {
    /// An old item, by name only. Listing names needs no access to the values.
    struct Item: Hashable { let namespace: String; let key: String }

    /// Call at every launch; it does nothing when there is nothing to move. Never throws: whatever
    /// could not be moved stays where it is. True when nothing is left to move.
    @discardableResult
    public static func run(into store: SecretStoring, reader: URL) -> Bool {
        // A locked Keychain, or an item some other program planted under our name, must fail here and
        // not put a password window on the screen during launch.
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(true) }
        return run(into: store, list: listItems, read: { try readKeys(with: reader) },
                   oldIsNewer: oldIsNewer, delete: deleteOld)
    }

    static func run(into store: SecretStoring, list: () -> [Item], read: () throws -> [LegacyKey],
                    oldIsNewer: (Item) -> Bool?, delete: (Item) -> Bool) -> Bool {
        let items = Set(list())
        guard !items.isEmpty else { return true }
        let keys: [LegacyKey]
        do { keys = try read() } catch {
            log("the stored API keys could not be read, so they were not moved")
            return false
        }
        var moved = 0
        for key in keys {
            let item = Item(namespace: key.namespace, key: key.key)
            // Asked again for each key: at the later retry the user may have deleted it in Settings since
            // the reader read it, and it must not come back.
            // ponytail: a key saved in Settings between the lookup and the set below is overwritten. That
            // is a moment, only at the retry; add-if-absent on SecretStoring would close it.
            guard items.contains(item), list().contains(item) else { continue }
            do {
                // `lookup`, not `get`: a Keychain that cannot be read right now must not look like "not set".
                let current = try store.lookup(widgetId: item.namespace, key: item.key)
                if current != key.value {
                    // Both exist and differ after someone went back to an old version and entered a new key
                    // there, or after a failed move and a new key here. The later one is the one in use.
                    let replace: Bool
                    if current == nil { replace = true } else {
                        guard let newer = oldIsNewer(item) else { continue }
                        replace = newer
                    }
                    if replace {
                        try store.set(widgetId: item.namespace, key: item.key, value: key.value)
                        // Never delete the only copy on the strength of a write that was not read back.
                        guard try store.lookup(widgetId: item.namespace, key: item.key) == key.value else { continue }
                    }
                }
                if delete(item) { moved += 1 }
            } catch { continue }
        }
        log("moved \(moved) of \(items.count) stored API keys")
        return moved == items.count
    }

    /// Counts only: names of widgets and keys stay out of the log.
    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("[Vardek] LegacyKeyMigration: \(message)\n".utf8))
    }

    // MARK: Keychain

    private static func listItems() -> [Item] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll,
        ]
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess else { return [] }
        return (found as? [[CFString: Any]] ?? []).compactMap { item in
            guard let service = item[kSecAttrService] as? String, service.hasPrefix(LegacyKey.servicePrefix),
                  let key = item[kSecAttrAccount] as? String else { return nil }
            return Item(namespace: String(service.dropFirst(LegacyKey.servicePrefix.count)), key: key)
        }
    }

    /// Nil when either date is missing.
    private static func oldIsNewer(_ item: Item) -> Bool? {
        func modified(_ servicePrefix: String) -> Date? {
            let query: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword, kSecAttrService: servicePrefix + item.namespace,
                kSecAttrAccount: item.key, kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitOne,
            ]
            var found: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess else { return nil }
            return (found as? [CFString: Any])?[kSecAttrModificationDate] as? Date
        }
        guard let old = modified(LegacyKey.servicePrefix),
              let current = modified(KeychainSecretStore.productionNamespace + ".") else { return nil }
        return old > current
    }

    private static func deleteOld(_ item: Item) -> Bool {
        (try? KeychainSecretStore.deleteItem(service: LegacyKey.servicePrefix + item.namespace, key: item.key)) != nil
    }

    // MARK: Reader

    struct ReaderFailed: Error {}

    /// The shell waits up to 15 s for the daemon's first answer, so the reader gets far less.
    /// `checkingIdentity` is false only in tests, which cannot sign a reader.
    static func readKeys(with reader: URL, checkingIdentity: Bool = true, timeout: TimeInterval = 5,
                         maxBytes: Int = 4 << 20) throws -> [LegacyKey] {
        let process = Process(), output = Pipe()
        process.executableURL = reader
        process.environment = ["HOME": NSHomeDirectory()]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        if checkingIdentity { try process.requireAtLaunch(identifier: VardekCodeIdentity.legacyKeyReaderIdentifier) }
        try process.run()
        try? output.fileHandleForWriting.close()
        // Killed at the deadline, which also ends the read below.
        let deadline = DispatchWorkItem { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
            if data.count > maxBytes { process.terminate(); throw ReaderFailed() }
        }
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw ReaderFailed() }
        return try JSONDecoder().decode([LegacyKey].self, from: data)
    }
}
