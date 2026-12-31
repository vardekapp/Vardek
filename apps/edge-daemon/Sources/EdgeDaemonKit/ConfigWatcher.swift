import Foundation

/// Watches the config file for external edits (DispatchSource). The store's own
/// atomic writes also trigger events, but reloadFromDisk() returns nil for them
/// (content already in memory), so only genuine hand edits reach the callback.
public final class ConfigWatcher: @unchecked Sendable {
    private let store: ConfigStore
    private let onExternalChange: @Sendable (EdgeConfig) -> Void
    private let queue = DispatchQueue(label: "vardek.config-watcher")
    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private var retry: DispatchWorkItem?
    private var stopped = false

    public init(store: ConfigStore, onExternalChange: @escaping @Sendable (EdgeConfig) -> Void) {
        self.store = store
        self.onExternalChange = onExternalChange
    }

    public func start() {
        queue.async {
            self.stopped = false
            self.arm()
        }
    }

    public func stop() {
        queue.async {
            self.stopped = true
            self.retry?.cancel()
            self.retry = nil
            self.pending?.cancel()
            self.pending = nil
            self.source?.cancel()
            self.source = nil
        }
    }

    // Runs on `queue`.
    private func arm() {
        guard !stopped else { return }
        source?.cancel()
        source = nil
        // Without O_NONBLOCK, opening a FIFO with no writer blocks this queue forever. Anything that
        // is not a regular file is treated like a missing one: nothing to watch yet, so retry.
        var fd = open(store.url.path, O_EVTONLY | O_NONBLOCK | O_NOFOLLOW)
        if fd >= 0 {
            var info = stat()
            if fstat(fd, &info) != 0 || (info.st_mode & S_IFMT) != S_IFREG {
                close(fd)
                fd = -1
            }
        }
        guard fd >= 0 else {
            // File missing (deleted mid-edit); retry until the editor writes it back.
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.stopped else { return }
                self.arm()
                // Re-armed after a gap: an edit made while nothing was watched raised no event.
                if self.source != nil { self.scheduleReload() }
            }
            retry = work
            queue.asyncAfter(deadline: .now() + 1, execute: work)
            return
        }
        retry = nil
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let events = source.data
            self.scheduleReload()
            // Atomic replace = rename/delete of the watched inode: re-arm on the new file.
            if !events.isDisjoint(with: [.delete, .rename]) { self.arm() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    // Runs on `queue`. Debounce: editors and atomic writes fire event bursts.
    private func scheduleReload() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            do {
                if let newConfig = try self.store.reloadFromDisk() {
                    self.onExternalChange(newConfig)
                }
            } catch {
                fputs("edge-daemon: ignoring invalid external config edit: \(error)\n", stderr)
            }
        }
        pending = work
        queue.asyncAfter(deadline: .now() + 0.2, execute: work)
    }
}
