import Foundation
import VardekIPC

/// A capability is the connected pipe pair inherited by our child, not a port,
/// PID, public challenge or bearer token. This client never connects to a listener.
public final class NativeDaemonClient: @unchecked Sendable {
    private struct Pending {
        let continuation: CheckedContinuation<IPCResponse, Error>
        let deadline: DispatchWorkItem
    }
    private let input: GuardedHandle
    private let output: GuardedHandle
    private let lock = NSLock()
    private let writer = DispatchQueue(label: "vardek.ipc.write")
    private var pending: [String: Pending] = [:]
    /// Widget requests the daemon may still be working on. An id stays here until the daemon
    /// answers, even if WebKit cancelled the load: the daemon's slot is still taken, so a widget
    /// that starts and cancels loads in a loop must not get the slot back early.
    private var widgetRequests: Set<String> = []
    private var closed = false
    private var consecutiveTimeouts = 0
    private let requestTimeout: TimeInterval
    private let invalidated: @Sendable (NativeDaemonClient) -> Void

    /// A timed-out request fails alone. This many timeouts in a row with no reply
    /// in between means the daemon is hung: the session is invalidated (and the
    /// app relaunches a freshly validated child).
    public static let maxConsecutiveTimeouts = 3

    /// `invalidated` receives this client so owners can ignore a late callback
    /// from a session they have already replaced.
    public init(input: FileHandle, output: FileHandle, requestTimeout: TimeInterval = 15,
                invalidated: @escaping @Sendable (NativeDaemonClient) -> Void = { _ in }) {
        let input = GuardedHandle(input)
        self.input = input
        self.output = GuardedHandle(output)
        self.requestTimeout = requestTimeout
        self.invalidated = invalidated
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                // `use` returns nil once invalidate() has closed the handle. A read already blocked
                // keeps the descriptor open until the daemon writes or exits; DaemonLauncher makes
                // sure it exits (SIGKILL if it ignores SIGTERM).
                while let bytes = try input.use({ try IPCFraming.read(from: $0) }) ?? nil {
                    let reply = try JSONDecoder().decode(IPCResponse.self, from: bytes)
                    lock.lock()
                    // Any reply, even a late one, proves the daemon is alive. A 429 does not: the
                    // read loop answers it while every handler may be hung.
                    if reply.status != 429 { consecutiveTimeouts = 0 }
                    let request = pending.removeValue(forKey: reply.id)
                    widgetRequests.remove(reply.id)
                    lock.unlock()
                    // Late/unknown responses cannot complete a new request.
                    request?.deadline.cancel()
                    request?.continuation.resume(returning: reply)
                }
            } catch { /* No raw peer data or diagnostics in logs. */ }
            invalidate()
        }
    }

    /// Whether a page fetch is made on a widget's behalf: its proxy call or its helper read.
    static func isWidgetTraffic(path: String?) -> Bool {
        guard let path else { return false }
        if path == "/api/proxy" { return true }
        // "/api/widgets/<id>/helper". The id is still percent-encoded here, so it is one part.
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 5 && parts[0] == "" && parts[1] == "api" && parts[2] == "widgets"
            && !parts[3].isEmpty && parts[4] == "helper"
    }

    /// `forWidget`: the request serves widget content or a widget's own traffic, so it may use
    /// only the widget share of the slots (`IPCLimits`).
    public func request(operation: String = "http", clientID: String? = nil,
                        method: String? = nil, path: String? = nil,
                        headers: [String: String]? = nil, body: Data? = nil,
                        forWidget: Bool = false) async throws -> IPCResponse {
        let id = UUID().uuidString
        let request = IPCRequest(id: id, operation: operation, clientID: clientID,
                                 method: method, path: path, headers: headers, body: body)
        let bytes = try JSONEncoder().encode(request)
        guard bytes.count <= 16 * 1024 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let deadline = DispatchWorkItem { [weak self] in self?.expire(id) }
                lock.lock()
                // Checked under the lock: a cancel that raced ahead finds nothing
                // pending, so it must be caught here.
                if Task.isCancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                let abandoned = widgetRequests.filter { pending[$0] == nil }.count
                guard !closed, pending.count + abandoned < IPCLimits.requests,
                      !forWidget || widgetRequests.count < IPCLimits.widgetRequests else {
                    lock.unlock(); continuation.resume(throwing: URLError(.cannotConnectToHost)); return
                }
                pending[id] = Pending(continuation: continuation, deadline: deadline)
                if forWidget { widgetRequests.insert(id) }
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + requestTimeout, execute: deadline)
                writer.async { [self] in
                    lock.lock()
                    let active = !closed && pending[id] != nil
                    if !active { widgetRequests.remove(id) }   // never sent, so no reply will free it
                    lock.unlock()
                    guard active else { return }
                    do { _ = try output.use { try IPCFraming.write(bytes, to: $0) } }
                    catch { invalidate() }
                }
            }
        } onCancel: { [weak self] in
            self?.finish(id, with: CancellationError())
        }
    }

    /// Requests currently waiting for a reply (for tests and diagnostics).
    public var pendingCount: Int { lock.lock(); defer { lock.unlock() }; return pending.count }

    private func finish(_ id: String, with error: Error) {
        lock.lock(); let request = pending.removeValue(forKey: id); lock.unlock()
        request?.deadline.cancel()
        request?.continuation.resume(throwing: error)
    }

    /// Fails only this request. A late reply for it is dropped by id.
    private func expire(_ id: String) {
        lock.lock()
        guard let request = pending.removeValue(forKey: id) else { lock.unlock(); return }
        consecutiveTimeouts += 1
        let hung = consecutiveTimeouts >= Self.maxConsecutiveTimeouts
        lock.unlock()
        // Invalidate first so the caller never observes a hung session as live.
        if hung { invalidate() }
        request.continuation.resume(throwing: URLError(.timedOut))
    }

    public func invalidate() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        let requests = pending.values
        pending.removeAll()
        lock.unlock()
        output.close()   // deferred until an in-flight read or write returns
        input.close()
        for request in requests {
            request.deadline.cancel()
            request.continuation.resume(throwing: URLError(.networkConnectionLost))
        }
        invalidated(self)
    }
}
