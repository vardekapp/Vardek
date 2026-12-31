import Foundation
import Darwin
import VardekIPC

/// Non-secret grants bound to one immutable installation. Failed writes never
/// publish a grant in memory; malformed persisted grants fail startup closed.
/// A grant for an id no route can name is unusable, so it is dropped on load
/// (a stricter identifier rule must never stop the daemon launching).
public final class WidgetApprovalStore: @unchecked Sendable {
    private struct Record: Codable {
        let installationID: String
        let token: UUID
        /// Set while the user allows this installation's helper to run (ADR 0006); a new value for
        /// each grant. Versions without the feature leave it out when they rewrite the file.
        var macAccess: UUID?
    }
    /// Held by every change and by `withApproval`, which can last as long as a Keychain call. Reads do
    /// not wait for it: they take only `recordsLock`, for a moment. Taken before `recordsLock`.
    private let changes = NSLock()
    private let recordsLock = NSLock()
    private let url: URL?
    private var _records: [String: Record]
    /// Set only while holding `changes`.
    private var records: [String: Record] {
        get { recordsLock.lock(); defer { recordsLock.unlock() }; return _records }
        set { recordsLock.lock(); defer { recordsLock.unlock() }; _records = newValue }
    }
    /// Grants the user is ending right now, counted per installation. Hidden from every read at once,
    /// because the change itself may have to wait for `changes`. Guarded by `recordsLock`.
    private struct Ending: Hashable { let widgetID, installationID: String; let macAccessOnly: Bool }
    private var ending: [Ending: Int] = [:]
    /// How often the user ended a grant of each widget. Locks are not first come, first served, so a
    /// grant that waited for `changes` compares this with the value from when it was asked for.
    private var endedCount: [String: Int] = [:]
    func endings(of widgetID: String) -> Int {
        recordsLock.lock(); defer { recordsLock.unlock() }
        return endedCount[widgetID, default: 0]
    }
    /// True while the file on disk may still hold a grant, or lack one, that memory does not.
    private var unsaved = false
    private let write: @Sendable (Data, URL) throws -> Void

    public convenience init(url: URL? = nil) throws {
        try self.init(url: url, write: { try OwnerOnlyFile.write($0, to: $1) })
    }

    /// `write` is a test seam: a disk that refuses writes cannot be arranged portably.
    init(url: URL?, write: @escaping @Sendable (Data, URL) throws -> Void) throws {
        self.url = url
        self.write = write
        if let url, FileManager.default.fileExists(atPath: url.path) {
            let loaded = try JSONDecoder().decode([String: Record].self, from: BoundedFile.read(url, maxBytes: BoundedFile.stateLimit))
            guard loaded.values.allSatisfy({ !$0.installationID.isEmpty }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            _records = loaded.filter { Identifier.isValid($0.key, as: .widgetID) }
            for id in loaded.keys where _records[id] == nil {
                FileHandle.standardError.write(Data(
                    "[Vardek] WidgetApprovalStore: dropped approval for invalid widget id \(id.debugDescription)\n".utf8))
            }
        } else {
            _records = [:]
        }
    }

    public func isApproved(widgetID: String, installationID: String) -> Bool {
        approvalToken(widgetID: widgetID, installationID: installationID) != nil
    }

    public func approvalToken(widgetID: String, installationID: String) -> UUID? {
        visible(widgetID, installationID)?.token
    }

    /// The record as reads may see it: nil, or without Mac access, while that is being ended.
    private func visible(_ widgetID: String, _ installationID: String) -> Record? {
        recordsLock.lock(); defer { recordsLock.unlock() }
        guard var record = _records[widgetID], record.installationID == installationID,
              ending[Ending(widgetID: widgetID, installationID: installationID, macAccessOnly: false)] == nil else { return nil }
        if ending[Ending(widgetID: widgetID, installationID: installationID, macAccessOnly: true)] != nil { record.macAccess = nil }
        return record
    }

    /// Hides a grant from now until `operation`, which ends it, is over. The user must not have to
    /// wait for some other widget's Keychain call before a revoke counts.
    func whileEnding<T>(widgetID: String, installationID: String, macAccessOnly: Bool = false,
                        operation: () throws -> T) rethrows -> T {
        let key = Ending(widgetID: widgetID, installationID: installationID, macAccessOnly: macAccessOnly)
        recordsLock.lock(); ending[key, default: 0] += 1; endedCount[widgetID, default: 0] += 1; recordsLock.unlock()
        defer {
            recordsLock.lock()
            if let count = ending[key], count > 1 { ending[key] = count - 1 } else { ending[key] = nil }
            recordsLock.unlock()
        }
        return try operation()
    }

    public func isApproved(widgetID: String, installationID: String, token: UUID) -> Bool {
        approvalToken(widgetID: widgetID, installationID: installationID) == token
    }

    /// Serializes a bounded synchronous privileged operation with revocation.
    /// The operation must not call this store again or perform asynchronous work.
    public func withApproval<T>(widgetID: String, installationID: String,
                                operation: () throws -> T) throws -> T? {
        changes.lock(); defer { changes.unlock() }
        guard visible(widgetID, installationID) != nil else { return nil }
        return try operation()
    }

    struct EndedMeanwhile: Error {}

    /// `endings`: the count from before any wait. Throws `EndedMeanwhile` if the user ended a grant since.
    func approve(widgetID: String, installationID: String, endings: Int) throws {
        try approve(widgetID: widgetID, installationID: installationID, expected: endings)
    }

    public func approve(widgetID: String, installationID: String) throws {
        try approve(widgetID: widgetID, installationID: installationID, expected: nil)
    }

    private func approve(widgetID: String, installationID: String, expected: Int?) throws {
        guard Identifier.isValid(widgetID, as: .widgetID), !installationID.isEmpty else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        changes.lock(); defer { changes.unlock() }
        if let expected, endings(of: widgetID) != expected { throw EndedMeanwhile() }
        var updated = records
        updated[widgetID] = Record(installationID: installationID, token: UUID())
        try persist(updated)
        records = updated
    }

    public func revoke(widgetID: String) throws {
        changes.lock(); defer { changes.unlock() }
        var updated = records
        updated[widgetID] = nil
        // Revoke in memory even if persistence fails, disabling current grants.
        records = updated
        try persistRevocation()
    }

    /// The current Mac access grant of this exact installation, or nil when it is off.
    public func macAccess(widgetID: String, installationID: String) -> UUID? {
        visible(widgetID, installationID)?.macAccess
    }

    /// False if this installation is not approved. Takes effect only once saved.
    func allowMacAccess(widgetID: String, installationID: String, endings expected: Int? = nil) throws -> Bool {
        changes.lock(); defer { changes.unlock() }
        if let expected, endings(of: widgetID) != expected { throw EndedMeanwhile() }
        guard let record = records[widgetID], record.installationID == installationID else { return false }
        guard record.macAccess == nil else { return true }
        var updated = records
        updated[widgetID]?.macAccess = UUID()
        try persist(updated)
        records = updated
        return true
    }

    /// Off in memory even if saving fails, like `revoke`. A retry after a failed save tries again:
    /// the old grant may still be on disk.
    func denyMacAccess(widgetID: String, installationID: String) throws {
        try whileEnding(widgetID: widgetID, installationID: installationID, macAccessOnly: true) {
            changes.lock(); defer { changes.unlock() }
            guard records[widgetID]?.installationID == installationID,
                  records[widgetID]?.macAccess != nil || unsaved else { return }
            records[widgetID]?.macAccess = nil
            try persistRevocation()
        }
    }

    /// Turns Mac access off for every record whose installation is not in `current` (widget id to
    /// installation ID), so the same files coming back are asked about again. Approvals stay. Off
    /// in memory even if saving fails, like `revoke`; the next sweep retries the save.
    func dropMacAccess(notIn current: [String: String]) {
        changes.lock(); defer { changes.unlock() }
        let stale = records.filter { $0.value.macAccess != nil && current[$0.key] != $0.value.installationID }.keys
        guard !stale.isEmpty else { return }
        for id in stale { records[id]?.macAccess = nil }
        do { try persistRevocation() } catch {
            FileHandle.standardError.write(Data(
                "[Vardek] WidgetApprovalStore: Mac access of a changed or removed widget is off, but that could not be saved; it is tried again at the next rescan\n".utf8))
        }
    }

    /// Writes out a revocation that could not be saved when it was made. Called by every
    /// secrets sweep (launch and rescan); does nothing when the file is up to date.
    func retryUnsavedRevocation() {
        changes.lock(); defer { changes.unlock() }
        if unsaved { try? persistRevocation() }
    }

    private func persist(_ updated: [String: Record]) throws {
        guard let url else { return }
        try write(try JSONEncoder().encode(updated), url)
        unsaved = false
    }

    /// A grant left on disk comes back at the next launch, so a revocation tries harder than an
    /// approval: once more after repairing the folder's permissions, then by deleting the file,
    /// which a full disk still allows. No file means no grants, so that fails closed. The other
    /// grants stay in memory and are written back at the next change or sweep. Throws only when
    /// the old file could not be replaced or removed. Runs under `changes`.
    private func persistRevocation() throws {
        guard let url else { return }
        unsaved = true
        if (try? persist(records)) != nil { return }
        OwnerOnlyFile.restrict(url)
        do { try persist(records) } catch {
            guard unlink(url.path) == 0 || errno == ENOENT else { throw error }
            FileHandle.standardError.write(Data(
                "[Vardek] WidgetApprovalStore: could not save a revocation, so the approvals file was removed; other widgets need approval again if Vardek restarts before it can be saved\n".utf8))
        }
    }
}
