import Foundation
import CoreGraphics
import Darwin

public struct DisplayInfo: Codable, Equatable {
    public var id: UInt32
    public var width: Int
    public var height: Int
    public var isEdge: Bool

    /// Returns a copy with isEdge recomputed from the 2560×720 rule.
    func matchingEdge() -> DisplayInfo {
        DisplayInfo(id: id, width: width, height: height, isEdge: width == 2560 && height == 720)
    }
}

public struct TouchDriverStatus: Codable, Equatable {
    public var installed: Bool
    public var running: Bool
    public init(installed: Bool, running: Bool) {
        self.installed = installed; self.running = running
    }
}

public enum SystemInfo {
    /// CoreGraphics enumeration — works headless (no AppKit).
    public static func activeDisplays() -> [DisplayInfo] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).map { id in
            DisplayInfo(id: id, width: CGDisplayPixelsWide(id), height: CGDisplayPixelsHigh(id),
                        isEdge: false).matchingEdge()
        }
    }

    /// installed = any LaunchAgent plist whose name mentions the Xeneon driver;
    /// running = process-grep for the driver name.
    public static func touchDriverStatus(
        launchAgentsDir: URL, processGrep: (String) -> Bool
    ) -> TouchDriverStatus {
        let plists = (try? FileManager.default.contentsOfDirectory(atPath: launchAgentsDir.path)) ?? []
        let installed = plists.contains { $0.lowercased().contains("xeneon") }
        return TouchDriverStatus(installed: installed, running: processGrep("XeneonEdgeTouchDriver"))
    }

    /// True when the executable path of any process this user can inspect contains `pattern`
    /// (case-insensitive). In-process, no helper binary: this runs on a request, and the daemon
    /// never blocks on a child process. Matching the executable, not the whole command line, means
    /// a `tail` of the driver's log is not mistaken for the driver. An empty pattern matches nothing.
    public static func isProcessRunning(matching pattern: String) -> Bool {
        guard !pattern.isEmpty else { return false }
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return false }
        // Headroom: processes can start between the sizing call and the listing call.
        var pids = [pid_t](repeating: 0, count: capacity + 32)
        let listed = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))   // PROC_PIDPATHINFO_MAXSIZE
        for pid in pids.prefix(max(listed, 0)) where pid > 0 {
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }   // other users' processes: skipped
            if String(validatingCChars: path)?.range(of: pattern, options: .caseInsensitive) != nil { return true }
        }
        return false
    }

    public static func json(displays: [DisplayInfo], touchDriver: TouchDriverStatus) throws -> Data {
        struct Envelope: Encodable {
            let displays: [DisplayInfo]
            let touchDriver: TouchDriverStatus
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Envelope(displays: displays, touchDriver: touchDriver))
    }
}
