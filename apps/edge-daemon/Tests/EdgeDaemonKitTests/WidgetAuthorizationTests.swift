import Foundation
import FlyingFox
import Testing
@testable import EdgeDaemonKit

@Suite struct WidgetAuthorizationTests {
    private func fixture() throws -> (URL, WidgetLibrary, ConfigStore, InMemorySecretStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("user/example")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"id":"org.example.widget","name":"Example","permissions":{"proxy":["https://example.com/**"],"secrets":["KEY"]}}"#.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        try Data("<html>original</html>".utf8).write(to: folder.appendingPathComponent("index.html"))
        let library = WidgetLibrary(bundledDir: root.appendingPathComponent("bundled"), userDir: root.appendingPathComponent("user"))
        return (root, library, try ConfigStore(url: root.appendingPathComponent("config.json")), InMemorySecretStore())
    }

    private func request(_ path: String, method: HTTPMethod = .GET, headers: [HTTPHeader: String] = [:], body: [String: String] = [:]) throws -> HTTPRequest {
        var all: [HTTPHeader: String] = [.host: "localhost:8137", HTTPHeader("X-Vardek-Relay"): "1"]
        all.merge(headers) { _, new in new }
        return HTTPRequest(method: method, version: .http11, path: path, query: [], headers: all, body: try JSONEncoder().encode(body))
    }

    /// The only route that runs an action is widget-actions, bound to the macro-pad placement.
    /// There is no separate "Admin runs an action" endpoint: nothing called it, and a route that
    /// runs owner-authored commands with no caller is attack surface for no benefit.
    @Test func noAdminEndpointRunsActions() async throws {
        let (root, library, config, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var value = config.config
        value.actions = [.init(id: "example", label: "Example", type: "shell", command: "never execute")]
        try config.replace(with: value)
        let log = ScriptLog()
        let server = DaemonServer(port: 8137, repoRoot: root, configStore: config, hub: SubscriptionHub(), widgetLibrary: library, secretStore: secrets, actionRunner: ActionRunner(exec: { _, args in log.append(args.joined(separator: " ")) }))
        let handler = server.makeHandler()
        for headers in [[:], [HTTPHeader("X-Vardek-Admin"): "1"]] as [[HTTPHeader: String]] {
            // no route matches: the handler throws and the real server answers 404
            await #expect(throws: HTTPUnhandledError.self) {
                try await handler.handleRequest(self.request("/api/actions/example/run", method: .POST, headers: headers))
            }
        }
        #expect(log.scripts.isEmpty)
    }

    @Test func unversionedWidgetCannotReadLegacySecretStatus() async throws {
        let (root, library, config, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try secrets.set(widgetId: "org.example.widget", key: "KEY", value: "legacy-value")
        let server = DaemonServer(port: 8137, repoRoot: root, configStore: config, hub: SubscriptionHub(), widgetLibrary: library, secretStore: secrets)
        let result = try await server.makeHandler().handleRequest(request("/api/secrets/org.example.widget"))
        #expect(result.statusCode.code == 409)
    }
    @Test func approvingAnInstallationDeletesSupersededInstallationKeys() async throws {
        let (root, library, config, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let approvals = try WidgetApprovalStore(url: root.appendingPathComponent("approvals.json"))
        let entry = try #require(library.entry(id: "org.example.widget"))
        let old = "installation.org.example.widget." + String(repeating: "a", count: 64)
        let sibling = "installation.org.example.widget.extra." + String(repeating: "b", count: 64)
        try secrets.set(widgetId: old, key: "KEY", value: "stale")                      // superseded: delete
        try secrets.set(widgetId: entry.secretNamespace, key: "KEY", value: "current")  // current: keep
        try secrets.set(widgetId: "org.example.widget", key: "KEY", value: "legacy")    // legacy: keep
        try secrets.set(widgetId: sibling, key: "KEY", value: "other widget")           // other id: keep
        let server = DaemonServer(port: 8137, repoRoot: root, configStore: config, hub: SubscriptionHub(),
                                  widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
        let admin: [HTTPHeader: String] = [HTTPHeader("X-Vardek-Admin"): "1", HTTPHeader("X-Vardek-Installation"): entry.installationID]
        let approve = try await server.makeHandler().handleRequest(request("/api/widgets/org.example.widget/approve",
            method: .POST, headers: admin, body: ["installationID": entry.installationID]))
        #expect(approve.statusCode.code == 204)
        #expect(secrets.keys(widgetId: old).isEmpty)
        #expect(secrets.get(widgetId: entry.secretNamespace, key: "KEY") == "current")
        #expect(secrets.get(widgetId: "org.example.widget", key: "KEY") == "legacy")
        #expect(secrets.get(widgetId: sibling, key: "KEY") == "other widget")
    }

    @Test func approvalMigrationAndRevocationFailClosed() async throws {
        let (root, library, config, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let approvals = try WidgetApprovalStore(url: root.appendingPathComponent("approvals.json"))
        let entry = try #require(library.entry(id: "org.example.widget"))
        let admin: [HTTPHeader: String] = [HTTPHeader("X-Vardek-Admin"): "1", HTTPHeader("X-Vardek-Installation"): entry.installationID]
        let frame: [HTTPHeader: String] = [HTTPHeader("X-Vardek-Installation"): entry.installationID]
        let server = DaemonServer(port: 8137, repoRoot: root, configStore: config, hub: SubscriptionHub(), widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
        let handler = server.makeHandler()
        try secrets.set(widgetId: entry.manifest.id, key: "KEY", value: "legacy-value")
        let denied = try await handler.handleRequest(request("/api/secrets/org.example.widget", headers: frame))
        #expect(denied.statusCode.code == 403)
        let status = try await handler.handleRequest(request("/api/secrets/org.example.widget", headers: admin))
        #expect(status.statusCode.code == 200)
        let statusData = try await status.bodyData
        let json = try #require(try JSONSerialization.jsonObject(with: statusData) as? [String: Any])
        #expect(json["approved"] as? Bool == false)
        #expect(json["legacyKeys"] as? [String] == ["KEY"])
        #expect(!String(decoding: statusData, as: UTF8.self).contains("legacy-value"))
        let noAdmin = try await handler.handleRequest(request("/api/widgets/org.example.widget/approve", method: .POST, body: ["installationID": entry.installationID]))
        #expect(noAdmin.statusCode.code == 403)
        let stale = try await handler.handleRequest(request("/api/widgets/org.example.widget/approve", method: .POST, headers: admin, body: ["installationID": "stale"]))
        #expect(stale.statusCode.code == 409)
        let approve = try await handler.handleRequest(request("/api/widgets/org.example.widget/approve", method: .POST, headers: admin, body: ["installationID": entry.installationID]))
        #expect(approve.statusCode.code == 204)
        #expect(try WidgetApprovalStore(url: root.appendingPathComponent("approvals.json")).isApproved(widgetID: entry.manifest.id, installationID: entry.installationID))
        // Approval alone does not silently adopt the legacy key; cancellation is safe.
        #expect(secrets.get(widgetId: entry.secretNamespace, key: "KEY") == nil)
        let migration = try await handler.handleRequest(request("/api/widgets/org.example.widget/migrate-secrets", method: .POST, headers: admin, body: ["installationID": entry.installationID]))
        #expect(migration.statusCode.code == 204)
        #expect(secrets.get(widgetId: entry.secretNamespace, key: "KEY") == "legacy-value")
        #expect(secrets.get(widgetId: entry.manifest.id, key: "KEY") == "legacy-value")
        let statusAfter = try await handler.handleRequest(request("/api/secrets/org.example.widget", headers: frame))
        #expect(statusAfter.statusCode.code == 200)
        #expect(!String(decoding: try await statusAfter.bodyData, as: UTF8.self).contains("legacy-value"))
        let undeclared = try await handler.handleRequest(request("/api/secrets/org.example.widget/OTHER", method: .PUT, headers: admin, body: ["installationID": entry.installationID, "value": "x"]))
        #expect(undeclared.statusCode.code == 403)
        let revoke = try await handler.handleRequest(request("/api/widgets/org.example.widget/approval", method: .DELETE, headers: admin))
        #expect(revoke.statusCode.code == 204)
        let afterRevoke = try await handler.handleRequest(request("/api/secrets/org.example.widget", headers: frame))
        #expect(afterRevoke.statusCode.code == 403)
        // Revoking ends the installation's keys; the legacy (raw widget id) record is left for the
        // explicit migration flow.
        #expect(secrets.get(widgetId: entry.secretNamespace, key: "KEY") == nil)
        #expect(secrets.get(widgetId: entry.manifest.id, key: "KEY") == "legacy-value")
    }

    @Test func replacedContentRejectsOldFrameAndOldApproval() async throws {
        let (root, library, config, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let approvals = try WidgetApprovalStore()
        let old = try #require(library.entry(id: "org.example.widget"))
        try approvals.approve(widgetID: old.manifest.id, installationID: old.installationID)
        try secrets.set(widgetId: old.secretNamespace, key: "KEY", value: "old-value")
        try Data("<html>changed</html>".utf8).write(to: root.appendingPathComponent("user/example/index.html"))
        library.rescan()
        let new = try #require(library.entry(id: old.manifest.id))
        #expect(new.installationID != old.installationID)
        let handler = DaemonServer(port: 8137, repoRoot: root, configStore: config, hub: SubscriptionHub(), widgetLibrary: library, secretStore: secrets, approvalStore: approvals).makeHandler()
        let oldHeaders: [HTTPHeader: String] = [HTTPHeader("X-Vardek-Installation"): old.installationID]
        let stale = try await handler.handleRequest(request("/api/secrets/org.example.widget", headers: oldHeaders))
        #expect(stale.statusCode.code == 409)
        let current = try await handler.handleRequest(request("/api/secrets/org.example.widget", headers: [HTTPHeader("X-Vardek-Installation"): new.installationID]))
        #expect(current.statusCode.code == 403)
        let approveOld = try await handler.handleRequest(request("/api/widgets/org.example.widget/approve", method: .POST, headers: [HTTPHeader("X-Vardek-Admin"): "1"], body: ["installationID": old.installationID]))
        #expect(approveOld.statusCode.code == 409)
        #expect(secrets.get(widgetId: new.secretNamespace, key: "KEY") == nil)
    }

    @Test func onlyCurrentBundledMacroPadCanInvokeWidgetActions() async throws {
        let (root, library, config, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("bundled/macro")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"id":"com.vardek.macro-pad","name":"Macro Pad"}"#.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        try Data("<html>macro</html>".utf8).write(to: folder.appendingPathComponent("index.html"))
        library.rescan()
        let macro = try #require(library.entry(id: "com.vardek.macro-pad"))
        let user = try #require(library.entry(id: "org.example.widget"))
        var value = config.config
        value.actions = [.init(id: "example", label: "Example", type: "shell", command: "inert command")]
        value.widgets = [Self.pad("pad-1")]
        try config.replace(with: value)
        let log = ScriptLog()
        let handler = DaemonServer(port: 8137, repoRoot: root, configStore: config, hub: SubscriptionHub(), widgetLibrary: library, secretStore: secrets, actionRunner: ActionRunner(exec: { _, args in log.append(args.joined(separator: " ")) })).makeHandler()
        let denied = try await handler.handleRequest(request("/api/widget-actions/org.example.widget/example/run", method: .POST, headers: [HTTPHeader("X-Vardek-Installation"): user.installationID, HTTPHeader("X-Vardek-Instance"): "pad-1"]))
        #expect(denied.statusCode.code == 403)
        let stale = try await handler.handleRequest(request("/api/widget-actions/com.vardek.macro-pad/example/run", method: .POST, headers: [HTTPHeader("X-Vardek-Installation"): "stale", HTTPHeader("X-Vardek-Instance"): "pad-1"]))
        #expect(stale.statusCode.code == 409)
        #expect(log.scripts.isEmpty)
        let allowed = try await handler.handleRequest(request("/api/widget-actions/com.vardek.macro-pad/example/run", method: .POST, headers: [HTTPHeader("X-Vardek-Installation"): macro.installationID, HTTPHeader("X-Vardek-Instance"): "pad-1"]))
        #expect(allowed.statusCode.code == 204)
        #expect(log.scripts.count == 1)
    }

    /// Secret routes accept only the key names {{secret:KEY}} can inject, not every widget-id character.
    @Test func secretRoutesRefuseKeysTheProxyCannotName() async throws {
        let (root, library, config, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let user = try #require(library.entry(id: "org.example.widget"))
        let handler = DaemonServer(port: 8137, repoRoot: root, configStore: config, hub: SubscriptionHub(), widgetLibrary: library, secretStore: secrets).makeHandler()
        let admin = [HTTPHeader("X-Vardek-Admin"): "1", HTTPHeader("X-Vardek-Installation"): user.installationID]
        for key in ["API-KEY", "api.key", ".hidden"] {
            let result = try await handler.handleRequest(request("/api/secrets/org.example.widget/\(key)", method: .DELETE, headers: admin))
            #expect(result.statusCode.code == 400, Comment(rawValue: key))
        }
        // a valid key name gets past the charset check (and is then refused: the widget is unapproved)
        let valid = try await handler.handleRequest(request("/api/secrets/org.example.widget/KEY", method: .DELETE, headers: admin))
        #expect(valid.statusCode.code == 403)
    }

    private static func pad(_ instanceId: String, page: Int = 0, actions: String? = nil, enabled: Bool = true,
                            widgetId: String = "com.vardek.macro-pad") -> EdgeConfig.WidgetInstance {
        .init(widgetId: widgetId, instanceId: instanceId, enabled: enabled,
              slot: .init(col: 0, row: 0, cols: 1, rows: 1),
              settings: actions.map { ["actions": .string($0)] } ?? [:], page: page)
    }

    /// An action runs only for the placement that sent it: the instance must exist, be enabled,
    /// belong to the macro-pad, and list the action (an empty list means every action).
    @Test func widgetActionsAreBoundToTheCallingPlacement() async throws {
        let (root, library, config, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("bundled/macro")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"id":"com.vardek.macro-pad","name":"Macro Pad"}"#.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        try Data("<html>macro</html>".utf8).write(to: folder.appendingPathComponent("index.html"))
        library.rescan()
        let macro = try #require(library.entry(id: "com.vardek.macro-pad"))
        var value = config.config
        value.actions = [.init(id: "a", label: "A", type: "shell", command: "inert a"),
                         .init(id: "b", label: "B", type: "shell", command: "inert b"),
                         .init(id: "c", label: "C", type: "shell", command: "inert c")]
        value.widgets = [Self.pad("limited", actions: "a"), Self.pad("spaced", page: 1, actions: " b , ,a "),
                         Self.pad("all", page: 2), Self.pad("off", page: 3, enabled: false),
                         Self.pad("other", page: 4, widgetId: "org.example.widget")]
        try config.replace(with: value)
        let log = ScriptLog()
        let handler = DaemonServer(port: 8137, repoRoot: root, configStore: config, hub: SubscriptionHub(), widgetLibrary: library, secretStore: secrets, actionRunner: ActionRunner(exec: { _, args in log.append(args.joined(separator: " ")) })).makeHandler()
        func run(_ action: String, instance: String?) async throws -> Int {
            var headers = [HTTPHeader("X-Vardek-Installation"): macro.installationID]
            if let instance { headers[HTTPHeader("X-Vardek-Instance")] = instance }
            return try await handler.handleRequest(request("/api/widget-actions/com.vardek.macro-pad/\(action)/run", method: .POST, headers: headers)).statusCode.code
        }
        #expect(try await run("a", instance: nil) == 400)
        #expect(try await run("a", instance: "bad/id") == 400)
        #expect(try await run("a", instance: "missing") == 403)
        #expect(try await run("a", instance: "off") == 403)
        #expect(try await run("a", instance: "other") == 403)
        #expect(try await run("b", instance: "limited") == 403)
        #expect(log.scripts.isEmpty)
        #expect(try await run("a", instance: "limited") == 204)
        #expect(try await run("b", instance: "spaced") == 204)
        #expect(try await run("c", instance: "all") == 204)
        #expect(log.scripts.count == 3)
    }

}
