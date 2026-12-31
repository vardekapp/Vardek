import Foundation
import Security
import MachO
import VardekIPC

/// The production bundled directory is a resource of the vendor-signed app
/// containing this executable, never an arbitrary directory supplied by the caller.
public enum BundledWidgetTrust {
    public struct Invalid: Error, CustomStringConvertible {
        public let description: String
        init(_ description: String) { self.description = description }
    }

    static let vendorRequirement = VardekCodeIdentity.app

    public static func runningExecutableURL() throws -> URL {
        var length: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &length)
        var buffer = [CChar](repeating: 0, count: Int(length))
        guard _NSGetExecutablePath(&buffer, &length) == 0, let path = String(validatingCChars: buffer) else {
            throw Invalid("Cannot identify the running daemon executable")
        }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath()
    }

    /// Pure path binding, separated from signature verification for focused tests.
    static func resourceRoot(executable: URL, requestedRoot: URL?) throws -> URL {
        let executable = executable.resolvingSymlinksInPath().standardizedFileURL
        let macOS = executable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        guard executable.lastPathComponent == "EdgeDaemon", macOS.lastPathComponent == "MacOS",
              contents.lastPathComponent == "Contents", app.pathExtension == "app" else {
            throw Invalid("Production EdgeDaemon must run from a signed Vardek application bundle")
        }
        let resources = contents.appendingPathComponent("Resources", isDirectory: true).standardizedFileURL
        guard resources.resolvingSymlinksInPath().path == resources.path else {
            throw Invalid("Application resources must not redirect outside the signed bundle")
        }
        if let requestedRoot, requestedRoot.resolvingSymlinksInPath().standardizedFileURL.path != resources.path {
            throw Invalid("--root must identify this application's signed Contents/Resources directory")
        }
        return resources
    }

    /// Authenticate the live parent as the shell in this same validated bundle.
    /// Inherited connected pipes then remain capabilities even if a TCP port is reused.
    ///
    /// This is the second layer. The first is the parent launch constraint in the daemon's signature
    /// (scripts/vardek-daemon-parent.plist): the kernel refuses the spawn itself. The daemon refuses to
    /// run on a macOS where that cannot be relied on (`SupportedMacOS`).
    ///
    /// `vendorRequirement` also names the shell generation, which the constraint cannot express. It is
    /// judged from the running parent's own signature, not from a path. Keep all three (ADR 0004).
    public static func validateParent(resourceRoot: URL) throws {
        // Asked at run time: nothing else stops the binary being started directly on an older system.
        guard SupportedMacOS.includesThisMac else { throw Invalid("Vardek requires \(SupportedMacOS.description)") }
        let parent = getppid()
        guard parent > 1 else { throw Invalid("The daemon requires its native application parent") }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: parent)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
            throw Invalid("Cannot authenticate the daemon parent")
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(vendorRequirement as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess else {
            throw Invalid("Daemon parent is not the vendor-signed Vardek application")
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { throw Invalid("Cannot inspect the authenticated parent") }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any],
              let executable = dictionary[kSecCodeInfoMainExecutable as String] as? URL,
              executable.resolvingSymlinksInPath() == resourceRoot.deletingLastPathComponent().appendingPathComponent("MacOS/Vardek").resolvingSymlinksInPath(),
              getppid() == parent else { throw Invalid("Daemon parent does not belong to this application") }
    }

    public static func validatedResourceRoot(executable: URL, requestedRoot: URL?) throws -> URL {
        let root = try resourceRoot(executable: executable, requestedRoot: requestedRoot)
        let app = root.deletingLastPathComponent().deletingLastPathComponent()
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            throw Invalid("Cannot verify the Vardek application signature")
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(vendorRequirement as CFString, [], &requirement) == errSecSuccess,
              let requirement else { throw Invalid("Cannot construct the Vardek vendor requirement") }
        // Resources are validated by default; do not set doNotValidateResources.
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            throw Invalid("Vardek requires an intact application signed by its release vendor")
        }
        return root
    }
}
