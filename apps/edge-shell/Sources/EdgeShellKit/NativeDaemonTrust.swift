import Foundation
import Security
import VardekIPC

/// The owned channel is trusted only after validating both the sealed bundle and
/// the running child's exact code hash. HTTP status and bundle IDs alone are not identity.
public enum NativeDaemonTrust {
    public struct Invalid: Error {}
    private static let vendor = VardekCodeIdentity.app
    private static let daemonVendor = VardekCodeIdentity.daemon

    public static func validatedChildRequirement(app: URL, daemon: URL) throws -> SecRequirement {
        var bundle: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &bundle) == errSecSuccess, let bundle,
              SecRequirementCreateWithString(vendor as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(bundle, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures), requirement) == errSecSuccess,
              daemon.resolvingSymlinksInPath() == app.appendingPathComponent("Contents/MacOS/EdgeDaemon").standardizedFileURL else { throw Invalid() }
        var child: SecStaticCode?
        var childVendor: SecRequirement?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(daemon as CFURL, [], &child) == errSecSuccess, let child,
              SecRequirementCreateWithString(daemonVendor as CFString, [], &childVendor) == errSecSuccess, let childVendor,
              SecStaticCodeCheckValidity(child, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), childVendor) == errSecSuccess,
              SecCodeCopySigningInformation(child, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any], let hash = dictionary[kSecCodeInfoUnique as String] as? Data else { throw Invalid() }
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        var exact: SecRequirement?
        guard SecRequirementCreateWithString("(\(daemonVendor)) and cdhash H\"\(hex)\"" as CFString, [], &exact) == errSecSuccess, let exact else { throw Invalid() }
        return exact
    }

    public static func validateRunningChild(pid: Int32, requirement: SecRequirement) throws {
        var code: SecCode?
        guard pid > 1,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary, [], &code) == errSecSuccess,
              let code, SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { throw Invalid() }
    }
}
