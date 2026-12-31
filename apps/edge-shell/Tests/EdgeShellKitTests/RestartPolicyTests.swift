import Foundation
import Testing
@testable import EdgeShellKit

@Suite struct RestartPolicyTests {
    @Test func backsOffThenGivesUpWithinTheWindow() {
        var policy = RestartPolicy(delays: [1, 2, 4], window: 300)
        let t0 = Date(timeIntervalSince1970: 0)
        #expect(policy.nextDelay(now: t0) == 1)
        #expect(policy.nextDelay(now: t0 + 10) == 2)
        #expect(policy.nextDelay(now: t0 + 20) == 4)
        #expect(policy.nextDelay(now: t0 + 30) == nil)   // budget spent: show Restart
    }

    @Test func attemptsOutsideTheWindowAreForgotten() {
        var policy = RestartPolicy(delays: [1, 2], window: 60)
        let t0 = Date(timeIntervalSince1970: 0)
        _ = policy.nextDelay(now: t0)
        _ = policy.nextDelay(now: t0 + 1)
        #expect(policy.nextDelay(now: t0 + 2) == nil)
        #expect(policy.nextDelay(now: t0 + 120) == 1)
    }

    @Test func manualResetRestoresTheBudget() {
        var policy = RestartPolicy(delays: [1], window: 300)
        let t0 = Date(timeIntervalSince1970: 0)
        _ = policy.nextDelay(now: t0)
        #expect(policy.nextDelay(now: t0) == nil)
        policy.reset()
        #expect(policy.nextDelay(now: t0) == 1)
    }
}
