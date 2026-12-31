import Foundation
import Darwin
import VardekIPC

public struct WidgetManifest: Codable, Equatable {
    public struct Size: Codable, Equatable {
        public var cols: Int
        public var rows: Int
        public init(cols: Int, rows: Int) { self.cols = cols; self.rows = rows }
    }

    public struct Permissions: Codable, Equatable {
        public var proxy: [String]
        public var secrets: [String]
        /// A program Vardek runs outside the sandbox once the user allows Mac access (ADR 0006).
        /// Optional, so a manifest without it normalizes to the same bytes, and the same
        /// installation ID, as before the field existed.
        public var helper: Helper?
        public init(proxy: [String] = [], secrets: [String] = [], helper: Helper? = nil) {
            self.proxy = proxy
            self.secrets = secrets
            self.helper = helper
        }
    }

    /// `scripts` are joined in order into one program; `every` is seconds between starts.
    public struct Helper: Codable, Equatable {
        public var scripts: [String]
        public var every: Int
    }

    /// Fixed design canvas for scale-to-fit rendering (xemd widgets). Absent = v1 native sizing.
    public struct Canvas: Codable, Equatable {
        public var width: Int
        public var height: Int
    }

    public var id: String
    public var name: String
    public var version: String
    public var entry: String
    public var subscriptions: [String]
    public var sizes: [Size]
    public var settingsSchema: [String: JSONValue]
    public var permissions: Permissions
    /// Auto-refresh interval in seconds; nil = no automatic refresh.
    public var refreshInterval: Int?
    /// Fixed canvas size for scale-to-fit rendering; nil = fill cell (v1 widgets).
    public var canvas: Canvas?
    /// Compatibility shim identifier; e.g. "icue" for iCUE marketplace widgets.
    public var compat: String?
    /// Optional emoji the Admin shows as the widget's icon; nil = fall back to a
    /// built-in per-widget icon or a neutral default. Lets add-on widgets self-describe.
    public var icon: String?

    enum CodingKeys: String, CodingKey {
        case id, name, version, entry, subscriptions, sizes, settingsSchema, permissions
        case refreshInterval, canvas, compat, icon
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        version = try container.decodeIfPresent(String.self, forKey: .version) ?? "0.0.0"
        entry = try container.decodeIfPresent(String.self, forKey: .entry) ?? "index.html"
        subscriptions = try container.decodeIfPresent([String].self, forKey: .subscriptions) ?? []
        sizes = try container.decodeIfPresent([Size].self, forKey: .sizes) ?? [Size(cols: 1, rows: 1)]
        settingsSchema = try container.decodeIfPresent(
            [String: JSONValue].self, forKey: .settingsSchema) ?? [:]
        permissions = try container.decodeIfPresent(
            Permissions.self, forKey: .permissions) ?? Permissions()
        refreshInterval = try container.decodeIfPresent(Int.self, forKey: .refreshInterval)
        canvas = try container.decodeIfPresent(Canvas.self, forKey: .canvas)
        compat = try container.decodeIfPresent(String.self, forKey: .compat)
        icon = try container.decodeIfPresent(String.self, forKey: .icon)
    }
}

public struct WidgetLibraryEntry: Equatable {
    public let manifest: WidgetManifest
    public let source: String   // "bundled" | "user"
    public let folder: URL
    public let files: [String: Data]
    public let installationID: String
    public var isBundled: Bool { source == "bundled" }
    public var secretNamespace: String {
        isBundled ? manifest.id : "installation.\(manifest.id).\(installationID)"
    }
}

public struct WidgetScanError: Equatable {
    public let folder: String
    public let source: String
    public let reason: String
}

/// Scans widget directories for folders containing `manifest.json`.
/// Installs immutable snapshots; user widgets cannot replace bundled identities.
public final class WidgetLibrary: @unchecked Sendable {
    public let bundledDir: URL
    public let userDir: URL

    /// Channels the daemon publishes to widgets. A manifest may subscribe to these and nothing else.
    /// `config` is accepted because AUTHORING documents it; the widget runtime does not forward
    /// config frames, so it opens no channel a widget could not already reach.
    static let dataChannels: Set<String> = ["sensors", "config"]
    /// Bounds on what one scan will hold in memory, whatever is on disk.
    static let defaultMaxWidgetsPerDirectory = 256
    static let defaultMaxLibraryBytes = 512 * 1_024 * 1_024
    /// The two limits above, per instance so tests can use small ones.
    private let maxWidgetsPerDirectory: Int
    private let maxLibraryBytes: Int

    /// Guards the two arrays, for a moment at a time. Reads take only this one.
    private let lock = NSLock()
    /// Held by whatever changes the library or must not see it change (`withCurrentEntry`). That can
    /// last as long as a Keychain call, so nothing that only reads may wait for it. Taken before `lock`.
    private let changes = NSLock()
    private var _entries: [WidgetLibraryEntry] = []
    private var _errors: [WidgetScanError] = []

    public var entries: [WidgetLibraryEntry] { lock.lock(); defer { lock.unlock() }; return _entries }
    public var errors: [WidgetScanError] { lock.lock(); defer { lock.unlock() }; return _errors }

    public convenience init(bundledDir: URL, userDir: URL) {
        self.init(bundledDir: bundledDir, userDir: userDir,
                  maxWidgetsPerDirectory: Self.defaultMaxWidgetsPerDirectory,
                  maxLibraryBytes: Self.defaultMaxLibraryBytes)
    }

    init(bundledDir: URL, userDir: URL,
         maxWidgetsPerDirectory: Int = WidgetLibrary.defaultMaxWidgetsPerDirectory,
         maxLibraryBytes: Int = WidgetLibrary.defaultMaxLibraryBytes) {
        self.bundledDir = URL(fileURLWithPath: bundledDir.path, isDirectory: true)
        self.userDir = URL(fileURLWithPath: userDir.path, isDirectory: true)
        self.maxWidgetsPerDirectory = maxWidgetsPerDirectory
        self.maxLibraryBytes = maxLibraryBytes
        rescan()
    }

    public func entry(id: String) -> WidgetLibraryEntry? {
        entries.first { $0.manifest.id == id }
    }

    /// Serialize short privilege mutations with snapshot publication. Never await
    /// or call back into the library inside this operation.
    func withCurrentEntry<T>(id: String, installationID: String,
                             operation: (WidgetLibraryEntry) throws -> T) rethrows -> T? {
        changes.lock(); defer { changes.unlock() }
        guard let entry = entries.first(where: { $0.manifest.id == id && $0.installationID == installationID }) else { return nil }
        return try operation(entry)
    }

    public func rescan() {
        var byID: [String: WidgetLibraryEntry] = [:]
        var failures: [WidgetScanError] = []
        var seenUserIDs = Set<String>()
        var duplicateUserIDs = Set<String>()
        var libraryBytes = 0   // bundled widgets are scanned first, so user folders cannot crowd them out
        var libraryFull = false   // once set, the remaining folders are reported without being read
        for (dir, source) in [(bundledDir, "bundled"), (userDir, "user")] {
            guard FileManager.default.fileExists(atPath: dir.path) else { continue }
            do {
                let root = try WidgetSnapshot.openDirectory(dir.path)
                defer { close(root) }
                for name in try WidgetSnapshot.names(in: root, limit: maxWidgetsPerDirectory, countingOnlyFolders: true) {
                    let folder = dir.appendingPathComponent(name)
                    // Reading a folder only to refuse it would spend the very memory the cap protects.
                    guard !libraryFull else {
                        failures.append(WidgetScanError(folder: name, source: source,
                            reason: "Installed widgets reached the library size limit; this folder was not read"))
                        continue
                    }
                    do {
                        var files = try WidgetSnapshot.read(folder: name, parent: root)
                        guard let data = files["manifest.json"] else { continue }
                        var manifest = try JSONDecoder().decode(WidgetManifest.self, from: data)
                        try Self.validate(&manifest)
                        try Self.validateHelper(manifest.permissions.helper, name: manifest.name, files: files, source: source)
                        if source == "user" {
                            // com.vardek.* belongs to bundled widgets; "installation." prefixes
                            // installation-scoped secret namespaces (WidgetLibraryEntry.secretNamespace),
                            // so a user id there would alias another installation's secrets via the
                            // legacy-migrate path. Matched case-insensitively.
                            guard !Identifier.isReserved(widgetID: manifest.id) else {
                                throw ManifestError.invalid("ids starting com.vardek. or installation. are reserved")
                            }
                            guard seenUserIDs.insert(manifest.id).inserted else {
                                duplicateUserIDs.insert(manifest.id)
                                throw ManifestError.invalid("Duplicate user widget id: \(manifest.id)")
                            }
                            guard byID[manifest.id] == nil else {
                                throw ManifestError.invalid("User widget cannot replace bundled id: \(manifest.id)")
                            }
                        }
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                        let normalized = try encoder.encode(manifest)
                        guard normalized.count <= WidgetSnapshot.maxFileBytes,
                              files.values.reduce(0, { $0 + $1.count }) - data.count + normalized.count <= WidgetSnapshot.maxTotalBytes else {
                            throw ManifestError.invalid("Normalized widget exceeds the 10 MiB file or 50 MiB installation limit")
                        }
                        files["manifest.json"] = normalized
                        let installedBytes = files.values.reduce(0) { $0 + $1.count }
                        guard libraryBytes + installedBytes <= maxLibraryBytes else {
                            libraryFull = true
                            throw ManifestError.invalid("Installed widgets exceed the library size limit (\(maxLibraryBytes) bytes in total)")
                        }
                        libraryBytes += installedBytes
                        libraryFull = libraryBytes >= maxLibraryBytes
                        byID[manifest.id] = WidgetLibraryEntry(manifest: manifest, source: source,
                            folder: folder, files: files, installationID: WidgetSnapshot.identity(files: files))
                    } catch {
                        failures.append(WidgetScanError(folder: name, source: source, reason: Self.describe(error)))
                    }
                }
            } catch {
                failures.append(WidgetScanError(folder: dir.lastPathComponent, source: source, reason: Self.describe(error)))
            }
        }
        for id in duplicateUserIDs where byID[id]?.source == "user" { byID.removeValue(forKey: id) }
        let sorted = byID.values.sorted { $0.manifest.id < $1.manifest.id }
        changes.lock(); defer { changes.unlock() }
        lock.lock()
        _entries = sorted
        _errors = failures
        lock.unlock()
    }

    /// JSON for `GET /api/widgets`: `{ "widgets": [...], "errors": [...] }`.
    public func libraryJSON(approvalStore: WidgetApprovalStore? = nil) throws -> Data {
        struct WidgetOut: Encodable {
            let id, name, version, entry, source, installationID: String
            let approved, macAccess: Bool
            let subscriptions: [String]
            let sizes: [WidgetManifest.Size]
            let settingsSchema: [String: JSONValue]
            let permissions: WidgetManifest.Permissions
            let refreshInterval: Int?
            let canvas: WidgetManifest.Canvas?
            let compat: String?
            let icon: String?
        }
        struct ErrorOut: Encodable { let folder, source, reason: String }
        struct Envelope: Encodable {
            let widgets: [WidgetOut]
            let errors: [ErrorOut]
        }
        lock.lock()
        let envelope = Envelope(
            widgets: _entries.map {
                WidgetOut(
                    id: $0.manifest.id, name: $0.manifest.name, version: $0.manifest.version,
                    entry: $0.manifest.entry, source: $0.source, installationID: $0.installationID,
                    approved: $0.isBundled || approvalStore?.isApproved(widgetID: $0.manifest.id, installationID: $0.installationID) == true,
                    macAccess: approvalStore?.macAccess(widgetID: $0.manifest.id, installationID: $0.installationID) != nil,
                    subscriptions: $0.manifest.subscriptions, sizes: $0.manifest.sizes,
                    settingsSchema: $0.manifest.settingsSchema,
                    permissions: $0.manifest.permissions,
                    refreshInterval: $0.manifest.refreshInterval,
                    canvas: $0.manifest.canvas,
                    compat: $0.manifest.compat,
                    icon: $0.manifest.icon)
            },
            errors: _errors.map { ErrorOut(folder: $0.folder, source: $0.source, reason: $0.reason) })
        lock.unlock()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(envelope)
    }

    enum ManifestError: Error { case invalid(String) }

    private static func validate(_ manifest: inout WidgetManifest) throws {
        guard Identifier.isValid(manifest.id, as: .widgetID)
        else { throw ManifestError.invalid("id must be 1-128 ASCII characters of A-Z a-z 0-9 _ . - with no leading '.'") }
        // The only names {{secret:KEY}} can inject; anything else could be stored but never used.
        guard manifest.permissions.secrets.allSatisfy({ Identifier.isValid($0, as: .secretKey) })
        else { throw ManifestError.invalid("permissions.secrets entries must be A-Z a-z 0-9 _ (max 128)") }
        // Revoking looks each one up in the Keychain while the library is locked.
        guard manifest.permissions.secrets.count <= 64
        else { throw ManifestError.invalid("permissions.secrets must have at most 64 entries") }
        guard !manifest.name.isEmpty else { throw ManifestError.invalid("empty name") }
        guard !manifest.sizes.isEmpty,
              manifest.sizes.allSatisfy({ $0.cols >= 1 && $0.rows >= 1 })
        else { throw ManifestError.invalid("sizes must be non-empty with positive spans") }
        // Everything below reaches the trusted dashboard page as-is, so it is bounded here.
        guard manifest.sizes.count <= 64, manifest.sizes.allSatisfy({ $0.cols <= 32 && $0.rows <= 32 })
        else { throw ManifestError.invalid("sizes must be at most 64 entries of at most 32 columns and rows") }
        guard Set(manifest.subscriptions).count == manifest.subscriptions.count,
              manifest.subscriptions.allSatisfy({ Self.dataChannels.contains($0) })
        else { throw ManifestError.invalid("subscriptions may only name each of these once: \(Self.dataChannels.sorted().joined(separator: ", "))") }
        if let interval = manifest.refreshInterval {
            guard (1...86_400).contains(interval)
            else { throw ManifestError.invalid("refreshInterval must be 1-86400 seconds") }
        }
        if let canvas = manifest.canvas {
            guard (1...16_384).contains(canvas.width), (1...16_384).contains(canvas.height)
            else { throw ManifestError.invalid("canvas width and height must be 1-16384") }
        }
        let entryComponents = manifest.entry.split(separator: "/").filter { $0 != "." }
        guard !manifest.entry.hasPrefix("/"), !entryComponents.isEmpty,
              !entryComponents.contains(".."),
              !manifest.entry.contains(where: { "%?#\\:".contains($0) }),
              manifest.entry.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else { throw ManifestError.invalid("entry must be a relative path inside the widget folder") }
        manifest.entry = entryComponents.joined(separator: "/")
        guard ["html", "htm"].contains((manifest.entry as NSString).pathExtension.lowercased())
        else { throw ManifestError.invalid("entry must be an HTML document (.html or .htm)") }
        guard manifest.permissions.proxy.allSatisfy({ ProxyPermission($0) != nil })
        else { throw ManifestError.invalid("proxy permissions must be HTTPS origins with valid ports and optional path globs") }
    }

    /// A script must be a file of the snapshot, so its path needs no rule of its own.
    private static func validateHelper(_ helper: WidgetManifest.Helper?, name: String, files: [String: Data], source: String) throws {
        guard let helper else { return }
        // Bundled widgets need no approval, so one with a helper would skip the warning.
        guard source == "user" else { throw ManifestError.invalid("a bundled widget cannot have permissions.helper") }
        // The name stands in the warning's title; scalars are counted because one visible character can hold thousands.
        let plain = name.unicodeScalars.count <= 64 && !name.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) || "\"\u{201C}\u{201D}".unicodeScalars.contains($0)
        }
        guard plain else {
            throw ManifestError.invalid("a widget with permissions.helper needs a name of at most 64 characters without control characters or double quotes")
        }
        guard (1...8).contains(helper.scripts.count), Set(helper.scripts).count == helper.scripts.count,
              helper.scripts.allSatisfy({ $0.hasSuffix(".js") && files[$0] != nil })
        else { throw ManifestError.invalid("permissions.helper.scripts must name 1-8 different .js files in the widget folder") }
        guard (60...86_400).contains(helper.every)
        else { throw ManifestError.invalid("permissions.helper.every must be 60-86400 seconds") }
    }

    private static func describe(_ error: Error) -> String {
        if case ManifestError.invalid(let reason) = error { return reason }
        if error is DecodingError { return "manifest.json is not a valid manifest: \(error)" }
        return "\(error)"
    }
}
