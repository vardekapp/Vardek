import Foundation

public final class SensorPublisher {
    private let backend: SensorBackend
    private let hub: SubscriptionHub
    private let interval: TimeInterval
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    public init(backend: SensorBackend, hub: SubscriptionHub, interval: TimeInterval = 1.0) {
        self.backend = backend
        self.hub = hub
        self.interval = interval
    }

    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard task == nil else { return }
        let backend = self.backend
        let hub = self.hub
        let interval = self.interval
        task = Task {
            while !Task.isCancelled {
                // Skip the whole sensor sweep (host_processor_info + host_statistics64
                // + getifaddrs + HID) and JSON encode when nobody is listening —
                // the panel's dashboard only subscribes while it's showing sensors.
                if await hub.subscriberCount(of: "sensors") > 0,
                   let payload = try? backend.snapshot().json() {
                    await hub.broadcast(channel: "sensors", payloadJSON: payload)
                }
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        task?.cancel()
        task = nil
    }
}
