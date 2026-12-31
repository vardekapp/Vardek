import Foundation
import Testing
import FlyingFox
import VardekIPC
@testable import EdgeDaemonKit

/// The private session decodes a request path exactly once (ARCHITECTURE: "decode once").
/// These run the real routes behind the real session so a second `removingPercentEncoding`
/// in a route or file handler shows up as a wrong file, profile, or action.
@Suite struct PathDecodingTests {
    private struct Fixture {
        let session: NativeDaemonSession
        let config: ConfigStore
        let log: ScriptLog
        let root: URL
    }

    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let background = root.appendingPathComponent("background")
        try FileManager.default.createDirectory(at: background, withIntermediateDirectories: true)
        try Data("literal-percent".utf8).write(to: background.appendingPathComponent("100%.png"))
        try Data("encoded-lookalike".utf8).write(to: background.appendingPathComponent("a%41.png"))
        try Data("decoded-lookalike".utf8).write(to: background.appendingPathComponent("aA.png"))
        let widget = root.appendingPathComponent("user-widgets/example")
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        try Data(#"{"id":"org.example.widget","name":"Example"}"#.utf8).write(to: widget.appendingPathComponent("manifest.json"))
        try Data("<html></html>".utf8).write(to: widget.appendingPathComponent("index.html"))
        try Data("spaced".utf8).write(to: widget.appendingPathComponent("a b.png"))
        try Data("literal-escape".utf8).write(to: widget.appendingPathComponent("a%20b.png"))
        let library = WidgetLibrary(bundledDir: root.appendingPathComponent("widgets"),
                                    userDir: root.appendingPathComponent("user-widgets"))
        library.rescan()
        // A user installation is served only once approved.
        let approvals = try WidgetApprovalStore()
        try approvals.approve(widgetID: "org.example.widget",
                              installationID: try #require(library.entry(id: "org.example.widget")).installationID)
        let config = try ConfigStore(url: root.appendingPathComponent("config.json"))
        var value = config.config
        value.profiles = [.init(name: "50% off", widgets: [], carousel: .init(intervalSec: 0))]
        value.actions = [.init(id: "aA", label: "Decoded", type: "shell", command: "ran aA")]
        try config.replace(with: value)
        let log = ScriptLog()
        let server = DaemonServer(port: 8137, repoRoot: root, configStore: config, hub: SubscriptionHub(),
                                  widgetLibrary: library, secretStore: InMemorySecretStore(),
                                  approvalStore: approvals, backgroundDir: background,
                                  actionRunner: ActionRunner(exec: { _, args in log.append(args.joined(separator: " ")) }))
        return Fixture(session: NativeDaemonSession(handler: server.makeHandler(), hub: SubscriptionHub()),
                       config: config, log: log, root: root)
    }

    private func send(_ f: Fixture, _ path: String, method: String = "GET",
                      headers: [String: String] = [:]) async -> IPCResponse {
        await f.session.handle(IPCRequest(id: UUID().uuidString, operation: "http", clientID: nil,
                                          method: method, path: path, headers: headers, body: nil))
    }

    @Test func backgroundWithLiteralPercentIsServed() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let response = await send(f, "/background/100%25.png")
        #expect(response.status == 200)
        #expect(String(decoding: response.body, as: UTF8.self) == "literal-percent")
    }

    @Test func backgroundIsNotDecodedASecondTime() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        // %2541 is the file "a%41.png"; a second decode would serve "aA.png" instead.
        let response = await send(f, "/background/a%2541.png")
        #expect(response.status == 200)
        #expect(String(decoding: response.body, as: UTF8.self) == "encoded-lookalike")
    }

    @Test func profileNameWithLiteralPercentActivates() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let response = await send(f, "/api/profiles/50%25%20off/activate", method: "POST",
                                  headers: ["X-Vardek-Relay": "1", "X-Vardek-Admin": "1"])
        #expect(response.status == 204)
        #expect(f.config.config.activeProfile == "50% off")
    }

    @Test func actionIdIsNotDecodedASecondTime() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        // Decodes once to "a%41", which is not a valid identifier; twice would run "aA".
        let response = await send(f, "/api/widget-actions/com.vardek.macro-pad/a%2541/run", method: "POST",
                                  headers: ["X-Vardek-Relay": "1"])
        #expect(response.status == 400)
        #expect(f.log.scripts.isEmpty)
    }

    @Test func widgetFilesAreNotDecodedASecondTime() async throws {
        let f = try makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let literal = await send(f, "/widgets/org.example.widget/a%2520b.png")
        #expect(literal.status == 200)
        #expect(String(decoding: literal.body, as: UTF8.self) == "literal-escape")
        let spaced = await send(f, "/widgets/org.example.widget/a%20b.png")
        #expect(spaced.status == 200)
        #expect(String(decoding: spaced.body, as: UTF8.self) == "spaced")
    }
}
