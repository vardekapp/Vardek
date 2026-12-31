import Foundation

/// Bounded automatic recovery: each attempt within `window` takes the next delay;
/// once they are used up, recovery stops and the user decides (Restart button).
/// Every attempt still goes through the full launcher trust checks.
public struct RestartPolicy: Sendable {
    public let delays: [TimeInterval]
    public let window: TimeInterval
    private var attempts: [Date] = []

    public init(delays: [TimeInterval] = [1, 2, 4, 8, 16], window: TimeInterval = 300) {
        self.delays = delays
        self.window = window
    }

    /// Delay before the next attempt, or nil when the budget for `window` is spent.
    public mutating func nextDelay(now: Date = Date()) -> TimeInterval? {
        attempts.removeAll { now.timeIntervalSince($0) >= window }
        guard attempts.count < delays.count else { return nil }
        let delay = delays[attempts.count]
        attempts.append(now)
        return delay
    }

    public mutating func reset() { attempts.removeAll() }
}
