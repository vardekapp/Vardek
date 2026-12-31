import Foundation
import Testing
@testable import EdgeDaemonKit

// Unit tests for InMemorySecretStore (protocol behaviour; KeychainSecretStore is acceptance-tested).
@Suite struct SecretStoreTests {
    @Test func setAndGet() throws {
        let store = InMemorySecretStore()
        try store.set(widgetId: "com.test.w", key: "API_KEY", value: "secret123")
        #expect(store.get(widgetId: "com.test.w", key: "API_KEY") == "secret123")
    }

    @Test func getMissingReturnsNil() {
        let store = InMemorySecretStore()
        #expect(store.get(widgetId: "com.test.w", key: "MISSING") == nil)
    }

    @Test func deleteRemovesKey() throws {
        let store = InMemorySecretStore()
        try store.set(widgetId: "com.test.w", key: "K", value: "v")
        try store.delete(widgetId: "com.test.w", key: "K")
        #expect(store.get(widgetId: "com.test.w", key: "K") == nil)
    }

    @Test func deleteNonexistentIsNoOp() throws {
        let store = InMemorySecretStore()
        try store.delete(widgetId: "com.test.w", key: "NOPE")   // must not throw
    }

    @Test func keysReturnsList() throws {
        let store = InMemorySecretStore()
        try store.set(widgetId: "com.test.w", key: "A", value: "1")
        try store.set(widgetId: "com.test.w", key: "B", value: "2")
        let k = store.keys(widgetId: "com.test.w").sorted()
        #expect(k == ["A", "B"])
    }

    @Test func keysIsolatedByWidgetId() throws {
        let store = InMemorySecretStore()
        try store.set(widgetId: "com.test.one", key: "K", value: "v")
        #expect(store.keys(widgetId: "com.test.two").isEmpty)
    }
}

// REST endpoint tests — secrets surface of DaemonServer injected with InMemorySecretStore.
@Suite(.serialized)
struct SecretsEndpointTests {

    private func makeRepoRoot(secretKeys: [String] = ["UNIFI_KEY", "ANOTHER"]) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-secrets-\(UUID().uuidString)")
        for dir in ["dashboard", "admin", "widgets"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try Data("<html>d</html>".utf8).write(to: root.appendingPathComponent("dashboard/index.html"))
        try Data("<html>a</html>".utf8).write(to: root.appendingPathComponent("admin/index.html"))
        // Widget manifest with declared secret keys
        let widget = root.appendingPathComponent("widgets/com.test.widget")
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        let permissions: [String: Any] = ["proxy": [], "secrets": secretKeys]
        let manifest: [String: Any] = [
            "id": "com.test.widget", "name": "Test",
            "permissions": permissions
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: widget.appendingPathComponent("manifest.json"))
        try Data("<html>widget</html>".utf8).write(to: widget.appendingPathComponent("index.html"))
        return root
    }

    private func withSecretsServer<T>(
        secretStore: InMemorySecretStore = InMemorySecretStore(),
        secretKeys: [String] = ["UNIFI_KEY", "ANOTHER"],
        _ body: (UInt16, InMemorySecretStore, String) async throws -> T
    ) async throws -> T {
        let root = try makeRepoRoot(secretKeys: secretKeys)
        let store = try ConfigStore(url: root.appendingPathComponent("config.json"))
        let library = WidgetLibrary(
            bundledDir: root.appendingPathComponent("widgets"),
            userDir: root.appendingPathComponent("user-widgets"))
        let port = TestPorts.reserve()
        let server = DaemonServer(
            port: port, repoRoot: root, configStore: store,
            hub: SubscriptionHub(), widgetLibrary: library,
            secretStore: secretStore)
        let task = Task { try await server.run() }
        try await Task.sleep(nanoseconds: 500_000_000)
        do {
            let installationID = try #require(library.entry(id: "com.test.widget")?.installationID)
            let result = try await body(port, secretStore, installationID)
            task.cancel(); _ = try? await task.value
            return result
        } catch {
            task.cancel(); _ = try? await task.value
            throw error
        }
    }

    // GET returns declared keys with set:false when nothing stored
    @Test func getListsDeclaredKeysUnset() async throws {
        try await withSecretsServer { port, _, installationID in
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.test.widget")!)
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            req.setValue(installationID, forHTTPHeaderField: "X-Vardek-Installation")
            let (data, response) = try await URLSession.shared.data(for: req)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let keys = try #require(obj["keys"] as? [[String: Any]])
            #expect(keys.count == 2)
            for entry in keys {
                #expect(entry["set"] as? Bool == false)
                #expect(entry["key"] is String)
            }
        }
    }

    // CRITICAL: GET response must never include a value field
    @Test func getResponseContainsNoValueField() async throws {
        try await withSecretsServer { port, store, installationID in
            try store.set(widgetId: "com.test.widget", key: "UNIFI_KEY", value: "supersecret")
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.test.widget")!)
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            req.setValue(installationID, forHTTPHeaderField: "X-Vardek-Installation")
            let (data, response) = try await URLSession.shared.data(for: req)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            let json = String(decoding: data, as: UTF8.self)
            // Must not contain the actual secret value
            #expect(!json.contains("supersecret"))
            // Must not contain a "value" field at all
            #expect(!json.contains("\"value\""))
        }
    }

    // PUT then GET shows set:true
    @Test func putThenGetShowsSetTrue() async throws {
        try await withSecretsServer { port, _, installationID in
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.test.widget/UNIFI_KEY")!)
            req.httpMethod = "PUT"
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["value": "mysecret", "installationID": installationID])
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            req.setValue(installationID, forHTTPHeaderField: "X-Vardek-Installation")
            let (_, putResp) = try await URLSession.shared.data(for: req)
            #expect((putResp as? HTTPURLResponse)?.statusCode == 204)

            var getReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.test.widget")!)
            getReq.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            getReq.setValue(installationID, forHTTPHeaderField: "X-Vardek-Installation")
            let (data, _) = try await URLSession.shared.data(for: getReq)
            let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let keys = try #require(obj["keys"] as? [[String: Any]])
            let entry = try #require(keys.first { $0["key"] as? String == "UNIFI_KEY" })
            #expect(entry["set"] as? Bool == true)
        }
    }

    // DELETE then GET shows set:false
    @Test func deleteThenGetShowsSetFalse() async throws {
        try await withSecretsServer { port, store, installationID in
            try store.set(widgetId: "com.test.widget", key: "UNIFI_KEY", value: "v")
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.test.widget/UNIFI_KEY")!)
            req.httpMethod = "DELETE"
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            req.setValue(installationID, forHTTPHeaderField: "X-Vardek-Installation")
            let (_, delResp) = try await URLSession.shared.data(for: req)
            #expect((delResp as? HTTPURLResponse)?.statusCode == 204)

            var getReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.test.widget")!)
            getReq.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            getReq.setValue(installationID, forHTTPHeaderField: "X-Vardek-Installation")
            let (data, _) = try await URLSession.shared.data(for: getReq)
            let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let keys = try #require(obj["keys"] as? [[String: Any]])
            let entry = try #require(keys.first { $0["key"] as? String == "UNIFI_KEY" })
            #expect(entry["set"] as? Bool == false)
        }
    }

    // Charset rejection: bad widget id (contains !) → 400
    @Test func rejectsBadWidgetId() async throws {
        try await withSecretsServer { port, _, installationID in
            // "bad!id" — exclamation mark is outside [A-Za-z0-9_.-], percent-encoded so URL parses
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/bad%21id")!)
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            req.setValue(installationID, forHTTPHeaderField: "X-Vardek-Installation")
            let (_, response) = try await URLSession.shared.data(for: req)
            #expect((response as? HTTPURLResponse)?.statusCode == 400)
        }
    }

    // Charset rejection: bad key → 400
    @Test func rejectsBadKeyOnPut() async throws {
        try await withSecretsServer { port, _, installationID in
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.test.widget/bad%20key")!)
            req.httpMethod = "PUT"
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["value": "v", "installationID": installationID])
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            req.setValue(installationID, forHTTPHeaderField: "X-Vardek-Installation")
            let (_, response) = try await URLSession.shared.data(for: req)
            #expect((response as? HTTPURLResponse)?.statusCode == 400)
        }
    }

    // Charset rejection: bad key → 400 on DELETE
    @Test func rejectsBadKeyOnDelete() async throws {
        try await withSecretsServer { port, _, installationID in
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.test.widget/bad!key")!)
            req.httpMethod = "DELETE"
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            req.setValue(installationID, forHTTPHeaderField: "X-Vardek-Installation")
            let (_, response) = try await URLSession.shared.data(for: req)
            #expect((response as? HTTPURLResponse)?.statusCode == 400)
        }
    }

    @Test func undeclaredSecretKeyCannotBeStored() async throws {
        try await withSecretsServer { port, store, installationID in
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.test.widget/UNDECLARED")!)
            req.httpMethod = "PUT"
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "value": "secret", "installationID": installationID
            ])
            let (_, response) = try await URLSession.shared.data(for: req)
            #expect((response as? HTTPURLResponse)?.statusCode == 403)
            #expect(store.get(widgetId: "com.test.widget", key: "UNDECLARED") == nil)
        }
    }

    // Unknown widgets have no installation or secret namespace to inspect.
    @Test func unknownWidgetReturns404() async throws {
        try await withSecretsServer { port, _, installationID in
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/secrets/com.unknown.widget")!)
            req.setValue("1", forHTTPHeaderField: "X-Vardek-Relay")
            req.setValue(installationID, forHTTPHeaderField: "X-Vardek-Installation")
            let (_, response) = try await URLSession.shared.data(for: req)
            #expect((response as? HTTPURLResponse)?.statusCode == 404)
        }
    }
}
