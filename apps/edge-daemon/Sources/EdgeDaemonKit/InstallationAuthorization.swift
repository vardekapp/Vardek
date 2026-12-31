import Foundation
import FlyingFox
import VardekIPC

/// An HTTP status and a message from a fixed vocabulary. Thrown by the proxy pipeline and by
/// `InstallationAuthorization`, and turned into a JSON error response. Anything thrown that is not
/// an `HTTPRejection` (a Keychain status, an I/O error) becomes a generic 500 so no internal
/// detail reaches the caller.
struct HTTPRejection: Error {
    let status: HTTPStatusCode
    let message: String
    init(_ status: HTTPStatusCode, _ message: String) { self.status = status; self.message = message }

    var response: HTTPResponse {
        let body = (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data()
        return HTTPResponse(statusCode: status, headers: [.contentType: "application/json"], body: body)
    }

    static func response(for error: Error) -> HTTPResponse {
        (error as? HTTPRejection ?? HTTPRejection(.internalServerError, "operation failed")).response
    }
}

/// Every decision about what one widget *installation* may do with approvals and secrets.
///
/// An installation is a widget id plus the digest of its content. A user widget acts only while
/// that exact installation is approved; a bundled widget needs no approval. Each public method is
/// one whole operation — look the installation up, check the rules, re-check inside the library
/// and approval locks so a replacement or revoke cannot slip between the check and the effect —
/// so a route is: parse the path, make one call, map the result. Errors are always an
/// `HTTPRejection` (404 unknown widget, 409 installation changed, 403 not allowed).
///
/// Lock order is library, then approval. Operations are synchronous; they never await. One that waits
/// for the Keychain holds up other changes, but not reads, so widgets and the dashboard keep loading.
/// Secrets of a user widget live under `entry.secretNamespace` (digest-bound), never under the
/// raw widget id, so a content change cannot inherit another installation's keys.
final class InstallationAuthorization: @unchecked Sendable {
    /// How long an installation's keys survive after the installation disappears from disk.
    static let orphanGracePeriod: TimeInterval = 7 * 86_400

    private let library: WidgetLibrary
    private let approvals: WidgetApprovalStore
    private let secrets: SecretStoring
    private let stateURL: URL?
    private let now: @Sendable () -> Date
    private let stateLock = NSLock()

    /// `stateURL` is where the secret lifecycle bookkeeping (see `sweepSecrets`) is kept between
    /// launches; nil keeps it in memory only.
    init(library: WidgetLibrary, approvals: WidgetApprovalStore, secrets: SecretStoring,
         stateURL: URL? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.library = library
        self.approvals = approvals
        self.secrets = secrets
        self.stateURL = stateURL
        self.now = now
    }

    // MARK: Lookup

    /// The current entry for `id`, provided the caller named its current installation.
    func entry(_ id: String, installation: String?) throws -> WidgetLibraryEntry {
        guard let entry = library.entry(id: id) else { throw HTTPRejection(.notFound, "widget not found") }
        guard entry.installationID == installation else {
            throw HTTPRejection(.conflict, "widget installation changed; reload")
        }
        return entry
    }

    func isApproved(_ entry: WidgetLibraryEntry) -> Bool {
        entry.isBundled || approvals.isApproved(widgetID: entry.manifest.id, installationID: entry.installationID)
    }

    // MARK: Secrets

    struct SecretStatus: Sendable {
        struct Key: Sendable { let key: String; let isSet: Bool }
        let keys: [Key]
        /// Keys stored under the raw widget id before installation namespaces existed. Admin only.
        let legacyKeys: [String]
        let approved: Bool
    }

    /// Key names and whether each is set — never values. A widget sees its own status once
    /// approved; Admin may also look before approval (to offer migration) but cannot use keys.
    func secretStatus(_ id: String, installation: String?, admin: Bool) throws -> SecretStatus {
        let entry = try entry(id, installation: installation)
        let granted = isApproved(entry)
        guard granted || admin else { throw Self.approvalRequired }
        let stored = granted ? Set(secrets.keys(widgetId: entry.secretNamespace)) : []
        let declared = entry.manifest.permissions.secrets
        let legacy = admin && !entry.isBundled
            ? secrets.keys(widgetId: entry.manifest.id).filter { declared.contains($0) }.sorted() : []
        return SecretStatus(keys: declared.map { .init(key: $0, isSet: stored.contains($0)) },
                            legacyKeys: legacy, approved: granted)
    }

    func setSecret(_ id: String, installation: String?, key: String, value: String) throws {
        let entry = try declaredKeyOfApprovedInstallation(id, installation: installation, key: key)
        try withApprovedInstallation(entry) {
            try secrets.set(widgetId: entry.secretNamespace, key: key, value: value)
        }
    }

    func deleteSecret(_ id: String, installation: String?, key: String) throws {
        let entry = try declaredKeyOfApprovedInstallation(id, installation: installation, key: key)
        try withApprovedInstallation(entry) {
            try secrets.delete(widgetId: entry.secretNamespace, key: key)
        }
    }

    /// Explicit, trusted confirmation copies only declared keys from the legacy (raw widget id)
    /// namespace into this installation's. Legacy records stay intact and nothing is overwritten.
    func migrateLegacySecrets(_ id: String, installation: String?) throws {
        let entry = try userEntry(id, installation: installation)
        guard isApproved(entry) else { throw Self.approvalRequired }
        try withApprovedInstallation(entry) {
            for key in entry.manifest.permissions.secrets {
                // `lookup`, not `get`: a Keychain that cannot be read right now must stop the copy, not
                // look like "not set" and overwrite a secret the user already entered.
                if try secrets.lookup(widgetId: entry.secretNamespace, key: key) == nil,
                   let value = try secrets.lookup(widgetId: entry.manifest.id, key: key) {
                    try secrets.set(widgetId: entry.secretNamespace, key: key, value: value)
                }
            }
        }
        _ = try self.entry(id, installation: entry.installationID)
    }

    // MARK: Gate

    /// For a caller that cannot hold the locks across an await (the proxy: DNS and the upstream
    /// fetch). Captures the installation and, for a user widget, the approval token at the start;
    /// `stillValid()` re-checks after each await and throws if the widget was replaced, or its
    /// approval revoked (even if re-approved: approving issues a new token).
    struct Gate {
        let entry: WidgetLibraryEntry
        fileprivate let token: UUID?
        fileprivate let library: WidgetLibrary
        fileprivate let approvals: WidgetApprovalStore

        func stillValid() throws {
            guard let active = library.entry(id: entry.manifest.id),
                  active.installationID == entry.installationID,
                  active.isBundled == entry.isBundled else { throw InstallationAuthorization.installationChanged }
            if !entry.isBundled {
                guard let token, approvals.isApproved(widgetID: entry.manifest.id,
                                                      installationID: entry.installationID, token: token) else {
                    throw InstallationAuthorization.approvalRequired
                }
            }
        }
    }

    func gate(_ id: String, installation: String?) throws -> Gate {
        let entry = try entry(id, installation: installation)
        var token: UUID?
        if !entry.isBundled {
            guard let granted = approvals.approvalToken(widgetID: id, installationID: entry.installationID) else {
                throw Self.approvalRequired
            }
            token = granted
        }
        return Gate(entry: entry, token: token, library: library, approvals: approvals)
    }

    // MARK: Approval

    /// Approves this exact installation, then deletes the keys of the widget's older installations
    /// (their namespaces are digest-bound and can never be used again). The cleanup runs in the
    /// same critical section as the approval and is measured against the entry that is current
    /// *under the lock*, so a concurrent replacement can never have its keys deleted as "superseded".
    /// Legacy raw-id keys stay for the explicit migration.
    func approve(_ id: String, installation: String?) throws {
        let endings = approvals.endings(of: id)   // before any wait
        let entry = try userEntry(id, installation: installation)
        let completed = try library.withCurrentEntry(id: id, installationID: entry.installationID) { current in
            try Self.unlessEnded { try approvals.approve(widgetID: id, installationID: current.installationID, endings: endings) }
            // A deletion left over from an earlier revoke must not take keys saved from now on.
            withState { $0.pendingDelete.remove(current.secretNamespace) }
            for namespace in secrets.supersededInstallationNamespaces(widgetID: id, current: current.secretNamespace) {
                for key in secrets.keys(widgetId: namespace) { try? secrets.delete(widgetId: namespace, key: key) }
            }
            return true
        }
        guard completed == true else { throw Self.installationChanged }
        _ = try self.entry(id, installation: entry.installationID)
    }

    /// Ends the grant for this exact installation and deletes the keys saved for it. If the widget
    /// changed in the meantime the request is refused rather than revoking whatever is installed now.
    ///
    /// The grant goes first, so a failure after that point can never leave a revoked widget able to
    /// act. The keys are then deleted even if persisting the revoke failed. If a key cannot be
    /// deleted (a locked Keychain), the request fails with a generic 500 and the namespace is
    /// remembered so the next sweep retries it. Legacy raw-id keys are never touched here.
    func revoke(_ id: String, installation: String?) throws {
        let entry = try userEntry(id, installation: installation)
        // The grant stops counting here, before any wait for the locks below.
        let completed = try approvals.whileEnding(widgetID: id, installationID: entry.installationID) {
            try library.withCurrentEntry(id: id, installationID: entry.installationID) { current in
                var failure: Error?
                do { try approvals.revoke(widgetID: id) } catch { failure = error }
                // The declared names too: `delete` also removes a key from 1.0.28 or earlier that could not be
                // moved yet and so is not listed. The move would otherwise bring it back.
                if !deleteKeys(inNamespace: current.secretNamespace, and: current.manifest.permissions.secrets) {
                    withState { $0.pendingDelete.insert(current.secretNamespace) }
                    failure = failure ?? HTTPRejection(.internalServerError, "operation failed")
                }
                if let failure { throw failure }
                return true
            }
        }
        guard completed == true else { throw Self.installationChanged }
    }

    // MARK: Mac access

    /// One helper that may run now. `grant` changes each time the user turns access on, so work
    /// started under an older grant can be told apart.
    struct HelperJob: Sendable {
        let widgetID: String
        let grant: UUID
        let program: Data
        let every: TimeInterval
    }

    func allowMacAccess(_ id: String, installation: String?) throws {
        let endings = approvals.endings(of: id)   // before any wait
        let entry = try userEntry(id, installation: installation)
        guard entry.manifest.permissions.helper != nil else {
            throw HTTPRejection(.forbidden, "widget has no helper")
        }
        let allowed = try library.withCurrentEntry(id: id, installationID: entry.installationID) { current in
            try Self.unlessEnded {
                try approvals.allowMacAccess(widgetID: id, installationID: current.installationID, endings: endings)
            }
        }
        guard let allowed else { throw Self.installationChanged }
        guard allowed else { throw Self.approvalRequired }
    }

    func denyMacAccess(_ id: String, installation: String?) throws {
        let entry = try userEntry(id, installation: installation)
        try approvals.denyMacAccess(widgetID: id, installationID: entry.installationID)
    }

    /// The grant of an approved installation, or nil when Mac access is off.
    func macAccess(_ id: String, installation: String?) throws -> UUID? {
        let entry = try entry(id, installation: installation)
        guard isApproved(entry) else { throw Self.approvalRequired }
        return approvals.macAccess(widgetID: id, installationID: entry.installationID)
    }

    /// Every helper the user allows, with its program taken from the approved snapshot, never from disk.
    func allowedHelpers() -> [HelperJob] {
        library.entries.compactMap { entry in
            guard !entry.isBundled, let helper = entry.manifest.permissions.helper,
                  let grant = approvals.macAccess(widgetID: entry.manifest.id, installationID: entry.installationID)
            else { return nil }
            let program = Data(helper.scripts.compactMap { entry.files[$0] }.joined(separator: Data("\n".utf8)))
            return HelperJob(widgetID: entry.manifest.id, grant: grant, program: program, every: TimeInterval(helper.every))
        }
    }

    // MARK: Secret lifecycle

    /// Run after every scan (launch and rescan). First ends Mac access for any installation the
    /// scan did not find (changed, removed or unreadable), for good, and retries an unsaved
    /// revocation. Then deletes keys that can never be used again, without ever doing so silently
    /// or quickly:
    ///  - namespaces whose revoke could not finish deleting (retried every sweep), and
    ///  - installation namespaces with no matching installation on disk, once they have been
    ///    missing for `orphanGracePeriod` (7 days) as observed by sweeps. Presence is re-checked
    ///    on every sweep, so an installation that returns before the deadline is simply kept.
    /// Legacy raw-id namespaces and anything that is not `installation.<id>.<64 hex>` are never
    /// touched. Never throws and never blocks launch: an unreadable state file means the clock
    /// starts over, which only delays deletion.
    func sweepSecrets() {
        approvals.retryUnsavedRevocation()
        let entries = library.entries   // taken first: the store's lock must never wait for the library's
        approvals.dropMacAccess(notIn: Dictionary(uniqueKeysWithValues: entries.map { ($0.manifest.id, $0.installationID) }))
        let live = Set(entries.map(\.secretNamespace))
        let orphans = Set(secrets.namespaces().filter { Self.isInstallationNamespace($0) && !live.contains($0) })
        let current = now()
        let candidates = withState { state -> (retry: Set<String>, due: Set<String>) in
            state.missingSince = state.missingSince.filter { orphans.contains($0.key) }   // returned, or already gone
            var due = Set<String>()
            for namespace in orphans {
                if let since = state.missingSince[namespace] {
                    if current.timeIntervalSince(since) >= Self.orphanGracePeriod { due.insert(namespace) }
                } else {
                    state.missingSince[namespace] = current
                }
            }
            return (state.pendingDelete, due)
        }
        for namespace in candidates.retry.union(candidates.due) {
            let declared = entries.first { $0.secretNamespace == namespace }?.manifest.permissions.secrets ?? []
            guard deleteKeys(inNamespace: namespace, and: declared) else { continue }
            withState { $0.pendingDelete.remove(namespace); $0.missingSince[namespace] = nil }
        }
    }

    /// `installation.<widget id>.<64 lowercase hex>`: the only shape the sweep will ever delete.
    static func isInstallationNamespace(_ namespace: String) -> Bool {
        let prefix = "installation."
        guard namespace.hasPrefix(prefix), namespace.count > prefix.count + 65 else { return false }
        let digest = namespace.suffix(64)
        let separator = namespace[namespace.index(namespace.endIndex, offsetBy: -65)]
        return separator == "." && Identifier.isValid(String(digest), as: .installationID)
    }

    /// True if every key in the namespace is gone afterwards.
    private func deleteKeys(inNamespace namespace: String, and declared: [String] = []) -> Bool {
        var complete = true
        for key in Set(secrets.keys(widgetId: namespace)).union(declared) {
            do { try secrets.delete(widgetId: namespace, key: key) } catch { complete = false }
        }
        return complete
    }

    private struct LifecycleState: Codable {
        var missingSince: [String: Date] = [:]
        var pendingDelete: Set<String> = []
    }

    /// Reads, mutates and persists the bookkeeping under one lock.
    @discardableResult
    private func withState<T>(_ body: (inout LifecycleState) -> T) -> T {
        stateLock.lock(); defer { stateLock.unlock() }
        var state = stateURL.flatMap { try? BoundedFile.read($0, maxBytes: BoundedFile.stateLimit) }
            .flatMap { try? JSONDecoder().decode(LifecycleState.self, from: $0) } ?? LifecycleState()
        let result = body(&state)
        if let stateURL, let data = try? JSONEncoder().encode(state) {
            try? OwnerOnlyFile.write(data, to: stateURL)
        }
        return result
    }

    // MARK: Rules shared by the operations above

    fileprivate static let approvalRequired = HTTPRejection(.forbidden, "widget installation requires approval")
    fileprivate static let installationChanged = HTTPRejection(.conflict, "widget installation changed; reload")

    /// The user pressed Revoke or turned Mac access off while this grant was still waiting for its turn.
    private static func unlessEnded<T>(_ grant: () throws -> T) throws -> T {
        do { return try grant() } catch is WidgetApprovalStore.EndedMeanwhile {
            throw HTTPRejection(.conflict, "Access was turned off while this was waiting. Try again if you still want it.")
        }
    }

    /// A user widget only: bundled widgets are never approved, revoked or migrated.
    private func userEntry(_ id: String, installation: String?) throws -> WidgetLibraryEntry {
        let entry = try entry(id, installation: installation)
        guard !entry.isBundled else { throw HTTPRejection(.forbidden, "bundled widgets need no approval") }
        return entry
    }

    private func declaredKeyOfApprovedInstallation(_ id: String, installation: String?, key: String) throws -> WidgetLibraryEntry {
        let entry = try entry(id, installation: installation)
        guard isApproved(entry) else { throw Self.approvalRequired }
        guard entry.manifest.permissions.secrets.contains(key) else {
            throw HTTPRejection(.forbidden, "secret key not declared by widget")
        }
        return entry
    }

    /// Runs `operation` only if `entry` is still the current installation and (for a user widget)
    /// still approved, holding the library and approval locks so neither can change underneath it.
    private func withApprovedInstallation(_ entry: WidgetLibraryEntry, operation: () throws -> Void) throws {
        let completed = try library.withCurrentEntry(id: entry.manifest.id, installationID: entry.installationID) { current in
            guard current.source == entry.source else { throw HTTPRejection(.conflict, "widget source changed; reload") }
            if current.isBundled {
                try operation()
            } else {
                let granted = try approvals.withApproval(widgetID: current.manifest.id, installationID: current.installationID) {
                    try operation()
                    return true
                }
                guard granted == true else { throw Self.approvalRequired }
            }
            return true
        }
        guard completed == true else { throw Self.installationChanged }
    }
}
