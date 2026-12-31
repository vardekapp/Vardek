import Foundation
import Darwin
import Testing
@testable import EdgeDaemonKit

struct WidgetLibraryTests {
    @Test func bundledManifestsRemainCompatibleWithValidation() {
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repo.deleteLastPathComponent() }
        let bundled = repo.appendingPathComponent("widgets")
        let library = WidgetLibrary(bundledDir: bundled, userDir: bundled.appendingPathComponent("absent"))
        #expect(!library.entries.isEmpty)
        #expect(library.errors.isEmpty)
    }

    @Test func normalizesSafeEntryAndRejectsAmbiguousEntries() throws {
        for (path, expected) in [("./index.html", "index.html"), ("pages/./index.htm", "pages/index.htm"), ("pages//index.html", "pages/index.html")] {
            let manifest = try JSONSerialization.data(withJSONObject: ["id": "test", "name": "Test", "entry": path])
            let bundled = try makeDir(["test": String(decoding: manifest, as: UTF8.self)])
            defer { try? FileManager.default.removeItem(at: bundled) }
            let library = WidgetLibrary(bundledDir: bundled, userDir: bundled.appendingPathComponent("absent"))
            let entry = try #require(library.entry(id: "test"))
            #expect(entry.manifest.entry == expected)
        }
        for path in ["", "/index.html", "../index.html", "pages/../index.html", "index%2ehtml",
                     "index.html?x=1", "index.html#x", "pages\\index.html", "index.svg", "index.js"] {
            let manifest = try JSONSerialization.data(withJSONObject: ["id": "test", "name": "Test", "entry": path])
            let bundled = try makeDir(["test": String(decoding: manifest, as: UTF8.self)])
            defer { try? FileManager.default.removeItem(at: bundled) }
            let library = WidgetLibrary(bundledDir: bundled, userDir: bundled.appendingPathComponent("absent"))
            #expect(library.entries.isEmpty, "entry: \(path)")
            #expect(library.errors.count == 1)
        }
    }

    @Test func rejectsUnsafeProxyPermissionsAndInvalidIdentifiers() throws {
        let invalid = ["**", "http://example.com/**", "https://*/**", "https://api.*.com/**",
                       "https://user:pass@example.com/**", "https://example.com:*/**",
                       "https://example.com:0/**", "https://example.com:65536/**",
                       "https://example.com; connect-src */**", "https://example.com/\n*",
                       "https://example.com/**#x", "https://%65xample.com/**"]
        for pattern in invalid {
            let manifest: [String: Any] = ["id": "test", "name": "Test",
                "permissions": ["proxy": [pattern], "secrets": []]]
            let bundled = try makeDir(["test": String(decoding: JSONSerialization.data(withJSONObject: manifest), as: UTF8.self)])
            defer { try? FileManager.default.removeItem(at: bundled) }
            let library = WidgetLibrary(bundledDir: bundled, userDir: bundled.appendingPathComponent("absent"))
            #expect(library.entries.isEmpty, "pattern: \(pattern)")
            #expect(library.errors.count == 1)
        }
        for id in ["bad/id", "bad id", "bad%2fid", "bad?query", "bad#fragment"] {
            let manifest = try JSONSerialization.data(withJSONObject: ["id": id, "name": "Test"])
            let bundled = try makeDir(["test": String(decoding: manifest, as: UTF8.self)])
            defer { try? FileManager.default.removeItem(at: bundled) }
            #expect(WidgetLibrary(bundledDir: bundled, userDir: bundled.appendingPathComponent("absent")).entries.isEmpty)
        }
    }

    @Test func manifestIdentifiersFollowTheSharedRules() throws {
        // User widgets: reserved prefixes are matched case-insensitively; ids follow the shared rule.
        for id in ["Com.Vardek.Weather", "INSTALLATION.abc", ".hidden", "..x", String(repeating: "a", count: 129)] {
            let manifest = try JSONSerialization.data(withJSONObject: ["id": id, "name": "Test"])
            let user = try makeDir(["w": String(decoding: manifest, as: UTF8.self)])
            defer { try? FileManager.default.removeItem(at: user) }
            let library = WidgetLibrary(bundledDir: user.appendingPathComponent("absent"), userDir: user)
            #expect(library.entries.isEmpty, "id: \(id)")
            #expect(library.errors.count == 1, "id: \(id)")
        }
        // Secret keys are what {{secret:KEY}} can name; anything else could be stored but never used.
        for key in ["API-KEY", "api.key", "a b", "", "K\n"] {
            let manifest: [String: Any] = ["id": "test", "name": "Test", "permissions": ["proxy": [], "secrets": [key]]]
            let bundled = try makeDir(["test": String(decoding: JSONSerialization.data(withJSONObject: manifest), as: UTF8.self)])
            defer { try? FileManager.default.removeItem(at: bundled) }
            let library = WidgetLibrary(bundledDir: bundled, userDir: bundled.appendingPathComponent("absent"))
            #expect(library.entries.isEmpty, "secret key: \(key.debugDescription)")
            #expect(library.errors.count == 1, "secret key: \(key.debugDescription)")
        }
        let ok: [String: Any] = ["id": "test", "name": "Test", "permissions": ["proxy": [], "secrets": ["API_KEY", "token9"]]]
        let bundled = try makeDir(["test": String(decoding: JSONSerialization.data(withJSONObject: ok), as: UTF8.self)])
        defer { try? FileManager.default.removeItem(at: bundled) }
        #expect(WidgetLibrary(bundledDir: bundled, userDir: bundled.appendingPathComponent("absent")).entries.count == 1)
    }

    /// Makes a temp dir containing widget folders; returns its URL.
    private func makeDir(_ widgets: [String: String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-tests-\(UUID().uuidString)")
        for (folder, manifest) in widgets {
            let widgetDir = dir.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: widgetDir, withIntermediateDirectories: true)
            try Data(manifest.utf8).write(to: widgetDir.appendingPathComponent("manifest.json"))
        }
        if widgets.isEmpty {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private let clockManifest = """
    { "id": "com.vardek.clock", "name": "Clock", "version": "1.0.0",
      "entry": "index.html", "subscriptions": [],
      "sizes": [ { "cols": 1, "rows": 1 }, { "cols": 2, "rows": 1 } ],
      "settingsSchema": {} }
    """

    /// These fields reach the trusted dashboard page unchanged, so the scan is where they are bounded.
    @Test func manifestValuesTheDashboardUsesAreBounded() throws {
        let refused = [
            #"{ "id": "com.example.w", "name": "W", "subscriptions": ["media"] }"#,
            #"{ "id": "com.example.w", "name": "W", "subscriptions": ["sensors", "sensors"] }"#,
            #"{ "id": "com.example.w", "name": "W", "subscriptions": ["config", "config"] }"#,
            #"{ "id": "com.example.w", "name": "W", "subscriptions": ["sensors", "config", "sensors"] }"#,
            #"{ "id": "com.example.w", "name": "W", "refreshInterval": -1 }"#,
            #"{ "id": "com.example.w", "name": "W", "refreshInterval": 0 }"#,
            #"{ "id": "com.example.w", "name": "W", "canvas": { "width": 0, "height": 720 } }"#,
            #"{ "id": "com.example.w", "name": "W", "canvas": { "width": 2560, "height": -1 } }"#,
            #"{ "id": "com.example.w", "name": "W", "sizes": [ { "cols": 33, "rows": 1 } ] }"#,
        ]
        for manifest in refused {
            let library = WidgetLibrary(bundledDir: try makeDir(["w": manifest]), userDir: try makeDir([:]))
            #expect(library.entries.isEmpty, Comment(rawValue: manifest))
            #expect(library.errors.count == 1, Comment(rawValue: manifest))
        }
        let accepted = #"{ "id": "com.example.w", "name": "W", "subscriptions": ["sensors", "config"], "refreshInterval": 60, "canvas": { "width": 2560, "height": 720 } }"#
        let library = WidgetLibrary(bundledDir: try makeDir(["w": accepted]), userDir: try makeDir([:]))
        #expect(library.entry(id: "com.example.w") != nil)
        #expect(library.errors.isEmpty)
    }

    /// Each bound is exact: the last value inside it loads, the first outside it is refused.
    @Test func manifestBoundsHoldAtTheirExactBoundaries() throws {
        func sizes(_ n: Int) -> String {
            "[" + Array(repeating: #"{ "cols": 1, "rows": 1 }"#, count: n).joined(separator: ",") + "]"
        }
        let cases: [(field: String, ok: [String], refused: [String])] = [
            ("sizes count", [sizes(64)], [sizes(65)]),
            ("size span", [#"[{ "cols": 32, "rows": 32 }]"#], [#"[{ "cols": 33, "rows": 1 }]"#, #"[{ "cols": 1, "rows": 33 }]"#]),
        ]
        for (field, ok, refused) in cases {
            for value in ok { #expect(try loads(#""sizes": \#(value)"#), Comment(rawValue: "\(field) \(value.prefix(40))")) }
            for value in refused { #expect(try !loads(#""sizes": \#(value)"#), Comment(rawValue: "\(field) \(value.prefix(40))")) }
        }
        func secrets(_ n: Int) -> String {
            #""permissions": { "proxy": [], "secrets": ["# + (0..<n).map { "\"K\($0)\"" }.joined(separator: ",") + "] }"
        }
        #expect(try loads(secrets(64)))
        #expect(try !loads(secrets(65)))
        for value in ["86400", "1"] { #expect(try loads(#""refreshInterval": \#(value)"#), "refreshInterval \(value)") }
        for value in ["86401", "0"] { #expect(try !loads(#""refreshInterval": \#(value)"#), "refreshInterval \(value)") }
        for value in [#"{ "width": 16384, "height": 16384 }"#, #"{ "width": 1, "height": 1 }"#] {
            #expect(try loads(#""canvas": \#(value)"#), Comment(rawValue: "canvas \(value)"))
        }
        for value in [#"{ "width": 16385, "height": 1 }"#, #"{ "width": 1, "height": 16385 }"#,
                      #"{ "width": 0, "height": 1 }"#, #"{ "width": 1, "height": 0 }"#] {
            #expect(try !loads(#""canvas": \#(value)"#), Comment(rawValue: "canvas \(value)"))
        }
    }

    /// True when a widget with this extra manifest field passes the scan.
    private func loads(_ field: String) throws -> Bool {
        let manifest = #"{ "id": "com.example.w", "name": "W", \#(field) }"#
        let library = WidgetLibrary(bundledDir: try makeDir(["w": manifest]), userDir: try makeDir([:]))
        return library.entry(id: "com.example.w") != nil && library.errors.isEmpty
    }

    // MARK: Scan limits (injected so the tests need not write hundreds of MiB)

    @Test func tooManyFoldersRefusesThatDirectoryAndNamesTheLimit() throws {
        let bundled = try makeDir(["clock": clockManifest])
        var widgets: [String: String] = [:]
        for n in 0..<4 { widgets["w\(n)"] = #"{"id":"com.example.w\#(n)","name":"W"}"# }
        let user = try makeDir(widgets)
        defer { try? FileManager.default.removeItem(at: bundled); try? FileManager.default.removeItem(at: user) }
        let library = WidgetLibrary(bundledDir: bundled, userDir: user, maxWidgetsPerDirectory: 3)
        #expect(library.entries.map(\.manifest.id) == ["com.vardek.clock"])   // bundled unaffected, user refused
        #expect(library.errors.count == 1)
        #expect(library.errors.first?.source == "user")
        #expect(library.errors.first?.reason.contains("More than 3 widget folders") == true)
        // Exactly at the limit still loads.
        widgets.removeValue(forKey: "w3")
        let atLimit = WidgetLibrary(bundledDir: bundled, userDir: try makeDir(widgets), maxWidgetsPerDirectory: 3)
        #expect(atLimit.entries.count == 4)
        #expect(atLimit.errors.isEmpty)
    }

    @Test func strayFilesDoNotCountTowardTheFolderLimit() throws {
        var widgets: [String: String] = [:]
        for n in 0..<3 { widgets["w\(n)"] = #"{"id":"com.example.w\#(n)","name":"W"}"# }
        let user = try makeDir(widgets)
        defer { try? FileManager.default.removeItem(at: user) }
        for n in 0..<3 { try Data("x".utf8).write(to: user.appendingPathComponent("stray\(n).txt")) }
        let library = WidgetLibrary(bundledDir: try makeDir([:]), userDir: user, maxWidgetsPerDirectory: 3)
        #expect(library.entries.count == 3)
        #expect(library.errors.count == 3)   // each stray file is still reported as not a folder
        #expect(library.errors.allSatisfy { $0.reason.contains("Not a folder") })
    }

    @Test func libraryByteCapIsCountedBundledFirstAndLaterFoldersAreNotRead() throws {
        // A folder holding a symlink fails with "Symbolic links ..." if it is read at all; a folder
        // that is skipped unread reports the library limit instead.
        func trap(in dir: URL, named name: String) throws {
            let folder = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(#"{"id":"com.example.\#(name)","name":"T"}"#.utf8).write(to: folder.appendingPathComponent("manifest.json"))
            try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link"),
                                                       withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        }
        let bundled = try makeDir(["clock": clockManifest])
        let big = try makeDir(["a": #"{"id":"com.example.a","name":"A"}"#])
        try Data(repeating: 0x61, count: 600).write(to: big.appendingPathComponent("a/index.html"))
        try trap(in: big, named: "b")
        defer { try? FileManager.default.removeItem(at: bundled); try? FileManager.default.removeItem(at: big) }

        let bundledBytes = try #require(WidgetLibrary(bundledDir: bundled, userDir: try makeDir([:])).entries.first)
            .files.values.reduce(0) { $0 + $1.count }

        // Cap = bundled + 100: "a" (600 bytes) does not fit because the bundled widget was counted first,
        // and once one folder is refused for size the rest are skipped unread.
        let library = WidgetLibrary(bundledDir: bundled, userDir: big, maxLibraryBytes: bundledBytes + 100)
        #expect(library.entries.map(\.manifest.id) == ["com.vardek.clock"])
        let reasons = Dictionary(uniqueKeysWithValues: library.errors.map { ($0.folder, $0.reason) })
        #expect(reasons["a"]?.contains("library") == true)
        #expect(reasons["b"]?.contains("library") == true)
        #expect(reasons["b"]?.contains("Symbolic") == false)

        // Cap exactly reached by the bundled widget: every user folder is skipped unread.
        let exact = WidgetLibrary(bundledDir: bundled, userDir: big, maxLibraryBytes: bundledBytes)
        #expect(exact.entries.map(\.manifest.id) == ["com.vardek.clock"])
        let exactReasons = Dictionary(uniqueKeysWithValues: exact.errors.map { ($0.folder, $0.reason) })
        #expect(exactReasons["a"]?.contains("library") == true)
        #expect(exactReasons["b"]?.contains("library") == true)
        #expect(exactReasons["b"]?.contains("Symbolic") == false)
    }

    @Test func scansBundledWidget() throws {
        let bundled = try makeDir(["com.vardek.clock": clockManifest])
        let user = try makeDir([:])
        let library = WidgetLibrary(bundledDir: bundled, userDir: user)
        #expect(library.entries.count == 1)
        let entry = try #require(library.entry(id: "com.vardek.clock"))
        #expect(entry.manifest.name == "Clock")
        #expect(entry.source == "bundled")
        #expect(entry.manifest.sizes.first == WidgetManifest.Size(cols: 1, rows: 1))
        #expect(library.errors.isEmpty)
    }

    @Test func manifestDefaultsApplied() throws {
        let minimal = #"{ "id": "com.example.min", "name": "Min" }"#
        let bundled = try makeDir(["com.example.min": minimal])
        let library = WidgetLibrary(bundledDir: bundled, userDir: try makeDir([:]))
        let manifest = try #require(library.entry(id: "com.example.min")).manifest
        #expect(manifest.version == "0.0.0")
        #expect(manifest.entry == "index.html")
        #expect(manifest.subscriptions.isEmpty)
        #expect(manifest.sizes == [WidgetManifest.Size(cols: 1, rows: 1)])
        #expect(manifest.settingsSchema.isEmpty)
    }

    @Test func permissionsDefaultEmptyWhenAbsent() throws {
        let minimal = #"{ "id": "com.example.min", "name": "Min" }"#
        let library = WidgetLibrary(
            bundledDir: try makeDir(["com.example.min": minimal]), userDir: try makeDir([:]))
        let manifest = try #require(library.entry(id: "com.example.min")).manifest
        #expect(manifest.permissions.proxy.isEmpty)
        #expect(manifest.permissions.secrets.isEmpty)
    }

    @Test func permissionsDecodedWhenPresent() throws {
        let withPerms = """
        { "id": "com.example.p", "name": "P",
          "permissions": { "proxy": ["https://api.example.com/*"], "secrets": ["apiKey"] } }
        """
        let library = WidgetLibrary(
            bundledDir: try makeDir(["com.example.p": withPerms]), userDir: try makeDir([:]))
        let manifest = try #require(library.entry(id: "com.example.p")).manifest
        #expect(manifest.permissions.proxy == ["https://api.example.com/*"])
        #expect(manifest.permissions.secrets == ["apiKey"])
    }

    @Test func libraryJSONCarriesPermissions() throws {
        let withPerms = """
        { "id": "com.example.p", "name": "P",
          "permissions": { "proxy": ["https://api.example.com/*"], "secrets": ["apiKey"] } }
        """
        let library = WidgetLibrary(
            bundledDir: try makeDir(["com.example.p": withPerms]), userDir: try makeDir([:]))
        let object = try #require(
            try JSONSerialization.jsonObject(with: library.libraryJSON()) as? [String: Any])
        let widgets = try #require(object["widgets"] as? [[String: Any]])
        let perms = try #require(widgets[0]["permissions"] as? [String: Any])
        #expect(perms["proxy"] as? [String] == ["https://api.example.com/*"])
        #expect(perms["secrets"] as? [String] == ["apiKey"])
    }

    @Test func userCannotReplaceReservedBundledWidget() throws {
        let bundled = try makeDir(["com.vardek.clock": clockManifest])
        let userManifest = clockManifest.replacingOccurrences(of: "\"Clock\"", with: "\"My Clock\"")
        let user = try makeDir(["com.vardek.clock": userManifest])
        let library = WidgetLibrary(bundledDir: bundled, userDir: user)
        #expect(library.entries.count == 1)
        let entry = try #require(library.entry(id: "com.vardek.clock"))
        #expect(entry.manifest.name == "Clock")
        #expect(entry.source == "bundled")
        #expect(library.errors.count == 1)
    }

    @Test func userCannotClaimInstallationNamespacePrefix() throws {
        let bundled = try makeDir([:])
        let manifest = clockManifest.replacingOccurrences(of: "com.vardek.clock",
            with: "installation.example.victim." + String(repeating: "a", count: 64))
        let user = try makeDir(["evil": manifest])
        let library = WidgetLibrary(bundledDir: bundled, userDir: user)
        #expect(library.entries.isEmpty)
        #expect(library.errors.count == 1)
    }

    @Test func finderMetadataIsIgnoredAtRootAndInsideWidgets() throws {
        let user = try makeDir(["widget": #"{"id":"com.example.test","name":"Test"}"#])
        defer { try? FileManager.default.removeItem(at: user) }
        let library = WidgetLibrary(bundledDir: try makeDir([:]), userDir: user)
        let before = try #require(library.entry(id: "com.example.test")).installationID
        // Finder writes these when the folder is opened; none is a widget or widget content.
        try Data("finder".utf8).write(to: user.appendingPathComponent(".DS_Store"))
        try Data("finder".utf8).write(to: user.appendingPathComponent("widget/.DS_Store"))
        try Data("appledouble".utf8).write(to: user.appendingPathComponent("widget/._index.html"))
        library.rescan()
        #expect(library.errors.isEmpty)
        let after = try #require(library.entry(id: "com.example.test"))
        #expect(after.installationID == before)   // approval survives Finder browsing
        #expect(after.files[".DS_Store"] == nil)
        #expect(after.files["._index.html"] == nil)
    }

    @Test func hardLinkedFileRejectsTheWidget() throws {
        // A hard link can publish a file from elsewhere on disk as widget content.
        let user = try makeDir(["widget": #"{"id":"com.example.test","name":"Test"}"#])
        defer { try? FileManager.default.removeItem(at: user) }
        let outside = user.deletingLastPathComponent().appendingPathComponent("secret-\(UUID().uuidString).txt")
        try Data("private".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.linkItem(at: outside, to: user.appendingPathComponent("widget/data.txt"))
        let library = WidgetLibrary(bundledDir: try makeDir([:]), userDir: user)
        #expect(library.entry(id: "com.example.test") == nil)
        #expect(library.errors.first?.reason.contains("Hard link") == true)
    }

    @Test func plainFileAtWidgetsRootIsReportedAsNotAFolder() throws {
        let user = try makeDir([:])
        defer { try? FileManager.default.removeItem(at: user) }
        try Data("x".utf8).write(to: user.appendingPathComponent("notes.txt"))
        let library = WidgetLibrary(bundledDir: try makeDir([:]), userDir: user)
        #expect(library.errors.count == 1)
        #expect(library.errors.first?.reason.contains("Not a folder") == true)
    }

    @Test func identityTracksAllBytesAndNormalizesManifest() throws {
        let user = try makeDir(["widget": #"{"id":"com.example.test","name":"Test","entry":"./index.html","source":"bundled","installationID":"forged"}"#])
        defer { try? FileManager.default.removeItem(at: user) }
        let folder = user.appendingPathComponent("widget")
        try Data("original".utf8).write(to: folder.appendingPathComponent("index.html"))
        let library = WidgetLibrary(bundledDir: try makeDir([:]), userDir: user)
        let original = try #require(library.entry(id: "com.example.test"))
        #expect(original.installationID.count == 64)
        #expect(!original.isBundled)
        #expect(original.secretNamespace == "installation.com.example.test.\(original.installationID)")
        try Data(#"{ "name": "Test", "id": "com.example.test", "entry": "index.html" }"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        library.rescan()
        #expect(library.entry(id: original.manifest.id)?.installationID == original.installationID)
        try Data("changed".utf8).write(to: folder.appendingPathComponent("index.html"))
        library.rescan()
        #expect(library.entry(id: original.manifest.id)?.installationID != original.installationID)
        #expect(original.files["index.html"] == Data("original".utf8))
        let current = try #require(library.entry(id: original.manifest.id))
        let restarted = WidgetLibrary(bundledDir: library.bundledDir, userDir: user)
        #expect(restarted.entry(id: current.manifest.id)?.installationID == current.installationID)
        let object = try #require(try JSONSerialization.jsonObject(with: library.libraryJSON()) as? [String: Any])
        let widgets = try #require(object["widgets"] as? [[String: Any]])
        #expect(widgets.first?["installationID"] as? String == current.installationID)
        #expect(widgets.first?["approved"] as? Bool == false)
        let approvals = try WidgetApprovalStore()
        try approvals.approve(widgetID: current.manifest.id, installationID: current.installationID)
        let approvedObject = try #require(try JSONSerialization.jsonObject(with: library.libraryJSON(approvalStore: approvals)) as? [String: Any])
        #expect((approvedObject["widgets"] as? [[String: Any]])?.first?["approved"] as? Bool == true)
    }

    @Test func importBoundsRejectOversizedFileTotalAndCount() throws {
        for limit in ["file", "total", "count"] {
            let user = try makeDir(["widget": #"{"id":"com.example.test","name":"Test"}"#])
            defer { try? FileManager.default.removeItem(at: user) }
            let folder = user.appendingPathComponent("widget")
            let count = limit == "count" ? 1_024 : (limit == "total" ? 5 : 1)
            let size = limit == "count" ? 0 : (10 * 1_024 * 1_024 + (limit == "file" ? 1 : 0))
            for index in 0..<count {
                try Data(repeating: 0, count: size).write(to: folder.appendingPathComponent("asset-\(index)"))
            }
            let library = WidgetLibrary(bundledDir: try makeDir([:]), userDir: user)
            #expect(library.entries.isEmpty, "limit: \(limit)")
            #expect(library.errors.count == 1)
        }
    }

    @Test func duplicateUserIDsFailClosed() throws {
        let manifest = #"{"id":"com.example.same","name":"Same"}"#
        let user = try makeDir(["one": manifest, "two": manifest, "three": manifest])
        let library = WidgetLibrary(bundledDir: try makeDir([:]), userDir: user)
        #expect(library.entries.isEmpty)
        #expect(!library.errors.isEmpty)
    }

    @Test func rejectsSymlinkInDesignatedRootTraversal() throws {
        let root = try makeDir([:])
        defer { try? FileManager.default.removeItem(at: root) }
        let actual = root.appendingPathComponent("actual/widgets")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"),
            withDestinationURL: root.appendingPathComponent("actual"))
        let library = WidgetLibrary(bundledDir: root.appendingPathComponent("absent"),
            userDir: root.appendingPathComponent("alias/widgets"))
        #expect(library.entries.isEmpty)
        #expect(library.errors.count == 1)
    }

    @Test func rejectsSymlinkedWidgetRootAndNonregularFile() throws {
        let outside = try makeDir(["widget": #"{"id":"com.example.test","name":"Test"}"#])
        let user = try makeDir([:])
        defer { try? FileManager.default.removeItem(at: outside); try? FileManager.default.removeItem(at: user) }
        try FileManager.default.createSymbolicLink(at: user.appendingPathComponent("linked"),
            withDestinationURL: outside.appendingPathComponent("widget"))
        let linked = WidgetLibrary(bundledDir: try makeDir([:]), userDir: user)
        #expect(linked.entries.isEmpty)
        #expect(linked.errors.count == 1)
        let fifo = outside.appendingPathComponent("widget/pipe").path
        #expect(mkfifo(fifo, 0o600) == 0)
        let nonregular = WidgetLibrary(bundledDir: try makeDir([:]), userDir: outside)
        #expect(nonregular.entries.isEmpty)
        #expect(nonregular.errors.count == 1)
    }

    @Test func rejectsSymlinkedFilesAndDirectories() throws {
        for path in ["asset.txt", "nested"] {
            let user = try makeDir(["widget": #"{"id":"com.example.test","name":"Test"}"#])
            defer { try? FileManager.default.removeItem(at: user) }
            try FileManager.default.createSymbolicLink(at: user.appendingPathComponent("widget/" + path),
                withDestinationURL: user)
            let library = WidgetLibrary(bundledDir: try makeDir([:]), userDir: user)
            #expect(library.entries.isEmpty)
            #expect(library.errors.count == 1)
        }
    }

    @Test func invalidManifestExcludedWithReason() throws {
        let bundled = try makeDir([
            "com.vardek.clock": clockManifest,
            "broken": "{ not json",
            "no-id": #"{ "name": "Nameless" }"#,
            "bad-entry": #"{ "id": "com.example.esc", "name": "Esc", "entry": "../../etc/passwd" }"#,
        ])
        let library = WidgetLibrary(bundledDir: bundled, userDir: try makeDir([:]))
        #expect(library.entries.count == 1)
        #expect(library.errors.count == 3)
        let folders = Set(library.errors.map(\.folder))
        #expect(folders == ["broken", "no-id", "bad-entry"])
        #expect(library.errors.allSatisfy { !$0.reason.isEmpty })
    }

    @Test func folderWithoutManifestIgnoredSilently() throws {
        let bundled = try makeDir(["com.vardek.clock": clockManifest])
        try FileManager.default.createDirectory(
            at: bundled.appendingPathComponent("random-junk"), withIntermediateDirectories: true)
        let library = WidgetLibrary(bundledDir: bundled, userDir: try makeDir([:]))
        #expect(library.entries.count == 1)
        #expect(library.errors.isEmpty)
    }

    @Test func optionalManifestFieldsDecodedWhenPresent() throws {
        let withExtras = """
        { "id": "com.example.xemd", "name": "Xemd",
          "refreshInterval": 60,
          "canvas": { "width": 2560, "height": 720 } }
        """
        let library = WidgetLibrary(
            bundledDir: try makeDir(["com.example.xemd": withExtras]), userDir: try makeDir([:]))
        let manifest = try #require(library.entry(id: "com.example.xemd")).manifest
        #expect(manifest.refreshInterval == 60)
        #expect(manifest.canvas == WidgetManifest.Canvas(width: 2560, height: 720))
    }

    @Test func optionalManifestFieldsNilWhenAbsent() throws {
        let minimal = #"{ "id": "com.example.min", "name": "Min" }"#
        let library = WidgetLibrary(
            bundledDir: try makeDir(["com.example.min": minimal]), userDir: try makeDir([:]))
        let manifest = try #require(library.entry(id: "com.example.min")).manifest
        #expect(manifest.refreshInterval == nil)
        #expect(manifest.canvas == nil)
    }

    @Test func libraryJSONCarriesOptionalFields() throws {
        let withExtras = """
        { "id": "com.example.xemd", "name": "Xemd",
          "refreshInterval": 30,
          "canvas": { "width": 1920, "height": 540 } }
        """
        let library = WidgetLibrary(
            bundledDir: try makeDir(["com.example.xemd": withExtras]), userDir: try makeDir([:]))
        let object = try #require(
            try JSONSerialization.jsonObject(with: library.libraryJSON()) as? [String: Any])
        let widgets = try #require(object["widgets"] as? [[String: Any]])
        #expect(widgets[0]["refreshInterval"] as? Int == 30)
        let canvas = try #require(widgets[0]["canvas"] as? [String: Any])
        #expect(canvas["width"] as? Int == 1920)
        #expect(canvas["height"] as? Int == 540)
    }

    @Test func compatNilWhenAbsent() throws {
        let minimal = #"{ "id": "com.example.min", "name": "Min" }"#
        let library = WidgetLibrary(
            bundledDir: try makeDir(["com.example.min": minimal]), userDir: try makeDir([:]))
        let manifest = try #require(library.entry(id: "com.example.min")).manifest
        #expect(manifest.compat == nil)
    }

    @Test func compatDecodedWhenPresent() throws {
        let withCompat = #"{ "id": "com.example.icue", "name": "iCUE", "compat": "icue" }"#
        let library = WidgetLibrary(
            bundledDir: try makeDir(["com.example.icue": withCompat]), userDir: try makeDir([:]))
        let manifest = try #require(library.entry(id: "com.example.icue")).manifest
        #expect(manifest.compat == "icue")
    }

    @Test func libraryJSONCarriesCompat() throws {
        let withCompat = #"{ "id": "com.example.icue", "name": "iCUE", "compat": "icue" }"#
        let library = WidgetLibrary(
            bundledDir: try makeDir(["com.example.icue": withCompat]), userDir: try makeDir([:]))
        let object = try #require(
            try JSONSerialization.jsonObject(with: library.libraryJSON()) as? [String: Any])
        let widgets = try #require(object["widgets"] as? [[String: Any]])
        #expect(widgets[0]["compat"] as? String == "icue")
    }

    @Test func libraryJSONCompatAbsentWhenNil() throws {
        let minimal = #"{ "id": "com.example.min", "name": "Min" }"#
        let library = WidgetLibrary(
            bundledDir: try makeDir(["com.example.min": minimal]), userDir: try makeDir([:]))
        let object = try #require(
            try JSONSerialization.jsonObject(with: library.libraryJSON()) as? [String: Any])
        let widgets = try #require(object["widgets"] as? [[String: Any]])
        // nil compat should encode as JSON null or be absent; either way not "icue"
        #expect((widgets[0]["compat"] as? String) == nil)
    }

    @Test func rescanPicksUpNewWidget() throws {
        let bundled = try makeDir(["com.vardek.clock": clockManifest])
        let user = try makeDir([:])
        let library = WidgetLibrary(bundledDir: bundled, userDir: user)
        #expect(library.entries.count == 1)
        let newDir = user.appendingPathComponent("com.example.new")
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        try Data(#"{ "id": "com.example.new", "name": "New" }"#.utf8)
            .write(to: newDir.appendingPathComponent("manifest.json"))
        library.rescan()
        #expect(library.entries.count == 2)
        #expect(library.entry(id: "com.example.new")?.source == "user")
    }

    @Test func libraryJSONShape() throws {
        let bundled = try makeDir(["com.vardek.clock": clockManifest, "broken": "{"])
        let library = WidgetLibrary(bundledDir: bundled, userDir: try makeDir([:]))
        let object = try #require(
            try JSONSerialization.jsonObject(with: library.libraryJSON()) as? [String: Any])
        let widgets = try #require(object["widgets"] as? [[String: Any]])
        let errors = try #require(object["errors"] as? [[String: Any]])
        #expect(widgets.count == 1)
        #expect(widgets[0]["id"] as? String == "com.vardek.clock")
        #expect(widgets[0]["source"] as? String == "bundled")
        #expect((widgets[0]["sizes"] as? [[String: Any]])?.count == 2)
        #expect(errors.count == 1)
        #expect(errors[0]["folder"] as? String == "broken")
    }
}
