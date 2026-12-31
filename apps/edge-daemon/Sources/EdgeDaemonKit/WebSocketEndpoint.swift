import Foundation
import FlyingFox

/// Rejects the WebSocket handshake unless the browser Origin matches the daemon's
/// own loopback bind (`http://127.0.0.1:<port>` or `http://localhost:<port>`).
/// Blocks sandboxed widgets (Origin `null`) and cross-site pages from reaching the
/// daemon's channels; an absent Origin (non-browser clients) passes.
///
/// The allowlist is pinned to the real bind rather than derived from the request's
/// own `Host` header: under DNS rebinding (an attacker domain resolving to
/// 127.0.0.1) the browser sends matching `Origin`/`Host` for that domain, so a
/// Host-echo comparison would accept it and expose the config channel's action
/// command text. See DaemonServer's /ws route.
struct OriginGatedWSHandler: HTTPHandler {
    let inner: WebSocketHTTPHandler
    let policy: RequestSecurityPolicy

    init(inner: WebSocketHTTPHandler, port: UInt16) {
        self.inner = inner
        self.policy = RequestSecurityPolicy(port: port)
    }

    func handleRequest(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard policy.allowsOrigins(in: request.headers) else {
            return HTTPResponse(statusCode: .forbidden)
        }
        return try await inner.handleRequest(request)
    }
}

struct HubWSHandler: WSMessageHandler {
    let hub: SubscriptionHub

    static let knownChannels: Set<String> = ["sensors", "config", "secrets", "helper"]
    static let sortedChannels: [String] = knownChannels.sorted()

    func makeMessages(for client: AsyncStream<WSMessage>) async throws -> AsyncStream<WSMessage> {
        AsyncStream { continuation in
            let id = UUID()
            let task = Task {
                continuation.yield(.text(WireFrames.hello(
                    channels: HubWSHandler.sortedChannels, arch: DaemonInfo.arch)))
                await hub.register(id) { text in
                    continuation.yield(.text(text))
                }
                for await message in client {
                    guard case .text(let text) = message else { continue }
                    switch ClientMessage.parse(text) {
                    case .subscribe(let channels):
                        for channel in channels where !HubWSHandler.knownChannels.contains(channel) {
                            continuation.yield(.text(WireFrames.error(
                                code: "unknown-channel", message: "no channel '\(channel)'")))
                        }
                        let valid = channels.filter(HubWSHandler.knownChannels.contains)
                        if !valid.isEmpty { await hub.subscribe(id, channels: valid) }
                    case .unsubscribe(let channels):
                        await hub.unsubscribe(id, channels: channels)
                    case nil:
                        continuation.yield(.text(WireFrames.error(
                            code: "bad-message", message: "unparseable message")))
                    }
                }
                await hub.unregister(id)
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
                Task { await hub.unregister(id) }
            }
        }
    }
}
