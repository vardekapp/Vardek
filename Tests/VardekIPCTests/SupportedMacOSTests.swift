import Foundation
import Testing
import VardekIPC

@Suite struct SupportedMacOSTests {
    @Test(arguments: [("13.7.8", false), ("14.4", false), ("14.7.6", false), ("14.7.7", true), ("14.8", true), ("15.0", false),
                      ("15.5", false), ("15.5.9", false), ("15.6", true), ("15.7.2", true), ("26.0", true), ("27.2.1", true)])
    func onlyVersionsWithApplesFixes(version: String, supported: Bool) {
        let parts = version.split(separator: ".").compactMap { Int($0) } + [0]
        #expect(SupportedMacOS.includes(.init(majorVersion: parts[0], minorVersion: parts[1], patchVersion: parts[2])) == supported)
    }

    /// macOS itself refuses anything older, before Vardek can say so.
    @Test func theAppBundleNamesTheOldestVersion() throws {
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { repo.deleteLastPathComponent() }
        let script = try String(contentsOf: repo.appendingPathComponent("scripts/make-app.sh"), encoding: .utf8)
        #expect(script.contains("<key>LSMinimumSystemVersion</key><string>14.7.7</string>"))
    }
}
