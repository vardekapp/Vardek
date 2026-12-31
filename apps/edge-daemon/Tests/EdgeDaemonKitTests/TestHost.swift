import Foundation

/// Facts about the machine running the tests, for suites that need more than a
/// CPU and a filesystem.
enum TestHost {
    /// False on a host that cannot run WebKit.
    ///
    /// `WKWebView` and `NSApplication.shared` need a usable window server. A
    /// GitHub macOS runner has no logged-in GUI session, and WebKit there kills
    /// the whole test process with signal 5 — not an assertion failure, a trap
    /// that takes every in-flight test with it.
    ///
    /// This is a declared opt-out, not capability detection: the obvious probes
    /// lie. `CGSessionCopyCurrentDictionary()` returns a dictionary on the
    /// runner even though WebKit cannot work there, so a run gated on it still
    /// crashed. An explicit environment flag is honest about being a policy
    /// choice and cannot silently start skipping on a developer's Mac.
    ///
    /// `CI` is set by GitHub Actions. Set `VARDEK_SKIP_GUI_TESTS=1` to skip
    /// these suites anywhere else, for example over SSH.
    static var canRunWebKit: Bool {
        let environment = ProcessInfo.processInfo.environment
        if environment["VARDEK_SKIP_GUI_TESTS"] != nil { return false }
        return environment["CI"] == nil
    }
}
