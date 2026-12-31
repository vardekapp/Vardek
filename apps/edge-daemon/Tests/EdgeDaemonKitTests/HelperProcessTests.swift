import Foundation
import Testing
@testable import EdgeDaemonKit

/// The real thing: /usr/bin/osascript.
@Suite struct HelperProcessTests {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (Int32, Data)?
        func set(_ status: Int32, _ data: Data) { lock.lock(); value = (status, data); lock.unlock() }
        var result: (Int32, Data)? { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func run(_ program: String, timeout: TimeInterval = 20, limit: Int = 1000,
                     stopAfter: TimeInterval? = nil) async throws -> (Int32, String) {
        let box = Box()
        let stop = try ActionRunner.spawnHelper(Data(program.utf8), timeout: timeout, outputLimit: limit) { box.set($0, $1) }
        if let stopAfter { try await Task.sleep(nanoseconds: UInt64(stopAfter * 1e9)); stop() }
        for _ in 0..<1500 where box.result == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        let (status, data) = try #require(box.result, "the helper must end")
        return (status, String(decoding: data, as: UTF8.self))
    }

    @Test func returnsWhatRunReturns() async throws {
        let (status, output) = try await run(#"function run() { return JSON.stringify({ n: 1, s: "é" }); }"#)
        #expect(status == 0)
        #expect(output == "{\"n\":1,\"s\":\"é\"}\n")
    }

    @Test func aProgramLargerThanAPipeBufferRuns() async throws {
        let (status, output) = try await run("// " + String(repeating: "x", count: 300_000) + "\nfunction run() { return 7; }")
        #expect(status == 0)
        #expect(output == "7\n")
    }

    @Test func aBrokenProgramFailsWithoutHarm() async throws {
        #expect(try await run("this is not JavaScript" + String(repeating: " ", count: 300_000)).0 != 0)
    }

    @Test func tooMuchOutputEndsTheRun() async throws {
        let (_, output) = try await run(#"function run() { return "x".repeat(5000000); }"#)
        #expect(output.utf8.count > 1000)
        #expect(output.utf8.count < 100_000)
    }

    @Test(arguments: [true, false])
    func aHungHelperIsStopped(byTimeout: Bool) async throws {
        let started = Date()
        let (status, _) = try await run("delay(60)", timeout: byTimeout ? 0.5 : 60, stopAfter: byTimeout ? nil : 0.5)
        #expect(status != 0)
        #expect(Date().timeIntervalSince(started) < 15)
    }

    /// The daemon's private session runs over inherited pipes: a helper must not get them.
    @Test func inheritsNoDescriptorsBeyondTheStandardThree() async throws {
        let secret = Pipe()
        // Not close-on-exec, and a number osascript does not reach with files of its own.
        let fd = fcntl(secret.fileHandleForReading.fileDescriptor, F_DUPFD, 200)
        #expect(fd >= 200)
        defer { close(fd) }
        let (status, output) = try await run("""
            ObjC.import("unistd");
            function run() { return $.dup(\(fd)) === -1 ? "closed" : "open"; }
            """)
        #expect(status == 0)
        #expect(output == "closed\n")
        withExtendedLifetime(secret) {}
    }
}
