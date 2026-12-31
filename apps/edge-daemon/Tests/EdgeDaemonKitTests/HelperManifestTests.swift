import Foundation
import Testing
@testable import EdgeDaemonKit

@Suite struct HelperManifestTests {
    /// The library after one widget with this name and `permissions` value is scanned.
    private func scan(_ permissions: String, name: String = "N", source: String = "user", id: String = "org.example.w") throws -> WidgetLibrary {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }   // the library keeps its own copy
        let folder = root.appendingPathComponent("\(source)/w")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("lib"), withIntermediateDirectories: true)
        let nameJSON = String(decoding: try JSONEncoder().encode(name), as: UTF8.self)
        let manifest = #"{"id":"\#(id)","name":\#(nameJSON),"permissions":\#(permissions)}"#
        for name in ["index.html", "a.js", "lib/b.js", "c.txt"] + (1...8).map({ "\($0).js" }) {
            try Data(name.utf8).write(to: folder.appendingPathComponent(name))
        }
        try Data(manifest.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        return WidgetLibrary(bundledDir: root.appendingPathComponent("bundled"), userDir: root.appendingPathComponent("user"))
    }
    private func helper(_ scripts: [String], every: String = "300") -> String {
        let list = scripts.map { "\"\($0)\"" }.joined(separator: ",")
        return #"{"proxy":[],"secrets":[],"helper":{"scripts":[\#(list)],"every":\#(every)}}"#
    }

    @Test func aValidHelperIsKept() throws {
        let entry = try #require(scan(helper(["lib/b.js", "a.js"])).entry(id: "org.example.w"))
        #expect(entry.manifest.permissions.helper == .init(scripts: ["lib/b.js", "a.js"], every: 300))
        for every in ["60", "86400"] { #expect(try scan(helper(["a.js"], every: every)).errors.isEmpty) }
        // The maximum is 8: eight distinct scripts present in the folder are accepted.
        let eight = try scan(helper((1...8).map({ "\($0).js" })))
        #expect(eight.errors.isEmpty)
        #expect(eight.entry(id: "org.example.w")?.manifest.permissions.helper?.scripts.count == 8)
    }

    @Test(arguments: [[], ["missing.js"], ["../w/a.js"], ["./a.js"], ["/a.js"], ["c.txt"], ["a.js", "a.js"],
                      ["a.js", "1.js", "2.js", "3.js", "4.js", "5.js", "6.js", "7.js", "8.js"]])
    func badScriptsAreRefused(_ scripts: [String]) throws {
        let library = try scan(helper(scripts))
        #expect(library.entries.isEmpty)
        #expect(library.errors.first?.reason.contains("permissions.helper.scripts") == true)
    }

    @Test(arguments: ["59", "86401", "-1", "300.5", "null"])
    func badIntervalsAreRefused(_ every: String) throws {
        let library = try scan(helper(["a.js"], every: every))
        #expect(library.entries.isEmpty)
        #expect(library.errors.count == 1)
    }

    /// The name stands in the Mac access warning, so a helper widget's name must not reshape it.
    @Test(arguments: [String(repeating: "a", count: 65), "a" + String(repeating: "\u{0301}", count: 64),
                      "a\nb", "a\u{2028}b", "a\u{202E}b", "a\"b", "a\u{201C}b", "a\u{201D}b"])
    func aHelperWidgetNeedsAPlainShortName(_ name: String) throws {
        let library = try scan(helper(["a.js"]), name: name)
        #expect(library.entries.isEmpty)
        #expect(library.errors.first?.reason.contains("permissions.helper needs a name") == true)
    }

    @Test(arguments: [String(repeating: "a", count: 64), "Clock read-only"])
    func aHelperWidgetWithAPlainNameIsKept(_ name: String) throws {
        let library = try scan(helper(["a.js"]), name: name)
        #expect(library.errors.isEmpty)
        #expect(library.entry(id: "org.example.w") != nil)
    }

    @Test func aWidgetWithoutAHelperKeepsItsName() throws {
        let library = try scan(#"{"proxy":[],"secrets":[]}"#, name: "a" + String(repeating: "a", count: 64) + "\u{202E}")
        #expect(library.errors.isEmpty)
        #expect(library.entry(id: "org.example.w") != nil)
    }

    @Test func aBundledWidgetCannotHaveAHelper() throws {
        let library = try scan(helper(["a.js"]), source: "bundled", id: "com.vardek.w")
        #expect(library.entries.isEmpty)
        #expect(library.errors.first?.reason.contains("bundled widget") == true)
    }

    /// The installation ID covers the normalized manifest. If widgets without a helper started to
    /// carry the new field, an update of Vardek would end every approval its users have given.
    @Test func widgetsWithoutAHelperKeepTheirInstallationID() throws {
        let entry = try #require(scan(#"{"proxy":[],"secrets":[]}"#).entry(id: "org.example.w"))
        let manifest = String(decoding: try #require(entry.files["manifest.json"]), as: UTF8.self)
        #expect(manifest.contains(#""permissions":{"proxy":[],"secrets":[]}"#))
    }
}
