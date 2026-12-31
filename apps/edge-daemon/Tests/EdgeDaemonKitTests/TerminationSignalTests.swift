import Foundation
import Testing
@testable import EdgeDaemonKit

/// SIGTERM's disposition belongs to the whole process, so these run one at a time.
@Suite(.serialized) struct TerminationSignalTests {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [String] = []
        var events: [String] { lock.lock(); defer { lock.unlock() }; return _events }
        func add(_ event: String) { lock.lock(); _events.append(event); lock.unlock() }
    }

    private func restore(_ source: DispatchSourceSignal) {
        source.cancel()
        signal(SIGTERM, SIG_DFL)
    }

    @Test func sigtermStopsThenExits() async throws {
        let log = Log()
        let source = TerminationSignal.install(stop: { log.add("stop") }, exit: { log.add("exit") })
        defer { restore(source) }
        try await Task.sleep(nanoseconds: 200_000_000)   // the source registers asynchronously
        kill(getpid(), SIGTERM)
        for _ in 0..<200 where log.events.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 100_000_000)   // room for a second call
        #expect(log.events == ["stop", "exit"])
    }

    /// The real /usr/bin/osascript: started under the handler, it must still die on SIGTERM.
    @Test func aHelperStartedUnderTheHandlerStillStopsOnSIGTERM() async throws {
        let source = TerminationSignal.install(stop: {}, exit: {})
        defer { restore(source) }
        let log = Log()
        let stop = try ActionRunner.spawnHelper(Data("delay(60)".utf8), timeout: 60, outputLimit: 1000) { status, _ in
            log.add("\(status)")
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        let stopped = Date()
        stop()
        for _ in 0..<1000 where log.events.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(log.events.count == 1)
        #expect(Date().timeIntervalSince(stopped) < 4)   // under 5 s: not the SIGKILL
    }
}
