import Foundation
import Darwin
import Testing
@testable import EdgeDaemonKit

private final class ExecLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(String, [String])] = []
    var calls: [(String, [String])] { lock.lock(); defer { lock.unlock() }; return _calls }
    func record(_ exe: String, _ args: [String]) {
        lock.lock(); _calls.append((exe, args)); lock.unlock()
    }
}

struct ActionRunnerTests {
    private func spec(_ type: String, _ command: String, id: String = "a1") -> EdgeConfig.ActionSpec {
        EdgeConfig.ActionSpec(id: id, label: "L", type: type, command: command)
    }

    @Test func openBuildsExactArgv() {
        let log = ExecLog()
        let runner = ActionRunner(exec: { log.record($0, $1) })
        #expect(runner.run(spec("open", "/Applications/Safari.app")) == .started)
        #expect(log.calls.count == 1)
        #expect(log.calls[0].0 == "/usr/bin/open")
        #expect(log.calls[0].1 == ["/Applications/Safari.app"])
    }

    @Test func shellPassesCommandAsSingleArgument() {
        let log = ExecLog()
        let runner = ActionRunner(exec: { log.record($0, $1) })
        // Command with quotes/spaces stays one argv element — never re-tokenized.
        let cmd = #"say "hello world" && echo done"#
        #expect(runner.run(spec("shell", cmd)) == .started)
        #expect(log.calls[0].0 == "/bin/zsh")
        #expect(log.calls[0].1 == ["-c", cmd])
    }

    @Test func applescriptUsesOsascript() {
        let log = ExecLog()
        let runner = ActionRunner(exec: { log.record($0, $1) })
        #expect(runner.run(spec("applescript", "display notification \"hi\"")) == .started)
        #expect(log.calls[0].0 == "/usr/bin/osascript")
        #expect(log.calls[0].1 == ["-e", "display notification \"hi\""])
    }

    @Test func debounceBlocksRapidRepeatsPerId() {
        let log = ExecLog()
        nonisolated(unsafe) var clock = Date(timeIntervalSince1970: 1_000)   // single-threaded test; the runner reads it synchronously
        let runner = ActionRunner(now: { clock }, exec: { log.record($0, $1) })
        #expect(runner.run(spec("open", "/x", id: "a")) == .started)
        #expect(runner.run(spec("open", "/x", id: "a")) == .busy) // same id, same instant
        #expect(runner.run(spec("open", "/x", id: "b")) == .started) // different id passes
        clock = clock.addingTimeInterval(0.4)
        #expect(runner.run(spec("open", "/x", id: "a")) == .busy) // still inside window
        clock = clock.addingTimeInterval(0.2)
        #expect(runner.run(spec("open", "/x", id: "a")) == .started) // window elapsed
        #expect(log.calls.count == 3)
    }

    @Test func unknownTypeRunsNothing() {
        let log = ExecLog()
        let runner = ActionRunner(exec: { log.record($0, $1) })
        #expect(runner.run(spec("bogus", "/x")) == .invalid)
        #expect(log.calls.isEmpty)
    }
}

private final class ActionTestState: @unchecked Sendable {
    private let lock = NSLock()
    private var completions: [ActionRunner.Completion] = []
    private var results: [ActionRunResult] = []
    private var children: [Process] = []
    private var exits: [(Int32, Data)] = []
    private var timeouts: [TimeInterval?] = []
    func launched(timeout: TimeInterval?) { lock.lock(); timeouts.append(timeout); lock.unlock() }
    var launchTimeouts: [TimeInterval?] { lock.lock(); defer { lock.unlock() }; return timeouts }
    private var clock = Date(timeIntervalSince1970: 1000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return clock }
    func advance() { lock.lock(); clock.addTimeInterval(1); lock.unlock() }
    func save(_ completion: @escaping ActionRunner.Completion) { lock.lock(); completions.append(completion); lock.unlock() }
    func record(_ result: ActionRunResult) { lock.lock(); results.append(result); lock.unlock() }
    func own(_ child: Process) { lock.lock(); children.append(child); lock.unlock() }
    func exited(_ status: Int32, _ tail: Data) { lock.lock(); exits.append((status, tail)); lock.unlock() }
    var callbacks: [ActionRunner.Completion] { lock.lock(); defer { lock.unlock() }; return completions }
    var outcomes: [ActionRunResult] { lock.lock(); defer { lock.unlock() }; return results }
    var captured: [(Int32, Data)] { lock.lock(); defer { lock.unlock() }; return exits }
    func terminateChildren() {
        lock.lock(); let owned = children; lock.unlock()
        // Each child leads its own process group, so this also reaps anything it backgrounded.
        for process in owned { kill(-process.processIdentifier, SIGKILL) }
    }
}

extension ActionRunnerTests {
    @Test func concurrentCallsHaveEightSlotsAndNoQueue() {
        let state = ActionTestState()
        let runner = ActionRunner(now: { state.now }, launch: { _, _, _, done in state.save(done) })
        DispatchQueue.concurrentPerform(iterations: 64) { index in
            state.record(runner.run(spec("shell", "ignored", id: "id-\(index)")))
        }
        #expect(state.outcomes.filter { $0 == .started }.count == 8)
        #expect(state.outcomes.filter { $0 == .busy }.count == 56)
        #expect(runner.runningCount == 8)
        #expect(state.callbacks.count == 8)
        state.callbacks.forEach { $0(0, Data()) }
        #expect(runner.runningCount == 0)
        #expect(runner.run(spec("shell", "ignored", id: "fresh")) == .started)
        state.callbacks.last?(0, Data())
    }

    @Test func concurrentCallsForSameActionLaunchOnlyOnce() {
        let state = ActionTestState()
        let runner = ActionRunner(now: { state.now }, launch: { _, _, _, done in state.save(done) })
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            state.record(runner.run(spec("shell", "ignored")))
        }
        #expect(state.outcomes.filter { $0 == .started }.count == 1)
        #expect(state.outcomes.filter { $0 == .busy }.count == 63)
        #expect(state.callbacks.count == 1)
        state.callbacks.first?(0, Data())
        #expect(runner.runningCount == 0)
    }

    @Test func sameActionRemainsBusyBeyondDebounceAndOldCompletionCannotFreeNewSlot() {
        let state = ActionTestState()
        let runner = ActionRunner(now: { state.now }, launch: { _, _, _, done in state.save(done) })
        #expect(runner.run(spec("shell", "ignored")) == .started)
        state.advance()
        #expect(runner.run(spec("shell", "ignored")) == .busy)
        let first = state.callbacks[0]
        first(0, Data())
        #expect(runner.run(spec("shell", "ignored")) == .started)
        first(0, Data())
        #expect(runner.runningCount == 1)
        state.callbacks[1](0, Data())
        #expect(runner.runningCount == 0)
    }

    @Test func launchFailureReleasesSlotAndAllowsImmediateRetry() {
        let runner = ActionRunner(launch: { _, args, _, done in
            _ = try ActionRunner.spawn("/nonexistent-vardek-test-executable", args, completion: done)
        })
        for _ in 0..<12 {
            #expect(runner.run(spec("shell", "ignored")) == .launchFailed)
            #expect(runner.runningCount == 0)
        }
        #expect(runner.run(spec("bogus", "ignored")) == .invalid)
    }

    @Test(arguments: [Int32(0), Int32(7)])
    func megabyteStderrDoesNotBlockExitAndRetainsOnlyTail(status: Int32) async throws {
        let state = ActionTestState()
        defer { state.terminateChildren() }
        let runner = ActionRunner(launch: { _, args, _, done in
            let process = try ActionRunner.spawn("/bin/sh", args) { code, tail in
                state.exited(code, tail)
                done(code, tail)
            }
            state.own(process)
        })
        let chunk = String(repeating: "x", count: 1024)
        let command = "i=0; while [ $i -lt 1024 ]; do printf '\(chunk)' >&2; i=$((i+1)); done; printf 'TAIL-MARKER' >&2; exit \(status)"
        #expect(runner.run(spec("shell", command)) == .started)
        for _ in 0..<250 {
            if !state.captured.isEmpty && runner.runningCount == 0 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let exit = try #require(state.captured.first, "Child must exit within five seconds even with a full stderr pipe")
        #expect(exit.0 == status)
        #expect(exit.1.count == ActionRunner.maximumStderrBytes)
        #expect(exit.1.suffix(11) == Data("TAIL-MARKER".utf8))
        #expect(runner.runningCount == 0)
    }

    @Test func closingStderrBeforeExitDoesNotCloseSlotEarly() async throws {
        let state = ActionTestState()
        defer { state.terminateChildren() }
        let runner = ActionRunner(launch: { _, args, _, done in
            state.own(try ActionRunner.spawn("/bin/sh", args, completion: done))
        })
        // 2 s, so that the child is still alive at the check below even when the machine is loaded.
        #expect(runner.run(spec("shell", "exec 2>&-; exec /bin/sleep 2")) == .started)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(runner.runningCount == 1)
        for _ in 0..<250 {
            if runner.runningCount == 0 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(runner.runningCount == 0)
    }

    @Test func hungShellActionIsKilledAfterItsTimeoutAndFreesItsSlot() async throws {
        let state = ActionTestState()
        defer { state.terminateChildren() }
        let runner = ActionRunner(launch: { _, args, _, done in
            state.own(try ActionRunner.spawn("/bin/sh", args, timeout: 0.3, completion: done))
        })
        #expect(runner.run(spec("shell", "exec /bin/sleep 60")) == .started)
        #expect(runner.runningCount == 1)
        for _ in 0..<250 {
            if runner.runningCount == 0 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(runner.runningCount == 0)
    }

    /// Once the group is gone its number may be reused, so nothing may be sent to it any more.
    @Test func aGroupThatIsGoneIsNeverSignalledAgain() async throws {
        final class Sent: @unchecked Sendable {
            private let lock = NSLock(); private var _signals: [Int32] = []
            var signals: [Int32] { lock.lock(); defer { lock.unlock() }; return _signals }
            func add(_ signal: Int32) -> Int { lock.lock(); defer { lock.unlock() }; _signals.append(signal); return _signals.count }
        }
        let gone = Sent(), stubborn = Sent(), queue = DispatchQueue(label: "test.kill")
        killGroup(-4242, after: .now() + 0.5, on: queue) { gone.add($1) < 2 ? 0 : ESRCH }
        killGroup(-4242, after: .now() + 0.5, on: queue) { _ = stubborn.add($1); return 0 }
        for _ in 0..<200 where stubborn.signals.last != SIGKILL { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(stubborn.signals.last == SIGKILL && stubborn.signals.filter { $0 == SIGKILL }.count == 1)
        #expect(gone.signals == [0, 0])
    }

    /// The timeout reaches the action's background jobs too, not only the shell that started them.
    /// The `trap` variant ignores SIGTERM (inherited by the job), so only the SIGKILL 5 s later can stop it.
    /// `Process.terminate()` already signals the group; the old SIGKILL reached only the shell's own pid.
    @Test(arguments: ["", "trap '' TERM; "])
    func aTimedOutShellActionTakesItsBackgroundJobsWithIt(prefix: String) async throws {
        let state = ActionTestState()
        defer { state.terminateChildren() }
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-action-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let runner = ActionRunner(launch: { _, args, _, done in
            let child = try ActionRunner.spawn("/bin/sh", args, timeout: 0.3, completion: done)
            #expect(getpgid(child.processIdentifier) == child.processIdentifier)   // Process makes it a group leader
            state.own(child)
        })
        #expect(runner.run(spec("shell", "\(prefix)/bin/sleep 60 & echo $! > '\(pidFile.path)'; wait")) == .started)
        for _ in 0..<400 {
            if runner.runningCount == 0 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(runner.runningCount == 0)
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let grandchild = try #require(pid_t(text))
        var gone = false
        for _ in 0..<100 {
            if kill(grandchild, 0) == -1 && errno == ESRCH { gone = true; break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        if !gone { kill(grandchild, SIGKILL) }
        #expect(gone)
    }

    @Test func onlyShellActionsGetATimeout() {
        let state = ActionTestState()
        let runner = ActionRunner(now: { state.now }, launch: { _, _, timeout, done in
            state.launched(timeout: timeout)
            state.save(done)
        })
        for (index, type) in ["shell", "open", "applescript"].enumerated() {
            #expect(runner.run(spec(type, "x", id: "a\(index)")) == .started)
        }
        #expect(state.launchTimeouts == [ActionRunner.shellTimeout, nil, nil])
    }
}
