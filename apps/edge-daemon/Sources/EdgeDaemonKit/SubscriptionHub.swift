import Foundation

public actor SubscriptionHub {
    public typealias Sender = @Sendable (String) async -> Void

    private struct Client {
        var sender: Sender
        var channels: Set<String> = []
    }

    private var clients: [UUID: Client] = [:]
    private var lastFrame: [String: String] = [:]

    public init() {}

    public func register(_ id: UUID, sender: @escaping Sender) {
        clients[id] = Client(sender: sender)
    }

    public func unregister(_ id: UUID) {
        clients[id] = nil
    }

    public func subscribe(_ id: UUID, channels: [String]) async {
        guard var client = clients[id] else { return }
        let fresh = channels.filter { !client.channels.contains($0) }
        client.channels.formUnion(channels)
        clients[id] = client
        for channel in fresh {
            if let frame = lastFrame[channel] {
                // ponytail: await client.sender() is a suspension point; a concurrent broadcast()
                // can interleave between replay-loop iterations. Self-heals on next broadcast.
                // Upgrade path: per-client FIFO queue if ordering ever matters.
                await client.sender(frame)
            }
        }
    }

    public func unsubscribe(_ id: UUID, channels: [String]) {
        clients[id]?.channels.subtract(channels)
    }

    public func subscriberCount(of channel: String) -> Int {
        clients.values.filter { $0.channels.contains(channel) }.count
    }

    public func broadcast(channel: String, payloadJSON: String) async {
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        let frame = WireFrames.data(channel: channel, payloadJSON: payloadJSON, ts: ts)
        lastFrame[channel] = frame
        let senders = clients.values
            .filter { $0.channels.contains(channel) }
            .map(\.sender)
        for sender in senders {
            await sender(frame)
        }
    }
}
