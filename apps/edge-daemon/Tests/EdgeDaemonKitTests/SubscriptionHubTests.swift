import Foundation
import Testing
@testable import EdgeDaemonKit

struct SubscriptionHubTests {
    @Test func broadcastReachesOnlySubscribers() async {
        let hub = SubscriptionHub()
        let subscriber = UUID(), bystander = UUID()
        actor Inbox {
            var messages: [String] = []
            func add(_ message: String) { messages.append(message) }
        }
        let inboxA = Inbox(), inboxB = Inbox()
        await hub.register(subscriber) { await inboxA.add($0) }
        await hub.register(bystander) { await inboxB.add($0) }
        await hub.subscribe(subscriber, channels: ["sensors"])
        await hub.broadcast(channel: "sensors", payloadJSON: #"{"x":1}"#)
        #expect(await inboxA.messages.count == 1)
        #expect(await inboxA.messages.first?.contains(#""channel":"sensors""#) == true)
        #expect(await inboxB.messages.isEmpty)
    }

    @Test func unsubscribeStopsDelivery() async {
        let hub = SubscriptionHub()
        let id = UUID()
        actor Counter { var n = 0; func bump() { n += 1 } }
        let counter = Counter()
        await hub.register(id) { _ in await counter.bump() }
        await hub.subscribe(id, channels: ["sensors"])
        await hub.unsubscribe(id, channels: ["sensors"])
        await hub.broadcast(channel: "sensors", payloadJSON: "{}")
        #expect(await counter.n == 0)
    }

    @Test func unregisterRemovesClient() async {
        let hub = SubscriptionHub()
        let id = UUID()
        await hub.register(id) { _ in }
        await hub.subscribe(id, channels: ["sensors"])
        await hub.unregister(id)
        #expect(await hub.subscriberCount(of: "sensors") == 0)
    }

    @Test func lateSubscriberReceivesLastFrame() async {
        let hub = SubscriptionHub()
        await hub.broadcast(channel: "widgets", payloadJSON: #"{"available":false}"#)  // nobody listening
        let id = UUID()
        actor Inbox { var messages: [String] = []; func add(_ m: String) { messages.append(m) } }
        let inbox = Inbox()
        await hub.register(id) { await inbox.add($0) }
        await hub.subscribe(id, channels: ["widgets"])
        #expect(await inbox.messages.count == 1)
        #expect(await inbox.messages[0].contains(#""available":false"#))
    }

    @Test func resubscribeDoesNotReplayAgain() async {
        let hub = SubscriptionHub()
        await hub.broadcast(channel: "widgets", payloadJSON: #"{"available":false}"#)
        let id = UUID()
        actor Inbox { var messages: [String] = []; func add(_ m: String) { messages.append(m) } }
        let inbox = Inbox()
        await hub.register(id) { await inbox.add($0) }
        await hub.subscribe(id, channels: ["widgets"])
        await hub.subscribe(id, channels: ["widgets"])  // duplicate
        #expect(await inbox.messages.count == 1)
    }
}
