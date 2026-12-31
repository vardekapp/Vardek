import Foundation
import Testing
@testable import EdgeDaemonKit

@Suite struct OffPoolTests {
    @Test func blockingWorkDoesNotStarveTheCooperativePool() async throws {
        let queue = DispatchQueue(label: "test.offpool.concurrent", attributes: .concurrent)
        let blockers = ProcessInfo.processInfo.activeProcessorCount * 2
        let started = ContinuousClock.now
        let tasks = (0..<blockers).map { _ in Task { await offPool(on: queue) { Thread.sleep(forTimeInterval: 0.6) } } }
        try await Task.sleep(for: .milliseconds(100))
        let probe = ContinuousClock.now
        await Task {}.value
        #expect(ContinuousClock.now - probe < .milliseconds(300))
        for task in tasks { await task.value }
        #expect(ContinuousClock.now - started >= .milliseconds(600))
    }

    /// A burst waits in the subsystem's queue instead of claiming a thread per request.
    @Test func aSerialQueueRunsOneJobAtATime() async {
        let queue = DispatchQueue(label: "test.offpool.serial")
        let gauge = Gauge()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { await offPool(on: queue) { gauge.enter(); Thread.sleep(forTimeInterval: 0.02); gauge.leave() } }
            }
        }
        #expect(gauge.peak == 1)
    }

    @Test func returnsTheWorkResult() async {
        #expect(await offPool(on: .global()) { 42 } == 42)
    }
}

private final class Gauge: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private var highest = 0
    func enter() { lock.lock(); current += 1; highest = max(highest, current); lock.unlock() }
    func leave() { lock.lock(); current -= 1; lock.unlock() }
    var peak: Int { lock.lock(); defer { lock.unlock() }; return highest }
}
