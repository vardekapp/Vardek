/// Designated requirements for the vendor-signed app and its daemon helper.
/// Single source for the shell's child validation, the daemon's bundled-widget
/// trust, and scripts/make-release.sh (a test keeps the script in sync).
public enum VardekCodeIdentity {
    public static let teamID = "MK87JP6GTY"

    public static func requirement(identifier: String) -> String {
        "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(teamID)\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
    }

    /// An Info.plist entry that names the generation of the shell, so that a daemon and a shell from
    /// different generations never work together (ADR 0004). Info.plist is sealed by the signature, so
    /// this holds wherever the app is on disk. Raise the value here and in make-app.sh together.
    public static let shellGeneration = "info[VardekShellGeneration] = \"2\""

    public static let app = requirement(identifier: "com.vardek.app") + " and " + shellGeneration
    /// "EdgeDaemon" up to 1.0.28. The Keychain gives API keys to an identity, so never go back to the
    /// old one, and never sign anything but `LegacyKeyReader` with it (ADR 0004).
    public static let daemonIdentifier = "com.vardek.daemon"
    public static let daemon = requirement(identifier: daemonIdentifier)
    public static let legacyKeyReaderIdentifier = "EdgeDaemon"
    public static let legacyKeyReader = requirement(identifier: legacyKeyReaderIdentifier)
}
