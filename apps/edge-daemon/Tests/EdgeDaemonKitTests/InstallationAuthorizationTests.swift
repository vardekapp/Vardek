import Foundation
import Testing
import FlyingFox
@testable import EdgeDaemonKit

/// The module is exercised directly — no HTTP, no Keychain: the library reads a temp folder, the
/// approval store has no file (in-memory), and secrets are `InMemorySecretStore`.
@Suite struct InstallationAuthorizationTests {
    private struct Fixture {
        let root: URL
        let library: WidgetLibrary
        let approvals: WidgetApprovalStore
        let secrets: InMemorySecretStore
        let auth: InstallationAuthorization
        var user: WidgetLibraryEntry { library.entry(id: "org.example.widget")! }
        var bundled: WidgetLibraryEntry { library.entry(id: "com.vardek.macro-pad")! }
    }

    private func makeFixture(approvals store: WidgetApprovalStore? = nil) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for (dir, manifest) in [("user/example", #"{"id":"org.example.widget","name":"Example","permissions":{"proxy":[],"secrets":["KEY","OTHER"]}}"#),
                                ("bundled/pad", #"{"id":"com.vardek.macro-pad","name":"Pad","permissions":{"proxy":[],"secrets":["PADKEY"]}}"#)] {
            let folder = root.appendingPathComponent(dir)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(manifest.utf8).write(to: folder.appendingPathComponent("manifest.json"))
            try Data("<html></html>".utf8).write(to: folder.appendingPathComponent("index.html"))
        }
        let library = WidgetLibrary(bundledDir: root.appendingPathComponent("bundled"), userDir: root.appendingPathComponent("user"))
        let approvals = try store ?? WidgetApprovalStore()
        let secrets = InMemorySecretStore()
        return Fixture(root: root, library: library, approvals: approvals, secrets: secrets,
                       auth: InstallationAuthorization(library: library, approvals: approvals, secrets: secrets))
    }

    private func rejection(_ body: () throws -> Void) -> (Int, String)? {
        do { try body(); return nil } catch let r as HTTPRejection { return (r.status.code, r.message) } catch { return (-1, "\(error)") }
    }

    @Test func lookupUsesAFixedVocabulary() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(rejection { _ = try f.auth.entry("nope", installation: f.user.installationID) }?.0 == 404)
        #expect(rejection { _ = try f.auth.entry("org.example.widget", installation: "stale") }?.0 == 409)
        #expect(rejection { _ = try f.auth.entry("org.example.widget", installation: nil) }?.0 == 409)
        #expect(try f.auth.entry("org.example.widget", installation: f.user.installationID).manifest.id == "org.example.widget")
    }

    @Test func secretWritesNeedApprovalAndADeclaredKeyAndLandInTheInstallationNamespace() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = f.user.installationID
        #expect(rejection { try f.auth.setSecret("org.example.widget", installation: id, key: "KEY", value: "v") }?.0 == 403)
        try f.auth.approve("org.example.widget", installation: id)
        #expect(rejection { try f.auth.setSecret("org.example.widget", installation: id, key: "UNDECLARED", value: "v") }?.0 == 403)
        try f.auth.setSecret("org.example.widget", installation: id, key: "KEY", value: "v")
        #expect(f.secrets.get(widgetId: f.user.secretNamespace, key: "KEY") == "v")
        #expect(f.secrets.get(widgetId: "org.example.widget", key: "KEY") == nil)   // never the raw widget id
        try f.auth.deleteSecret("org.example.widget", installation: id, key: "KEY")
        #expect(f.secrets.get(widgetId: f.user.secretNamespace, key: "KEY") == nil)
        #expect(rejection { try f.auth.deleteSecret("org.example.widget", installation: "stale", key: "KEY") }?.0 == 409)
    }

    /// A Keychain that does not answer holds up the change that needs it, not the pages that load widgets.
    @Test func readsDoNotWaitForABlockedKeychain() throws {
        final class Blocked: SecretStoring, @unchecked Sendable {
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            func get(widgetId: String, key: String) -> String? { nil }
            func set(widgetId: String, key: String, value: String) throws { entered.signal(); release.wait() }
            func delete(widgetId: String, key: String) throws {}
            func keys(widgetId: String) -> [String] { [] }
            func namespaces() -> [String] { [] }
        }
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let entry = f.user, secrets = Blocked()
        try f.approvals.approve(widgetID: "org.example.widget", installationID: entry.installationID)
        let auth = InstallationAuthorization(library: f.library, approvals: f.approvals, secrets: secrets)
        let written = DispatchSemaphore(value: 0), read = DispatchSemaphore(value: 0), revoked = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? auth.setSecret("org.example.widget", installation: entry.installationID, key: "KEY", value: "v")
            written.signal()
        }
        #expect(secrets.entered.wait(timeout: .now() + 5) == .success)
        DispatchQueue.global().async {
            #expect(auth.isApproved(entry) && f.library.entry(id: "org.example.widget") != nil)
            #expect((try? f.library.libraryJSON(approvalStore: f.approvals)) != nil)
            read.signal()
        }
        #expect(read.wait(timeout: .now() + 5) == .success)
        // Revoking and turning Mac access off count at once, although the change itself has to wait:
        // a key can never be saved for a widget that was just revoked.
        let gate = try auth.gate("org.example.widget", installation: entry.installationID)
        try gate.stillValid()
        DispatchQueue.global().async {
            try? auth.revoke("org.example.widget", installation: entry.installationID)
            revoked.signal()
        }
        for _ in 0..<500 where auth.isApproved(entry) { usleep(10_000) }
        #expect(!auth.isApproved(entry))
        #expect(rejection { try gate.stillValid() }?.0 == 403)
        #expect(revoked.wait(timeout: .now() + 0.1) == .timedOut)
        secrets.release.signal()
        #expect(written.wait(timeout: .now() + 5) == .success && revoked.wait(timeout: .now() + 5) == .success)
        #expect(!auth.isApproved(entry))
        try auth.approve("org.example.widget", installation: entry.installationID)
        #expect(auth.isApproved(entry))   // the old revoke hides nothing any more
    }

    /// Revoke pressed while an older Approve still waits: whichever gets the lock first, access has ended.
    @Test func aGrantThatWaitedDoesNotOutliveALaterRevoke() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = "org.example.widget", installation = f.user.installationID
        let before = f.approvals.endings(of: id)   // the older request was here
        try f.auth.approve(id, installation: installation)
        try f.auth.revoke(id, installation: installation)
        #expect(throws: WidgetApprovalStore.EndedMeanwhile.self) {
            try f.approvals.approve(widgetID: id, installationID: installation, endings: before)
        }
        #expect(!f.approvals.isApproved(widgetID: id, installationID: installation))
        try f.auth.approve(id, installation: installation)   // asked for after the revoke
        let beforeOff = f.approvals.endings(of: id)
        try f.approvals.denyMacAccess(widgetID: id, installationID: installation)
        #expect(throws: WidgetApprovalStore.EndedMeanwhile.self) {
            try f.approvals.allowMacAccess(widgetID: id, installationID: installation, endings: beforeOff)
        }
        #expect(f.approvals.macAccess(widgetID: id, installationID: installation) == nil)
        #expect(f.auth.isApproved(f.user))
    }

    @Test func approveRefusesBundledAndStaleInstallations() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(rejection { try f.auth.approve("com.vardek.macro-pad", installation: f.bundled.installationID) }?.0 == 403)
        #expect(rejection { try f.auth.approve("org.example.widget", installation: "stale") }?.0 == 409)
        #expect(!f.approvals.isApproved(widgetID: "org.example.widget", installationID: f.user.installationID))
    }

    @Test func approveDeletesOnlySupersededInstallationKeys() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let old = "installation.org.example.widget." + String(repeating: "a", count: 64)
        let sibling = "installation.org.example.widget.extra." + String(repeating: "b", count: 64)
        try f.secrets.set(widgetId: old, key: "KEY", value: "stale")
        try f.secrets.set(widgetId: f.user.secretNamespace, key: "KEY", value: "current")
        try f.secrets.set(widgetId: "org.example.widget", key: "KEY", value: "legacy")
        try f.secrets.set(widgetId: sibling, key: "KEY", value: "other widget")
        try f.auth.approve("org.example.widget", installation: f.user.installationID)
        #expect(f.secrets.get(widgetId: old, key: "KEY") == nil)
        #expect(f.secrets.get(widgetId: f.user.secretNamespace, key: "KEY") == "current")
        #expect(f.secrets.get(widgetId: "org.example.widget", key: "KEY") == "legacy")
        #expect(f.secrets.get(widgetId: sibling, key: "KEY") == "other widget")
    }

    @Test func revokeEndsTheGrantAndRefusesBundledAndStale() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = f.user.installationID
        try f.auth.approve("org.example.widget", installation: id)
        #expect(rejection { try f.auth.revoke("org.example.widget", installation: "stale") }?.0 == 409)
        #expect(f.approvals.isApproved(widgetID: "org.example.widget", installationID: id))
        #expect(rejection { try f.auth.revoke("com.vardek.macro-pad", installation: f.bundled.installationID) }?.0 == 403)
        try f.auth.revoke("org.example.widget", installation: id)
        #expect(!f.approvals.isApproved(widgetID: "org.example.widget", installationID: id))
    }

    @Test func legacyMigrationCopiesOnlyDeclaredKeysAndNeverOverwrites() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = f.user.installationID
        try f.secrets.set(widgetId: "org.example.widget", key: "KEY", value: "legacy")
        try f.secrets.set(widgetId: "org.example.widget", key: "OTHER", value: "legacy-other")
        try f.secrets.set(widgetId: "org.example.widget", key: "UNDECLARED", value: "legacy-undeclared")
        #expect(rejection { try f.auth.migrateLegacySecrets("org.example.widget", installation: id) }?.0 == 403)   // not approved
        try f.auth.approve("org.example.widget", installation: id)
        try f.secrets.set(widgetId: f.user.secretNamespace, key: "OTHER", value: "already-set")
        try f.auth.migrateLegacySecrets("org.example.widget", installation: id)
        #expect(f.secrets.get(widgetId: f.user.secretNamespace, key: "KEY") == "legacy")
        #expect(f.secrets.get(widgetId: f.user.secretNamespace, key: "OTHER") == "already-set")
        #expect(f.secrets.get(widgetId: f.user.secretNamespace, key: "UNDECLARED") == nil)
        #expect(rejection { try f.auth.migrateLegacySecrets("com.vardek.macro-pad", installation: f.bundled.installationID) }?.0 == 403)
    }

    /// A Keychain that cannot be read right now (locked, or interaction not allowed) answers like an
    /// empty one through `get`. `lookup` tells the two apart.
    private struct UnreadableKeychain: SecretStoring {
        let inner: InMemorySecretStore
        let unreadableNamespace: String
        func get(widgetId: String, key: String) -> String? {
            widgetId == unreadableNamespace ? nil : inner.get(widgetId: widgetId, key: key)
        }
        func lookup(widgetId: String, key: String) throws -> String? {
            if widgetId == unreadableNamespace { throw KeychainError(status: errSecInteractionNotAllowed) }
            return inner.get(widgetId: widgetId, key: key)
        }
        func set(widgetId: String, key: String, value: String) throws { try inner.set(widgetId: widgetId, key: key, value: value) }
        func delete(widgetId: String, key: String) throws { try inner.delete(widgetId: widgetId, key: key) }
        func keys(widgetId: String) -> [String] { inner.keys(widgetId: widgetId) }
        func namespaces() -> [String] { inner.namespaces() }
    }

    @Test func legacyMigrationNeverOverwritesASecretItCouldNotRead() throws {
        // A failed read used to look like "not set", so migration copied the legacy value over a
        // secret the user had already entered in the installation's own namespace.
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = f.user.installationID
        let namespace = f.user.secretNamespace
        let unreadable = UnreadableKeychain(inner: f.secrets, unreadableNamespace: namespace)
        let auth = InstallationAuthorization(library: f.library, approvals: f.approvals, secrets: unreadable)
        try auth.approve("org.example.widget", installation: id)
        try f.secrets.set(widgetId: namespace, key: "KEY", value: "set-by-the-user")
        try f.secrets.set(widgetId: "org.example.widget", key: "KEY", value: "legacy")

        #expect(throws: (any Error).self) { try auth.migrateLegacySecrets("org.example.widget", installation: id) }
        #expect(f.secrets.get(widgetId: namespace, key: "KEY") == "set-by-the-user")
    }

    @Test func secretStatusRevealsKeyNamesOnlyToApprovedWidgetsAndAdmin() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = f.user.installationID
        try f.secrets.set(widgetId: "org.example.widget", key: "KEY", value: "legacy")
        #expect(rejection { _ = try f.auth.secretStatus("org.example.widget", installation: id, admin: false) }?.0 == 403)
        let admin = try f.auth.secretStatus("org.example.widget", installation: id, admin: true)
        #expect(!admin.approved)
        #expect(admin.legacyKeys == ["KEY"])
        #expect(admin.keys.allSatisfy { !$0.isSet })
        try f.auth.approve("org.example.widget", installation: id)
        try f.auth.setSecret("org.example.widget", installation: id, key: "KEY", value: "v")
        let widget = try f.auth.secretStatus("org.example.widget", installation: id, admin: false)
        #expect(widget.approved)
        #expect(widget.legacyKeys.isEmpty)   // only Admin sees legacy keys
        #expect(widget.keys.first { $0.key == "KEY" }?.isSet == true)
        #expect(widget.keys.first { $0.key == "OTHER" }?.isSet == false)
    }

    // MARK: Gate — for callers that cannot hold a lock across an await (the proxy)

    @Test func gateUsesTheSameVocabularyAsLookup() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(rejection { _ = try f.auth.gate("nope", installation: f.user.installationID) }?.0 == 404)
        #expect(rejection { _ = try f.auth.gate("org.example.widget", installation: "stale") }?.0 == 409)
        #expect(rejection { _ = try f.auth.gate("org.example.widget", installation: f.user.installationID) }?.0 == 403)   // unapproved
        let bundled = try f.auth.gate("com.vardek.macro-pad", installation: f.bundled.installationID)   // bundled needs no approval
        try bundled.stillValid()
    }

    @Test func gateNoticesReplacementRevokeAndReapproval() throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = f.user.installationID
        try f.auth.approve("org.example.widget", installation: id)
        let gate = try f.auth.gate("org.example.widget", installation: id)
        try gate.stillValid()
        // revoke and re-approve the same bytes: a new token, so the old gate is dead
        try f.auth.revoke("org.example.widget", installation: id)
        #expect(rejection { try gate.stillValid() }?.0 == 403)
        try f.auth.approve("org.example.widget", installation: id)
        #expect(rejection { try gate.stillValid() }?.0 == 403)
        // the widget's files change: a different installation, so the old gate is dead
        let fresh = try f.auth.gate("org.example.widget", installation: id)
        try Data("<html>changed</html>".utf8).write(to: f.user.folder.appendingPathComponent("index.html"))
        f.library.rescan()
        #expect(rejection { try fresh.stillValid() }?.0 == 409)
    }

    @Test func errorsOutsideTheVocabularyBecomeAGenericFailure() {
        struct KeychainStatus: Error {}
        #expect(HTTPRejection.response(for: KeychainStatus()).statusCode == .internalServerError)
        #expect(HTTPRejection.response(for: HTTPRejection(.forbidden, "x")).statusCode == .forbidden)
    }

    // MARK: Mac access

    /// Gives the example widget a helper, approves it and turns Mac access on.
    private func grantMacAccess(_ f: Fixture) throws {
        let folder = f.root.appendingPathComponent("user/example")
        try Data(#"{"id":"org.example.widget","name":"Example","permissions":{"proxy":[],"secrets":[],"helper":{"scripts":["a.js"],"every":300}}}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        try Data("one".utf8).write(to: folder.appendingPathComponent("a.js"))
        f.library.rescan()
        try f.auth.approve("org.example.widget", installation: f.user.installationID)
        try f.auth.allowMacAccess("org.example.widget", installation: f.user.installationID)
    }

    private func rescanAndSweep(_ f: Fixture) {
        f.library.rescan()
        f.auth.sweepSecrets()
    }

    @Test(arguments: [false, true])
    func theSameFilesComingBackDoNotBringMacAccessBack(folderDeleted: Bool) throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try grantMacAccess(f)
        let installation = f.user.installationID
        let folder = f.root.appendingPathComponent("user/example")
        let aside = f.root.appendingPathComponent("aside")
        if folderDeleted {
            try FileManager.default.moveItem(at: folder, to: aside)
        } else {
            try Data("two".utf8).write(to: folder.appendingPathComponent("a.js"))
        }
        rescanAndSweep(f)
        if folderDeleted {
            try FileManager.default.moveItem(at: aside, to: folder)
        } else {
            try Data("one".utf8).write(to: folder.appendingPathComponent("a.js"))
        }
        rescanAndSweep(f)
        #expect(f.user.installationID == installation)
        #expect(f.approvals.isApproved(widgetID: "org.example.widget", installationID: installation))
        #expect(f.approvals.macAccess(widgetID: "org.example.widget", installationID: installation) == nil)
        #expect(f.auth.allowedHelpers().isEmpty)
    }

    @Test func aSweepWithNothingChangedKeepsMacAccessAndWritesNothing() throws {
        final class Disk: @unchecked Sendable { var writes = 0 }   // used from this test's thread only
        let disk = Disk()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let f = try makeFixture(approvals: WidgetApprovalStore(url: url, write: {
            disk.writes += 1
            try OwnerOnlyFile.write($0, to: $1)
        }))
        defer { try? FileManager.default.removeItem(at: f.root) }
        try grantMacAccess(f)
        let grant = try #require(f.auth.allowedHelpers().first?.grant)
        let writes = disk.writes
        rescanAndSweep(f)
        #expect(f.auth.allowedHelpers().map(\.grant) == [grant])
        #expect(disk.writes == writes)
    }

    @Test func droppedMacAccessIsSaved() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let f = try makeFixture(approvals: WidgetApprovalStore(url: url))
        defer { try? FileManager.default.removeItem(at: f.root) }
        try grantMacAccess(f)
        let installation = f.user.installationID
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("user/example"))
        rescanAndSweep(f)
        let reopened = try WidgetApprovalStore(url: url)
        #expect(reopened.isApproved(widgetID: "org.example.widget", installationID: installation))
        #expect(reopened.macAccess(widgetID: "org.example.widget", installationID: installation) == nil)
    }
}
