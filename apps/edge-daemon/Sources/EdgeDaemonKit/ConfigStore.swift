import Foundation
import VardekIPC

public enum ConfigError: Error, Equatable {
    case invalid(String)
    /// The caller edited an older revision; nothing was written.
    case conflict
}

public final class ConfigStore: @unchecked Sendable {
    public let url: URL
    private var _config: EdgeConfig
    public var config: EdgeConfig { lock.lock(); defer { lock.unlock() }; return _config }
    /// Changes on every accepted write or reload. The boot prefix keeps a
    /// revision from a previous daemon run from ever matching.
    private let bootID = String(UUID().uuidString.prefix(8))
    private var _revisionCounter = 0
    public var revision: String { lock.lock(); defer { lock.unlock() }; return "\(bootID)-\(_revisionCounter)" }
    public var onChange: ((EdgeConfig) -> Void)?

    private let lock = NSLock()

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    /// `initial` is written only when there is no config file yet.
    public init(url: URL, initial: EdgeConfig = .default) throws {
        self.url = url
        if FileManager.default.fileExists(atPath: url.path) {
            OwnerOnlyFile.restrict(url)   // pre-1.0.22 files were 0644 in a 0755 folder
            let data = try Self.readConfigFile(url)
            let loaded: EdgeConfig
            do {
                loaded = try JSONDecoder().decode(EdgeConfig.self, from: data)
            } catch {
                throw ConfigError.invalid("not a valid config document: \(error)")
            }
            self._config = try Self.loadedOrRepaired(loaded, writingRepairTo: url)
        } else {
            self._config = initial
            try Self.atomicWrite(Self.encoder().encode(_config), to: url)
            OwnerOnlyFile.restrict(url)
        }
    }

    public func currentJSON() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        return try Self.encoder().encode(_config)
    }

    /// Config and its revision read together, so they always describe the same state.
    /// `redacted` clears action command text (see `EdgeConfig.redactingActionCommands`); the
    /// revision is the same either way, so an Admin read and a dashboard read agree on it.
    public func currentJSONAndRevision(redacted: Bool = false) throws -> (json: Data, revision: String) {
        lock.lock()
        defer { lock.unlock() }
        let config = redacted ? _config.redactingActionCommands() : _config
        return (try Self.encoder().encode(config), "\(bootID)-\(_revisionCounter)")
    }

    @discardableResult
    public func replace(withJSON data: Data, expectedRevision: String? = nil) throws -> EdgeConfig {
        try replaceWithRevision(json: data, expectedRevision: expectedRevision).config
    }

    /// `replace(withJSON:)` that also reports the revision of the write it made. Reading `revision`
    /// afterwards could name a later writer's state, and the caller's next `If-Match` would then
    /// match a state it never saw.
    public func replaceWithRevision(json data: Data, expectedRevision: String? = nil) throws -> (config: EdgeConfig, revision: String) {
        let candidate: EdgeConfig
        do {
            candidate = try JSONDecoder().decode(EdgeConfig.self, from: data)
        } catch {
            throw ConfigError.invalid("not a valid config document: \(error)")
        }
        guard let committed = try update(expectedRevision: expectedRevision, { _ in candidate }) else {
            preconditionFailure("a transform that returns a value always commits")
        }
        return committed
    }

    /// Replace the live config from an already-decoded value through the same
    /// validate + atomic-write + notify path as `replace(withJSON:)`. Lets
    /// in-process callers skip a needless encode→decode round-trip of a config they already hold.
    /// `expectedRevision` (optional): the revision the caller's edit was based
    /// on; a mismatch throws `.conflict` without writing (no silent lost update).
    /// Replaces the whole config from a value read earlier; to change part of it, use `update`.
    @discardableResult
    public func replace(with candidate: EdgeConfig, expectedRevision: String? = nil) throws -> EdgeConfig {
        guard let committed = try update(expectedRevision: expectedRevision, { _ in candidate }) else {
            preconditionFailure("a transform that returns a value always commits")
        }
        return committed.config
    }

    /// Read-modify-write in one critical section. `transform` sees the config exactly as it will be
    /// replaced, so a writer that lands between a read and a write cannot have its edit overwritten
    /// by a stale copy. Return nil for "no change": nothing is written and the revision stays.
    /// Validation, the revision check and the atomic write all happen under the same lock; `onChange`
    /// runs after it is released. `transform` runs under the lock, so keep it pure and quick.
    @discardableResult
    public func update(expectedRevision: String? = nil,
                       _ transform: (EdgeConfig) throws -> EdgeConfig?) throws -> (config: EdgeConfig, revision: String)? {
        let committed: (config: EdgeConfig, revision: String, onChange: ((EdgeConfig) -> Void)?)? = try {
            lock.lock()
            defer { lock.unlock() }
            guard let candidate = try transform(_config) else { return nil }
            try Self.validate(candidate)
            let encoded = try Self.encoder().encode(candidate)
            if let expectedRevision, expectedRevision != "\(bootID)-\(_revisionCounter)" {
                throw ConfigError.conflict
            }
            try Self.atomicWrite(encoded, to: url)
            _config = candidate
            _revisionCounter += 1
            return (candidate, "\(bootID)-\(_revisionCounter)", onChange)
        }()
        guard let committed else { return nil }
        committed.onChange?(committed.config)
        return (committed.config, committed.revision)
    }

    /// Copies the named profile's widgets+carousel into the live set and
    /// persists+broadcasts via the same validated path `replace(with:)` uses.
    /// Returns nil if no profile with that name exists — that's a lookup miss,
    /// not a validation failure, so it doesn't throw ConfigError; the caller
    /// (a route) maps nil to 404 the same way it already does for other
    /// not-found resources.
    @discardableResult
    public func activateProfile(named name: String) throws -> EdgeConfig? {
        // One critical section: the profile is looked up in, and copied onto, the same config that is written.
        // One critical section: the profile is looked up in, and copied onto, the same config that is written.
        try update { current in
            guard let profile = current.profiles.first(where: { $0.name == name }) else { return nil }
            var next = current
            next.widgets = profile.widgets
            next.carousel = profile.carousel
            next.activeProfile = profile.name
            return next
        }?.config
    }

    /// Add-ons moved from `com.vardek.<name>` (reserved for bundled widgets since
    /// 1.0.18) to `app.vardek.<name>`. A placement whose retired id no longer
    /// resolves is pointed at the renamed add-on when that is installed as a USER
    /// widget, keeping its instance id and non-secret settings. Approval and
    /// secrets are deliberately not carried over: the new installation needs
    /// approval and its keys re-entered (copying keys out of a com.vardek.*
    /// namespace is the aliasing the reservation prevents). `source` returns the
    /// library source ("bundled"/"user") for an id, or nil if not installed.
    /// Returns nil when nothing changed.
    @discardableResult
    public func adoptRenamedAddons(source: (String) -> String?) throws -> EdgeConfig? {
        // `source` takes the widget library's lock, so it is asked here, outside this store's lock. Its
        // answers are per id and stay true if the config moves before the update below.
        let snapshot = config
        let ids = snapshot.widgets.map(\.widgetId) + snapshot.profiles.flatMap { $0.widgets.map(\.widgetId) }
        var adopted: [String: String] = [:]
        for id in Set(ids) where id.hasPrefix(Self.retiredAddonPrefix) && source(id) == nil {
            let candidate = Self.addonPrefix + id.dropFirst(Self.retiredAddonPrefix.count)
            if source(candidate) == "user" { adopted[id] = candidate }
        }
        guard !adopted.isEmpty else { return nil }
        func renamed(_ i: EdgeConfig.WidgetInstance) -> EdgeConfig.WidgetInstance {
            guard let candidate = adopted[i.widgetId] else { return i }
            var next = i
            next.widgetId = candidate
            return next
        }
        return try update { current in
            var next = current
            next.widgets = next.widgets.map(renamed)
            next.profiles = next.profiles.map { p in var p = p; p.widgets = p.widgets.map(renamed); return p }
            return next == current ? nil : next
        }?.config
    }

    static let retiredAddonPrefix = "com.vardek."
    static let addonPrefix = "app.vardek."

    /// Validates `loaded`; if validation fails only because of grid-fit
    /// violations (overlap / out-of-bounds — the check ConfigStore gained
    /// after 1.0.7 already shipped), repairs by dropping the offending
    /// instances, persists the repair, logs what was dropped, and returns
    /// the repaired config. Any other validation failure (bad version, bad
    /// port, ...) is rethrown unchanged — this only recovers pre-existing
    /// bad layouts, it does not paper over a genuinely corrupt file. Cold
    /// start only; `reloadFromDisk` never repairs. See ADR-0001.
    private static func loadedOrRepaired(_ loaded: EdgeConfig, writingRepairTo url: URL) throws -> EdgeConfig {
        do {
            try validate(loaded)
            return loaded
        } catch {
            var (repaired, dropped) = repairingGridFit(loaded)
            // A stricter identifier rule must not stop the daemon launching: an action whose
            // id no route can name is unusable, so drop it rather than refuse the whole file.
            let usable = repaired.actions.filter { Identifier.isValid($0.id, as: .actionID) }
            if usable.count != repaired.actions.count {
                dropped += repaired.actions.filter { !Identifier.isValid($0.id, as: .actionID) }
                    .map { "action \($0.id.debugDescription): invalid id" }
                repaired.actions = usable
            }
            let (renamedConfig, renamed) = repairingProfileNames(repaired)
            repaired = renamedConfig
            dropped += renamed
            guard !dropped.isEmpty else { throw error }
            try validate(repaired)
            for reason in dropped {
                FileHandle.standardError.write(Data(
                    "[Vardek] ConfigStore: repaired invalid entry on load — \(reason)\n".utf8))
            }
            try atomicWrite(encoder().encode(repaired), to: url)
            return repaired
        }
    }

    /// Profile names travel in a URL path segment (`/api/profiles/<name>/activate`), so a name
    /// holding `/`, `\` or a control character could never be activated. Rename such profiles
    /// (bad characters become `-`, with a numeric suffix on collision) and keep the active
    /// profile pointing at the renamed one.
    private static func repairingProfileNames(_ config: EdgeConfig) -> (repaired: EdgeConfig, renamed: [String]) {
        var repaired = config
        var taken = Set(config.profiles.map(\.name).filter { Identifier.isValid($0, as: .profileName) })
        var renamed: [String] = []
        for index in repaired.profiles.indices where !Identifier.isValid(repaired.profiles[index].name, as: .profileName) {
            let old = repaired.profiles[index].name
            var base = String(String.UnicodeScalarView(old.unicodeScalars.map { Identifier.isUnsafeNameScalar($0) ? "-" : $0 }))
            if base.isEmpty { base = "Profile" }
            var candidate = base
            var suffix = 2
            while taken.contains(candidate) { candidate = "\(base) \(suffix)"; suffix += 1 }
            taken.insert(candidate)
            repaired.profiles[index].name = candidate
            if repaired.activeProfile == old { repaired.activeProfile = candidate }
            renamed.append("profile \(old.debugDescription) renamed to \(candidate.debugDescription)")
        }
        return (repaired, renamed)
    }

    /// Drops enabled instances (in the live widget set and every profile)
    /// that overlap another instance on the same page or fall outside the
    /// grid, keeping everything else.
    private static func repairingGridFit(_ config: EdgeConfig) -> (repaired: EdgeConfig, dropped: [String]) {
        var repaired = config
        var dropped: [String] = []
        let (fittingWidgets, widgetViolations) = partitionByGridFit(
            config.widgets, grid: config.grid, context: "config")
        repaired.widgets = fittingWidgets
        dropped += widgetViolations
        repaired.profiles = config.profiles.map { profile in
            var p = profile
            let (fitting, violations) = partitionByGridFit(
                profile.widgets, grid: config.grid, context: "profile \(profile.name)")
            p.widgets = fitting
            dropped += violations
            return p
        }
        return (repaired, dropped)
    }

    /// Partitions `widgets` into instances that fit `grid` without
    /// overlapping another *enabled* instance on the same page, and
    /// instances that don't. Disabled instances are always kept and never
    /// occupy space. Order-dependent: the first instance to claim a cell
    /// wins; a later conflicting instance is reported as the violator —
    /// mirrors admin's client-side `occupiedCells`/`fits` prediction.
    private static func partitionByGridFit(
        _ widgets: [EdgeConfig.WidgetInstance], grid: EdgeConfig.Grid, context: String
    ) -> (fitting: [EdgeConfig.WidgetInstance], violations: [String]) {
        struct Cell: Hashable { let col: Int; let row: Int }
        var occupiedByPage: [Int: Set<Cell>] = [:]
        var fitting: [EdgeConfig.WidgetInstance] = []
        var violations: [String] = []
        for instance in widgets {
            guard instance.enabled else { fitting.append(instance); continue }
            let slot = instance.slot
            let (colEnd, colOverflow) = slot.col.addingReportingOverflow(slot.cols)
            let (rowEnd, rowOverflow) = slot.row.addingReportingOverflow(slot.rows)
            let outOfBounds = slot.col < 0 || slot.row < 0 || slot.cols < 1 || slot.rows < 1 ||
                colOverflow || rowOverflow || colEnd > grid.columns || rowEnd > grid.rows
            if outOfBounds {
                violations.append("\(instance.instanceId): slot out of bounds (\(context))")
                continue
            }
            var occupied = occupiedByPage[instance.page, default: []]
            let cells = (slot.col..<(slot.col + slot.cols)).flatMap { c in
                (slot.row..<(slot.row + slot.rows)).map { r in Cell(col: c, row: r) }
            }
            if cells.contains(where: occupied.contains) {
                violations.append("\(instance.instanceId): overlaps another widget (\(context))")
                continue
            }
            cells.forEach { occupied.insert($0) }
            occupiedByPage[instance.page] = occupied
            fitting.append(instance)
        }
        return (fitting, violations)
    }

    private static func validate(_ config: EdgeConfig) throws {
        guard config.version == 1 else {
            throw ConfigError.invalid("unsupported config version \(config.version)")
        }
        guard (1...32).contains(config.grid.columns), (1...32).contains(config.grid.rows) else {
            throw ConfigError.invalid("grid dimensions must be between 1 and 32")
        }
        guard (1...65535).contains(config.daemon.port) else {
            throw ConfigError.invalid("daemon.port must be 1-65535")
        }
        try validateWidgetSet(config.widgets, carousel: config.carousel, grid: config.grid, context: "config")
        var seenProfiles = Set<String>()
        for profile in config.profiles {
            guard Identifier.isValid(profile.name, as: .profileName) else {
                throw ConfigError.invalid("profile name must not be empty or contain '/', '\\' or control characters")
            }
            guard seenProfiles.insert(profile.name).inserted else {
                throw ConfigError.invalid("duplicate profile name \(profile.name)")
            }
            try validateWidgetSet(profile.widgets, carousel: profile.carousel,
                                  grid: config.grid, context: "profile \(profile.name)")
        }
        var seenActionIds = Set<String>()
        for action in config.actions {
            guard Identifier.isValid(action.id, as: .actionID) else {
                throw ConfigError.invalid("action id must be 1-128 characters of A-Z a-z 0-9 _ . - with no leading '.' (id: \(action.id))")
            }
            guard seenActionIds.insert(action.id).inserted else {
                throw ConfigError.invalid("duplicate action id \(action.id)")
            }
            guard ["open", "shell", "applescript", "profile"].contains(action.type) else {
                throw ConfigError.invalid("action type must be open/shell/applescript/profile (id: \(action.id))")
            }
            guard !action.command.isEmpty else {
                throw ConfigError.invalid("action command must not be empty (id: \(action.id))")
            }
        }
        if let brightness = config.brightness {
            for level in [brightness.day, brightness.night] {
                guard (0...100).contains(level) else {
                    throw ConfigError.invalid("brightness levels must be 0-100")
                }
            }
            for time in [brightness.dayStart, brightness.nightStart] {
                guard BrightnessScheduler.minutesOfDay(time) != nil else {
                    throw ConfigError.invalid("brightness times must be HH:MM (got \(time))")
                }
            }
        }
        if let background = config.background {
            if let image = background.image {
                guard Identifier.isValid(image, as: .backgroundFilename) else {
                    throw ConfigError.invalid("background.image must be a plain filename with extension png/jpg/jpeg/webp")
                }
            }
            if let color = background.color {
                let hex = color.dropFirst()
                guard color.hasPrefix("#"), hex.count == 6,
                      hex.allSatisfy({ $0.isHexDigit }) else {
                    throw ConfigError.invalid("background.color must be #RRGGBB")
                }
            }
        }
    }

    /// Widget-array rules shared by the live set and every profile snapshot.
    private static func validateWidgetSet(_ widgets: [EdgeConfig.WidgetInstance],
                                          carousel: EdgeConfig.Carousel,
                                          grid: EdgeConfig.Grid,
                                          context: String) throws {
        let ids = widgets.map(\.instanceId)
        guard Set(ids).count == ids.count else {
            throw ConfigError.invalid("duplicate instanceId in \(context)")
        }
        for instance in widgets {
            guard instance.page >= 0 else {
                throw ConfigError.invalid("widget page must be >= 0 (instanceId: \(instance.instanceId), \(context))")
            }
        }
        let (_, violations) = partitionByGridFit(widgets, grid: grid, context: context)
        if let violation = violations.first {
            throw ConfigError.invalid(violation)
        }
        guard carousel.intervalSec >= 0 else {
            throw ConfigError.invalid("carousel.intervalSec must be >= 0 in \(context)")
        }
    }

    /// Re-reads the config file after an external (hand) edit. Returns the new
    /// config when it differs from memory, nil when identical. Throws
    /// ConfigError.invalid on unreadable/invalid content, leaving memory untouched.
    @discardableResult
    public func reloadFromDisk() throws -> EdgeConfig? {
        // The file is read under the lock. Read outside it, a write could land between the read and
        // the swap and a stale copy would replace the newer config in memory while disk kept the new one.
        lock.lock()
        defer { lock.unlock() }
        let data = try Self.readConfigFile(url)
        let candidate: EdgeConfig
        do {
            candidate = try JSONDecoder().decode(EdgeConfig.self, from: data)
        } catch {
            throw ConfigError.invalid("not a valid config document: \(error)")
        }
        try Self.validate(candidate)
        guard candidate != _config else { return nil }
        _config = candidate
        _revisionCounter += 1
        return candidate
    }

    /// The one place config.json is read from disk. A link (open fails with ELOOP) or a non-regular
    /// file is a planted or mistaken path, so it gets a plain message instead of a raw POSIXError dump.
    private static func readConfigFile(_ url: URL) throws -> Data {
        do {
            return try BoundedFile.read(url, maxBytes: BoundedFile.configLimit)
        } catch let error as POSIXError where error.code == .ELOOP {
            throw ConfigError.invalid(notAPlainFile)
        } catch let refused as BoundedFile.Refused where refused.description == "not a regular file" {
            throw ConfigError.invalid(notAPlainFile)
        } catch {
            throw ConfigError.invalid("config file unreadable: \(error)")
        }
    }

    private static let notAPlainFile = "config.json is a symbolic link or not a regular file; replace it with the file itself"

    private static func atomicWrite(_ data: Data, to url: URL) throws {
        try OwnerOnlyFile.write(data, to: url)
    }
}
