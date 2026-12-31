import Foundation
import Testing
@testable import EdgeDaemonKit

struct AppleSiliconBackendTests {
    @Test func memoryIsSane() {
        let snapshot = AppleSiliconBackend().snapshot()
        #expect(snapshot.memory.totalBytes > 4_000_000_000)
        #expect(snapshot.memory.usedBytes > 0)
        #expect(snapshot.memory.usedBytes < snapshot.memory.totalBytes)
        #expect(snapshot.memory.usedPercent > 0 && snapshot.memory.usedPercent < 100)
    }

    @Test func cpuLoadAppearsOnSecondSample() async throws {
        let backend = AppleSiliconBackend()
        _ = backend.snapshot()
        try await Task.sleep(nanoseconds: 200_000_000)
        let second = backend.snapshot()
        let load = try #require(second.cpu.loadPercent)
        #expect(load >= 0 && load <= 100)
    }

    @Test func networkDeltasAreNonNegative() async throws {
        let backend = AppleSiliconBackend()
        _ = backend.snapshot()
        try await Task.sleep(nanoseconds: 200_000_000)
        let second = backend.snapshot()
        #expect(second.network.rxBytesPerSec >= 0)
        #expect(second.network.txBytesPerSec >= 0)
        #expect(!second.network.interface.isEmpty)
    }

    @Test func gpuLoadIsDeferredNil() {
        #expect(AppleSiliconBackend().snapshot().gpu.loadPercent == nil)
    }
}
