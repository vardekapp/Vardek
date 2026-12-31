import Foundation
import Testing

/// `FileHandle.read(upToCount:)` leaks an 8 KB buffer per call on macOS 27 (issue #4: the shell
/// grew ~0.5-0.9 GB/hour). Its NSData-backed siblings are banned with it; read with POSIX `read`.
@Suite struct DescriptorReadBanTests {
    private static let banned = [".read(upToCount:", "readData(ofLength:", ".availableData",
                                        "readDataToEndOfFile(", ".readToEnd(",
                                        "readabilityHandler", "InBackgroundAndNotify", ".bytes.lines", "andle.bytes", "orReading.bytes", "tandardInput.bytes"]

    @Test func noShippedSourceReadsThroughFileHandle() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()   // VardekIPCTests
        root.deleteLastPathComponent()   // Tests
        root.deleteLastPathComponent()   // repo root
        var scanned = 0
        var offenders: [String] = []
        for folder in ["Sources", "apps/edge-daemon/Sources", "apps/edge-shell/Sources"] {
            let files = try #require(FileManager.default.enumerator(at: root.appendingPathComponent(folder),
                                                                    includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                scanned += 1
                let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
                for (index, line) in lines.enumerated() {
                    // A comment may name the banned call; splitting on " //" keeps a "scheme://" literal whole.
                    let code = line.trimmingCharacters(in: .whitespaces).hasPrefix("//")
                        ? "" : line.components(separatedBy: " //")[0]
                    if Self.banned.contains(where: code.contains) { offenders.append("\(file.lastPathComponent):\(index + 1)") }
                }
            }
        }
        #expect(scanned > 50)   // the walk really found the source tree
        #expect(offenders == [])
    }
}
