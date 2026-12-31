import Foundation

/// The shell quits by closing the session and sending SIGTERM at once. Unhandled, that ends the daemon
/// before it can stop a running helper, which leads its own process group and would run on with no limit.
public enum TerminationSignal {
    /// On SIGTERM awaits `stop`, then calls `exit`. The caller keeps the returned source alive.
    public static func install(stop: @escaping @Sendable () async -> Void,
                               exit: @escaping @Sendable () -> Void) -> DispatchSourceSignal {
        // A handler that does nothing, not SIG_IGN: exec resets a handled signal to the default but keeps
        // an ignored one ignored, so a child could not be stopped. Foundation's Process resets signals
        // itself; a child started with plain posix_spawn would not.
        signal(SIGTERM) { _ in }
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        source.setEventHandler { Task { await stop(); exit() } }
        source.resume()
        return source
    }
}
