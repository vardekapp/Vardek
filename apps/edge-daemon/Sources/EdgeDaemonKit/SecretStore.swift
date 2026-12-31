import Foundation
import Security
import VardekIPC

public protocol SecretStoring: Sendable {
    func get(widgetId: String, key: String) -> String?
    /// Like `get`, but nil means the key is definitely not there, and any other failure (a locked
    /// Keychain, interaction not allowed) throws. Use it wherever "not set" decides a write.
    func lookup(widgetId: String, key: String) throws -> String?
    func set(widgetId: String, key: String, value: String) throws
    func delete(widgetId: String, key: String) throws
    func keys(widgetId: String) -> [String]
    /// Every widget namespace that currently holds at least one key.
    func namespaces() -> [String]
}

extension SecretStoring {
    /// A store that cannot fail to read (memory) needs nothing more than `get`.
    public func lookup(widgetId: String, key: String) throws -> String? { get(widgetId: widgetId, key: key) }

    /// Installation namespaces of `widgetID` other than `current`. Matches
    /// exactly `installation.<widgetID>.<64 hex>` so a widget whose id merely
    /// starts with this one's (`org.x.widget.extra`) is never touched.
    func supersededInstallationNamespaces(widgetID: String, current: String) -> [String] {
        let prefix = "installation.\(widgetID)."
        return namespaces().filter { ns in
            guard ns != current, ns.hasPrefix(prefix) else { return false }
            let digest = ns.dropFirst(prefix.count)
            return digest.count == 64 && digest.allSatisfy { $0.isHexDigit }
        }
    }
}

// MARK: - In-memory (tests)

public final class InMemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var store: [String: [String: String]] = [:]

    public init() {}

    public func get(widgetId: String, key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return store[widgetId]?[key]
    }

    public func set(widgetId: String, key: String, value: String) throws {
        lock.lock(); defer { lock.unlock() }
        store[widgetId, default: [:]][key] = value
    }

    public func delete(widgetId: String, key: String) throws {
        lock.lock(); defer { lock.unlock() }
        store[widgetId]?[key] = nil
    }

    public func keys(widgetId: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return store[widgetId].map { Array($0.keys) } ?? []
    }

    public func namespaces() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return store.filter { !$0.value.isEmpty }.map(\.key)
    }
}

// MARK: - Keychain (production)

public struct KeychainError: Error { public let status: OSStatus }

public struct KeychainSecretStore: SecretStoring {
    private let namespace: String
    /// Not `com.vardek.secret`: versions up to 1.0.28 used that one (LegacyKeyMigration).
    public static let productionNamespace = "com.vardek.key"
    public init(namespace: String = Self.productionNamespace) { self.namespace = namespace }

    private func service(for widgetId: String) -> String { "\(namespace).\(widgetId)" }

    public func get(widgetId: String, key: String) -> String? {
        (try? lookup(widgetId: widgetId, key: key)) ?? nil
    }

    public func lookup(widgetId: String, key: String) throws -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service(for: widgetId),
            kSecAttrAccount: key,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var ref: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &ref)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        guard let data = ref as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func set(widgetId: String, key: String, value: String) throws {
        let data = Data(value.utf8)
        let svc = service(for: widgetId)
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
                                      kSecAttrService: svc, kSecAttrAccount: key]
        let addAttrs = query.merging([kSecValueData: data]) { $1 }
        let addStatus = SecItemAdd(addAttrs as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let updateStatus = SecItemUpdate(query as CFDictionary,
                                             [kSecValueData: data] as CFDictionary)
            guard updateStatus == errSecSuccess else { throw KeychainError(status: updateStatus) }
        } else {
            guard addStatus == errSecSuccess else { throw KeychainError(status: addStatus) }
        }
    }

    public func delete(widgetId: String, key: String) throws {
        try Self.deleteItem(service: service(for: widgetId), key: key)
        // A copy that could not be moved yet would bring the deleted key back at the next launch.
        if namespace == Self.productionNamespace {
            try Self.deleteItem(service: LegacyKey.servicePrefix + widgetId, key: key)
        }
    }

    /// Succeeds when the item is gone, or was never there. `SecKeychainItemDelete`, not
    /// `SecItemDelete`: the latter refuses an item made by a program at another path, so moving
    /// Vardek.app would leave keys that can never be deleted.
    static func deleteItem(service: String, key: String) throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key,
            kSecReturnRef: true, kSecMatchLimit: kSecMatchLimitOne,
        ]
        var found: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return }
        if status == errSecSuccess {
            guard let found, CFGetTypeID(found) == SecKeychainItemGetTypeID() else { throw KeychainError(status: errSecParam) }
            status = SecKeychainItemDelete(found as! SecKeychainItem)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func keys(widgetId: String) -> [String] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service(for: widgetId),
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll
        ]
        var ref: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &ref) == errSecSuccess,
              let items = ref as? [[CFString: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount] as? String }
    }

    /// Attributes only (never values), filtered to this store's service prefix.
    public func namespaces() -> [String] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll
        ]
        var ref: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &ref) == errSecSuccess,
              let items = ref as? [[CFString: Any]] else { return [] }
        let prefix = namespace + "."
        return Array(Set(items.compactMap { ($0[kSecAttrService] as? String)?.dropPrefix(prefix) }))
    }
}

private extension String {
    func dropPrefix(_ prefix: String) -> String? { hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil }
}
