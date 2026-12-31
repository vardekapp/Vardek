import Foundation
import FlyingFox
import Testing
@testable import EdgeDaemonKit

@Suite(.serialized)
struct WebSocketTests {
    // A policy value for the origin-gate handshake tests, which compare strings
    // and never bind. Fixtures that listen reserve a port via TestPorts.
    static let port: UInt16 = 18138

    // MARK: - Origin gate (pinned to loopback bind, not echoed Host)

    private func originGate(_ port: UInt16 = WebSocketTests.port) -> OriginGatedWSHandler {
        OriginGatedWSHandler(
            inner: .webSocket(HubWSHandler(hub: SubscriptionHub())), port: port)
    }

    private func handshake(origin: String?, host: String?) -> HTTPRequest {
        var headers: [HTTPHeader: String] = [:]
        if let origin { headers[HTTPHeader("Origin")] = origin }
        if let host { headers[HTTPHeader("Host")] = host }
        return HTTPRequest(method: .GET, version: .http11, path: "/ws", query: [],
                           headers: headers, body: Data())
    }

    @Test func rejectsForgedOriginUnderDNSRebinding() async throws {
        // Origin and Host both name the attacker domain (rebound to 127.0.0.1);
        // a Host-echo comparison would accept — the pinned allowlist must not.
        let resp = try await originGate().handleRequest(
            handshake(origin: "http://evil.com:\(Self.port)", host: "evil.com:\(Self.port)"))
        #expect(resp.statusCode == .forbidden)
    }

    @Test func rejectsWrongPortOrigin() async throws {
        let resp = try await originGate().handleRequest(
            handshake(origin: "http://127.0.0.1:1", host: "127.0.0.1:\(Self.port)"))
        #expect(resp.statusCode == .forbidden)
    }

    @Test func acceptsLoopbackOrigin() async throws {
        // Passes the gate (reaches inner, which rejects the non-upgrade GET with
        // something other than 403) for both 127.0.0.1 and localhost.
        for origin in ["http://127.0.0.1:\(Self.port)", "http://localhost:\(Self.port)"] {
            let resp = try await originGate().handleRequest(
                handshake(origin: origin, host: "127.0.0.1:\(Self.port)"))
            #expect(resp.statusCode != .forbidden)
        }
    }

    @Test func acceptsAbsentOrigin() async throws {
        let resp = try await originGate().handleRequest(
            handshake(origin: nil, host: "127.0.0.1:\(Self.port)"))
        #expect(resp.statusCode != .forbidden)
    }

    private func withServer<T>(_ body: (URLSessionWebSocketTask, SubscriptionHub) async throws -> T) async throws -> T {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try ConfigStore(url: root.appendingPathComponent("config.json"))
        let hub = SubscriptionHub()
        let library = WidgetLibrary(
            bundledDir: root.appendingPathComponent("widgets"),
            userDir: root.appendingPathComponent("user-widgets"))
        let port = TestPorts.reserve()
        let server = DaemonServer(port: port, repoRoot: root, configStore: store, hub: hub,
                                  widgetLibrary: library)
        let task = Task { try await server.run() }
        try await Task.sleep(nanoseconds: 500_000_000)
        let socket = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/ws")!)
        socket.resume()
        do {
            let result = try await body(socket, hub)
            socket.cancel(with: .normalClosure, reason: nil)
            task.cancel()
            _ = try? await task.value
            return result
        } catch {
            socket.cancel(with: .normalClosure, reason: nil)
            task.cancel()
            _ = try? await task.value
            throw error
        }
    }

    private func receiveText(_ socket: URLSessionWebSocketTask) async throws -> String {
        switch try await socket.receive() {
        case .string(let text): return text
        case .data(let data): return String(decoding: data, as: UTF8.self)
        @unknown default: return ""
        }
    }

    @Test func sendsHelloOnConnect() async throws {
        try await withServer { socket, _ in
            let hello = try await receiveText(socket)
            #expect(hello.contains(#""type":"hello""#))
            #expect(hello.contains(#""protocolVersion":1"#))
        }
    }

    @Test func subscribeThenBroadcastDelivers() async throws {
        try await withServer { socket, hub in
            _ = try await receiveText(socket) // hello
            try await socket.send(.string(#"{"type":"subscribe","channels":["sensors"]}"#))
            try await Task.sleep(nanoseconds: 300_000_000)
            await hub.broadcast(channel: "sensors", payloadJSON: #"{"ping":true}"#)
            let frame = try await receiveText(socket)
            #expect(frame.contains(#""channel":"sensors""#))
            #expect(frame.contains(#""ping":true"#))
        }
    }

    @Test func garbageGetsErrorFrame() async throws {
        try await withServer { socket, _ in
            _ = try await receiveText(socket) // hello
            try await socket.send(.string("garbage"))
            let frame = try await receiveText(socket)
            #expect(frame.contains(#""type":"error""#))
        }
    }

    @Test func subscribeUnknownChannelYieldsErrorAndKeepsValid() async throws {
        try await withServer { socket, hub in
            _ = try await receiveText(socket) // hello
            try await socket.send(.string(#"{"type":"subscribe","channels":["sensors","bogus"]}"#))
            let frame = try await receiveText(socket)
            #expect(frame.contains(#""type":"error""#))
            #expect(frame.contains(#""code":"unknown-channel""#))
            #expect(frame.contains("bogus"))
            try await Task.sleep(nanoseconds: 300_000_000)
            #expect(await hub.subscriberCount(of: "sensors") == 1)
            #expect(await hub.subscriberCount(of: "bogus") == 0)
        }
    }

    @Test func commandMessagesAreNoLongerPartOfTheProtocol() async throws {
        // Now Playing (the only command user) was removed in 1.0.22.
        try await withServer { socket, _ in
            _ = try await receiveText(socket) // hello
            try await socket.send(.string(#"{"type":"command","channel":"media","action":"playPause"}"#))
            let frame = try await receiveText(socket)
            #expect(frame.contains(#""code":"bad-message""#))
        }
    }

    @Test func mediaChannelIsGone() async throws {
        try await withServer { socket, hub in
            let hello = try await receiveText(socket)
            #expect(!hello.contains("media"))
            try await socket.send(.string(#"{"type":"subscribe","channels":["media"]}"#))
            let frame = try await receiveText(socket)
            #expect(frame.contains(#""code":"unknown-channel""#))
            #expect(await hub.subscriberCount(of: "media") == 0)
        }
    }

    // MARK: - secrets channel

    private func withSecretsServer<T>(
        _ body: (URLSessionWebSocketTask, UInt16, String) async throws -> T
    ) async throws -> T {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-sec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try ConfigStore(url: root.appendingPathComponent("config.json"))
        let hub = SubscriptionHub()
        let widget = root.appendingPathComponent("widgets/test")
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        try Data(#"{"id":"com.test.w","name":"Test","permissions":{"proxy":[],"secrets":["MY_KEY"]}}"#.utf8)
            .write(to: widget.appendingPathComponent("manifest.json"))
        try Data("<html>test</html>".utf8).write(to: widget.appendingPathComponent("index.html"))
        let library = WidgetLibrary(
            bundledDir: root.appendingPathComponent("widgets"),
            userDir: root.appendingPathComponent("user-widgets"))
        let port = TestPorts.reserve()
        let server = DaemonServer(
            port: port, repoRoot: root, configStore: store, hub: hub,
            widgetLibrary: library, secretStore: InMemorySecretStore())
        let task = Task { try await server.run() }
        try await Task.sleep(nanoseconds: 500_000_000)
        let socket = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/ws")!)
        socket.resume()
        do {
            let result = try await body(socket, port, try #require(library.entry(id: "com.test.w")).installationID)
            socket.cancel(with: .normalClosure, reason: nil)
            task.cancel()
            _ = try? await task.value
            return result
        } catch {
            socket.cancel(with: .normalClosure, reason: nil)
            task.cancel()
            _ = try? await task.value
            throw error
        }
    }

    @Test func helloAdvertisesSecrets() async throws {
        try await withServer { socket, _ in
            let hello = try await receiveText(socket)
            #expect(hello.contains("secrets"))
        }
    }

    @Test func putSecretBroadcastsSecretsFrame() async throws {
        try await withSecretsServer { socket, port, installationID in
            _ = try await receiveText(socket) // hello
            try await socket.send(.string(#"{"type":"subscribe","channels":["secrets"]}"#))
            try await Task.sleep(nanoseconds: 300_000_000)
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.test.w/MY_KEY")!)
            req.httpMethod = "PUT"
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            req.setValue(installationID, forHTTPHeaderField: "X-Vardek-Installation")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["value": "s3cr3t", "installationID": installationID])
            let (_, resp) = try await URLSession.shared.data(for: req)
            #expect((resp as? HTTPURLResponse)?.statusCode == 204)
            guard (resp as? HTTPURLResponse)?.statusCode == 204 else { return }
            let frame = try await receiveText(socket)
            #expect(frame.contains(#""channel":"secrets""#))
            #expect(frame.contains(#""widgetId":"com.test.w""#))
            #expect(!frame.contains("s3cr3t"))  // value never in broadcast
        }
    }

    @Test func configFramesNeverCarryActionCommandText() async throws {
        try await withSecretsServer { socket, port, _ in
            _ = try await receiveText(socket) // hello
            try await socket.send(.string(#"{"type":"subscribe","channels":["config"]}"#))
            try await Task.sleep(nanoseconds: 300_000_000)
            var config = EdgeConfig.default
            config.actions = [EdgeConfig.ActionSpec(id: "say", label: "Say", type: "shell", command: "say secret-phrase")]
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/config")!)
            req.httpMethod = "PUT"
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            req.httpBody = try JSONEncoder().encode(config)
            let (_, resp) = try await URLSession.shared.data(for: req)
            #expect((resp as? HTTPURLResponse)?.statusCode == 204)
            guard (resp as? HTTPURLResponse)?.statusCode == 204 else { return }
            let frame = try await receiveText(socket)
            #expect(frame.contains(#""channel":"config""#))
            #expect(frame.contains("Say"))                     // the catalogue still reaches the dashboard
            #expect(!frame.contains("secret-phrase"))          // the command text does not
        }
    }

    @Test func deleteSecretBroadcastsSecretsFrame() async throws {
        try await withSecretsServer { socket, port, installationID in
            _ = try await receiveText(socket) // hello
            try await socket.send(.string(#"{"type":"subscribe","channels":["secrets"]}"#))
            try await Task.sleep(nanoseconds: 300_000_000)
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.test.w/MY_KEY")!)
            req.httpMethod = "DELETE"
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            req.setValue(installationID, forHTTPHeaderField: "X-Vardek-Installation")
            let (_, resp) = try await URLSession.shared.data(for: req)
            #expect((resp as? HTTPURLResponse)?.statusCode == 204)
            guard (resp as? HTTPURLResponse)?.statusCode == 204 else { return }
            let frame = try await receiveText(socket)
            #expect(frame.contains(#""channel":"secrets""#))
            #expect(frame.contains(#""widgetId":"com.test.w""#))
        }
    }
}
