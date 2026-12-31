import Foundation

/// Hands out a loopback port that no other call in this process returns.
///
/// Fixtures used to bind one fixed port per suite and relied on the previous
/// listener being released before the next test bound the same number. Cancelling
/// the server task does not guarantee the socket is gone, so under CI load that
/// race lost and the run trapped with signal 5. Every bind now gets its own port, which removes
/// the dependency on teardown timing entirely.
///
/// Only for fixtures that actually listen on TCP (`DaemonServer.run()`). A port
/// used purely as a policy value — an origin-gate comparison, a config field —
/// can stay a constant, because nothing binds it.
enum TestPorts {
    // ponytail: process-local counter, no probe for a foreign listener on the
    // chosen number. If 18200+ ever collides with something else on the
    // machine, try a throwaway bind here and skip the port on failure.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var next: UInt16 = 18200

    /// A port for one `DaemonServer.run()`. Never returns the same value twice.
    static func reserve() -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        let port = next
        next += 1
        return port
    }
}
