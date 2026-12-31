/// One API key stored by Vardek 1.0.28 or earlier, as `LegacyKeyReader` hands it to the daemon.
public struct LegacyKey: Codable, Equatable, Sendable {
    /// The Keychain service prefix those versions used. Nothing new is ever written under it.
    public static let servicePrefix = "com.vardek.secret."

    /// The Keychain service without the prefix: a widget id or an installation namespace.
    public let namespace: String
    public let key: String
    public let value: String

    public init(namespace: String, key: String, value: String) {
        self.namespace = namespace; self.key = key; self.value = value
    }
}
