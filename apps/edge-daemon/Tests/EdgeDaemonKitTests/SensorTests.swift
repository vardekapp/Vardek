import Foundation
import Testing
@testable import EdgeDaemonKit

struct SensorTests {
    @Test func snapshotJSONHasSpecKeysAndExplicitNulls() throws {
        var snapshot = MockSensorBackend().snapshot()
        snapshot.gpu.tempC = nil
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(snapshot.json().utf8)) as? [String: Any])
        let cpu = try #require(object["cpu"] as? [String: Any])
        #expect(cpu["loadPercent"] is Double)
        let gpu = try #require(object["gpu"] as? [String: Any])
        #expect(gpu.keys.contains("tempC"))
        #expect(gpu["tempC"] is NSNull)
        let memory = try #require(object["memory"] as? [String: Any])
        #expect(memory["usedBytes"] is NSNumber)
        #expect(memory["totalBytes"] is NSNumber)
        #expect(memory["usedPercent"] is Double)
        let network = try #require(object["network"] as? [String: Any])
        #expect(network["interface"] is String)
        #expect(network["rxBytesPerSec"] is Double)
        #expect(network["txBytesPerSec"] is Double)
        // Phase 11 additivity: readings map present, existing keys unchanged above.
        let readings = try #require(object["readings"] as? [String: Any])
        #expect(readings["PMU tdie1"] is Double)
    }

    @Test func snapshotDecodesWithoutReadings() throws {
        // Pre-Phase-11 payload shape still decodes (readings defaults empty).
        let legacy = #"{"cpu":{"loadPercent":1.0,"tempC":null},"gpu":{"loadPercent":null,"tempC":null},"memory":{"usedBytes":1,"totalBytes":2,"usedPercent":50.0},"network":{"interface":"en0","rxBytesPerSec":0,"txBytesPerSec":0}}"#
        let snapshot = try JSONDecoder().decode(SensorSnapshot.self, from: Data(legacy.utf8))
        #expect(snapshot.readings.isEmpty)
    }

    @Test func publisherBroadcastsAtInterval() async throws {
        let hub = SubscriptionHub()
        let id = UUID()
        actor Counter { var n = 0; func bump() { n += 1 } }
        let counter = Counter()
        await hub.register(id) { _ in await counter.bump() }
        await hub.subscribe(id, channels: ["sensors"])
        let publisher = SensorPublisher(backend: MockSensorBackend(), hub: hub, interval: 0.05)
        publisher.start()
        // Poll instead of one fixed sleep: under full-suite load a 400 ms window
        // could see fewer ticks. Same assertion, bounded wait.
        let deadline = ContinuousClock.now + .seconds(5)
        while await counter.n < 3, ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        publisher.stop()
        let received = await counter.n
        #expect(received >= 3)
    }

    // B1: with zero subscribers on "sensors", the loop must not call snapshot()
    // (the expensive host_processor_info/HID sweep) at all.
    @Test func publisherSkipsSnapshotWithNoSubscribers() async throws {
        final class CountingBackend: SensorBackend, @unchecked Sendable {
            private let lock = NSLock(); private var calls = 0
            var count: Int { lock.lock(); defer { lock.unlock() }; return calls }   // sync accessor: NSLock is unavailable from async code
            func snapshot() -> SensorSnapshot {
                lock.lock(); calls += 1; lock.unlock()
                return MockSensorBackend().snapshot()
            }
        }
        let hub = SubscriptionHub()
        let backend = CountingBackend()
        let publisher = SensorPublisher(backend: backend, hub: hub, interval: 0.05)
        publisher.start()
        try await Task.sleep(nanoseconds: 400_000_000)
        publisher.stop()
        #expect(backend.count == 0)
    }
}
