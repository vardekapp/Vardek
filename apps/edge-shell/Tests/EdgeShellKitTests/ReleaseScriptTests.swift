import Foundation
import Testing
import VardekIPC

/// GitHub's macOS runners have System Integrity Protection off, and then the kernel checks no launch
/// constraint. There is nothing to test on such a Mac. `make-release.sh` checks it for every release.
private let kernelChecksLaunches: Bool = {
    var enforced: Int32 = 0, size = MemoryLayout<Int32>.size
    return sysctlbyname("security.mac.amfi.launch_constraints_enforced", &enforced, &size, nil, 0) == 0 && enforced == 1
}()

/// make-release.sh verifies the signed bundle against the same designated
/// requirements the app enforces at launch; the two copies must not drift.
struct ReleaseScriptTests {
    private func scripts() -> URL {
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repo.deleteLastPathComponent() }
        return repo.appendingPathComponent("scripts")
    }

    @Test func releaseScriptRequirementsMatchCodeIdentity() throws {
        let script = try String(contentsOf: scripts().appendingPathComponent("make-release.sh"), encoding: .utf8)
        #expect(script.contains("REQ_APP='\(VardekCodeIdentity.app)'"))
        #expect(script.contains("REQ_DAEMON='\(VardekCodeIdentity.daemon)'"))
        let app = try String(contentsOf: scripts().appendingPathComponent("make-app.sh"), encoding: .utf8)
        #expect(app.contains("<key>VardekShellGeneration</key><string>2</string>"))
        #expect(app.contains("<key>CFBundleIdentifier</key><string>com.vardek.app</string>"))
        let launcher = try String(contentsOf: scripts().deletingLastPathComponent()
            .appendingPathComponent("apps/edge-shell/Sources/EdgeShell/DaemonLauncher.swift"), encoding: .utf8)
        #expect(launcher.contains("Bundle.main.bundleIdentifier == \"com.vardek.app\""))
        #expect(VardekCodeIdentity.shellGeneration == "info[VardekShellGeneration] = \"2\"")
    }

    /// A wrong value here ships a daemon that Vardek itself cannot launch, and an extra or
    /// missing key changes who may launch it, so the whole dictionary is compared.
    @Test func daemonParentConstraintNamesExactlyTheApp() throws {
        let data = try Data(contentsOf: scripts().appendingPathComponent("vardek-daemon-parent.plist"))
        let constraint = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String]
        #expect(constraint == ["signing-identifier": "com.vardek.app", "team-identifier": VardekCodeIdentity.teamID])
        #expect(VardekCodeIdentity.app.contains("identifier \"com.vardek.app\""))
    }

    @Test func releaseSignsTheDaemonWithTheParentConstraint() throws {
        let script = try String(contentsOf: scripts().appendingPathComponent("make-release.sh"), encoding: .utf8)
        #expect(script.contains("--enforce-constraint-validity --launch-constraint-parent \"$DAEMON_PARENT\""))
        #expect(script.contains("/vardek-daemon-parent.plist\""))
    }

    /// The reader hands out API keys to whoever may start it, and is the only program allowed to
    /// keep the daemon's old identity.
    @Test func keyReaderKeepsTheOldIdentityAndOnlyTheDaemonMayStartIt() throws {
        let data = try Data(contentsOf: scripts().appendingPathComponent("vardek-key-reader-parent.plist"))
        let constraint = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String]
        #expect(constraint == ["signing-identifier": VardekCodeIdentity.daemonIdentifier,
                               "team-identifier": VardekCodeIdentity.teamID])
        let script = try String(contentsOf: scripts().appendingPathComponent("make-release.sh"), encoding: .utf8)
        #expect(script.contains("REQ_KEY_READER='\(VardekCodeIdentity.legacyKeyReader)'"))
        #expect(script.contains("--identifier \(VardekCodeIdentity.daemonIdentifier) "))
        let commands = script.components(separatedBy: "\ncodesign ").filter { $0.contains("--identifier EdgeDaemon ") }
        #expect(commands.count == 1)
        #expect(commands.first?.contains("--enforce-constraint-validity --launch-constraint-parent \"$KEY_READER_PARENT\"") == true)
        #expect(commands.first?.contains("MacOS/LegacyKeyReader\"") == true)
    }

    /// Any other program is killed by the kernel before it runs (ADR 0004).
    @Test(.enabled(if: kernelChecksLaunches)) func launchRequirementKillsAnythingButTheDaemon() throws {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/echo")
        process.arguments = ["ran"]
        process.standardOutput = output
        try process.requireAtLaunch(identifier: VardekCodeIdentity.daemonIdentifier)
        try process.run()
        try output.fileHandleForWriting.close()
        #expect(output.fileHandleForReading.availableData.isEmpty)
        process.waitUntilExit()
        #expect(process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL)
    }
}
