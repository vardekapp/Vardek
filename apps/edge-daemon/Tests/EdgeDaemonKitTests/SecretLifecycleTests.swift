import Foundation
import Testing
import FlyingFox
@testable import EdgeDaemonKit

/// What happens to a widget installation's saved secrets when its grant ends or its folder goes
/// away (Keychain items are credentials: nothing deletes them silently or without a grace period).
@Suite struct SecretLifecycleTests {
    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(days: Double) { now = now.addingTimeInterval(days * 86_400) }
    }

    /// A secret store whose deletes can be made to fail, like a locked or denied Keychain.
    private final class FlakySecretStore: SecretStoring, @unchecked Sendable {
        let inner = InMemorySecretStore()
        var failDeletes = false
        var deleted: [String] = []
        func get(widgetId: String, key: String) -> String? { inner.get(widgetId: widgetId, key: key) }
        func set(widgetId: String, key: String, value: String) throws { try inner.set(widgetId: widgetId, key: key, value: value) }
        func delete(widgetId: String, key: String) throws {
            if failDeletes { throw CocoaError(.fileWriteNoPermission) }
            deleted.append(key)
            try inner.delete(widgetId: widgetId, key: key)
        }
        func keys(widgetId: String) -> [String] { inner.keys(widgetId: widgetId) }
        func namespaces() -> [String] { inner.namespaces() }
    }

    private struct Fixture {
        let root: URL
        let library: WidgetLibrary
        let approvals: WidgetApprovalStore
        let secrets: FlakySecretStore
        let clock: Clock
        let stateURL: URL
        var user: WidgetLibraryEntry { library.entry(id: "org.example.widget")! }
        func authorization(approvals: WidgetApprovalStore? = nil) -> InstallationAuthorization {
            InstallationAuthorization(library: library, approvals: approvals ?? self.approvals, secrets: secrets,
                                      stateURL: stateURL, now: { [clock] in clock.now })
        }
    }

    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("user/example")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"id":"org.example.widget","name":"Example","permissions":{"proxy":[],"secrets":["KEY"]}}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        try Data("<html>one</html>".utf8).write(to: folder.appendingPathComponent("index.html"))
        let library = WidgetLibrary(bundledDir: root.appendingPathComponent("bundled"), userDir: root.appendingPathComponent("user"))
        return Fixture(root: root, library: library, approvals: try WidgetApprovalStore(), secrets: FlakySecretStore(),
                       clock: Clock(), stateURL: root.appendingPathComponent("state/secret-lifecycle.json"))
    }

    private func digest(_ c: Character) -> String { String(repeating: c, count: 64) }

    // MARK: Revoke

    /// A key from 1.0.28 or earlier that is still waiting to be moved is not listed, but the store
    /// deletes it by name (LegacyKeyMigration).
    @Test func revokeDeletesDeclaredKeysThatAreNotListed() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let auth = f.authorization()
        try auth.approve("org.example.widget", installation: f.user.installationID)
        try auth.revoke("org.example.widget", installation: f.user.installationID)
        #expect(f.secrets.deleted == ["KEY"])
    }

    @Test func aFailedRevokeIsRetriedByNameButNotAfterANewApproval() throws {
        for approvedAgain in [false, true] {
            let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
            let auth = f.authorization(), id = f.user.installationID
            try auth.approve("org.example.widget", installation: id)
            f.secrets.failDeletes = true
            #expect(throws: (any Error).self) { try auth.revoke("org.example.widget", installation: id) }
            f.secrets.failDeletes = false
            if approvedAgain {
                try auth.approve("org.example.widget", installation: id)
                try auth.setSecret("org.example.widget", installation: id, key: "KEY", value: "new")
            }
            auth.sweepSecrets()
            #expect(f.secrets.deleted == (approvedAgain ? [] : ["KEY"]))
            #expect(f.secrets.get(widgetId: f.user.secretNamespace, key: "KEY") == (approvedAgain ? "new" : nil))
        }
    }

    @Test func revokeDeletesTheInstallationsKeysAndNothingElse() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let auth = f.authorization()
        let id = f.user.installationID
        try auth.approve("org.example.widget", installation: id)
        let superseded = "installation.org.example.widget." + digest("a")
        let otherWidget = "installation.org.other.widget." + digest("b")
        try f.secrets.set(widgetId: f.user.secretNamespace, key: "KEY", value: "current")
        try f.secrets.set(widgetId: "org.example.widget", key: "KEY", value: "legacy")
        try f.secrets.set(widgetId: superseded, key: "KEY", value: "old installation")
        try f.secrets.set(widgetId: otherWidget, key: "KEY", value: "another widget")
        try auth.revoke("org.example.widget", installation: id)
        #expect(f.secrets.get(widgetId: f.user.secretNamespace, key: "KEY") == nil)
        #expect(f.secrets.get(widgetId: "org.example.widget", key: "KEY") == "legacy")        // migration flow owns these
        #expect(f.secrets.get(widgetId: superseded, key: "KEY") == "old installation")       // the sweep's job, after a grace period
        #expect(f.secrets.get(widgetId: otherWidget, key: "KEY") == "another widget")
        #expect(!f.approvals.isApproved(widgetID: "org.example.widget", installationID: id))
    }

    @Test func revokeStillDeletesKeysWhenPersistingTheRevokeFails() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let directory = f.root.appendingPathComponent("approvals-dir")
        let approvals = try WidgetApprovalStore(url: directory.appendingPathComponent("approvals.json"))
        let auth = f.authorization(approvals: approvals)
        let id = f.user.installationID
        try auth.approve("org.example.widget", installation: id)
        try f.secrets.set(widgetId: f.user.secretNamespace, key: "KEY", value: "v")
        // From here the approvals file cannot be written: the revoke takes effect in memory only.
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)
        #expect(throws: (any Error).self) { try auth.revoke("org.example.widget", installation: id) }
        #expect(!approvals.isApproved(widgetID: "org.example.widget", installationID: id))
        #expect(f.secrets.get(widgetId: f.user.secretNamespace, key: "KEY") == nil)
    }

    @Test func aFailedKeyDeleteStillRevokesAndIsRetriedLater() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let auth = f.authorization()
        let id = f.user.installationID
        try auth.approve("org.example.widget", installation: id)
        try f.secrets.set(widgetId: f.user.secretNamespace, key: "KEY", value: "v")
        f.secrets.failDeletes = true
        do { try auth.revoke("org.example.widget", installation: id); Issue.record("expected a failure") }
        catch let r as HTTPRejection { #expect(r.status.code == 500) }
        #expect(!f.approvals.isApproved(widgetID: "org.example.widget", installationID: id))   // grant gone regardless
        #expect(f.secrets.get(widgetId: f.user.secretNamespace, key: "KEY") == "v")           // key survived the failure
        // Keychain recovers; a fresh process (same state file) finishes the job at its next sweep,
        // even though the installation is still on disk and so is not an orphan.
        f.secrets.failDeletes = false
        f.authorization().sweepSecrets()
        #expect(f.secrets.get(widgetId: f.user.secretNamespace, key: "KEY") == nil)
    }

    /// The grant is already gone when a key delete fails, so the route must still tell dashboards:
    /// otherwise a mounted frame of the revoked widget keeps running until the next reload.
    @Test func aFailedKeyDeleteStillBroadcastsWidgetsOverHTTP() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let hub = SubscriptionHub()
        let server = DaemonServer(port: 8137, repoRoot: f.root,
                                  configStore: try ConfigStore(url: f.root.appendingPathComponent("config.json")),
                                  hub: hub, widgetLibrary: f.library, secretStore: f.secrets,
                                  approvalStore: f.approvals)
        let id = f.user.installationID
        try f.approvals.approve(widgetID: "org.example.widget", installationID: id)
        try f.secrets.set(widgetId: f.user.secretNamespace, key: "KEY", value: "v")
        f.secrets.failDeletes = true

        actor Inbox { var messages: [String] = []; func add(_ m: String) { messages.append(m) } }
        let inbox = Inbox()
        let client = UUID()
        await hub.register(client) { await inbox.add($0) }
        await hub.subscribe(client, channels: ["widgets"])

        let request = HTTPRequest(method: .DELETE, version: .http11, path: "/api/widgets/org.example.widget/approval",
                                  query: [],
                                  headers: [.host: "localhost:8137", HTTPHeader("X-Vardek-Relay"): "1",
                                            HTTPHeader("X-Vardek-Admin"): "1", HTTPHeader("X-Vardek-Installation"): id],
                                  body: Data())
        let response = try await server.makeHandler().handleRequest(request)
        #expect(response.statusCode.code == 500)
        #expect(!f.approvals.isApproved(widgetID: "org.example.widget", installationID: id))
        #expect(await inbox.messages.count == 1)
        #expect(await inbox.messages.first?.contains("widgets") == true)
    }

    // MARK: Sweep

    @Test func sweepDeletesAnOrphanOnlyAfterTheGracePeriod() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let auth = f.authorization()
        let orphan = "installation.org.gone.widget." + digest("c")
        try f.secrets.set(widgetId: orphan, key: "KEY", value: "v")
        auth.sweepSecrets()                                   // first sighting: recorded, not deleted
        #expect(f.secrets.get(widgetId: orphan, key: "KEY") == "v")
        f.clock.advance(days: 6.9)
        auth.sweepSecrets()
        #expect(f.secrets.get(widgetId: orphan, key: "KEY") == "v")
        f.clock.advance(days: 0.2)                            // past 7 days since the first sighting
        auth.sweepSecrets()
        #expect(f.secrets.get(widgetId: orphan, key: "KEY") == nil)
    }

    @Test func sweepNeverTouchesLiveInstallationsLegacyKeysOrOtherNamespaces() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let auth = f.authorization()
        let malformed = "installation.org.gone.widget.not-a-digest"
        try f.secrets.set(widgetId: f.user.secretNamespace, key: "KEY", value: "live")
        try f.secrets.set(widgetId: "org.example.widget", key: "KEY", value: "legacy")
        try f.secrets.set(widgetId: "org.gone.widget", key: "KEY", value: "legacy of a removed widget")
        try f.secrets.set(widgetId: malformed, key: "KEY", value: "malformed")
        auth.sweepSecrets()
        f.clock.advance(days: 60)
        auth.sweepSecrets()
        #expect(f.secrets.get(widgetId: f.user.secretNamespace, key: "KEY") == "live")
        #expect(f.secrets.get(widgetId: "org.example.widget", key: "KEY") == "legacy")
        #expect(f.secrets.get(widgetId: "org.gone.widget", key: "KEY") == "legacy of a removed widget")
        #expect(f.secrets.get(widgetId: malformed, key: "KEY") == "malformed")
    }

    @Test func anInstallationThatReturnsIsNotDeleted() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let auth = f.authorization()
        let original = f.user
        try f.secrets.set(widgetId: original.secretNamespace, key: "KEY", value: "v")
        let page = original.folder.appendingPathComponent("index.html")
        try Data("<html>two</html>".utf8).write(to: page)
        f.library.rescan()                                    // the original installation is now absent
        auth.sweepSecrets()
        f.clock.advance(days: 5)
        try Data("<html>one</html>".utf8).write(to: page)
        f.library.rescan()                                    // ...and is back
        auth.sweepSecrets()                                   // present again: its record is cleared
        f.clock.advance(days: 30)
        auth.sweepSecrets()
        #expect(f.secrets.get(widgetId: original.secretNamespace, key: "KEY") == "v")
    }

    @Test func theGraceClockSurvivesARestart() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let orphan = "installation.org.gone.widget." + digest("d")
        try f.secrets.set(widgetId: orphan, key: "KEY", value: "v")
        f.authorization().sweepSecrets()
        f.clock.advance(days: 8)
        f.authorization().sweepSecrets()                      // a different instance, same state file
        #expect(f.secrets.get(widgetId: orphan, key: "KEY") == nil)
    }

    @Test func anUnreadableStateFileDelaysDeletionInsteadOfBlockingLaunch() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try FileManager.default.createDirectory(at: f.stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: f.stateURL)
        let orphan = "installation.org.gone.widget." + digest("e")
        try f.secrets.set(widgetId: orphan, key: "KEY", value: "v")
        f.authorization().sweepSecrets()
        f.clock.advance(days: 30)
        #expect(f.secrets.get(widgetId: orphan, key: "KEY") == "v")   // started over: first sighting again
    }
}
