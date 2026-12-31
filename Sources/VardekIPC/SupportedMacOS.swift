import Foundation

/// The macOS versions a release runs on. The deployment target stays 14.4, for the API Vardek needs;
/// 14.7.7 and 15.6 have fixes from Apple in the launch checks that Vardek relies on (ADR 0004).
/// `LSMinimumSystemVersion` can name only one version, so the shell and the daemon both ask here.
public enum SupportedMacOS {
    public static let description = "macOS 14.7.7 or later (on macOS 15: 15.6 or later)"

    public static func includes(_ version: OperatingSystemVersion) -> Bool {
        let v = (version.majorVersion, version.minorVersion, version.patchVersion)
        return v.0 == 15 ? v >= (15, 6, 0) : v >= (14, 7, 7)
    }

    public static var includesThisMac: Bool { includes(ProcessInfo.processInfo.operatingSystemVersion) }
}
