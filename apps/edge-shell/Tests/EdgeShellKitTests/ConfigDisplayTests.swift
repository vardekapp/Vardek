import Foundation
import Darwin
import Testing
import VardekIPC
@testable import EdgeShellKit

/// The shell reads config.json before the daemon is up, from a path it does not control. The
/// FIFO and the oversized file both carry a valid `display` field, so a read that is not bounded
/// would return a preference; the bounded one must return nil, and promptly.
@Suite struct ConfigDisplayTests {
    private final class Box<T>: @unchecked Sendable { var value: T? }

    /// Runs `body` on another thread; nil if it has not finished within 5 s (a blocked read).
    private func finishesPromptly<T: Sendable>(_ body: @escaping @Sendable () -> T) -> T? {
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { box.value = body(); done.signal() }
        return done.wait(timeout: .now() + 5) == .success ? box.value : nil
    }

    private func scratch() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-display-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private let json = Data(#"{"display":"edge"}"#.utf8)

    @Test func readsTheDisplayFromARegularFile() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("config.json")
        try json.write(to: file)
        #expect(ConfigDisplay.preference(configURL: file) == .edgeOnly)
    }

    @Test func aFIFOAtTheConfigPathReturnsNilPromptly() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fifo = directory.appendingPathComponent("config.json")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        let payload = json
        Thread.detachNewThread {   // offers valid content to anyone who opens the FIFO for reading
            for _ in 0..<300 {
                let fd = open(fifo.path, O_WRONLY | O_NONBLOCK)
                if fd >= 0 {
                    _ = fcntl(fd, F_SETNOSIGPIPE, 1)   // the reader may already be gone; that must not kill the test process
                    _ = payload.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                    close(fd)
                    return
                }
                usleep(10_000)
            }
        }
        let refused = finishesPromptly { ConfigDisplay.preference(configURL: fifo) == nil }
        #expect(refused != nil, "blocked on the FIFO")
        #expect(refused == true)
    }

    @Test func anOversizedConfigReturnsNil() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("config.json")
        try (json + Data(repeating: 0x20, count: BoundedFile.configLimit + 1)).write(to: file)   // valid JSON, too big
        let refused = finishesPromptly { ConfigDisplay.preference(configURL: file) == nil }
        #expect(refused != nil, "blocked on the file")
        #expect(refused == true)
    }
}
