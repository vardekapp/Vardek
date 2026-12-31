import Foundation
import Darwin

public enum ActionRunResult: Equatable, Sendable {
    /// Accepted/launched, not confirmation that the command completed successfully.
    case started, busy, launchFailed, invalid
}

/// Commands come only from server-side config lookup. No caller-supplied argv,
/// command interpolation, or queue is introduced here. Only `shell` actions have a
/// timeout, a long one, so that eight hung scripts cannot hold every slot until the
/// daemon restarts. `open` returns at once, and an `applescript` may be waiting
/// on a dialog the user is still answering, so neither is ever killed.
public final class ActionRunner: @unchecked Sendable {
    public static let debounceInterval: TimeInterval = 0.5
    public static let shellTimeout: TimeInterval = 600
    public static let maximumConcurrentActions = 8
    public static let maximumStderrBytes = 64 * 1024
    typealias Completion = @Sendable (Int32, Data) -> Void
    typealias Launch = @Sendable (String, [String], TimeInterval?, @escaping Completion) throws -> Void

    private let now: @Sendable () -> Date
    private let launch: Launch
    private let lock = NSLock()
    private var lastRun: [String: (Date, UUID)] = [:]
    private var running: [String: UUID] = [:]

    public convenience init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(now: now, launch: { executable, arguments, timeout, completion in
            _ = try Self.spawn(executable, arguments, timeout: timeout, completion: completion)
        })
    }

    // Synchronous inert executor retained for existing authorization/argv tests.
    public convenience init(now: @escaping @Sendable () -> Date = { Date() },
                            exec: @escaping @Sendable (String, [String]) -> Void) {
        self.init(now: now, launch: { executable, arguments, _, completion in
            exec(executable, arguments)
            completion(0, Data())
        })
    }

    init(now: @escaping @Sendable () -> Date = { Date() }, launch: @escaping Launch) {
        self.now = now
        self.launch = launch
    }

    var runningCount: Int { lock.lock(); defer { lock.unlock() }; return running.count }

    @discardableResult
    public func run(_ action: EdgeConfig.ActionSpec) -> ActionRunResult {
        let executable: String
        let arguments: [String]
        var timeout: TimeInterval?
        switch action.type {
        case "open": executable = "/usr/bin/open"; arguments = [action.command]
        case "shell": executable = "/bin/zsh"; arguments = ["-c", action.command]; timeout = Self.shellTimeout
        case "applescript": executable = "/usr/bin/osascript"; arguments = ["-e", action.command]
        default: return .invalid
        }
        let timestamp = now()
        let token = UUID()
        lock.lock()
        // Expired debounce entries need not accumulate as configuration IDs change.
        lastRun = lastRun.filter { timestamp.timeIntervalSince($0.value.0) < Self.debounceInterval }
        guard running[action.id] == nil, running.count < Self.maximumConcurrentActions,
              lastRun[action.id] == nil else { lock.unlock(); return .busy }
        running[action.id] = token
        lastRun[action.id] = (timestamp, token)
        lock.unlock()
        do {
            try launch(executable, arguments, timeout) { [self] status, _ in
                finish(action.id, token: token, launchFailed: false)
                if status != 0 {
                    // Never log the command, identifier, or captured stderr: any can contain secrets.
                    FileHandle.standardError.write(Data("Vardek action exited with status \(status)\n".utf8))
                }
            }
            return .started
        } catch {
            finish(action.id, token: token, launchFailed: true)
            return .launchFailed
        }
    }

    private func finish(_ id: String, token: UUID, launchFailed: Bool) {
        lock.lock(); defer { lock.unlock() }
        if running[id] == token { running.removeValue(forKey: id) }
        if launchFailed, lastRun[id]?.1 == token { lastRun.removeValue(forKey: id) }
    }

    /// Returns the owned process so integration tests can terminate it on failure.
    static func spawn(_ executable: String, _ arguments: [String], timeout: TimeInterval? = nil,
                      completion: @escaping Completion) throws -> Process {
        let child = ActionProcess(completion: completion)
        try child.start(executable, arguments, timeout: timeout)
        return child.process
    }

    /// Runs a widget helper (ADR 0006) with macOS's own JavaScript, the program on standard input,
    /// and hands its standard output to `completion`. More than `outputLimit` bytes stops it, and
    /// `completion` then gets more than that many bytes. The returned closure stops it early.
    static func spawnHelper(_ program: Data, timeout: TimeInterval, outputLimit: Int,
                            completion: @escaping Completion) throws -> @Sendable () -> Void {
        let input = try unlinkedFile(holding: program)
        defer { try? input.close() }
        let child = ActionProcess(outputLimit: outputLimit, completion: completion)
        try child.start("/usr/bin/osascript", ["-l", "JavaScript", "-"], timeout: timeout, input: input)
        return { child.stop() }
    }

    /// A file with no name, open for reading. Unlike a pipe it takes a program of any size at once,
    /// and a child that exits without reading it cannot raise SIGPIPE here.
    private static func unlinkedFile(holding data: Data) throws -> FileHandle {
        var template = Array((NSTemporaryDirectory() + "vardek-helper-XXXXXX").utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        unlink(template)
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.seek(toOffset: 0)
        return file
    }
}

/// SIGKILL to what is left of a process group (`group` is negative) at `deadline`. A group id is not
/// reused while any member lives, so this looks often and stops as soon as the group is gone: after
/// that the number could belong to someone else. `send` is `kill`, except in tests.
func killGroup(_ group: pid_t, after deadline: DispatchTime, on queue: DispatchQueue,
               send: @escaping @Sendable (pid_t, Int32) -> Int32 = { kill($0, $1) == 0 ? 0 : errno }) {
    queue.asyncAfter(deadline: .now() + 0.1) {
        if send(group, 0) == ESRCH { return }
        if DispatchTime.now() < deadline { killGroup(group, after: deadline, on: queue, send: send) } else { _ = send(group, SIGKILL) }
    }
}

/// All reader state is confined to one serial queue. O_NONBLOCK prevents either
/// readiness callbacks or termination cleanup from waiting on a descendant that
/// inherited the pipe: an action's standard error, or a helper's standard output.
/// The direct process owns the concurrency slot until exit.
private final class ActionProcess: @unchecked Sendable {
    let process = Process()
    private let pipe = Pipe()
    private let queue = DispatchQueue(label: "vardek.action.output")
    private var reader: DispatchSourceRead?
    private var tail = Data()
    private var finishedReading = false
    private let completion: ActionRunner.Completion

    /// Nil keeps the tail of standard error. A limit captures standard output instead.
    private let outputLimit: Int?

    init(outputLimit: Int? = nil, completion: @escaping ActionRunner.Completion) {
        self.outputLimit = outputLimit
        self.completion = completion
    }

    func start(_ executable: String, _ arguments: [String], timeout: TimeInterval?,
               input: FileHandle = .nullDevice) throws {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = outputLimit == nil ? FileHandle.nullDevice : pipe
        process.standardError = outputLimit == nil ? pipe : FileHandle.nullDevice
        let fd = pipe.fileHandleForReading.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw POSIXError(.EIO)
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        reader = source
        source.setEventHandler { [self] in drain() }
        source.setCancelHandler { [pipe] in try? pipe.fileHandleForReading.close() }
        process.terminationHandler = { [self] process in
            queue.async { [self] in
                drain()
                reader?.cancel()
                reader = nil
                process.terminationHandler = nil
                completion(process.terminationStatus, tail)
                tail.removeAll()
            }
        }
        source.resume()
        do {
            try process.run()
            try? pipe.fileHandleForWriting.close()
            if let timeout { enforce(timeout) }
        } catch {
            process.terminationHandler = nil
            try? pipe.fileHandleForWriting.close()
            queue.async { [self] in reader?.cancel(); reader = nil }
            throw error
        }
    }

    /// At the deadline, SIGTERM to the action's whole process group, then SIGKILL to it 5 s later.
    /// `Process` makes the child a group leader (pgid == pid) and its descendants inherit the
    /// group, so a script's background jobs stop with it instead of outliving its slot.
    // ponytail: a descendant that calls setsid() or setpgid() leaves the group and survives the
    // timeout. Upgrade: run actions under a launchd job, or walk descendants with
    // proc_listchildpids, if a script that daemonizes itself ever needs containing.
    private func enforce(_ timeout: TimeInterval) {
        queue.asyncAfter(deadline: .now() + timeout) { [self] in stop() }
    }

    func stop() {
        // Signals on the caller's thread on purpose: at quit the process exits right after this.
        guard process.isRunning else { return }
        let group = -process.processIdentifier
        kill(group, SIGTERM)
        killGroup(group, after: .now() + 5, on: queue)
    }

    private func drain() {
        guard !finishedReading else { return }
        var buffer = [UInt8](repeating: 0, count: 8192)
        // Bound each callback so a continuously writing child cannot starve exit cleanup.
        for _ in 0..<32 {
            let count = Darwin.read(pipe.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                if count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK) {
                    finishedReading = true
                    reader?.cancel()
                }
                return
            }
            tail.append(contentsOf: buffer.prefix(count))
            if let outputLimit {
                guard tail.count > outputLimit else { continue }
                finishedReading = true
                reader?.cancel()
                stop()
                return
            }
            if tail.count > ActionRunner.maximumStderrBytes {
                tail.removeFirst(tail.count - ActionRunner.maximumStderrBytes)
            }
        }
    }
}
