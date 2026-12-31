import Foundation
import Testing
@testable import EdgeDaemonKit

struct SystemInfoTests {
    @Test func edgeDetectionIsExact2560x720() {
        #expect(DisplayInfo(id: 1, width: 2560, height: 720, isEdge: false).matchingEdge().isEdge)
        #expect(!DisplayInfo(id: 1, width: 2560, height: 1080, isEdge: false).matchingEdge().isEdge)
        #expect(!DisplayInfo(id: 1, width: 720, height: 2560, isEdge: false).matchingEdge().isEdge)
    }

    @Test func jsonShape() throws {
        let data = try SystemInfo.json(
            displays: [DisplayInfo(id: 7, width: 2560, height: 720, isEdge: true)],
            touchDriver: TouchDriverStatus(installed: true, running: false))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let displays = try #require(object["displays"] as? [[String: Any]])
        #expect(displays[0]["id"] as? Int == 7)
        #expect(displays[0]["isEdge"] as? Bool == true)
        let touch = try #require(object["touchDriver"] as? [String: Any])
        #expect(touch["installed"] as? Bool == true)
        #expect(touch["running"] as? Bool == false)
    }

    @Test func activeDisplaysReturnsShape() {
        // Headless CI may return zero displays; assert no crash + consistent isEdge rule.
        let displays = SystemInfo.activeDisplays()
        for d in displays {
            #expect(d.isEdge == (d.width == 2560 && d.height == 720))
        }
    }

    // MARK: process check without a helper binary

    private var ownExecutableName: String {
        var path = [CChar](repeating: 0, count: 4096)
        precondition(proc_pidpath(getpid(), &path, UInt32(path.count)) > 0)
        return URL(fileURLWithPath: String(validatingCChars: path)!).lastPathComponent
    }

    @Test func findsARunningProcessByExecutableName() {
        #expect(SystemInfo.isProcessRunning(matching: ownExecutableName))
    }

    @Test func processMatchIgnoresCase() {
        #expect(SystemInfo.isProcessRunning(matching: ownExecutableName.uppercased()))
        #expect(SystemInfo.isProcessRunning(matching: ownExecutableName.lowercased()))
    }

    @Test func noProcessMatchesAnUnknownName() {
        #expect(!SystemInfo.isProcessRunning(matching: "no-such-process-\(UUID().uuidString)"))
    }

    @Test func anEmptyPatternMatchesNothing() {
        // pgrep would match every process; "is the driver running?" must never answer yes to a blank name.
        #expect(!SystemInfo.isProcessRunning(matching: ""))
    }

    @Test func touchDriverDetection() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-la-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let none = SystemInfo.touchDriverStatus(launchAgentsDir: dir, processGrep: { _ in false })
        #expect(none == TouchDriverStatus(installed: false, running: false))

        try Data().write(to: dir.appendingPathComponent("com.ajvwhite.macxeneonedgetouchdriver.plist"))
        let installed = SystemInfo.touchDriverStatus(launchAgentsDir: dir, processGrep: { _ in false })
        #expect(installed.installed)
        #expect(!installed.running)

        let running = SystemInfo.touchDriverStatus(launchAgentsDir: dir, processGrep: { pattern in
            pattern.lowercased().contains("xeneon")
        })
        #expect(running.running)
    }
}
