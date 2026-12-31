import Foundation

/// The environment the shell hands to the EdgeDaemon child.
///
/// A launch from Finder starts with a small launchd environment; a launch from a terminal
/// carries the user's whole shell, which can hold API tokens and `DYLD_*`/`LD_*` loader
/// variables. The daemon runs Macro Pad actions as its own children, so anything it inherits
/// they inherit too. Only the variables a Finder launch would have are passed on.
/// ponytail: allowlist is fixed; add a name here if a macro action needs another variable.
public enum ChildEnvironment {
    private static let allowed: Set<String> = [
        "PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG",
        "__CF_USER_TEXT_ENCODING", "SSH_AUTH_SOCK",
    ]

    public static func sanitized(_ environment: [String: String]) -> [String: String] {
        environment.filter { allowed.contains($0.key) || $0.key.hasPrefix("LC_") }
    }
}
