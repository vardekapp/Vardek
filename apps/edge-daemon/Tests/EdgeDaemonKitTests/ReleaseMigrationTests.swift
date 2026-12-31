import Foundation
import Testing
@testable import EdgeDaemonKit

/// Isolated historical fixture, never the owner's live configuration or Keychain.
struct ReleaseMigrationTests {
    // Exact example configuration of 1.0.17.
    private let previousConfig = #"""
{
  "version": 1,
  "display": "auto",
  "daemon": { "port": 8137 },
  "grid": { "columns": 8, "rows": 2, "gutterPx": 8 },
  "carousel": { "intervalSec": 30 },
  "widgets": [
    {
      "widgetId": "com.vardek.system-sensors",
      "instanceId": "sensors-1",
      "enabled": true,
      "page": 0,
      "slot": { "col": 0, "row": 0, "cols": 3, "rows": 2 },
      "settings": {}
    },
    {
      "widgetId": "com.vardek.clock",
      "instanceId": "clock-1",
      "enabled": true,
      "page": 0,
      "slot": { "col": 3, "row": 0, "cols": 2, "rows": 2 },
      "settings": {}
    },
    {
      "widgetId": "com.vardek.custom-html",
      "instanceId": "custom-html-1",
      "enabled": false,
      "page": 0,
      "slot": { "col": 5, "row": 0, "cols": 2, "rows": 2 },
      "settings": { "url": "" }
    }
  ]
}
"""#

    @Test func historicalConfigurationAndFreshInstallRemainUsable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("config.json")
        let original = Data(previousConfig.utf8)
        try original.write(to: path)
        let loaded = try ConfigStore(url: path)
        #expect(loaded.config.widgets.count == 3)
        #expect(loaded.config.widgets[0].widgetId == "com.vardek.system-sensors")
        #expect(try Data(contentsOf: path) == original)
        _ = try ConfigStore(url: path)
        #expect(try Data(contentsOf: path) == original)
        let fresh = try ConfigStore(url: root.appendingPathComponent("fresh/config.json"))
        #expect(fresh.config == EdgeConfig.default)
        #expect(try !WidgetApprovalStore(url: root.appendingPathComponent("fresh/approvals.json"))
            .isApproved(widgetID: "org.example.widget", installationID: "unapproved"))
    }

    @Test func restartRemovalReinstallAndPermissionChangesPreserveIdentityBoundary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("user/example")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = Data(#"{"id":"org.example.widget","name":"Example","permissions":{"proxy":["https://example.com/**"],"secrets":["KEY"]}}"#.utf8)
        let html = Data("<html>unchanged</html>".utf8)
        try manifest.write(to: folder.appendingPathComponent("manifest.json"))
        try html.write(to: folder.appendingPathComponent("index.html"))
        let library = WidgetLibrary(bundledDir: root.appendingPathComponent("bundled"), userDir: root.appendingPathComponent("user"))
        let original = try #require(library.entry(id: "org.example.widget"))
        let approvalURL = root.appendingPathComponent("approvals.json")
        let approvals = try WidgetApprovalStore(url: approvalURL)
        try approvals.approve(widgetID: original.manifest.id, installationID: original.installationID)
        let secrets = InMemorySecretStore()
        try secrets.set(widgetId: original.secretNamespace, key: "KEY", value: "fixture-only")
        try FileManager.default.removeItem(at: folder)
        library.rescan()
        #expect(library.entry(id: original.manifest.id) == nil)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try manifest.write(to: folder.appendingPathComponent("manifest.json"))
        try html.write(to: folder.appendingPathComponent("index.html"))
        library.rescan()
        let restored = try #require(library.entry(id: original.manifest.id))
        let restarted = try WidgetApprovalStore(url: approvalURL)
        #expect(restored.installationID == original.installationID)
        #expect(restarted.isApproved(widgetID: restored.manifest.id, installationID: restored.installationID))
        #expect(secrets.get(widgetId: restored.secretNamespace, key: "KEY") == "fixture-only")
        let changed = String(decoding: manifest, as: UTF8.self).replacingOccurrences(of: "https://example.com/**", with: "https://other.example/**")
        try Data(changed.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        library.rescan()
        let replacement = try #require(library.entry(id: original.manifest.id))
        #expect(replacement.installationID != original.installationID)
        #expect(!restarted.isApproved(widgetID: replacement.manifest.id, installationID: replacement.installationID))
        #expect(secrets.get(widgetId: replacement.secretNamespace, key: "KEY") == nil)
        #expect(secrets.get(widgetId: original.secretNamespace, key: "KEY") == "fixture-only")
    }

    @Test func restartIgnoresUnpublishedApprovalTemporaryFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("approvals.json")
        let store = try WidgetApprovalStore(url: path)
        try store.approve(widgetID: "org.example.widget", installationID: "old")
        let old = try Data(contentsOf: path)
        // Model interruption before atomic rename: an unpublished partial write
        // must neither replace the committed record nor invent a new approval.
        try Data(#"{"org.example.widget":{"installationID":"new""#.utf8)
            .write(to: root.appendingPathComponent(".approvals-interrupted"))
        let restarted = try WidgetApprovalStore(url: path)
        #expect(restarted.isApproved(widgetID: "org.example.widget", installationID: "old"))
        #expect(!restarted.isApproved(widgetID: "org.example.widget", installationID: "new"))
        #expect(try Data(contentsOf: path) == old)
    }
}
