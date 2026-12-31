import Foundation
import VardekIPC
import Testing
@testable import EdgeDaemonKit

private final class CapturedURL: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: URL?
    var value: URL? {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

@Suite(.serialized)
struct DaemonHTTPTests {

    private func makeRepoRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-http-\(UUID().uuidString)")
        for directory in ["dashboard", "admin", "widgets", "background", "docs-site", "MD files"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        try Data("<html>dash</html>".utf8).write(to: root.appendingPathComponent("dashboard/index.html"))
        try Data("<html>admin</html>".utf8).write(to: root.appendingPathComponent("admin/index.html"))
        try Data("<html>docs viewer</html>".utf8).write(to: root.appendingPathComponent("docs-site/index.html"))
        try Data("# Overview".utf8).write(to: root.appendingPathComponent("MD files/Vardek - Overview.md"))
        try Data("# Phase 1".utf8).write(to: root.appendingPathComponent("MD files/Vardek Phase 1.md"))
        try Data("not markdown".utf8).write(to: root.appendingPathComponent("MD files/notes.txt"))
        // Trusted assets are read once when DaemonServer starts; create them first.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("dashboard/sdk"), withIntermediateDirectories: true)
        for script in ["dashboard/vardek.js", "dashboard/sdk/widget-sdk.js", "dashboard/sdk/icue-shim.js", "dashboard/sdk/canvas-fx.js"] {
            try Data("/* \(script) */".utf8).write(to: root.appendingPathComponent(script))
        }
        let widget = root.appendingPathComponent("widgets/com.vardek.clock")
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        try Data(#"{ "id": "com.vardek.clock", "name": "Clock" }"#.utf8)
            .write(to: widget.appendingPathComponent("manifest.json"))
        // The one widget allowed to run actions (POST /api/widget-actions/...).
        let pad = root.appendingPathComponent("widgets/com.vardek.macro-pad")
        try FileManager.default.createDirectory(at: pad, withIntermediateDirectories: true)
        try Data(#"{ "id": "com.vardek.macro-pad", "name": "Macro Pad" }"#.utf8)
            .write(to: pad.appendingPathComponent("manifest.json"))
        try Data("<html>pad</html>".utf8).write(to: pad.appendingPathComponent("index.html"))
        return root
    }

    private func withServer<T>(
        configure: ((DaemonServer) -> Void)? = nil,
        actionRunner: ActionRunner = ActionRunner(),
        _ body: (UInt16, ConfigStore, URL) async throws -> T
    ) async throws -> T {
        let root = try makeRepoRoot()
        let store = try ConfigStore(url: root.appendingPathComponent("config.json"))
        let library = WidgetLibrary(
            bundledDir: root.appendingPathComponent("widgets"),
            userDir: root.appendingPathComponent("user-widgets"))
        let port = TestPorts.reserve()
        let server = DaemonServer(
            port: port, repoRoot: root, configStore: store,
            hub: SubscriptionHub(), widgetLibrary: library,
            secretStore: InMemorySecretStore(),
            backgroundDir: root.appendingPathComponent("background"),
            actionRunner: actionRunner)
        configure?(server)
        let task = Task { try await server.run() }
        try await Task.sleep(nanoseconds: 500_000_000)
        do {
            let result = try await body(port, store, root)
            task.cancel()
            _ = try? await task.value   // wait for socket to close before next test
            return result
        } catch {
            task.cancel()
            _ = try? await task.value
            throw error
        }
    }

    @Test func servesDashboardAtRoot() async throws {
        try await withServer { port, _, _ in
            let (data, response) = try await URLSession.shared.data(
                from: URL(string: "http://127.0.0.1:\(port)/")!)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: data, as: UTF8.self).contains("dash"))
        }
    }

    @Test func servesAdmin() async throws {
        try await withServer { port, _, _ in
            let (data, _) = try await URLSession.shared.data(
                from: URL(string: "http://127.0.0.1:\(port)/admin")!)
            #expect(String(decoding: data, as: UTF8.self).contains("admin"))
        }
    }

    @Test func servesDocsViewer() async throws {
        try await withServer { port, _, _ in
            let (data, response) = try await URLSession.shared.data(
                from: URL(string: "http://127.0.0.1:\(port)/docs")!)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: data, as: UTF8.self).contains("docs viewer"))
        }
    }

    @Test func docsListReturnsSortedMarkdownNames() async throws {
        try await withServer { port, _, _ in
            let (data, _) = try await URLSession.shared.data(
                from: URL(string: "http://127.0.0.1:\(port)/api/docs")!)
            struct Envelope: Decodable { var docs: [String] }
            let envelope = try JSONDecoder().decode(Envelope.self, from: data)
            #expect(envelope.docs == ["Vardek - Overview", "Vardek Phase 1"])
        }
    }

    @Test func docsSrcServesMarkdown() async throws {
        try await withServer { port, _, _ in
            var url = URLComponents(string: "http://127.0.0.1:\(port)")!
            url.path = "/docs-src/Vardek - Overview.md"
            let (data, response) = try await URLSession.shared.data(from: url.url!)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: data, as: UTF8.self) == "# Overview")
        }
    }

    @Test func getConfigReturnsCurrent() async throws {
        try await withServer { port, _, _ in
            let (data, response) = try await URLSession.shared.data(
                from: URL(string: "http://127.0.0.1:\(port)/api/config")!)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            let config = try JSONDecoder().decode(EdgeConfig.self, from: data)
            #expect(config == EdgeConfig.default)
        }
    }

    @Test func getConfigWithoutAdminMarkerOmitsActionCommands() async throws {
        // Command text is Admin-authored shell/AppleScript. Dashboard code and widgets get the catalogue,
        // not the commands; only Admin reads them back (it needs them to edit and save).
        try await withServer { port, store, _ in
            var config = EdgeConfig.default
            config.actions = [EdgeConfig.ActionSpec(id: "say", label: "Say", icon: "mic", type: "shell",
                                                    command: "say secret-phrase")]
            _ = try store.replace(withJSON: JSONEncoder().encode(config))
            let url = URL(string: "http://127.0.0.1:\(port)/api/config")!

            let (anonymous, anonymousResponse) = try await URLSession.shared.data(from: url)
            #expect(!String(decoding: anonymous, as: UTF8.self).contains("secret-phrase"))
            let seen = try JSONDecoder().decode(EdgeConfig.self, from: anonymous)
            #expect(seen.actions.map(\.id) == ["say"])
            #expect(seen.actions.map(\.label) == ["Say"])

            var admin = URLRequest(url: url)
            admin.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            let (full, adminResponse) = try await URLSession.shared.data(for: admin)
            #expect(try JSONDecoder().decode(EdgeConfig.self, from: full) == config)

            let revision = (anonymousResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Vardek-Revision")
            #expect(revision != nil)
            #expect(revision == (adminResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Vardek-Revision"))
        }
    }

    @Test func putConfigAppliesAndPersists() async throws {
        try await withServer { port, store, _ in
            var config = EdgeConfig.default
            config.display = "edge"
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/config")!)
            request.httpMethod = "PUT"
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
                request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            request.httpBody = try JSONEncoder().encode(config)
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 204)
            #expect(store.config.display == "edge")
        }
    }

    @Test func putRejectsInvalidConfig() async throws {
        try await withServer { port, store, _ in
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/config")!)
            request.httpMethod = "PUT"
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
                request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            request.httpBody = Data("garbage".utf8)
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 400)
            #expect(String(decoding: data, as: UTF8.self).contains("error"))
            #expect(store.config == EdgeConfig.default)
        }
    }

    @Test func putConfigRequiresAdminMarker() async throws {
        // Config holds Macro Pad command text; only the trusted Admin may write it.
        try await withServer { port, store, _ in
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/config")!)
            request.httpMethod = "PUT"
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            var config = store.config
            config.carousel.intervalSec = 77
            request.httpBody = try JSONEncoder().encode(config)
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 403)
            #expect(store.config.carousel.intervalSec != 77)
        }
    }

    @Test func putConfigWithStaleIfMatchReturns409() async throws {
        try await withServer { port, store, _ in
            let url = URL(string: "http://127.0.0.1:\(port)/api/config")!
            let (_, getResponse) = try await URLSession.shared.data(from: url)
            let revision = try #require((getResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Vardek-Revision"))
            func put(_ interval: Int, ifMatch: String) async throws -> HTTPURLResponse {
                var config = store.config
                config.carousel.intervalSec = interval
                var request = URLRequest(url: url)
                request.httpMethod = "PUT"
                request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
                request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
                request.setValue(ifMatch, forHTTPHeaderField: "If-Match")
                request.httpBody = try JSONEncoder().encode(config)
                return try #require(try await URLSession.shared.data(for: request).1 as? HTTPURLResponse)
            }
            let ok = try await put(11, ifMatch: revision)
            #expect(ok.statusCode == 204)
            let next = try #require(ok.value(forHTTPHeaderField: "X-Vardek-Revision"))
            #expect(next != revision)
            #expect(try await put(22, ifMatch: revision).statusCode == 409)   // stale
            #expect(store.config.carousel.intervalSec == 11)
            #expect(try await put(22, ifMatch: next).statusCode == 204)
        }
    }

    @Test func putConfigWithoutRelayHeaderReturns403() async throws {
        try await withServer { port, _, _ in
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/config")!)
            request.httpMethod = "PUT"
            request.httpBody = Data("{}".utf8)
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 403)
            #expect(String(decoding: data, as: UTF8.self).contains("relay header required"))
        }
    }

    @Test func widgetsEndpointReturnsEnvelope() async throws {
        try await withServer { port, _, _ in
            let (data, response) = try await URLSession.shared.data(
                from: URL(string: "http://127.0.0.1:\(port)/api/widgets")!)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let widgets = try #require(object["widgets"] as? [[String: Any]])
            #expect(widgets.count == 2)   // the fixture's clock and the macro-pad actions run from
            let clock = try #require(widgets.first { ($0["id"] as? String) == "com.vardek.clock" })
            #expect(clock["source"] as? String == "bundled")
            #expect((object["errors"] as? [Any])?.isEmpty == true)
        }
    }

    @Test func rescanPicksUpNewWidgetFolder() async throws {
        try await withServer { port, _, root in
            let widget = root.appendingPathComponent("user-widgets/com.example.new")
            try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
            try Data(#"{ "id": "com.example.new", "name": "New" }"#.utf8)
                .write(to: widget.appendingPathComponent("manifest.json"))
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/widgets/rescan")!)
            request.httpMethod = "POST"
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            let (_, rescanResponse) = try await URLSession.shared.data(for: request)
            #expect((rescanResponse as? HTTPURLResponse)?.statusCode == 204)
            let (data, _) = try await URLSession.shared.data(
                from: URL(string: "http://127.0.0.1:\(port)/api/widgets")!)
            #expect(String(decoding: data, as: UTF8.self).contains("com.example.new"))
        }
    }

    @Test func rescanRepointsRetiredAddonPlacement() async throws {
        try await withServer { port, store, root in
            var config = store.config
            config.widgets = [EdgeConfig.WidgetInstance(widgetId: "com.vardek.old-addon", instanceId: "a-1",
                enabled: true, slot: EdgeConfig.Slot(col: 0, row: 0, cols: 1, rows: 1), settings: [:])]
            try store.replace(with: config)
            let widget = root.appendingPathComponent("user-widgets/app.vardek.old-addon")
            try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
            try Data(#"{ "id": "app.vardek.old-addon", "name": "Renamed" }"#.utf8)
                .write(to: widget.appendingPathComponent("manifest.json"))
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/widgets/rescan")!)
            request.httpMethod = "POST"
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 204)
            #expect(store.config.widgets.map(\.widgetId) == ["app.vardek.old-addon"])
        }
    }

    @Test func helpFileWithSpacesLoadsThroughNativeSession() async throws {
        // The real Help path: docs viewer → bridge → private session → router.
        let root = try makeRepoRoot()
        // 8137 = the fixed synthetic authority the native session presents (production value).
        let server = DaemonServer(
            port: 8137, repoRoot: root, configStore: try ConfigStore(url: root.appendingPathComponent("config.json")),
            hub: SubscriptionHub(), widgetLibrary: WidgetLibrary(bundledDir: root.appendingPathComponent("widgets"),
                                                                 userDir: root.appendingPathComponent("user-widgets")),
            secretStore: InMemorySecretStore(), backgroundDir: root.appendingPathComponent("background"))
        let session = server.makeNativeSession()
        let ok = await session.handle(IPCRequest(id: UUID().uuidString, operation: "http", method: "GET",
                                                 path: "/docs-src/Vardek%20-%20Overview.md"))
        #expect(ok.status == 200)
        #expect(String(decoding: ok.body, as: UTF8.self) == "# Overview")
        let escape = await session.handle(IPCRequest(id: UUID().uuidString, operation: "http", method: "GET",
                                                     path: "/docs-src/%2E%2E/config.json"))
        #expect(escape.status == 400)
    }

    @Test func rescanWithoutRelayHeaderReturns403() async throws {
        try await withServer { port, _, _ in
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/widgets/rescan")!)
            request.httpMethod = "POST"
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 403)
            #expect(String(decoding: data, as: UTF8.self).contains("relay header required"))
        }
    }

    @Test func vardekJSHasCORSHeader() async throws {
        try await withServer { port, _, root in
            try Data("/* bridge */".utf8)
                .write(to: root.appendingPathComponent("dashboard/vardek.js"))
            let (_, response) = try await URLSession.shared.data(
                from: URL(string: "http://127.0.0.1:\(port)/vardek.js")!)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 200)
            #expect(http.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == "*")
        }
    }

    @Test func widgetSDKJSHasCORSHeader() async throws {
        try await withServer { port, _, root in
            let sdkDir = root.appendingPathComponent("dashboard/sdk")
            try FileManager.default.createDirectory(at: sdkDir, withIntermediateDirectories: true)
            try Data("/* sdk */".utf8).write(to: sdkDir.appendingPathComponent("widget-sdk.js"))
            let (_, response) = try await URLSession.shared.data(
                from: URL(string: "http://127.0.0.1:\(port)/sdk/widget-sdk.js")!)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 200)
            #expect(http.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == "*")
        }
    }

    @Test func icueShimJSHasCORSHeader() async throws {
        try await withServer { port, _, root in
            let sdkDir = root.appendingPathComponent("dashboard/sdk")
            try FileManager.default.createDirectory(at: sdkDir, withIntermediateDirectories: true)
            try Data("/* icue-shim */".utf8).write(to: sdkDir.appendingPathComponent("icue-shim.js"))
            let (_, response) = try await URLSession.shared.data(
                from: URL(string: "http://127.0.0.1:\(port)/sdk/icue-shim.js")!)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 200)
            #expect(http.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == "*")
        }
    }

    @Test func canvasFxJSHasCORSHeader() async throws {
        try await withServer { port, _, root in
            let sdkDir = root.appendingPathComponent("dashboard/sdk")
            try FileManager.default.createDirectory(at: sdkDir, withIntermediateDirectories: true)
            try Data("/* canvas-fx */".utf8).write(to: sdkDir.appendingPathComponent("canvas-fx.js"))
            let (_, response) = try await URLSession.shared.data(
                from: URL(string: "http://127.0.0.1:\(port)/sdk/canvas-fx.js")!)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 200)
            #expect(http.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == "*")
        }
    }

    @Test func revealInvokesHandlerAndCreatesFolder() async throws {
        let captured = CapturedURL()
        try await withServer(configure: { server in
            server.revealHandler = { url in captured.value = url }
        }) { port, _, root in
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/widgets/reveal")!)
            request.httpMethod = "POST"
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 204)
            let userDir = root.appendingPathComponent("user-widgets")
            #expect(captured.value == userDir)
            #expect(FileManager.default.fileExists(atPath: userDir.path))
        }
    }

    @Test func revealWithoutRelayHeaderReturns403() async throws {
        try await withServer { port, _, _ in
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/widgets/reveal")!)
            request.httpMethod = "POST"
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 403)
            #expect(String(decoding: data, as: UTF8.self).contains("relay header required"))
        }
    }

    @Test func proxyWithoutRelayHeaderReturns403() async throws {
        try await withServer { port, _, _ in
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/proxy")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{}".utf8)
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 403)
            #expect(String(decoding: data, as: UTF8.self).contains("relay header required"))
        }
    }

    @Test func proxyWithRelayHeaderPassesGate() async throws {
        try await withServer { port, _, _ in
            // With relay header the gate passes; proxy then returns 400 for invalid/empty JSON body
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/proxy")!)
            request.httpMethod = "POST"
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            request.httpBody = Data("not-json".utf8)
            let (_, response) = try await URLSession.shared.data(for: request)
            // Gate passed; proxy rejects the malformed body with 400, not 403 relay-denied
            let status = (response as? HTTPURLResponse)?.statusCode
            #expect(status == 400)
        }
    }

    @Test func secretsWithoutRelayHeaderReturns403() async throws {
        try await withServer { port, _, _ in
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.test.w/MY_KEY")!)
            request.httpMethod = "PUT"
            request.httpBody = try JSONSerialization.data(withJSONObject: ["value": "secret"])
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 403)
            #expect(String(decoding: data, as: UTF8.self).contains("relay header required"))
        }
    }

    // MARK: A6 — body-size cap on relay-gated write routes

    @Test func putSecretRejectsOversizedBody() async throws {
        try await withServer { port, _, _ in
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.test.w/MY_KEY")!)
            request.httpMethod = "PUT"
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            let huge = String(repeating: "a", count: 1_048_577)   // 1 MB + 1
            request.httpBody = try JSONSerialization.data(withJSONObject: ["value": huge])
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 413)
        }
    }

    @Test func brightnessSetRejectsOversizedBody() async throws {
        try await withServer { port, _, _ in
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/brightness/set")!)
            request.httpMethod = "POST"
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            request.httpBody = Data(repeating: 0x61, count: 1_048_577)   // 1 MB + 1
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 413)
        }
    }

    // MARK: Power route (Phase 16) — power-off is rejected at the route, not
    // just hidden in Admin (see DaemonServer's /api/power/set comment: it
    // wedged the real Xeneon Edge off IOAVService on real-hardware testing).

    @Test func powerSetRejectsOff() async throws {
        try await withServer { port, _, _ in
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/power/set")!)
            request.httpMethod = "POST"
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["on": false])
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 400)
        }
    }

    // MARK: Background wallpaper route (Phase 8)

    private func status(_ port: UInt16, _ path: String) async throws -> Int {
        let (_, response) = try await URLSession.shared.data(
            from: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        return (response as? HTTPURLResponse)?.statusCode ?? -1
    }

    @Test func backgroundServesValidImage() async throws {
        try await withServer { port, _, root in
            try Data([0x89, 0x50, 0x4E, 0x47]).write(
                to: root.appendingPathComponent("background/wall.png"))
            let (data, response) = try await URLSession.shared.data(
                from: URL(string: "http://127.0.0.1:\(port)/background/wall.png")!)
            let http = response as? HTTPURLResponse
            #expect(http?.statusCode == 200)
            #expect(http?.value(forHTTPHeaderField: "Content-Type") == "image/png")
            #expect(data.count == 4)
        }
    }

    @Test func backgroundRejectsTraversalAndBadNames() async throws {
        try await withServer { port, _, root in
            // a real secret-ish file outside the background dir
            try Data("secret".utf8).write(to: root.appendingPathComponent("config.json.bak.png"))
            #expect(try await status(port, "/background/../config.json.bak.png") == 404)
            #expect(try await status(port, "/background/%2e%2e%2fconfig.json.bak.png") == 404)
            #expect(try await status(port, "/background/.hidden.png") == 404)
            #expect(try await status(port, "/background/wall.txt") == 404)     // extension not allowed
            #expect(try await status(port, "/background/missing.png") == 404)  // absent file
        }
    }

    @Test func backgroundRejectsSymlinkEscape() async throws {
        try await withServer { port, _, root in
            let outside = root.appendingPathComponent("outside.png")
            try Data("outside".utf8).write(to: outside)
            try FileManager.default.createSymbolicLink(
                at: root.appendingPathComponent("background/link.png"),
                withDestinationURL: outside)
            #expect(try await status(port, "/background/link.png") == 404)
        }
    }

    /// A hard link makes any file the user can read look like a background image.
    @Test func backgroundRejectsHardLinks() async throws {
        try await withServer { port, _, root in
            let other = root.appendingPathComponent("config.json.bak.png")
            try Data("secret".utf8).write(to: other)
            #expect(link(other.path, root.appendingPathComponent("background/x.png").path) == 0)
            #expect(try await status(port, "/background/x.png") == 404)
        }
    }

    /// The file is opened without following a symlink, so even one that stays inside the folder
    /// is refused: nothing between the check and the read can swap the target.
    @Test func backgroundRefusesSymlinksEvenWithinTheFolder() async throws {
        try await withServer { port, _, root in
            try Data("inside".utf8).write(to: root.appendingPathComponent("background/real.png"))
            try FileManager.default.createSymbolicLink(
                at: root.appendingPathComponent("background/alias.png"),
                withDestinationURL: root.appendingPathComponent("background/real.png"))
            #expect(try await status(port, "/background/real.png") == 200)
            #expect(try await status(port, "/background/alias.png") == 404)
        }
    }

    /// Only a regular file of sane size is read: a FIFO would block the read forever, and an
    /// enormous file would be loaded whole into memory.
    @Test func backgroundRefusesNonRegularAndOversizeFiles() async throws {
        try await withServer { port, _, root in
            let background = root.appendingPathComponent("background")
            #expect(mkfifo(background.appendingPathComponent("pipe.png").path, 0o600) == 0)
            let big = background.appendingPathComponent("big.png")
            #expect(FileManager.default.createFile(atPath: big.path, contents: nil))
            let handle = try FileHandle(forWritingTo: big)
            try handle.truncate(atOffset: UInt64(50 * 1024 * 1024 + 1))   // sparse: costs no disk
            try handle.close()
            try Data("ok".utf8).write(to: background.appendingPathComponent("ok.png"))
            #expect(try await status(port, "/background/ok.png") == 200)
            #expect(try await status(port, "/background/pipe.png") == 404)
            #expect(try await status(port, "/background/big.png") == 404)
        }
    }

    // MARK: HTTP authority and browser-origin security

    @Test func malformedAuthoritiesAreRejectedOnTheWire() async throws {
        try await withServer { port, _, _ in
            for host in [nil, "", "127.0.0.1", "127.0.0.1:1", "127.0.0.1:\(port).evil",
                         "localhost.evil:\(port)", "127.0.0.1:\(port), attacker.example"] as [String?] {
                let header = host.map { "Host: \($0)\r\n" } ?? ""
                let response = try await rawHTTPHeaders(port: port,
                    request: "GET /api/status HTTP/1.1\r\n\(header)Connection: close\r\n\r\n")
                #expect(response.hasPrefix("HTTP/1.1 403"), "Host: \(host ?? "absent")")
            }
            for host in ["127.0.0.1:\(port)", "localhost:\(port)"] {
                let response = try await rawHTTPHeaders(port: port,
                    request: "GET /api/status HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n\r\n")
                #expect(response.hasPrefix("HTTP/1.1 200"))
            }
        }
    }

    @Test func foreignAuthorityCannotReachAnyRoute() async throws {
        try await withServer { port, _, _ in
            for path in ["/", "/admin", "/docs", "/api/config", "/api/widgets",
                         "/dashboard/missing.js", "/widgets/com.vardek.clock/index.html",
                         "/ws", "/does-not-exist"] {
                var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
                request.setValue("attacker.example:\(port)", forHTTPHeaderField: "Host")
                request.setValue("http://attacker.example:\(port)", forHTTPHeaderField: "Origin")
                request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
                let (_, response) = try await URLSession.shared.data(for: request)
                #expect((response as? HTTPURLResponse)?.statusCode == 403, "path: \(path)")
            }
        }
    }

    @Test func hostileOriginsCannotReachSensitiveRoutesWithRelay() async throws {
        try await withServer { port, store, _ in
            let before = try store.currentJSON()
            let routes = [("PUT", "/api/config"), ("POST", "/api/proxy"),
                          ("GET", "/api/secrets/test"), ("PUT", "/api/secrets/test/key"),
                          ("DELETE", "/api/secrets/test/key"), ("POST", "/api/widget-actions/com.vardek.macro-pad/missing/run"),
                          ("GET", "/api/config"), ("GET", "/API/config"),
                          ("GET", "/Api/secrets/test"), ("GET", "/WS")]
            for origin in ["null", "http://attacker.example", "http://127.0.0.1:1"] {
                for (method, path) in routes {
                    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
                    request.httpMethod = method
                    request.setValue(origin, forHTTPHeaderField: "Origin")
                    request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
                    if method == "PUT" || method == "POST" { request.httpBody = Data("{}".utf8) }
                    let (_, response) = try await URLSession.shared.data(for: request)
                    #expect((response as? HTTPURLResponse)?.statusCode == 403, "\(method) \(path), \(origin)")
                }
            }
            #expect(try store.currentJSON() == before)
        }
    }

    @Test func approvedAuthoritiesAndOriginsPreserveConfigWrites() async throws {
        try await withServer { port, store, _ in
            for host in ["127.0.0.1:\(port)", "localhost:\(port)"] {
                for origin in [nil, "http://\(host)"] as [String?] {
                    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/config")!)
                    request.httpMethod = "PUT"
                    request.setValue(host, forHTTPHeaderField: "Host")
                    if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
                    request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
                    request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
                    request.httpBody = try store.currentJSON()
                    let (_, response) = try await URLSession.shared.data(for: request)
                    #expect((response as? HTTPURLResponse)?.statusCode == 204)
                }
            }
        }
    }

    @Test func hostileOriginCannotExecuteConfiguredAction() async throws {
        let log = ArgvLog()
        try await withServer(actionRunner: ActionRunner(exec: { log.record($0, $1) })) { port, store, _ in
            try installAction(store)
            var request = try await actionRequest(port, "calc")
            request.setValue("http://attacker.example", forHTTPHeaderField: "Origin")
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 403)
            #expect(log.calls.isEmpty)
            #expect(try await postAction(port, "calc") == 204)
            #expect(log.calls.count == 1)
        }
    }

    @Test func trustedDocumentsCannotBeFramedButWidgetSDKStillLoads() async throws {
        try await withServer { port, _, root in
            try Data("// test sdk".utf8).write(to: root.appendingPathComponent("dashboard/vardek.js"))
            for path in ["/", "/admin", "/docs"] {
                let (_, response) = try await URLSession.shared.data(
                    from: URL(string: "http://127.0.0.1:\(port)\(path)")!)
                let http = try #require(response as? HTTPURLResponse)
                #expect(http.statusCode == 200)
                let policy = try #require(http.value(forHTTPHeaderField: "Content-Security-Policy"))
                #expect(policy == RequestSecurityHandler.trustedDocumentPolicy(framesWidgets: path == "/"))
                #expect(policy.contains("script-src 'self';") && policy.contains("frame-ancestors 'none'"))
                #expect(policy.contains(path == "/" ? "frame-src vardek-widget:" : "frame-src 'none'"))
            }
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/vardek.js")!)
            request.setValue("null", forHTTPHeaderField: "Origin")
            let (_, response) = try await URLSession.shared.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 200)
            #expect(http.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == "*")
        }
    }

    // MARK: Help pages, Origin and body limits

    /// A source checkout has the Help pages in docs-public; an app bundle has them in "MD files".
    @Test func helpPagesLoadFromASourceCheckout() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-help-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for (folder, name) in [("docs-public", "Source"), ("MD files", "Bundle")] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
            try Data("# X".utf8).write(to: root.appendingPathComponent("\(folder)/\(name).md"))
            #expect(TrustedUIAssets(root: root).docNames == [name])
        }
    }

    // The /ws handshake is gated by Origin — widgets (Origin "null") and
    // cross-site pages are rejected; same-origin and absent-Origin pass.
    private func wsHandshake(_ port: UInt16, origin: String?) async throws -> Int {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/ws")!)
        request.setValue("websocket", forHTTPHeaderField: "Upgrade")
        request.setValue("upgrade", forHTTPHeaderField: "Connection")
        request.setValue("dGhlIHNhbXBsZSBub25jZQ==", forHTTPHeaderField: "Sec-WebSocket-Key")
        request.setValue("13", forHTTPHeaderField: "Sec-WebSocket-Version")
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        let (_, response) = try await URLSession.shared.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? -1
    }

    @Test func wsRejectsForeignOrigins() async throws {
        try await withServer { port, _, _ in
            let widget = try await wsHandshake(port, origin: "null")          // sandboxed widget
            let crossSite = try await wsHandshake(port, origin: "http://evil.example")
            let sameOrigin = try await wsHandshake(port, origin: "http://127.0.0.1:\(port)")
            let absent = try await wsHandshake(port, origin: nil)             // non-browser client
            #expect(widget == 403)
            #expect(crossSite == 403)
            #expect(sameOrigin != 403)
            #expect(absent != 403)
        }
    }

    @Test func putConfigRejectsOversizeBody() async throws {
        // Bodies over 1 MB → 413 before decode.
        try await withServer { port, _, _ in
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/config")!)
            request.httpMethod = "PUT"
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            request.httpBody = Data(count: DaemonServer.maxBodyBytes + 1)
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 413)
            // without the marker the body is never read: 403, not 413
            request.setValue(nil, forHTTPHeaderField: "X-Vardek-Admin")
            let (_, denied) = try await URLSession.shared.data(for: request)
            #expect((denied as? HTTPURLResponse)?.statusCode == 403)
        }
    }

    @Test func hostOriginSanitizesCSP() {
        // Only bare host[:port] is accepted; injection attempts → nil.
        #expect(WidgetFileHandler.hostOrigin("127.0.0.1:8137") == "http://127.0.0.1:8137")
        #expect(WidgetFileHandler.hostOrigin("edge.local") == "http://edge.local")
        #expect(WidgetFileHandler.hostOrigin("x; script-src *") == nil)   // directive injection
        #expect(WidgetFileHandler.hostOrigin("x y") == nil)              // space
        #expect(WidgetFileHandler.hostOrigin("") == nil)
    }

    // MARK: Actions route (Phase 9)

    private final class ArgvLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(String, [String])] = []
        var calls: [(String, [String])] { lock.lock(); defer { lock.unlock() }; return _calls }
        func record(_ exe: String, _ args: [String]) { lock.lock(); _calls.append((exe, args)); lock.unlock() }
    }

    /// The placement actions run from: an enabled macro-pad instance that lists no actions (= all).
    private static let macroPad = EdgeConfig.WidgetInstance(
        widgetId: "com.vardek.macro-pad", instanceId: "pad-1", enabled: true,
        slot: EdgeConfig.Slot(col: 4, row: 0, cols: 2, rows: 1), settings: [:])

    private func installAction(_ store: ConfigStore) throws {
        var config = EdgeConfig.default
        config.widgets.append(Self.macroPad)
        config.actions = [EdgeConfig.ActionSpec(
            id: "calc", label: "Calculator", type: "open",
            command: "/System/Applications/Calculator.app")]
        _ = try store.replace(withJSON: JSONEncoder().encode(config))
    }

    /// A widget-actions request exactly as the dashboard runtime sends it for the macro-pad.
    private func actionRequest(_ port: UInt16, _ id: String, relay: Bool = true) async throws -> URLRequest {
        let (data, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/api/widgets")!)
        let widgets = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["widgets"] as? [[String: Any]] ?? []
        let installation = widgets.first { ($0["id"] as? String) == "com.vardek.macro-pad" }?["installationID"] as? String ?? ""
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/widget-actions/com.vardek.macro-pad/\(id)/run")!)
        request.httpMethod = "POST"
        if relay { request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay") }
        request.setValue(installation, forHTTPHeaderField: "X-Vardek-Installation")
        request.setValue("pad-1", forHTTPHeaderField: "X-Vardek-Instance")
        return request
    }

    private func postAction(_ port: UInt16, _ id: String, relay: Bool = true) async throws -> Int {
        let (_, response) = try await URLSession.shared.data(for: try await actionRequest(port, id, relay: relay))
        return (response as? HTTPURLResponse)?.statusCode ?? -1
    }

    @Test func actionRunExecutesConfiguredCommand() async throws {
        let log = ArgvLog()
        try await withServer(actionRunner: ActionRunner(exec: { log.record($0, $1) })) { port, store, _ in
            try installAction(store)
            #expect(try await postAction(port, "calc") == 204)
            #expect(log.calls.count == 1)
            #expect(log.calls[0].0 == "/usr/bin/open")
            #expect(log.calls[0].1 == ["/System/Applications/Calculator.app"])
        }
    }

    @Test func actionRunGatesAndRejects() async throws {
        let log = ArgvLog()
        try await withServer(actionRunner: ActionRunner(exec: { log.record($0, $1) })) { port, store, _ in
            try installAction(store)
            #expect(try await postAction(port, "calc", relay: false) == 403)  // relay gate
            #expect(try await postAction(port, "unknown") == 404)             // unknown id
            #expect(try await postAction(port, "%2F..%2Fetc") == 400)         // invalid ident
            #expect(log.calls.isEmpty)
        }
    }

    @Test func actionLaunchFailureIs500AndReleasesSlot() async throws {
        let runner = ActionRunner(launch: { _, _, _, _ in throw CocoaError(.fileNoSuchFile) })
        try await withServer(actionRunner: runner) { port, store, _ in
            try installAction(store)
            #expect(try await postAction(port, "calc") == 500)
            #expect(try await postAction(port, "calc") == 500)
            #expect(runner.runningCount == 0)
        }
    }

    @Test func actionResultHTTPMapping() {
        #expect(DaemonServer.actionResponse(.started).statusCode == .noContent)
        #expect(DaemonServer.actionResponse(.busy).statusCode.code == 429)
        #expect(DaemonServer.actionResponse(.launchFailed).statusCode == .internalServerError)
        #expect(DaemonServer.actionResponse(.invalid).statusCode == .badRequest)
    }

    @Test func actionRunDebounces() async throws {
        let log = ArgvLog()
        // Fixed clock: second hit lands inside the 500 ms window deterministically.
        let fixed = Date()
        try await withServer(actionRunner: ActionRunner(now: { fixed }, exec: { log.record($0, $1) })) { port, store, _ in
            try installAction(store)
            #expect(try await postAction(port, "calc") == 204)
            #expect(try await postAction(port, "calc") == 429)
            #expect(log.calls.count == 1)
        }
    }

    // MARK: Sensors list (Phase 11)

    @Test func sensorsListReturnsInjectedNames() async throws {
        let root = try makeRepoRoot()
        let store = try ConfigStore(url: root.appendingPathComponent("config.json"))
        let library = WidgetLibrary(
            bundledDir: root.appendingPathComponent("widgets"),
            userDir: root.appendingPathComponent("user-widgets"))
        let port = TestPorts.reserve()
        let server = DaemonServer(
            port: port, repoRoot: root, configStore: store,
            hub: SubscriptionHub(), widgetLibrary: library,
            backgroundDir: root.appendingPathComponent("background"),
            sensorNames: { ["PMU tdie1", "PMU tdie2"] })
        let task = Task { try await server.run() }
        try await Task.sleep(nanoseconds: 500_000_000)
        defer { task.cancel() }
        var sensorsRequest = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/sensors")!)
        sensorsRequest.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
        sensorsRequest.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
        let (data, response) = try await URLSession.shared.data(for: sensorsRequest)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["sensors"] as? [String] == ["PMU tdie1", "PMU tdie2"])
        task.cancel()
        _ = try? await task.value
    }

    // MARK: Profiles (Phase 10)

    private func installProfile(_ store: ConfigStore) throws {
        var config = EdgeConfig.default
        config.profiles = [EdgeConfig.Profile(
            name: "night",
            widgets: [EdgeConfig.WidgetInstance(
                widgetId: "com.vardek.clock", instanceId: "clock-night", enabled: true,
                slot: EdgeConfig.Slot(col: 0, row: 0, cols: 8, rows: 2), settings: [:])],
            carousel: EdgeConfig.Carousel(intervalSec: 0))]
        _ = try store.replace(withJSON: JSONEncoder().encode(config))
    }

    @Test func profileActivateCopiesIntoLiveSet() async throws {
        try await withServer { port, store, _ in
            try installProfile(store)
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/profiles/night/activate")!)
            request.httpMethod = "POST"
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 204)
            #expect(store.config.activeProfile == "night")
            #expect(store.config.widgets.map(\.instanceId) == ["clock-night"])
            #expect(store.config.carousel.intervalSec == 0)
            #expect(store.config.profiles.count == 1)   // snapshot itself untouched
        }
    }

    @Test func profileActivateGatesAndRejects() async throws {
        try await withServer { port, store, _ in
            try installProfile(store)
            var noRelay = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/profiles/night/activate")!)
            noRelay.httpMethod = "POST"
            let (_, denied) = try await URLSession.shared.data(for: noRelay)
            #expect((denied as? HTTPURLResponse)?.statusCode == 403)
            var unknown = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/profiles/nope/activate")!)
            unknown.httpMethod = "POST"
            unknown.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            unknown.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            let (_, missing) = try await URLSession.shared.data(for: unknown)
            #expect((missing as? HTTPURLResponse)?.statusCode == 404)
            #expect(store.config.activeProfile == nil)
        }
    }

    @Test func profileActionTypeActivates() async throws {
        try await withServer { port, store, _ in
            var config = EdgeConfig.default
            config.widgets.append(Self.macroPad)
            config.profiles = [EdgeConfig.Profile(
                name: "day", widgets: [], carousel: EdgeConfig.Carousel(intervalSec: 15))]
            config.actions = [EdgeConfig.ActionSpec(
                id: "go-day", label: "Day", type: "profile", command: "day")]
            _ = try store.replace(withJSON: JSONEncoder().encode(config))
            #expect(try await postAction(port, "go-day") == 204)
            #expect(store.config.activeProfile == "day")
            #expect(store.config.carousel.intervalSec == 15)
        }
    }

    @Test func backgroundRevealRequiresRelayHeader() async throws {
        let captured = CapturedURL()
        try await withServer(configure: { $0.revealHandler = { captured.value = $0 } }) { port, _, root in
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/background/reveal")!)
            request.httpMethod = "POST"
            let (_, denied) = try await URLSession.shared.data(for: request)
            #expect((denied as? HTTPURLResponse)?.statusCode == 403)
            #expect(captured.value == nil)
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            let (_, relayOnly) = try await URLSession.shared.data(for: request)
            #expect((relayOnly as? HTTPURLResponse)?.statusCode == 403)   // Admin-only, not just relay-gated
            #expect(captured.value == nil)
            request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            let (_, allowed) = try await URLSession.shared.data(for: request)
            #expect((allowed as? HTTPURLResponse)?.statusCode == 204)
            #expect(captured.value?.lastPathComponent == "background")
        }
    }
}

struct TrustedUIAssetsTests {
    @Test func servesSnapshotOnlyAndNeverWalksThePath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-assets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("admin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("MD files/Widgets"), withIntermediateDirectories: true)
        try Data("<html>admin</html>".utf8).write(to: root.appendingPathComponent("admin/index.html"))
        try Data("# X".utf8).write(to: root.appendingPathComponent("MD files/Widgets/My Page.md"))
        try Data("secret".utf8).write(to: root.appendingPathComponent("config.json"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("admin/link.html"),
                                                   withDestinationURL: root.appendingPathComponent("config.json"))
        let assets = TrustedUIAssets(root: root)
        // Changes after startup are invisible.
        try Data("<html>swapped</html>".utf8).write(to: root.appendingPathComponent("admin/index.html"))
        try Data("late".utf8).write(to: root.appendingPathComponent("admin/late.js"))
        #expect(assets.files["admin/index.html"] == Data("<html>admin</html>".utf8))
        #expect(assets.response("admin/late.js").statusCode == .notFound)
        #expect(assets.response("admin/link.html").statusCode == .notFound)
        #expect(assets.response("admin/../config.json").statusCode == .notFound)
        #expect(assets.docNames == ["Widgets/My Page"])
        #expect(assets.response("admin/index.html").headers[.contentType] == "text/html")
    }
}
