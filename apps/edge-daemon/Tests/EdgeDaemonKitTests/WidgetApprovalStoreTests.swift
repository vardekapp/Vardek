import Foundation
import Testing
@testable import EdgeDaemonKit

struct WidgetApprovalStoreTests {
    @Test func grantsAreBoundToInstallationAndPersistAcrossRestart() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("approvals.json")
        let store = try WidgetApprovalStore(url: url)
        #expect(!store.isApproved(widgetID: "example.test", installationID: "first"))
        try store.approve(widgetID: "example.test", installationID: "first")
        let restarted = try WidgetApprovalStore(url: url)
        #expect(restarted.isApproved(widgetID: "example.test", installationID: "first"))
        #expect(!restarted.isApproved(widgetID: "example.test", installationID: "changed"))
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        try restarted.revoke(widgetID: "example.test")
        #expect(try !WidgetApprovalStore(url: url).isApproved(widgetID: "example.test", installationID: "first"))
    }

    @Test func malformedExistingFileFailsClosed() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("invalid json".utf8).write(to: url)
        #expect(throws: (any Error).self) { try WidgetApprovalStore(url: url) }
    }

    @Test func recordsWithUnreachableIdsAreDroppedNotFatal() throws {
        // A stricter id rule must never stop the daemon from launching: an approval whose id no
        // route can name is unusable, so it is dropped and the rest are kept.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("approvals.json")
        let token = UUID().uuidString
        let json = #"{"example.test":{"installationID":"first","token":"\#(token)"},".hidden":{"installationID":"first","token":"\#(token)"},"bad id":{"installationID":"first","token":"\#(token)"}}"#
        try Data(json.utf8).write(to: url)
        let store = try WidgetApprovalStore(url: url)
        #expect(store.isApproved(widgetID: "example.test", installationID: "first"))
        #expect(!store.isApproved(widgetID: ".hidden", installationID: "first"))
        #expect(!store.isApproved(widgetID: "bad id", installationID: "first"))
    }

    @Test func failedPersistenceDoesNotGrantApproval() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("approvals.json")
        let store = try WidgetApprovalStore(url: url)
        // Parent is a regular file, so no temporary grant file can be created.
        try Data().write(to: directory)
        #expect(throws: (any Error).self) { try store.approve(widgetID: "example.test", installationID: "first") }
        #expect(!store.isApproved(widgetID: "example.test", installationID: "first"))
    }

    @Test func revokeAndReapproveInvalidatesOutstandingTokens() throws {
        let store = try WidgetApprovalStore()
        try store.approve(widgetID: "example.test", installationID: "first")
        let token = try #require(store.approvalToken(widgetID: "example.test", installationID: "first"))
        try store.revoke(widgetID: "example.test")
        try store.approve(widgetID: "example.test", installationID: "first")
        #expect(!store.isApproved(widgetID: "example.test", installationID: "first", token: token))
    }
    @Test func turningMacAccessOffCountsWhileAnotherChangeIsStuck() throws {
        let store = try WidgetApprovalStore()
        for id in ["example.a", "example.b"] { try store.approve(widgetID: id, installationID: "first") }
        #expect(try store.allowMacAccess(widgetID: "example.b", installationID: "first"))
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), denied = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = try? store.withApproval(widgetID: "example.a", installationID: "first") { entered.signal(); release.wait() }
        }
        #expect(entered.wait(timeout: .now() + 5) == .success)
        DispatchQueue.global().async {
            try? store.denyMacAccess(widgetID: "example.b", installationID: "first")
            denied.signal()
        }
        for _ in 0..<500 where store.macAccess(widgetID: "example.b", installationID: "first") != nil { usleep(10_000) }
        #expect(store.macAccess(widgetID: "example.b", installationID: "first") == nil)
        #expect(store.isApproved(widgetID: "example.b", installationID: "first"))   // only Mac access ends
        #expect(denied.wait(timeout: .now() + 0.1) == .timedOut)
        release.signal()
        #expect(denied.wait(timeout: .now() + 5) == .success)
        #expect(store.macAccess(widgetID: "example.b", installationID: "first") == nil)
    }

    @Test func gatedOperationSerializesWithRevocation() throws {
        let store = try WidgetApprovalStore()
        try store.approve(widgetID: "example.test", installationID: "first")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let operationFinished = DispatchSemaphore(value: 0)
        let revokeStarted = DispatchSemaphore(value: 0)
        let revokeFinished = DispatchSemaphore(value: 0)
        let secrets = InMemorySecretStore()
        DispatchQueue.global().async {
            defer { operationFinished.signal() }
            do {
                let result = try store.withApproval(widgetID: "example.test", installationID: "first") {
                    entered.signal()
                    #expect(release.wait(timeout: .now() + 2) == .success)
                    try secrets.set(widgetId: "installation.example.test.first", key: "TOKEN", value: "migrated")
                    return true
                }
                #expect(result == true)
            } catch { Issue.record(error) }
        }
        #expect(entered.wait(timeout: .now() + 2) == .success)
        DispatchQueue.global().async {
            revokeStarted.signal()
            defer { revokeFinished.signal() }
            do { try store.revoke(widgetID: "example.test") }
            catch { Issue.record(error) }
        }
        #expect(revokeStarted.wait(timeout: .now() + 2) == .success)
        #expect(revokeFinished.wait(timeout: .now() + 0.05) == .timedOut)
        release.signal()
        #expect(operationFinished.wait(timeout: .now() + 2) == .success)
        #expect(revokeFinished.wait(timeout: .now() + 2) == .success)
        #expect(secrets.get(widgetId: "installation.example.test.first", key: "TOKEN") == "migrated")
        #expect(!store.isApproved(widgetID: "example.test", installationID: "first"))
        let denied = try store.withApproval(widgetID: "example.test", installationID: "first") {
            Issue.record("Revoked operation must not execute")
            return true
        }
        #expect(denied == nil)
    }

    @Test func failedRevokeThrowsAndDisablesInMemoryGrant() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("approvals.json")
        let store = try WidgetApprovalStore(url: url)
        try store.approve(widgetID: "example.test", installationID: "first")
        // A directory at the destination cannot be replaced by the atomic file rename.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try store.revoke(widgetID: "example.test") }
        #expect(!store.isApproved(widgetID: "example.test", installationID: "first"))
        // Once the path is usable again, the next sweep saves it without another revoke.
        try FileManager.default.removeItem(at: url)
        store.retryUnsavedRevocation()
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(try !WidgetApprovalStore(url: url).isApproved(widgetID: "example.test", installationID: "first"))
    }

    @Test func aRevokeInAReadOnlyFolderSurvivesARestart() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { chmod(directory.path, 0o700); try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("approvals.json")
        let store = try WidgetApprovalStore(url: url)
        try store.approve(widgetID: "example.test", installationID: "first")
        try store.approve(widgetID: "example.other", installationID: "second")
        chmod(directory.path, 0o500)
        try store.revoke(widgetID: "example.test")
        let restarted = try WidgetApprovalStore(url: url)
        #expect(!restarted.isApproved(widgetID: "example.test", installationID: "first"))
        #expect(restarted.isApproved(widgetID: "example.other", installationID: "second"))
    }

    /// Nothing can be written (a full disk): the old grants must not be what the next launch reads.
    @Test func aRevokeThatCannotBeWrittenLeavesNoGrantBehind() throws {
        final class Disk: @unchecked Sendable { var full = false }   // used from this test only
        let disk = Disk()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("approvals.json")
        let store = try WidgetApprovalStore(url: url) { data, url in
            if disk.full { throw POSIXError(.ENOSPC) }
            try OwnerOnlyFile.write(data, to: url)
        }
        try store.approve(widgetID: "example.test", installationID: "first")
        try store.approve(widgetID: "example.other", installationID: "second")
        disk.full = true
        try store.revoke(widgetID: "example.test")
        #expect(try !WidgetApprovalStore(url: url).isApproved(widgetID: "example.test", installationID: "first"))
        #expect(store.isApproved(widgetID: "example.other", installationID: "second"))   // still running
        // Space returns: the sweep writes the surviving grant back, and only that one.
        disk.full = false
        store.retryUnsavedRevocation()
        let restarted = try WidgetApprovalStore(url: url)
        #expect(!restarted.isApproved(widgetID: "example.test", installationID: "first"))
        #expect(restarted.isApproved(widgetID: "example.other", installationID: "second"))
    }
}

extension WidgetApprovalStoreTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("approvals.json")
    }

    @Test func macAccessIsASeparateGrantForOneInstallation() throws {
        let url = scratch(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try WidgetApprovalStore(url: url)
        #expect(try !store.allowMacAccess(widgetID: "example.test", installationID: "first"))   // not approved
        try store.approve(widgetID: "example.test", installationID: "first")
        #expect(store.macAccess(widgetID: "example.test", installationID: "first") == nil)
        #expect(try store.allowMacAccess(widgetID: "example.test", installationID: "first"))
        let grant = try #require(store.macAccess(widgetID: "example.test", installationID: "first"))
        #expect(store.macAccess(widgetID: "example.test", installationID: "changed") == nil)
        #expect(try !store.allowMacAccess(widgetID: "example.test", installationID: "changed"))
        #expect(try WidgetApprovalStore(url: url).macAccess(widgetID: "example.test", installationID: "first") == grant)

        try store.denyMacAccess(widgetID: "example.test", installationID: "first")
        #expect(store.isApproved(widgetID: "example.test", installationID: "first"))
        #expect(try WidgetApprovalStore(url: url).macAccess(widgetID: "example.test", installationID: "first") == nil)
        #expect(try store.allowMacAccess(widgetID: "example.test", installationID: "first"))
        #expect(store.macAccess(widgetID: "example.test", installationID: "first") != grant)
    }

    @Test func approvingRevokingAndOlderFilesLeaveMacAccessOff() throws {
        let url = scratch(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try WidgetApprovalStore(url: url)
        for reset in [{ try store.approve(widgetID: "example.test", installationID: "first") },
                      { try store.approve(widgetID: "example.test", installationID: "second") },
                      { try store.revoke(widgetID: "example.test") }] {
            try store.approve(widgetID: "example.test", installationID: "first")
            #expect(try store.allowMacAccess(widgetID: "example.test", installationID: "first"))
            try reset()
            for id in ["first", "second"] { #expect(store.macAccess(widgetID: "example.test", installationID: id) == nil) }
        }
        try Data(#"{"example.test":{"installationID":"first","token":"\#(UUID().uuidString)"}}"#.utf8).write(to: url)
        let older = try WidgetApprovalStore(url: url)
        #expect(older.isApproved(widgetID: "example.test", installationID: "first"))
        #expect(older.macAccess(widgetID: "example.test", installationID: "first") == nil)
    }

    @Test func macAccessThatCannotBeSavedIsNotGrantedAndTurningItOffFailsClosed() throws {
        final class Disk: @unchecked Sendable { var full = false }   // used from this test's thread only
        let disk = Disk()
        let url = scratch(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try WidgetApprovalStore(url: url, write: {
            if disk.full { throw POSIXError(.ENOSPC) }
            try OwnerOnlyFile.write($0, to: $1)
        })
        try store.approve(widgetID: "example.test", installationID: "first")
        disk.full = true
        #expect(throws: (any Error).self) { try store.allowMacAccess(widgetID: "example.test", installationID: "first") }
        #expect(store.macAccess(widgetID: "example.test", installationID: "first") == nil)
        disk.full = false
        #expect(try store.allowMacAccess(widgetID: "example.test", installationID: "first"))
        disk.full = true
        try store.denyMacAccess(widgetID: "example.test", installationID: "first")
        #expect(store.macAccess(widgetID: "example.test", installationID: "first") == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))   // the old grant must not come back at launch
    }

    /// A dropped grant is off at once even when it cannot be saved, no old copy is left on disk to
    /// come back at launch, and a widget that did not change keeps its own grant.
    @Test func droppingMacAccessThatCannotBeSavedFailsClosedAndSparesOtherWidgets() throws {
        final class Disk: @unchecked Sendable { var full = false }   // used from this test's thread only
        let disk = Disk()
        let url = scratch(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try WidgetApprovalStore(url: url, write: {
            if disk.full { throw POSIXError(.ENOSPC) }
            try OwnerOnlyFile.write($0, to: $1)
        })
        for id in ["example.gone", "example.kept"] {
            try store.approve(widgetID: id, installationID: "first")
            #expect(try store.allowMacAccess(widgetID: id, installationID: "first"))
        }
        let kept = try #require(store.macAccess(widgetID: "example.kept", installationID: "first"))
        disk.full = true
        store.dropMacAccess(notIn: ["example.kept": "first"])
        #expect(store.macAccess(widgetID: "example.gone", installationID: "first") == nil)
        #expect(store.macAccess(widgetID: "example.kept", installationID: "first") == kept)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        disk.full = false
        store.retryUnsavedRevocation()
        let reopened = try WidgetApprovalStore(url: url)
        #expect(reopened.isApproved(widgetID: "example.gone", installationID: "first"))
        #expect(reopened.macAccess(widgetID: "example.gone", installationID: "first") == nil)
        #expect(reopened.macAccess(widgetID: "example.kept", installationID: "first") == kept)
    }

    /// Neither saving nor unlinking works, so the old grant stays on disk: every retry must say so.
    @Test func turningMacAccessOffKeepsFailingWhileTheOldGrantIsOnDisk() throws {
        final class Disk: @unchecked Sendable { var full = false }   // used from this test's thread only
        let disk = Disk()
        let url = scratch()
        let directory = url.deletingLastPathComponent()
        // Immutable, not mode 0500: the store repairs a mode, but not this flag.
        defer { chflags(directory.path, 0); try? FileManager.default.removeItem(at: directory) }
        let store = try WidgetApprovalStore(url: url, write: {
            if disk.full { throw POSIXError(.ENOSPC) }
            try OwnerOnlyFile.write($0, to: $1)
        })
        try store.approve(widgetID: "example.test", installationID: "first")
        #expect(try store.allowMacAccess(widgetID: "example.test", installationID: "first"))
        disk.full = true
        #expect(chflags(directory.path, UInt32(UF_IMMUTABLE)) == 0)
        for _ in 0..<2 {
            #expect(throws: (any Error).self) { try store.denyMacAccess(widgetID: "example.test", installationID: "first") }
        }
        #expect(chflags(directory.path, 0) == 0)
        disk.full = false
        try store.denyMacAccess(widgetID: "example.test", installationID: "first")
        #expect(try WidgetApprovalStore(url: url).macAccess(widgetID: "example.test", installationID: "first") == nil)
    }
}
