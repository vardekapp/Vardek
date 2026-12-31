import Foundation

extension Process {
    /// SIGTERM now, then SIGKILL once `grace` has passed if the process is still running. A child
    /// that ignores SIGTERM would otherwise keep its pipes, and any read blocked on them, alive.
    /// `blocking` waits on the calling thread instead of a timer, for a caller about to exit that
    /// would never see the timer fire.
    public func terminate(killingAfter grace: TimeInterval, blocking: Bool = false) {
        guard isRunning else { return }
        terminate()
        let escalate: @Sendable () -> Void = { [self] in killGroup() }
        if blocking {
            let deadline = DispatchTime.now() + grace
            while isRunning, DispatchTime.now() < deadline { usleep(10_000) }
            escalate()
        } else {
            DispatchQueue.global().asyncAfter(deadline: .now() + grace, execute: escalate)
        }
    }

    /// SIGKILL to the process's whole group, the same reach as `terminate()`: `Process` makes the
    /// child a group leader, so anything it forked dies with it. Only while it is running (an
    /// unreaped pid, so its group id, can't have been reused), and only when it really leads its
    /// own group, so the shell never signals a group it belongs to.
    public func killGroup() {
        guard isRunning else { return }
        let pid = processIdentifier
        kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
    }
}
