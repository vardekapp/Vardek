import Foundation
import Testing
@testable import EdgeDaemonKit

struct ConfigStoreTests {
    private func temporaryConfigURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-tests-\(UUID().uuidString)")
            .appendingPathComponent("config.json")
    }

    // MARK: read-modify-write is one step

    /// A build without Vardek's own widgets starts empty; an existing config is never replaced.
    @Test func theInitialConfigIsUsedOnlyWhenThereIsNoFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-initial-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var empty = EdgeConfig.default
        empty.widgets = []
        #expect(try ConfigStore(url: url, initial: empty).config == empty)
        #expect(try ConfigStore(url: url).config == empty)
    }

    @Test func concurrentUpdatesNeverLoseAnEdit() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let start = store.config.daemon.port
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            for _ in 0..<25 { _ = try? store.update { var next = $0; next.daemon.port += 1; return next } }
        }
        #expect(store.config.daemon.port == start + 100)
    }

    @Test func activatingAProfileCannotOverwriteAConcurrentEdit() throws {
        // activateProfile used to read the config, then write it back in a second step; an edit saved
        // in between (an Admin save, a macro tap) was silently replaced by the stale copy.
        let store = try ConfigStore(url: temporaryConfigURL())
        var seeded = store.config
        seeded.profiles = [EdgeConfig.Profile(name: "day", widgets: [], carousel: EdgeConfig.Carousel(intervalSec: 15))]
        try store.replace(with: seeded)
        let start = store.config.daemon.port
        DispatchQueue.concurrentPerform(iterations: 2) { worker in
            if worker == 0 {
                for _ in 0..<25 { _ = try? store.activateProfile(named: "day") }
            } else {
                for _ in 0..<25 { _ = try? store.update { var next = $0; next.daemon.port += 1; return next } }
            }
        }
        #expect(store.config.daemon.port == start + 25)
        #expect(store.config.activeProfile == "day")
    }

    @Test func reloadingFromDiskCannotReplaceANewerWriteWithAStaleRead() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        DispatchQueue.concurrentPerform(iterations: 2) { worker in
            if worker == 0 {
                for _ in 0..<100 { _ = try? store.reloadFromDisk() }
            } else {
                for _ in 0..<25 { _ = try? store.update { var next = $0; next.daemon.port += 1; return next } }
            }
        }
        // Memory and disk must describe the same config once both have finished.
        let onDisk = try JSONDecoder().decode(EdgeConfig.self, from: Data(contentsOf: store.url))
        #expect(store.config == onDisk)
    }

    @Test func updateReturnsTheRevisionOfItsOwnWrite() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let first = try #require(try store.update { var next = $0; next.carousel.intervalSec = 11; return next })
        #expect(first.revision == store.revision)
        #expect(first.config.carousel.intervalSec == 11)
        let second = try #require(try store.update { var next = $0; next.carousel.intervalSec = 12; return next })
        #expect(second.revision == store.revision)
        #expect(second.revision != first.revision)
        // A caller holding the first revision is told it is stale, and nothing is written.
        #expect(throws: ConfigError.conflict) {
            try store.update(expectedRevision: first.revision) { var next = $0; next.carousel.intervalSec = 99; return next }
        }
        #expect(store.config.carousel.intervalSec == 12)
    }

    @Test func updateReturningNilWritesNothing() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let before = store.revision
        #expect(try store.update { _ in nil } == nil)
        #expect(store.revision == before)
    }

    @Test func updateKeepsValidationAndLeavesTheStoreUntouchedOnFailure() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let before = store.config
        #expect(throws: ConfigError.self) {
            try store.update { var next = $0; next.carousel.intervalSec = -1; return next }
        }
        #expect(store.config == before)
    }

    @Test func redactingActionCommandsClearsOnlyTheCommandText() {
        var config = EdgeConfig.default
        config.display = "edge"
        config.actions = [
            EdgeConfig.ActionSpec(id: "say", label: "Say", icon: "mic", type: "shell", command: "say hello"),
            EdgeConfig.ActionSpec(id: "day", label: "Day", type: "profile", command: "day"),
        ]
        let redacted = config.redactingActionCommands()
        #expect(redacted.actions.map(\.command) == ["", ""])
        #expect(redacted.actions.map(\.id) == ["say", "day"])
        #expect(redacted.actions.map(\.label) == ["Say", "Day"])
        #expect(redacted.actions.map(\.icon) == ["mic", nil])
        #expect(redacted.actions.map(\.type) == ["shell", "profile"])
        var rest = redacted; rest.actions = config.actions
        #expect(rest == config)                              // nothing else changed
        #expect(config.actions[0].command == "say hello")    // the original is untouched
    }

    @Test func createsDefaultConfigWhenFileMissing() throws {
        let url = temporaryConfigURL()
        let store = try ConfigStore(url: url)
        #expect(store.config == EdgeConfig.default)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func loadsExistingConfig() throws {
        let url = temporaryConfigURL()
        var config = EdgeConfig.default
        config.daemon.port = 9999
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(config).write(to: url)
        let store = try ConfigStore(url: url)
        #expect(store.config.daemon.port == 9999)
    }

    @Test func replacePersistsAndNotifies() throws {
        let url = temporaryConfigURL()
        let store = try ConfigStore(url: url)
        var received: EdgeConfig?
        store.onChange = { received = $0 }
        var config = EdgeConfig.default
        config.display = "edge"
        let data = try JSONEncoder().encode(config)
        let applied = try store.replace(withJSON: data)
        #expect(applied.display == "edge")
        #expect(received?.display == "edge")
        let reloaded = try ConfigStore(url: url)
        #expect(reloaded.config.display == "edge")
    }

    @Test func replaceRejectsInvalidJSON() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        #expect(throws: ConfigError.self) {
            try store.replace(withJSON: Data("not json".utf8))
        }
        #expect(store.config == EdgeConfig.default)
    }

    @Test func replaceRejectsWrongVersion() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        var config = EdgeConfig.default
        config.version = 2
        #expect(throws: ConfigError.self) {
            try store.replace(withJSON: try JSONEncoder().encode(config))
        }
    }

    @Test func replaceRejectsDuplicateInstanceIds() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        var config = EdgeConfig.default
        config.widgets.append(config.widgets[0])
        #expect(throws: ConfigError.self) {
            try store.replace(withJSON: try JSONEncoder().encode(config))
        }
    }

    @Test func defaultConfigMatchesSpec() {
        let config = EdgeConfig.default
        #expect(config.version == 1)
        #expect(config.display == "auto")
        #expect(config.daemon.port == 8137)
        #expect(config.grid == EdgeConfig.Grid(columns: 8, rows: 2, gutterPx: 8))
        #expect(config.widgets.count == 1)
        #expect(config.widgets[0].widgetId == "com.vardek.system-sensors")
        #expect(config.widgets[0].slot == EdgeConfig.Slot(col: 0, row: 0, cols: 3, rows: 2))
    }

    @Test func rejectsOutOfRangePort() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-port-\(UUID().uuidString)")
            .appendingPathComponent("config.json")
        let store = try ConfigStore(url: url)
        var bad = EdgeConfig.default
        bad.daemon.port = 0
        let zeroPort = try JSONEncoder().encode(bad)
        #expect(throws: ConfigError.self) { try store.replace(withJSON: zeroPort) }
        bad.daemon.port = 70000
        let hugePort = try JSONEncoder().encode(bad)
        #expect(throws: ConfigError.self) { try store.replace(withJSON: hugePort) }
        #expect(store.config.daemon.port == 8137)
    }

    @Test func initRejectsOutOfRangePortInFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-initport-\(UUID().uuidString)")
            .appendingPathComponent("config.json")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var bad = EdgeConfig.default
        bad.daemon.port = 70000
        try JSONEncoder().encode(bad).write(to: url)
        #expect(throws: ConfigError.self) { try ConfigStore(url: url) }
    }

    // MARK: - Phase 4 Task 2: page + carousel

    /// Verbatim v1 fixture (no new keys) must decode with page=0 and intervalSec=30 defaults.
    @Test func v1FixtureDecodesWithDefaults() throws {
        let fixture = """
        {
          "version": 1,
          "display": "auto",
          "daemon": { "port": 8137 },
          "grid": { "columns": 8, "rows": 2, "gutterPx": 8 },
          "widgets": [
            {
              "widgetId": "com.vardek.system-sensors",
              "instanceId": "sensors-1",
              "enabled": true,
              "slot": { "col": 0, "row": 0, "cols": 3, "rows": 2 },
              "settings": {}
            },
            {
              "widgetId": "com.vardek.clock",
              "instanceId": "clock-1",
              "enabled": true,
              "slot": { "col": 3, "row": 0, "cols": 2, "rows": 2 },
              "settings": {}
            },
            {
              "widgetId": "com.vardek.custom-html",
              "instanceId": "custom-html-1",
              "enabled": false,
              "slot": { "col": 5, "row": 0, "cols": 2, "rows": 2 },
              "settings": { "url": "" }
            }
          ]
        }
        """
        let config = try JSONDecoder().decode(EdgeConfig.self, from: Data(fixture.utf8))
        #expect(config.carousel.intervalSec == 30)
        #expect(config.widgets.allSatisfy { $0.page == 0 })
    }

    /// Round-trip encode of EdgeConfig.default must contain both new keys (canonicalization proof).
    @Test func roundTripContainsNewKeys() throws {
        let data = try JSONEncoder().encode(EdgeConfig.default)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("\"page\""))
        #expect(json.contains("\"carousel\""))
    }

    /// replace(withJSON:) must reject page < 0.
    @Test func replaceRejectsNegativePage() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let negPage = """
        {"version":1,"display":"auto","daemon":{"port":8137},"grid":{"columns":8,"rows":2,"gutterPx":8},\
        "widgets":[{"widgetId":"w","instanceId":"i","enabled":true,\
        "slot":{"col":0,"row":0,"cols":1,"rows":1},"settings":{},"page":-1}],\
        "carousel":{"intervalSec":30}}
        """
        #expect(throws: ConfigError.self) {
            try store.replace(withJSON: Data(negPage.utf8))
        }
    }

    /// replace(withJSON:) must reject intervalSec < 0.
    @Test func replaceRejectsNegativeCarouselInterval() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let negInterval = """
        {"version":1,"display":"auto","daemon":{"port":8137},"grid":{"columns":8,"rows":2,"gutterPx":8},\
        "widgets":[{"widgetId":"w","instanceId":"i","enabled":true,\
        "slot":{"col":0,"row":0,"cols":1,"rows":1},"settings":{}}],\
        "carousel":{"intervalSec":-1}}
        """
        #expect(throws: ConfigError.self) {
            try store.replace(withJSON: Data(negInterval.utf8))
        }
    }

    // MARK: Background validation (Phase 8)

    private func configJSON(background: String) -> Data {
        Data("""
        {"version":1,"display":"auto","daemon":{"port":8137},"grid":{"columns":8,"rows":2,"gutterPx":8},\
        "widgets":[],"carousel":{"intervalSec":30},"background":\(background)}
        """.utf8)
    }

    @Test func backgroundAbsentDecodesNil() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        #expect(store.config.background == nil)
    }

    @Test func backgroundValidValuesAccepted() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let applied = try store.replace(
            withJSON: configJSON(background: ##"{"color":"#112233","image":"wall.png"}"##))
        #expect(applied.background?.color == "#112233")
        #expect(applied.background?.image == "wall.png")
    }

    @Test func backgroundRejectsBadFilenames() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        for bad in ["../x.png", "a/b.png", ".hidden.png", "wall.gif", "wall", ""] {
            #expect(throws: ConfigError.self, "should reject \(bad)") {
                try store.replace(withJSON: configJSON(background: #"{"image":"\#(bad)"}"#))
            }
        }
    }

    // MARK: Profiles validation (Phase 10)

    @Test func profilesAbsentDecodesEmpty() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        #expect(store.config.profiles.isEmpty)
        #expect(store.config.activeProfile == nil)
    }

    @Test func profilesRejectDuplicateNamesAndBadWidgets() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let base = #"{"version":1,"display":"auto","daemon":{"port":8137},"grid":{"columns":8,"rows":2,"gutterPx":8},"widgets":[],"carousel":{"intervalSec":30},"profiles":"#
        let dupName = base + #"[{"name":"a","widgets":[],"carousel":{"intervalSec":0}},{"name":"a","widgets":[],"carousel":{"intervalSec":0}}]}"#
        let dupInstance = base + #"[{"name":"a","widgets":[{"widgetId":"w","instanceId":"i","enabled":true,"slot":{"col":0,"row":0,"cols":1,"rows":1},"settings":{}},{"widgetId":"w","instanceId":"i","enabled":true,"slot":{"col":1,"row":0,"cols":1,"rows":1},"settings":{}}],"carousel":{"intervalSec":0}}]}"#
        let negInterval = base + #"[{"name":"a","widgets":[],"carousel":{"intervalSec":-1}}]}"#
        for bad in [dupName, dupInstance, negInterval] {
            #expect(throws: ConfigError.self) {
                try store.replace(withJSON: Data(bad.utf8))
            }
        }
    }

    // MARK: activateProfile

    @Test func activateProfileCopiesWidgetsAndCarouselIntoLiveSet() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        var config = EdgeConfig.default
        config.profiles = [EdgeConfig.Profile(
            name: "night",
            widgets: [EdgeConfig.WidgetInstance(
                widgetId: "com.vardek.clock", instanceId: "clock-night", enabled: true,
                slot: EdgeConfig.Slot(col: 0, row: 0, cols: 2, rows: 2), settings: [:])],
            carousel: EdgeConfig.Carousel(intervalSec: 0))]
        _ = try store.replace(withJSON: JSONEncoder().encode(config))

        let applied = try store.activateProfile(named: "night")
        #expect(applied?.activeProfile == "night")
        #expect(applied?.widgets.map(\.instanceId) == ["clock-night"])
        #expect(applied?.carousel.intervalSec == 0)
        #expect(store.config.activeProfile == "night")
        #expect(store.config.profiles.count == 1)   // snapshot itself untouched
    }

    // MARK: File permissions (config holds Macro Pad command text)

    private func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int ?? -1) & 0o777
    }

    @Test func configIsOwnerOnlyWhenCreatedAndRewritten() throws {
        let url = temporaryConfigURL()
        let store = try ConfigStore(url: url)
        #expect(try mode(url) == 0o600)
        #expect(try mode(url.deletingLastPathComponent()) == 0o700)
        var config = store.config
        config.carousel.intervalSec = 12
        try store.replace(with: config)
        #expect(try mode(url) == 0o600)
    }

    @Test func existingWorldReadableConfigIsTightenedOnLoad() throws {
        let url = temporaryConfigURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(EdgeConfig.default).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.deletingLastPathComponent().path)
        _ = try ConfigStore(url: url)
        #expect(try mode(url) == 0o600)
        #expect(try mode(url.deletingLastPathComponent()) == 0o700)
    }

    /// chmod follows links, so a planted config.json -> somefile link must not loosen or tighten
    /// the target: the daemon only ever restricts what sits at its own path.
    @Test func restrictNeverFollowsASymlink() throws {
        let url = temporaryConfigURL()
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("elsewhere.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        OwnerOnlyFile.restrict(url)
        #expect(try mode(target) == 0o644)
    }

    /// A symlinked or non-regular config.json is refused with a message that names the problem,
    /// at startup and on reload alike.
    @Test func aSymlinkedConfigIsRefusedWithAClearMessage() throws {
        let url = temporaryConfigURL()
        let directory = url.deletingLastPathComponent()
        let store = try ConfigStore(url: url)
        let target = directory.appendingPathComponent("elsewhere.json")
        try JSONEncoder().encode(EdgeConfig.default).write(to: target)
        let aside = directory.appendingPathComponent("aside.json")
        try FileManager.default.moveItem(at: url, to: aside)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)

        func message(_ body: () throws -> Any) -> String? {
            do { _ = try body(); return nil } catch ConfigError.invalid(let text) { return text } catch { return "\(error)" }
        }
        let atStartup = message { try ConfigStore(url: url) }
        let onReload = message { try store.reloadFromDisk() as Any }
        for text in [atStartup, onReload] {
            #expect(text?.contains("symbolic link or not a regular file") == true)
            #expect(text?.contains("POSIXError") == false)
        }
    }

    @Test func aDirectoryAtTheConfigPathIsRefusedWithTheSameMessage() throws {
        let url = temporaryConfigURL()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        do {
            _ = try ConfigStore(url: url)
            Issue.record("a directory at the config path must be refused")
        } catch ConfigError.invalid(let text) {
            #expect(text.contains("symbolic link or not a regular file"))
        }
    }

    // MARK: Revisions (lost-update protection)

    @Test func revisionChangesOnEveryWrite() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let r0 = store.revision
        var config = store.config
        config.carousel.intervalSec = 11
        try store.replace(with: config)
        #expect(store.revision != r0)
    }

    @Test func staleExpectedRevisionIsRejectedAndNothingIsWritten() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let stale = store.revision
        var first = store.config
        first.carousel.intervalSec = 11
        try store.replace(with: first, expectedRevision: stale)
        var second = store.config
        second.carousel.intervalSec = 22
        #expect(throws: ConfigError.conflict) { try store.replace(with: second, expectedRevision: stale) }
        #expect(store.config.carousel.intervalSec == 11)
        try store.replace(with: second, expectedRevision: store.revision)
        #expect(store.config.carousel.intervalSec == 22)
    }

    // MARK: Renamed add-ons (com.vardek.* → app.vardek.*)

    private func instance(_ id: String, _ instanceId: String, col: Int,
                          settings: [String: JSONValue] = [:]) -> EdgeConfig.WidgetInstance {
        EdgeConfig.WidgetInstance(widgetId: id, instanceId: instanceId, enabled: true,
            slot: EdgeConfig.Slot(col: col, row: 0, cols: 1, rows: 1), settings: settings)
    }

    @Test func adoptRenamedAddonsRepointsOnlyUnresolvedRetiredIDs() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        var config = EdgeConfig.default
        config.widgets = [
            instance("com.vardek.london-tube", "tube-1", col: 0, settings: ["station": .string("940GZZLUKSX")]),
            instance("com.vardek.clock", "clock-1", col: 1),          // bundled: resolves, untouched
            instance("com.vardek.gone", "gone-1", col: 2),             // no renamed add-on: untouched
            instance("com.vardek.bundledtwin", "twin-1", col: 3),      // renamed id is bundled: untouched
        ]
        config.profiles = [EdgeConfig.Profile(name: "p",
            widgets: [instance("com.vardek.london-tube", "tube-p", col: 0)],
            carousel: EdgeConfig.Carousel(intervalSec: 0))]
        _ = try store.replace(with: config)
        let sources: [String: String] = ["com.vardek.clock": "bundled", "app.vardek.london-tube": "user",
                                         "app.vardek.bundledtwin": "bundled"]

        let applied = try #require(try store.adoptRenamedAddons(source: { sources[$0] }))
        #expect(applied.widgets.map(\.widgetId) ==
                ["app.vardek.london-tube", "com.vardek.clock", "com.vardek.gone", "com.vardek.bundledtwin"])
        #expect(applied.widgets[0].settings["station"] == .string("940GZZLUKSX"))
        #expect(applied.widgets[0].instanceId == "tube-1")
        #expect(applied.profiles[0].widgets[0].widgetId == "app.vardek.london-tube")
        #expect(try ConfigStore(url: store.url).config == applied)   // persisted
        #expect(try store.adoptRenamedAddons(source: { sources[$0] }) == nil)   // idempotent
    }

    @Test func adoptRenamedAddonsLeavesResolvableRetiredIDAlone() throws {
        // A still-resolvable com.vardek.* id (e.g. a bundled widget) is never repointed,
        // even when an app.vardek.* twin exists.
        let store = try ConfigStore(url: temporaryConfigURL())
        var config = EdgeConfig.default
        config.widgets = [instance("com.vardek.weather", "w-1", col: 0)]
        _ = try store.replace(with: config)
        let sources = ["com.vardek.weather": "bundled", "app.vardek.weather": "user"]
        #expect(try store.adoptRenamedAddons(source: { sources[$0] }) == nil)
    }

    @Test func activateProfileReturnsNilForUnknownName() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        #expect(try store.activateProfile(named: "nope") == nil)
        #expect(store.config.activeProfile == nil)
    }

    // MARK: Brightness validation (Phase 12)

    private func configJSON(brightness: String) -> Data {
        Data("""
        {"version":1,"display":"auto","daemon":{"port":8137},"grid":{"columns":8,"rows":2,"gutterPx":8},\
        "widgets":[],"carousel":{"intervalSec":30},"brightness":\(brightness)}
        """.utf8)
    }

    @Test func brightnessAbsentDecodesNil() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        #expect(store.config.brightness == nil)
    }

    @Test func brightnessValidAccepted() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let applied = try store.replace(withJSON: configJSON(
            brightness: #"{"day":80,"night":25,"dayStart":"07:30","nightStart":"22:00"}"#))
        #expect(applied.brightness?.day == 80)
        #expect(applied.brightness?.nightStart == "22:00")
    }

    @Test func brightnessRejectsBadValues() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let bad = [
            #"{"day":101,"night":25,"dayStart":"07:30","nightStart":"22:00"}"#,   // level > 100
            #"{"day":80,"night":-1,"dayStart":"07:30","nightStart":"22:00"}"#,    // level < 0
            #"{"day":80,"night":25,"dayStart":"24:00","nightStart":"22:00"}"#,    // bad hour
            #"{"day":80,"night":25,"dayStart":"07:60","nightStart":"22:00"}"#,    // bad minute
            #"{"day":80,"night":25,"dayStart":"nope","nightStart":"22:00"}"#,     // malformed
        ]
        for json in bad {
            #expect(throws: ConfigError.self, "should reject \(json)") {
                try store.replace(withJSON: configJSON(brightness: json))
            }
        }
    }

    // MARK: Actions validation (Phase 9)

    private func configJSON(actions: String) -> Data {
        Data("""
        {"version":1,"display":"auto","daemon":{"port":8137},"grid":{"columns":8,"rows":2,"gutterPx":8},\
        "widgets":[],"carousel":{"intervalSec":30},"actions":\(actions)}
        """.utf8)
    }

    @Test func actionsAbsentDecodesEmpty() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        #expect(store.config.actions.isEmpty)
    }

    @Test func actionsValidAccepted() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let applied = try store.replace(withJSON: configJSON(
            actions: #"[{"id":"calc","label":"Calc","type":"open","command":"/x"}]"#))
        #expect(applied.actions.count == 1)
        #expect(applied.actions[0].id == "calc")
    }

    @Test func actionsRejectInvalid() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let bad = [
            #"[{"id":"a b","label":"L","type":"open","command":"/x"}]"#,     // bad ident
            #"[{"id":"a","label":"L","type":"exec","command":"/x"}]"#,       // unknown type
            #"[{"id":"a","label":"L","type":"shell","command":""}]"#,        // empty command
            #"[{"id":"a","label":"L","type":"open","command":"/x"},{"id":"a","label":"L2","type":"open","command":"/y"}]"#, // dup id
        ]
        for json in bad {
            #expect(throws: ConfigError.self) {
                try store.replace(withJSON: configJSON(actions: json))
            }
        }
    }

    @Test func backgroundRejectsBadColor() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        for bad in ["112233", "#12345", "#12345g", "red"] {
            #expect(throws: ConfigError.self, "should reject \(bad)") {
                try store.replace(withJSON: configJSON(background: ##"{"color":"\##(bad)"}"##))
            }
        }
    }

    // MARK: Grid-fit validation (ADR-0001)

    private func widgetJSON(id: String, col: Int, row: Int, cols: Int, rows: Int,
                             enabled: Bool = true, page: Int = 0) -> String {
        #"{"widgetId":"w","instanceId":"\#(id)","enabled":\#(enabled),"page":\#(page),"slot":{"col":\#(col),"row":\#(row),"cols":\#(cols),"rows":\#(rows)},"settings":{}}"#
    }

    private func configJSON(widgets: String) -> Data {
        Data("""
        {"version":1,"display":"auto","daemon":{"port":8137},"grid":{"columns":8,"rows":2,"gutterPx":8},\
        "widgets":[\(widgets)],"carousel":{"intervalSec":30}}
        """.utf8)
    }

    @Test func replaceRejectsOverlappingWidgets() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let a = widgetJSON(id: "a", col: 0, row: 0, cols: 2, rows: 2)
        let b = widgetJSON(id: "b", col: 1, row: 0, cols: 2, rows: 2)
        #expect(throws: ConfigError.self) {
            try store.replace(withJSON: configJSON(widgets: "\(a),\(b)"))
        }
    }

    @Test func replaceRejectsOutOfBoundsSlot() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let a = widgetJSON(id: "a", col: 7, row: 0, cols: 2, rows: 2)
        #expect(throws: ConfigError.self) {
            try store.replace(withJSON: configJSON(widgets: a))
        }
    }

    @Test func replaceAcceptsAdjacentNonOverlappingWidgets() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let a = widgetJSON(id: "a", col: 0, row: 0, cols: 2, rows: 2)
        let b = widgetJSON(id: "b", col: 2, row: 0, cols: 2, rows: 2)
        let applied = try store.replace(withJSON: configJSON(widgets: "\(a),\(b)"))
        #expect(applied.widgets.count == 2)
    }

    @Test func replaceIgnoresOverlapWithDisabledWidget() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let a = widgetJSON(id: "a", col: 0, row: 0, cols: 2, rows: 2, enabled: false)
        let b = widgetJSON(id: "b", col: 0, row: 0, cols: 2, rows: 2)
        let applied = try store.replace(withJSON: configJSON(widgets: "\(a),\(b)"))
        #expect(applied.widgets.count == 2)
    }

    @Test func replaceAllowsSameSlotOnDifferentPages() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let a = widgetJSON(id: "a", col: 0, row: 0, cols: 2, rows: 2, page: 0)
        let b = widgetJSON(id: "b", col: 0, row: 0, cols: 2, rows: 2, page: 1)
        let applied = try store.replace(withJSON: configJSON(widgets: "\(a),\(b)"))
        #expect(applied.widgets.count == 2)
    }

    @Test func profilesRejectOverlappingWidgets() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        let a = widgetJSON(id: "a", col: 0, row: 0, cols: 2, rows: 2)
        let b = widgetJSON(id: "b", col: 0, row: 0, cols: 2, rows: 2)
        let base = #"{"version":1,"display":"auto","daemon":{"port":8137},"grid":{"columns":8,"rows":2,"gutterPx":8},"widgets":[],"carousel":{"intervalSec":30},"profiles":"#
        let json = base + #"[{"name":"p","widgets":[\#(a),\#(b)],"carousel":{"intervalSec":0}}]}"#
        #expect(throws: ConfigError.self) {
            try store.replace(withJSON: Data(json.utf8))
        }
    }

    @Test func initRepairsOverlappingWidgetsOnDisk() throws {
        let url = temporaryConfigURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let a = widgetJSON(id: "a", col: 0, row: 0, cols: 2, rows: 2)
        let b = widgetJSON(id: "b", col: 1, row: 0, cols: 2, rows: 2)
        try configJSON(widgets: "\(a),\(b)").write(to: url)

        let store = try ConfigStore(url: url)
        #expect(store.config.widgets.count == 1)
        #expect(store.config.widgets[0].instanceId == "a")

        // repair was persisted — a fresh load doesn't need to repair again
        let reloaded = try ConfigStore(url: url)
        #expect(reloaded.config.widgets.count == 1)
        #expect(reloaded.config.widgets[0].instanceId == "a")
    }

    @Test func initDropsActionsWithInvalidIdsInsteadOfFailingLaunch() throws {
        let url = temporaryConfigURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var config = EdgeConfig.default
        config.actions = [.init(id: ".hidden", label: "Hidden", type: "open", command: "a"),
                          .init(id: String(repeating: "a", count: 129), label: "Long", type: "open", command: "b"),
                          .init(id: "ok", label: "Ok", type: "open", command: "c")]
        try JSONEncoder().encode(config).write(to: url)

        #expect(try ConfigStore(url: url).config.actions.map(\.id) == ["ok"])
        // the repair was persisted, and the same ids are still refused on a normal save
        #expect(try ConfigStore(url: url).config.actions.map(\.id) == ["ok"])
        #expect(throws: ConfigError.self) { try ConfigStore(url: url).replace(with: config) }
    }

    @Test func profileNamesMustBeRoutable() throws {
        let store = try ConfigStore(url: temporaryConfigURL())
        for name in ["A/B", "a\\b", "x\ty", ""] {
            var config = store.config
            config.profiles = [.init(name: name, widgets: [], carousel: .init(intervalSec: 0))]
            #expect(throws: ConfigError.self, Comment(rawValue: name.debugDescription)) { try store.replace(with: config) }
        }
        var ok = store.config
        ok.profiles = [.init(name: "50% off", widgets: [], carousel: .init(intervalSec: 0)),
                       .init(name: "Café", widgets: [], carousel: .init(intervalSec: 0))]
        _ = try store.replace(with: ok)
    }

    @Test func initRenamesUnroutableProfilesInsteadOfFailingLaunch() throws {
        let url = temporaryConfigURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var config = EdgeConfig.default
        let carousel = EdgeConfig.Carousel(intervalSec: 0)
        config.profiles = [.init(name: "A/B", widgets: [], carousel: carousel),
                           .init(name: "A-B", widgets: [], carousel: carousel),
                           .init(name: "x\ty", widgets: [], carousel: carousel)]
        config.activeProfile = "A/B"
        try JSONEncoder().encode(config).write(to: url)

        // "A/B" -> "A-B" would collide with the existing "A-B", so it becomes "A-B 2"
        let store = try ConfigStore(url: url)
        #expect(store.config.profiles.map(\.name) == ["A-B 2", "A-B", "x-y"])
        #expect(store.config.activeProfile == "A-B 2")
        // persisted: a fresh load needs no further repair
        #expect(try ConfigStore(url: url).config.profiles.map(\.name) == ["A-B 2", "A-B", "x-y"])
    }

    @Test func initStillRejectsNonGridFitInvalidConfig() throws {
        let url = temporaryConfigURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var bad = EdgeConfig.default
        bad.version = 2
        try JSONEncoder().encode(bad).write(to: url)
        #expect(throws: ConfigError.self) { try ConfigStore(url: url) }
    }

    @Test func reloadFromDiskDoesNotRepairOverlap() throws {
        let url = temporaryConfigURL()
        let store = try ConfigStore(url: url)
        let a = widgetJSON(id: "a", col: 0, row: 0, cols: 2, rows: 2)
        let b = widgetJSON(id: "b", col: 1, row: 0, cols: 2, rows: 2)
        try configJSON(widgets: "\(a),\(b)").write(to: url)
        #expect(throws: ConfigError.self) { try store.reloadFromDisk() }
        // in-memory config is untouched, and the bad file on disk is left as-is
        #expect(store.config == EdgeConfig.default)
    }
}
