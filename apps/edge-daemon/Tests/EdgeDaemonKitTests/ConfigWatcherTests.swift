import Foundation
import Testing
@testable import EdgeDaemonKit

private final class ChangeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: EdgeConfig?
    var value: EdgeConfig? {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

struct ConfigWatcherTests {
    private func makeStore() throws -> ConfigStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-watch-\(UUID().uuidString)")
            .appendingPathComponent("config.json")
        return try ConfigStore(url: url)
    }

    private func waitFor(_ condition: @escaping () -> Bool) async -> Bool {
        for _ in 0..<80 {   // up to 4 s
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    @Test func reloadFromDiskDetectsExternalChange() throws {
        let store = try makeStore()
        var changed = EdgeConfig.default
        changed.display = "edge"
        let encoder = JSONEncoder()
        try encoder.encode(changed).write(to: store.url, options: .atomic)
        let reloaded = try store.reloadFromDisk()
        #expect(reloaded?.display == "edge")
        #expect(store.config.display == "edge")
    }

    @Test func reloadFromDiskReturnsNilWhenUnchanged() throws {
        let store = try makeStore()
        #expect(try store.reloadFromDisk() == nil)
    }

    @Test func reloadFromDiskThrowsOnGarbageAndKeepsMemory() throws {
        let store = try makeStore()
        try Data("{ not json".utf8).write(to: store.url, options: .atomic)
        #expect(throws: ConfigError.self) { try store.reloadFromDisk() }
        #expect(store.config == .default)
    }

    @Test func watcherFiresOnExternalAtomicWrite() async throws {
        let store = try makeStore()
        let box = ChangeBox()
        let watcher = ConfigWatcher(store: store) { box.value = $0 }
        watcher.start()
        defer { watcher.stop() }
        try await Task.sleep(nanoseconds: 100_000_000)   // let the source arm
        var changed = EdgeConfig.default
        changed.display = "edge"
        try JSONEncoder().encode(changed).write(to: store.url, options: .atomic)
        let fired = await waitFor { box.value != nil }
        #expect(fired)
        #expect(box.value?.display == "edge")
        #expect(store.config.display == "edge")
    }

    @Test func watcherIgnoresNoOpRewrite() async throws {
        let store = try makeStore()
        let box = ChangeBox()
        let watcher = ConfigWatcher(store: store) { box.value = $0 }
        watcher.start()
        defer { watcher.stop() }
        try await Task.sleep(nanoseconds: 100_000_000)
        try store.currentJSON().write(to: store.url, options: .atomic)  // same content
        try await Task.sleep(nanoseconds: 600_000_000)                  // > debounce
        #expect(box.value == nil)
    }

    /// An open() of a FIFO with no writer blocks forever; on the watcher's queue that would wedge
    /// every later event. The path is swapped for a FIFO, then for a real file: the watcher must
    /// still arm on the real file and see an edit made to it. Bounded by `waitFor`, never hangs.
    @Test func aFIFOAtTheConfigPathDoesNotWedgeTheWatcher() async throws {
        let store = try makeStore()
        let box = ChangeBox()
        let watcher = ConfigWatcher(store: store) { box.value = $0 }
        watcher.start()
        defer { watcher.stop() }
        try await Task.sleep(nanoseconds: 100_000_000)   // armed on the original file

        let fifo = store.url.deletingLastPathComponent().appendingPathComponent("fifo")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        try #require(rename(fifo.path, store.url.path) == 0)   // rename over: the watcher re-arms on the FIFO
        try await Task.sleep(nanoseconds: 300_000_000)

        let replacement = store.url.deletingLastPathComponent().appendingPathComponent("replacement")
        try JSONEncoder().encode(EdgeConfig.default).write(to: replacement)
        try FileManager.default.removeItem(at: store.url)
        try FileManager.default.moveItem(at: replacement, to: store.url)
        try await Task.sleep(nanoseconds: 1_500_000_000)   // past the 1 s retry: armed on the real file

        var changed = EdgeConfig.default
        changed.display = "edge"
        try JSONEncoder().encode(changed).write(to: store.url)   // in place: a write event on the armed inode
        #expect(await waitFor { box.value != nil })
        #expect(box.value?.display == "edge")
    }

    /// An edit made while the file was missing produces no event on any armed inode; the retry that
    /// finds the file again must reload it itself.
    @Test func aFileThatComesBackAfterAGapIsReloaded() async throws {
        let store = try makeStore()
        let box = ChangeBox()
        let watcher = ConfigWatcher(store: store) { box.value = $0 }
        watcher.start()
        defer { watcher.stop() }
        try await Task.sleep(nanoseconds: 100_000_000)   // armed on the original file
        try FileManager.default.removeItem(at: store.url)
        try await Task.sleep(nanoseconds: 500_000_000)   // delete event + debounce: the watcher is now retrying
        var changed = EdgeConfig.default
        changed.display = "edge"
        try JSONEncoder().encode(changed).write(to: store.url)   // no armed source sees this
        #expect(await waitFor { store.config.display == "edge" })
        #expect(box.value?.display == "edge")
    }

    @Test func stopDuringMissingFileRetryNeverFires() async throws {
        let store = try makeStore()
        try FileManager.default.removeItem(at: store.url)   // force the retry path
        let box = ChangeBox()
        let watcher = ConfigWatcher(store: store) { box.value = $0 }
        watcher.start()
        try await Task.sleep(nanoseconds: 100_000_000)      // let arm() hit the retry branch
        watcher.stop()
        var changed = EdgeConfig.default
        changed.display = "edge"
        try JSONEncoder().encode(changed).write(to: store.url, options: .atomic)
        try await Task.sleep(nanoseconds: 1_500_000_000)     // past the 1 s retry + debounce
        #expect(box.value == nil)
    }
}
