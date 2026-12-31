import Foundation
import Testing
import FlyingFox
@testable import EdgeDaemonKit

/// Every route that only Admin calls requires the Admin marker (ADR 0005). The marker is a
/// convention enforced by CSP and the main-frame-only bridge, not authentication; what this pins
/// is that no Admin-only route is reachable with the relay header alone, and that the routes the
/// dashboard and widgets rely on stay open.
@Suite struct AdminGateTests {
    /// (method, path) of routes called only by Admin.
    static let adminOnly: [(String, String)] = [
        ("POST", "/api/brightness/set"), ("POST", "/api/power/set"), ("POST", "/api/widgets/rescan"),
        ("POST", "/api/widgets/reveal"), ("POST", "/api/profiles/night/activate"),
        ("POST", "/api/background/reveal"),
        ("GET", "/api/brightness"), ("GET", "/api/power"), ("GET", "/api/update/check"),
        ("GET", "/api/sensors"), ("GET", "/api/system"),
        ("PUT", "/api/config"), ("POST", "/api/widgets/x/approve"),
        ("DELETE", "/api/widgets/x/approval"), ("PUT", "/api/secrets/x/KEY"), ("DELETE", "/api/secrets/x/KEY"),
        ("POST", "/api/widgets/x/mac-access"), ("DELETE", "/api/widgets/x/mac-access"),
    ]

    private func makeHandler() throws -> (any HTTPHandler, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = WidgetLibrary(bundledDir: root.appendingPathComponent("widgets"),
                                    userDir: root.appendingPathComponent("user-widgets"))
        let server = DaemonServer(port: 8137, repoRoot: root,
                                  configStore: try ConfigStore(url: root.appendingPathComponent("config.json")),
                                  hub: SubscriptionHub(), widgetLibrary: library, secretStore: InMemorySecretStore(),
                                  sensorNames: { ["CPU"] })
        return (server.makeHandler(), root)
    }

    private func call(_ handler: any HTTPHandler, _ method: String, _ path: String, headers: [String: String]) async throws -> Int {
        var all: [HTTPHeader: String] = [.host: "localhost:8137"]
        for (name, value) in headers { all[HTTPHeader(name)] = value }
        let request = HTTPRequest(method: HTTPMethod(method), version: .http11, path: path, query: [],
                                  headers: all, body: Data())
        return try await handler.handleRequest(request).statusCode.code
    }

    @Test func adminOnlyRoutesRefuseTheRelayHeaderAlone() async throws {
        let (handler, root) = try makeHandler()
        defer { try? FileManager.default.removeItem(at: root) }
        for (method, path) in Self.adminOnly {
            #expect(try await call(handler, method, path, headers: ["X-Vardek-Relay": "1"]) == 403,
                    Comment(rawValue: "\(method) \(path) relay only"))
            #expect(try await call(handler, method, path, headers: [:]) == 403,
                    Comment(rawValue: "\(method) \(path) no headers"))
            #expect(try await call(handler, method, path, headers: ["X-Vardek-Admin": "1"]) == 403,
                    Comment(rawValue: "\(method) \(path) admin without relay"))
        }
    }

    @Test func routesTheDashboardAndWidgetsUseStayOpen() async throws {
        let (handler, root) = try makeHandler()
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["/api/status", "/api/config", "/api/widgets"] {
            #expect(try await call(handler, "GET", path, headers: [:]) == 200, Comment(rawValue: path))
        }
    }

    @Test func theMarkerOpensTheGateOnSideEffectFreeRoutes() async throws {
        let (handler, root) = try makeHandler()
        defer { try? FileManager.default.removeItem(at: root) }
        let headers = ["X-Vardek-Relay": "1", "X-Vardek-Admin": "1"]
        #expect(try await call(handler, "GET", "/api/sensors", headers: headers) == 200)
        #expect(try await call(handler, "POST", "/api/widgets/rescan", headers: headers) == 204)
        #expect(try await call(handler, "POST", "/api/profiles/missing/activate", headers: headers) == 404)
    }
}
