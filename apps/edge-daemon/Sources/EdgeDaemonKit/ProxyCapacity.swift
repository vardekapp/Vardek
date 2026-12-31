import Foundation

/// No waiters: request slots also bound outstanding blocking DNS workers.
final class ProxyCapacity: @unchecked Sendable {
    private let lock = NSLock()
    private var active: [String: Int] = [:]
    private var total = 0

    func acquire(widgetID: String, installationID: String) -> Lease? {
        let key = widgetID + ":" + installationID
        lock.lock(); defer { lock.unlock() }
        guard total < 16, active[key, default: 0] < 4 else { return nil }
        total += 1
        active[key, default: 0] += 1
        return Lease(owner: self, key: key)
    }

    private func release(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        total -= 1
        if active[key] == 1 { active.removeValue(forKey: key) }
        else { active[key, default: 0] -= 1 }
    }

    final class Lease: @unchecked Sendable {
        private let owner: ProxyCapacity
        private let key: String
        fileprivate init(owner: ProxyCapacity, key: String) { self.owner = owner; self.key = key }
        deinit { owner.release(key) }
    }
}

/// Cancellation may arrive before continuation installation or after DNS completes.
/// The first result wins, and late blocking-resolver completion is discarded.
final class ProxyDNSResult: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[String], Error>?
    private var completed: Result<[String], Error>?

    func install(_ continuation: CheckedContinuation<[String], Error>) -> Bool {
        lock.lock()
        if let completed {
            lock.unlock()
            continuation.resume(with: completed)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func finish(_ result: Result<[String], Error>) {
        lock.lock()
        guard completed == nil else { lock.unlock(); return }
        completed = result
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}
