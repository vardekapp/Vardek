import Foundation
import Testing
import VardekIPC
@testable import EdgeDaemonKit

/// GitHub's macOS runners have System Integrity Protection off, and then the kernel checks no launch
/// constraint. There is nothing to test on such a Mac. `make-release.sh` checks it for every release.
private let kernelChecksLaunches: Bool = {
    var enforced: Int32 = 0, size = MemoryLayout<Int32>.size
    return sysctlbyname("security.mac.amfi.launch_constraints_enforced", &enforced, &size, nil, 0) == 0 && enforced == 1
}()

/// The Keychain itself is never touched here: the lists, the reader and the delete are closures.
@Suite struct LegacyKeyMigrationTests {
    private typealias Item = LegacyKeyMigration.Item
    private let unifi = LegacyKey(namespace: "installation.app.vardek.unifi.abc", key: "UNIFI_KEY", value: "s3cret")

    private final class Old: @unchecked Sendable {
        var keys: [LegacyKey]
        var reads = 0
        init(_ keys: [LegacyKey]) { self.keys = keys }
        var items: [Item] { keys.map { Item(namespace: $0.namespace, key: $0.key) } }
        func delete(_ item: Item) -> Bool {
            keys.removeAll { $0.namespace == item.namespace && $0.key == item.key }
            return true
        }
    }

    @discardableResult
    private func migrate(_ old: Old, into store: SecretStoring, oldIsNewer: Bool? = false,
                         read: (() throws -> [LegacyKey])? = nil) -> Bool {
        LegacyKeyMigration.run(into: store, list: { old.items },
                               read: { old.reads += 1; return try read?() ?? old.keys },
                               oldIsNewer: { _ in oldIsNewer }, delete: old.delete)
    }

    /// A store whose writes or reads can fail like a locked Keychain.
    private struct Failing: SecretStoring {
        struct Locked: Error {}
        let base = InMemorySecretStore()
        var failsLookup = false, failsSet = false, losesWrites = false
        func get(widgetId: String, key: String) -> String? { base.get(widgetId: widgetId, key: key) }
        func lookup(widgetId: String, key: String) throws -> String? {
            if failsLookup { throw Locked() }
            return base.get(widgetId: widgetId, key: key)
        }
        func set(widgetId: String, key: String, value: String) throws {
            if failsSet { throw Locked() }
            if !losesWrites { try base.set(widgetId: widgetId, key: key, value: value) }
        }
        func delete(widgetId: String, key: String) throws { try base.delete(widgetId: widgetId, key: key) }
        func keys(widgetId: String) -> [String] { base.keys(widgetId: widgetId) }
        func namespaces() -> [String] { base.namespaces() }
    }

    @Test func movesEveryKeyAndDeletesTheOldOne() {
        let old = Old([unifi, LegacyKey(namespace: "com.vardek.flight-tracker", key: "KEY", value: "")])
        let store = InMemorySecretStore()
        #expect(migrate(old, into: store))
        #expect(store.get(widgetId: unifi.namespace, key: "UNIFI_KEY") == "s3cret")
        #expect(store.get(widgetId: "com.vardek.flight-tracker", key: "KEY") == "")   // set to empty is still set
        #expect(old.keys.isEmpty)
    }

    @Test func startsNoReaderWhenThereIsNothingToMove() {
        let old = Old([])
        migrate(old, into: InMemorySecretStore())
        #expect(old.reads == 0)
    }

    /// Two different keys: the later one wins, whichever side it is on, and without dates neither
    /// is thrown away.
    @Test func ofTwoDifferentKeysTheLaterOneIsKept() throws {
        for (oldIsNewer, kept, oldGone) in [(false, "here", true), (true, "s3cret", true), (nil, "here", false)] as [(Bool?, String, Bool)] {
            let old = Old([unifi]), store = InMemorySecretStore()
            try store.set(widgetId: unifi.namespace, key: unifi.key, value: "here")
            #expect(migrate(old, into: store, oldIsNewer: oldIsNewer) == oldGone)
            #expect(store.get(widgetId: unifi.namespace, key: unifi.key) == kept)
            #expect(old.keys.isEmpty == oldGone)
        }
    }

    /// Settings deletes a key while the retry's reader is running.
    @Test func aKeyDeletedDuringTheMoveDoesNotComeBack() {
        let old = Old([unifi]), store = InMemorySecretStore()
        #expect(!migrate(old, into: store, read: { let read = old.keys; old.keys = []; return read }))
        #expect(store.namespaces().isEmpty)
    }

    /// Stopped between the copy and the delete: the next launch only has to delete.
    @Test func anInterruptedMoveIsFinished() throws {
        let old = Old([unifi]), store = InMemorySecretStore()
        try store.set(widgetId: unifi.namespace, key: unifi.key, value: unifi.value)
        #expect(migrate(old, into: store, oldIsNewer: nil))
        #expect(old.keys.isEmpty)
    }

    @Test func nothingIsDeletedUnlessTheCopyIsConfirmed() {
        for store in [Failing(failsLookup: true), Failing(failsSet: true), Failing(losesWrites: true)] {
            let old = Old([unifi])
            #expect(!migrate(old, into: store))
            #expect(old.keys == [unifi])
        }
        let old = Old([unifi])
        migrate(old, into: InMemorySecretStore(), read: { throw LegacyKeyMigration.ReaderFailed() })
        #expect(old.keys == [unifi])
    }

    /// The reader leaves out what it cannot read, and cannot introduce a key that was not listed.
    @Test func onlyListedKeysAreAcceptedAndUnreadableOnesStay() {
        let old = Old([unifi]), store = InMemorySecretStore()
        migrate(old, into: store, read: { [LegacyKey(namespace: "other", key: "K", value: "planted")] })
        #expect(store.namespaces().isEmpty)
        #expect(old.keys == [unifi])
    }

    // MARK: The reader process

    private func script(_ body: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reader-\(UUID().uuidString)")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    @Test func readerOutputIsDecodedAndEveryFailureThrows() throws {
        let good = try script(#"echo '[{"namespace":"n","key":"K","value":"v"}]'"#)
        defer { try? FileManager.default.removeItem(at: good) }
        #expect(try LegacyKeyMigration.readKeys(with: good, checkingIdentity: false) == [LegacyKey(namespace: "n", key: "K", value: "v")])
        // The same program is killed by the kernel when its identity is checked.
        if kernelChecksLaunches {
            #expect(throws: LegacyKeyMigration.ReaderFailed.self) { try LegacyKeyMigration.readKeys(with: good) }
        }
        for body in ["echo '[]'; exit 1", "echo nonsense", "echo '[]'; kill -9 $$", "yes"] {
            let bad = try script(body)
            defer { try? FileManager.default.removeItem(at: bad) }
            #expect(throws: (any Error).self, Comment(rawValue: body)) { try LegacyKeyMigration.readKeys(with: bad, checkingIdentity: false, maxBytes: 1000) }
        }
        #expect(throws: (any Error).self) { try LegacyKeyMigration.readKeys(with: URL(fileURLWithPath: "/nonexistent"), checkingIdentity: false) }
    }

    @Test func aHungReaderIsStoppedAtTheDeadline() throws {
        let hung = try script("exec /bin/sleep 30")
        defer { try? FileManager.default.removeItem(at: hung) }
        let start = ContinuousClock.now
        #expect(throws: (any Error).self) { try LegacyKeyMigration.readKeys(with: hung, checkingIdentity: false, timeout: 0.3) }
        #expect(ContinuousClock.now - start < .seconds(10))
    }
}
