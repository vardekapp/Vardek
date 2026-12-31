import Foundation
import Testing
@testable import EdgeShellKit

@Suite struct ProcessTerminationTests {
    /// Starts `/bin/sh -c script` and returns once the script has written its first line to stdout,
    /// so a test signals only after the script's `trap` is in place. EOF (the child died first)
    /// returns an empty string and the test fails on its own expectations.
    private func start(_ script: String) throws -> (child: Process, firstLine: String) {
        let child = Process()
        let out = Pipe()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", script]
        child.standardOutput = out
        try child.run()
        try? out.fileHandleForWriting.close()
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = Darwin.read(out.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
        let line = String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self)
        return (child, line.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// An ignored signal stays ignored across exec, so `sleep` itself ignores SIGTERM.
    private func stubbornChild() throws -> Process {
        let (child, firstLine) = try start("trap '' TERM; echo ready; exec /bin/sleep 30")
        #expect(firstLine == "ready")   // the trap is in place before anything signals it
        return child
    }

    private func waitForExit(_ child: Process) async throws {
        for _ in 0..<100 {   // the termination handler reaps a moment after the signal lands
            if !child.isRunning { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func aChildThatIgnoresSIGTERMIsKilledAfterTheGrace() async throws {
        let child = try stubbornChild()
        defer { if child.isRunning { kill(-child.processIdentifier, SIGKILL) } }
        child.terminate(killingAfter: 0.2)
        try await waitForExit(child)
        try #require(!child.isRunning)   // terminationStatus raises on a running process
        #expect(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL)
    }

    /// Quitting: the caller exits next and would never see a timer fire.
    @Test func blockingModeHasKilledTheChildByTheTimeItReturns() async throws {
        let child = try stubbornChild()
        defer { if child.isRunning { kill(-child.processIdentifier, SIGKILL) } }
        child.terminate(killingAfter: 0.2, blocking: true)
        try await waitForExit(child)
        try #require(!child.isRunning)
        #expect(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL)
    }

    /// The escalation reaches what the child forked, the same reach `terminate()` already had.
    @Test func escalationKillsAStubbornGrandchildToo() async throws {
        // Ignored signals are inherited, so both the background sleep and the exec'd one ignore SIGTERM.
        let (child, firstLine) = try start("trap '' TERM; /bin/sleep 30 & echo $!; exec /bin/sleep 30")
        defer { if child.isRunning { kill(-child.processIdentifier, SIGKILL) } }
        let grandchild = try #require(pid_t(firstLine).flatMap { $0 > 1 ? $0 : nil })   // never kill(0) or kill(-1)
        defer { kill(grandchild, SIGKILL) }
        child.terminate(killingAfter: 0.2)
        var gone = false
        for _ in 0..<150 {
            if kill(grandchild, 0) == -1 && errno == ESRCH { gone = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(gone)
        try await waitForExit(child)
        #expect(!child.isRunning)
    }

    @Test func aChildThatHonoursSIGTERMIsNotKilled() async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        child.terminate(killingAfter: 0.2, blocking: true)
        child.waitUntilExit()
        #expect(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGTERM)
    }
}
