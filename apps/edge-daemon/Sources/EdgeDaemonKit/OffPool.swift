import Foundation

/// Runs blocking work (DDC bus transactions with `usleep`, directory hashing) on `queue`, off
/// Swift's cooperative pool, which has about one thread per core; a route that blocks one for
/// hundreds of milliseconds starves every other request. Callers pass one serial queue per
/// subsystem, so a burst waits in that queue instead of claiming a thread per request; the
/// session's in-flight limit (`IPCLimits.requests`) bounds how much can wait.
func offPool<T: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        queue.async { continuation.resume(returning: work()) }
    }
}

/// `offPool` for work that throws.
func offPoolThrowing<T: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await offPool(on: queue) { Result { try work() } }.get()
}

/// For work that calls the Keychain, which can wait for the user. Concurrent, unlike the other queues:
/// a revoke must be able to start while a save waits. The session's in-flight limit bounds the threads.
let keychainQueue = DispatchQueue(label: "vardek.keychain", qos: .userInitiated, attributes: .concurrent)
