import Foundation
import Security
import Testing
import VardekIPC
@testable import EdgeDaemonKit

struct BundledWidgetTrustTests {
    @Test func vendorSigningRequirementIsValid() {
        var requirement: SecRequirement?
        #expect(SecRequirementCreateWithString(BundledWidgetTrust.vendorRequirement as CFString, [], &requirement) == errSecSuccess)
        #expect(requirement != nil)
    }

    /// A shell without the Info.plist entry is refused, and adding the entry afterwards breaks the seal. Ad-hoc signed, because the vendor half of the requirement needs the vendor's key.
    @Test func onlyASealedShellGenerationIsAccepted() throws {
        func app(_ generation: String?, addedAfterSigning: Bool = false) throws -> OSStatus {
            let app = FileManager.default.temporaryDirectory.appendingPathComponent("Shell-\(UUID().uuidString).app")
            defer { try? FileManager.default.removeItem(at: app) }
            let macOS = app.appendingPathComponent("Contents/MacOS")
            try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macOS.appendingPathComponent("Vardek"))
            func writeInfo(_ generation: String?) throws {
                var info = ["CFBundleExecutable": "Vardek", "CFBundleIdentifier": "com.vardek.app", "CFBundlePackageType": "APPL"]
                info["VardekShellGeneration"] = generation
                try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                    .write(to: app.appendingPathComponent("Contents/Info.plist"))
            }
            try writeInfo(addedAfterSigning ? nil : generation)
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = ["--force", "--sign", "-", app.path]
            sign.standardError = FileHandle.nullDevice
            try sign.run()
            sign.waitUntilExit()
            try #require(sign.terminationStatus == 0)
            if addedAfterSigning { try writeInfo(generation) }
            var code: SecStaticCode?, requirement: SecRequirement?
            #expect(SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess)
            #expect(SecRequirementCreateWithString(VardekCodeIdentity.shellGeneration as CFString, [], &requirement) == errSecSuccess)
            return SecStaticCodeCheckValidity(try #require(code), [], requirement)
        }
        #expect(try app("2") == errSecSuccess)
        #expect(try app(nil) == errSecCSReqFailed)
        #expect(try app("1") == errSecCSReqFailed)
        #expect(try app("2", addedAfterSigning: true) != errSecSuccess)
        #expect(BundledWidgetTrust.vendorRequirement.hasSuffix(" and " + VardekCodeIdentity.shellGeneration))
    }

    @Test func resourceRootIsBoundToExecutableBundle() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("Trust-\(UUID().uuidString).app")
        let executable = app.appendingPathComponent("Contents/MacOS/EdgeDaemon")
        let resources = app.appendingPathComponent("Contents/Resources").resolvingSymlinksInPath()
        #expect(try BundledWidgetTrust.resourceRoot(executable: executable, requestedRoot: nil).path == resources.path)
        #expect(try BundledWidgetTrust.resourceRoot(executable: executable, requestedRoot: resources).path == resources.path)
        #expect(throws: BundledWidgetTrust.Invalid.self) {
            try BundledWidgetTrust.resourceRoot(executable: executable,
                requestedRoot: app.appendingPathComponent("other-resources"))
        }
        #expect(throws: BundledWidgetTrust.Invalid.self) {
            try BundledWidgetTrust.resourceRoot(executable: app.appendingPathComponent("EdgeDaemon"), requestedRoot: nil)
        }
    }

    @Test func unsignedApplicationCannotDeclareBundledTrust() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("Trust-\(UUID().uuidString).app")
        defer { try? FileManager.default.removeItem(at: app) }
        let executable = app.appendingPathComponent("Contents/MacOS/EdgeDaemon")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        try Data("unsigned".utf8).write(to: executable)
        #expect(throws: BundledWidgetTrust.Invalid.self) {
            try BundledWidgetTrust.validatedResourceRoot(executable: executable, requestedRoot: nil)
        }
    }

    @Test func resourceSymlinkCannotRedirectBundleTrust() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("Trust-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let contents = base.appendingPathComponent("Vardek.app/Contents")
        let outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: contents.appendingPathComponent("Resources"), withDestinationURL: outside)
        #expect(throws: BundledWidgetTrust.Invalid.self) {
            try BundledWidgetTrust.resourceRoot(executable: contents.appendingPathComponent("MacOS/EdgeDaemon"), requestedRoot: nil)
        }
    }
}
