import Foundation

/// A descriptor that is never closed while a thread is inside `use`. Closing a
/// `FileHandle` under a blocked read or an in-flight write lets the kernel hand
/// the same descriptor number to something else (a file, a socket) before the
/// old call returns, so the bytes go to, or come from, the wrong place.
public final class GuardedHandle: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var users = 0
    private var closing = false
    private var closed = false

    public init(_ handle: FileHandle) { self.handle = handle }

    /// Runs `body` with the handle, or returns nil when `close()` has been called.
    public func use<T>(_ body: (FileHandle) throws -> T) rethrows -> T? {
        lock.lock()
        if closing { lock.unlock(); return nil }
        users += 1
        lock.unlock()
        defer { leave() }
        return try body(handle)
    }

    /// Closes now when idle, otherwise when the last user leaves. New users are refused at once.
    public func close() {
        lock.lock()
        closing = true
        let now = users == 0 && !closed
        if now { closed = true }
        lock.unlock()
        if now { try? handle.close() }
    }

    private func leave() {
        lock.lock()
        users -= 1
        let now = closing && users == 0 && !closed
        if now { closed = true }
        lock.unlock()
        if now { try? handle.close() }
    }
}
