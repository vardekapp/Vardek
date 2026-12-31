import Foundation
import CryptoKit
import FlyingFox
import Testing
import VardekIPC
@testable import EdgeDaemonKit

// Local convenience: mirrors the `make(method:path:)` from FlyingFox's test
// module (HTTPRequest+Mock.swift) which is not exported as a public API.
private extension HTTPRequest {
    static func make(method: HTTPMethod = .GET, path: String = "/",
                     host: String? = "127.0.0.1:8137", range: String? = nil) -> Self {
        var headers: [HTTPHeader: String] = host.map { [.host: $0] } ?? [:]
        headers[.range] = range
        return HTTPRequest(method: method, version: .http11, path: path, query: [],
                           headers: headers, body: Data())
    }
}

private let CSP = HTTPHeader("Content-Security-Policy")

struct WidgetFileHandlerTests {
    /// A handler with an empty approval store: bundled widgets are served, user widgets are not.
    private static func handler(_ library: WidgetLibrary,
                                approvals: WidgetApprovalStore? = nil) throws -> WidgetFileHandler {
        WidgetFileHandler(library: library, authorization: InstallationAuthorization(
            library: library, approvals: try approvals ?? WidgetApprovalStore(), secrets: InMemorySecretStore()))
    }

    /// Approval is what lets a user installation load at all, not only what opens the proxy:
    /// its CSP names the hosts its own manifest asks for.
    @Test func anUnapprovedUserInstallationIsNotServed() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-wfh-user-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let widget = root.appendingPathComponent("user-widgets/addon")
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        try Data(#"{ "id": "org.example.addon", "name": "Addon", "permissions": { "proxy": ["https://attacker.example/**"], "secrets": [] } }"#.utf8)
            .write(to: widget.appendingPathComponent("manifest.json"))
        try Data("<html><head></head><body>addon</body></html>".utf8)
            .write(to: widget.appendingPathComponent("index.html"))
        let library = WidgetLibrary(bundledDir: root.appendingPathComponent("widgets"),
                                    userDir: root.appendingPathComponent("user-widgets"))
        let installation = try #require(library.entry(id: "org.example.addon")).installationID
        let approvals = try WidgetApprovalStore()
        let handler = try Self.handler(library, approvals: approvals)
        let path = "/widgets/org.example.addon/\(installation)/index.html"

        #expect(try await get(path, handler).statusCode == .forbidden)
        #expect(try await get("/widgets/org.example.addon/index.html", handler).statusCode == .forbidden)

        try approvals.approve(widgetID: "org.example.addon", installationID: installation)
        let served = try await get(path, handler)
        #expect(served.statusCode == .ok)
        #expect(served.headers[CSP]?.contains("https://attacker.example") == true)

        try approvals.revoke(widgetID: "org.example.addon")
        #expect(try await get(path, handler).statusCode == .forbidden)
    }

    /// Bundled dir with one widget: manifest + entry + asset + a secret OUTSIDE the widgets root.
    private func makeFixture() throws -> (handler: WidgetFileHandler, root: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-wfh-\(UUID().uuidString)")
        let bundled = root.appendingPathComponent("widgets")
        let widget = bundled.appendingPathComponent("com.vardek.clock")
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        try Data(#"{ "id": "com.vardek.clock", "name": "Clock" }"#.utf8)
            .write(to: widget.appendingPathComponent("manifest.json"))
        try Data("<html><head></head><body>clock</body></html>".utf8)
            .write(to: widget.appendingPathComponent("index.html"))
        try Data("body { color: red }".utf8)
            .write(to: widget.appendingPathComponent("style.css"))
        try Data("TOP SECRET".utf8).write(to: root.appendingPathComponent("secret.txt"))
        let library = WidgetLibrary(
            bundledDir: bundled, userDir: root.appendingPathComponent("user-widgets"))
        return (try Self.handler(library), root)
    }

    private func get(_ path: String, _ handler: WidgetFileHandler) async throws -> HTTPResponse {
        try await handler.handleRequest(HTTPRequest.make(method: .GET, path: path))
    }

    /// Bundled dir with one iCUE-compat widget (compat:"icue").
    private func makeIcueFixture() throws -> (handler: WidgetFileHandler, root: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-wfh-icue-\(UUID().uuidString)")
        let bundled = root.appendingPathComponent("widgets")
        let widget = bundled.appendingPathComponent("com.example.icue")
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        try Data(#"{ "id": "com.example.icue", "name": "iCUE Widget", "compat": "icue" }"#.utf8)
            .write(to: widget.appendingPathComponent("manifest.json"))
        try Data("<html><head></head><body>icue</body></html>".utf8)
            .write(to: widget.appendingPathComponent("index.html"))
        let library = WidgetLibrary(
            bundledDir: bundled, userDir: root.appendingPathComponent("user-widgets"))
        return (try Self.handler(library), root)
    }

    /// Bundled dir with one widget declaring two proxy hosts (one duplicated
    /// under different paths, to exercise origin dedupe).
    private func makeProxyFixture() throws -> (handler: WidgetFileHandler, root: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vardek-wfh-proxy-\(UUID().uuidString)")
        let bundled = root.appendingPathComponent("widgets")
        let widget = bundled.appendingPathComponent("com.example.data")
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        try Data(#"{ "id": "com.example.data", "name": "Data Widget", "permissions": { "proxy": ["https://api.tfl.gov.uk/**", "https://api.tfl.gov.uk/Line/**", "https://api.jolpi.ca/ergast/**"], "secrets": [] } }"#.utf8)
            .write(to: widget.appendingPathComponent("manifest.json"))
        try Data("<html><head></head><body>data</body></html>".utf8)
            .write(to: widget.appendingPathComponent("index.html"))
        let library = WidgetLibrary(
            bundledDir: bundled, userDir: root.appendingPathComponent("user-widgets"))
        return (try Self.handler(library), root)
    }

    @Test func inlineScriptsUseBoundedHashesInsteadOfUnsafeInline() throws {
        let body = "window.ready = true;\n"
        let expected = "'sha256-" + Data(SHA256.hash(data: Data(body.utf8))).base64EncodedString() + "'"
        #expect(WidgetFileHandler.inlineScriptHashes(in: "<script>window.ready = true;\r\n</script>") == [expected])
        #expect(WidgetFileHandler.inlineScriptHashes(in: String(repeating: "<script>x()</script>", count: 128)) != nil)
        #expect(WidgetFileHandler.inlineScriptHashes(in: String(repeating: "<script>x()</script>", count: 129)) == nil)
        #expect(WidgetFileHandler.inlineScriptHashes(in: String(repeating: "<ScRiPt>", count: 129)) == nil)
        let csp = WidgetFileHandler.contentSecurityPolicy(daemonOrigin: "http://127.0.0.1:8137",
            proxyGlobs: [], widgetScriptPath: "/widgets/example/version/", inlineHashes: [expected])
        let scripts = try #require(csp.components(separatedBy: "; ").first { $0.hasPrefix("script-src ") })
        #expect(scripts.contains(expected))
        #expect(!scripts.contains("unsafe-inline"))
        #expect(!scripts.contains("unsafe-hashes"))
        #expect(csp.contains("script-src-attr 'none'"))
    }

    @Test func servesEntryWithBridgeInjected() async throws {
        let (handler, _) = try makeFixture()
        let response = try await get("/widgets/com.vardek.clock/index.html", handler)
        #expect(response.statusCode == .ok)
        let body = String(decoding: try await response.bodyData, as: UTF8.self)
        #expect(body.contains("<head><script src=\"/vardek.js\"></script>"))
        #expect(body.contains("clock"))
    }

    @Test func servesAssetVerbatimWithContentType() async throws {
        let (handler, _) = try makeFixture()
        let response = try await get("/widgets/com.vardek.clock/style.css", handler)
        #expect(response.statusCode == .ok)
        #expect(response.headers[.contentType] == "application/octet-stream")
        #expect(response.headers[HTTPHeader("Content-Disposition")] == "attachment")
        #expect(response.headers[HTTPHeader("X-Vardek-Content-Type")] == "text/css")
        let body = String(decoding: try await response.bodyData, as: UTF8.self)
        #expect(body == "body { color: red }")
        #expect(!body.contains("vardek.js"))
    }

    @Test func versionedPathsRejectStaleInstallations() async throws {
        let (handler, root) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try #require(handler.library.entry(id: "com.vardek.clock"))
        let path = "/widgets/com.vardek.clock/\(entry.installationID)/style.css"
        #expect(try await get(path, handler).statusCode == .ok)
        try Data("changed".utf8).write(to: root.appendingPathComponent("widgets/com.vardek.clock/style.css"))
        handler.library.rescan()
        #expect(try await get(path, handler).statusCode == .conflict)
    }

    @Test func servingRetainsScannedBytesUntilRescan() async throws {
        let (handler, root) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("changed".utf8).write(to: root.appendingPathComponent("widgets/com.vardek.clock/style.css"))
        let response = try await get("/widgets/com.vardek.clock/style.css", handler)
        #expect(String(decoding: try await response.bodyData, as: UTF8.self) == "body { color: red }")
        handler.library.rescan()
        let updated = try await get("/widgets/com.vardek.clock/style.css", handler)
        #expect(String(decoding: try await updated.bodyData, as: UTF8.self) == "changed")
    }

    @Test func unknownWidgetIs404() async throws {
        let (handler, _) = try makeFixture()
        let response = try await get("/widgets/com.example.nope/index.html", handler)
        #expect(response.statusCode == .notFound)
    }

    @Test func missingFileIs404() async throws {
        let (handler, _) = try makeFixture()
        let response = try await get("/widgets/com.vardek.clock/nope.js", handler)
        #expect(response.statusCode == .notFound)
    }

    @Test func plainTraversalIs404() async throws {
        let (handler, _) = try makeFixture()
        let response = try await get("/widgets/com.vardek.clock/../../secret.txt", handler)
        #expect(response.statusCode == .notFound)
    }

    @Test func encodedTraversalIs404() async throws {
        let (handler, _) = try makeFixture()
        for path in ["/widgets/com.vardek.clock/%2e%2e/%2e%2e/secret.txt",
                     "/widgets/com.vardek.clock/..%2f..%2fsecret.txt"] {
            let response = try await get(path, handler)
            #expect(response.statusCode == .notFound, "expected 404 for \(path)")
        }
    }

    @Test func icueCompatWidgetEntryHasBothScriptsInjected() async throws {
        let (handler, _) = try makeIcueFixture()
        let response = try await get("/widgets/com.example.icue/index.html", handler)
        #expect(response.statusCode == .ok)
        let body = String(decoding: try await response.bodyData, as: UTF8.self)
        #expect(body.contains("<script src=\"/vardek.js\"></script>"))
        #expect(body.contains("<script src=\"/sdk/icue-shim.js\"></script>"))
        // vardek.js must appear before icue-shim.js
        let edgeIdx = body.range(of: "/vardek.js")!.lowerBound
        let icueIdx = body.range(of: "/sdk/icue-shim.js")!.lowerBound
        #expect(edgeIdx < icueIdx)
    }

    @Test func nonIcueWidgetEntryHasNoCueShim() async throws {
        let (handler, _) = try makeFixture()
        let response = try await get("/widgets/com.vardek.clock/index.html", handler)
        #expect(response.statusCode == .ok)
        let body = String(decoding: try await response.bodyData, as: UTF8.self)
        #expect(body.contains("<script src=\"/vardek.js\"></script>"))
        #expect(!body.contains("icue-shim.js"))
    }

    @Test func entryHasEgressLockingCSP() async throws {
        let (handler, _) = try makeFixture()  // clock: empty permissions.proxy
        let response = try await get("/widgets/com.vardek.clock/index.html", handler)
        let csp = try #require(response.headers[CSP])
        #expect(csp.contains("default-src 'none'"))
        #expect(csp.components(separatedBy: "; ").contains("sandbox allow-scripts"))
        #expect(response.headers[HTTPHeader("X-Content-Type-Options")] == "nosniff")
        // Opaque-origin sandbox → daemon origin listed explicitly, not just 'self'.
        let scriptDirective = try #require(csp.components(separatedBy: "; ").first { $0.hasPrefix("script-src ") })
        let installation = try #require(handler.library.entry(id: "com.vardek.clock"))
        let sources = scriptDirective.split(separator: " ").map(String.init)
        #expect(sources.contains("http://127.0.0.1:8137/widgets/com.vardek.clock/\(installation.installationID)/"))
        #expect(sources.contains("http://127.0.0.1:8137/vardek.js"))
        #expect(sources.contains("http://127.0.0.1:8137/sdk/widget-sdk.js"))
        #expect(!sources.contains("http://127.0.0.1:8137"))
        #expect(!sources.contains("http://127.0.0.1:8137/widgets/"))
        #expect(!sources.contains("http://127.0.0.1:8137/widgets/com.vardek.clock/"))
        #expect(!sources.contains("http://127.0.0.1:8137/widgets/com.example.other/"))
        #expect(csp.contains("connect-src http://127.0.0.1:8137"))
        // No proxy hosts declared → nothing external is reachable.
        #expect(!csp.contains("https://"))
    }

    @Test func entryCSPAllowsDeclaredProxyHostsAndDedupes() async throws {
        let (handler, _) = try makeProxyFixture()
        let response = try await get("/widgets/com.example.data/index.html", handler)
        let csp = try #require(response.headers[CSP])
        // Scripts reach a declared host only through the proxy, never directly.
        #expect(csp.components(separatedBy: "; ").contains("connect-src http://127.0.0.1:8137"))
        #expect(csp.contains("img-src http://127.0.0.1:8137 data: https://api.tfl.gov.uk https://api.jolpi.ca"))
        // Two globs share the tfl origin → deduped to one per directive; the origin
        // appears across style-src, img-src, font-src (3 total).
        let occurrences = csp.components(separatedBy: "https://api.tfl.gov.uk").count - 1
        #expect(occurrences == 3)
    }

    @Test func subResourceRetainsSecurityHeaders() async throws {
        let (handler, _) = try makeFixture()
        let response = try await get("/widgets/com.vardek.clock/style.css", handler)
        #expect(response.headers[CSP]?.contains("sandbox allow-scripts") == true)
        #expect(response.headers[HTTPHeader("X-Content-Type-Options")] == "nosniff")
        #expect(response.headers[HTTPHeader("Cache-Control")] == "no-store")
    }

    @Test func secondaryDocumentsAreSandboxedAndNeverDecodedAgain() async throws {
        let (handler, root) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("widgets/com.vardek.clock")
        for name in ["secondary.html", "secondary.htm", "secondary.svg"] {
            try Data("<html>secondary</html>".utf8).write(to: folder.appendingPathComponent(name))
            handler.library.rescan()
            let response = try await get("/widgets/com.vardek.clock/\(name)", handler)
            #expect(response.statusCode == .ok)
            #expect(response.headers[CSP]?.contains("sandbox allow-scripts") == true)
            #expect(response.headers[HTTPHeader("X-Content-Type-Options")] == "nosniff")
            #expect(response.headers[.contentType] == "application/octet-stream")
            #expect(response.headers[HTTPHeader("Content-Disposition")] == "attachment")
            #expect(response.headers[HTTPHeader("X-Vardek-Content-Type")] != "application/octet-stream")
        }
        // The session decodes once before routing; a "%2e" reaching the handler is a literal
        // file name, not a way to reach secondary.html.
        let encoded = try await get("/widgets/com.vardek.clock/secondary%2ehtml", handler)
        #expect(encoded.statusCode == .notFound)
    }

    @Test func unsafeProxyDeclarationsCannotInjectCSP() {
        let csp = WidgetFileHandler.contentSecurityPolicy(daemonOrigin: "http://127.0.0.1:8137",
            proxyGlobs: ["https://api.example.com; connect-src */**", "https://user@evil.example/**",
                         "http://evil.example/**", "https://*/**", "https://api.example.com:*/**"],
            widgetScriptPath: "/widgets/test/installation/")
        #expect(!csp.contains("connect-src *"))
        #expect(!csp.contains("evil.example"))
        #expect(!csp.contains("https://"))
    }

    @Test func proxyHostSourcesMapsDedupesAndKeepsWildcard() {
        let out = WidgetFileHandler.proxyHostSources(from: [
            "https://api.tfl.gov.uk/**",
            "https://api.tfl.gov.uk/Line/Status",   // same origin, different path
            "https://*.example.com/**",              // wildcard host preserved
            "not-a-url",                              // skipped
        ])
        #expect(out == ["https://api.tfl.gov.uk", "https://*.example.com"])
    }

    // MARK: - Media

    private static let mediaID = "com.example.media"

    /// Bundled widget that declares a proxy host and carries real sounds next to files that only
    /// claim to be: wrong leading bytes, a name the CSP cannot hold, and formats outside the list.
    private func makeMediaFixture() throws -> (handler: WidgetFileHandler, root: URL, base: String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-wfh-media-\(UUID().uuidString)")
        let widget = root.appendingPathComponent("widgets/\(Self.mediaID)")
        try FileManager.default.createDirectory(at: widget.appendingPathComponent("sounds"), withIntermediateDirectories: true)
        try Data(#"{ "id": "com.example.media", "name": "Media", "permissions": { "proxy": ["https://api.tfl.gov.uk/**"], "secrets": [] } }"#.utf8)
            .write(to: widget.appendingPathComponent("manifest.json"))
        let files: [String: Data] = [
            "index.html": Data("<html><head></head><body>media</body></html>".utf8),
            "style.css": Data("body { color: red }".utf8),
            "tone.mp3": silentMP3(frames: 4),
            "sounds/ding.mp3": Data("ID3".utf8) + silentMP3(frames: 1),
            "fake.mp3": Data("#EXTM3U\nhttps://attacker.example/a.ts\n".utf8),
            "bad name.mp3": silentMP3(frames: 1),
            "clip.webm": Data([0x1A, 0x45, 0xDF, 0xA3]), "list.m3u8": Data("#EXTM3U\n".utf8),
            "clip.mp4": Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data(count: 12),
        ]
        for (name, data) in files { try data.write(to: widget.appendingPathComponent(name)) }
        let library = WidgetLibrary(bundledDir: root.appendingPathComponent("widgets"), userDir: root.appendingPathComponent("user-widgets"))
        let installation = try #require(library.entry(id: Self.mediaID)).installationID
        return (try Self.handler(library), root, "/widgets/\(Self.mediaID)/\(installation)/")
    }

    private func mediaDirective(_ response: HTTPResponse) throws -> String {
        let csp = try #require(response.headers[CSP])
        return try #require(csp.components(separatedBy: "; ").first { $0.hasPrefix("media-src ") })
    }

    /// The source list is the exact files, never the folder, the origin, or a declared host: a
    /// playlist, another format, or another widget's clip is refused before any request is made.
    @Test func mediaSourceListsExactlyTheVerifiedSoundsOfThisInstallation() async throws {
        let (handler, root, base) = try makeMediaFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for file in ["index.html", "tone.mp3", "style.css"] {
            let response = try await get(base + file, handler)
            let origin = "http://127.0.0.1:8137" + base
            #expect(try mediaDirective(response) == "media-src \(origin)sounds/ding.mp3 \(origin)tone.mp3")
            // Declared proxy hosts stay where they were: style, img, font.
            let csp = try #require(response.headers[CSP])
            #expect(csp.components(separatedBy: "https://api.tfl.gov.uk").count - 1 == 3)
        }
    }

    @Test func mediaSourceIsNoneWithoutVerifiedMedia() async throws {
        let (handler, root) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try mediaDirective(try await get("/widgets/com.vardek.clock/index.html", handler)) == "media-src 'none'")
        // Without a usable daemon origin there is no source that could name the file.
        let fallback = WidgetFileHandler.contentSecurityPolicy(daemonOrigin: "'self'", proxyGlobs: ["https://api.example.com/**"],
            widgetScriptPath: "/widgets/test/installation/", mediaPaths: ["tone.mp3"])
        #expect(fallback.components(separatedBy: "; ").contains("media-src 'none'"))
    }

    @Test func mediaListIsAllOrNothingPastTheCap() {
        let sound = silentMP3(frames: 1)
        let files = Dictionary(uniqueKeysWithValues: (0..<33).map { ("s\($0).mp3", sound) })
        #expect(WidgetFileHandler.mediaPaths(in: files) == [])
        #expect(WidgetFileHandler.mediaPaths(in: files.filter { $0.key != "s0.mp3" }).count == 32)
    }

    /// The leading-byte filter runs on files the widget author chose: a short one must not trap.
    @Test func filesThatDoNotStartLikeAnMP3AreNotMedia() {
        let notMedia: [Data] = [Data(), Data([0xFF]), Data([0xFF, 0x00]), Data([0x00, 0xFB]), Data("ID".utf8),
                                Data("id3".utf8), Data("#EXTM3U".utf8), Data("RIFF....WAVE".utf8),
                                Data([0x1A, 0x45, 0xDF, 0xA3]), Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8)]
        for data in notMedia {
            #expect(WidgetFileHandler.mediaPaths(in: ["x.mp3": data]) == [], Comment(rawValue: "\(Array(data))"))
        }
        for data in [Data("ID3".utf8), Data([0xFF, 0xFB]), Data([0xFF, 0xE0, 0x00])] {
            #expect(WidgetFileHandler.mediaPaths(in: ["x.mp3": data]) == ["x.mp3"], Comment(rawValue: "\(Array(data))"))
        }
    }

    /// Guard: a media type label would let `<img>` decode the file through the wider `img-src`.
    @Test func mediaIsServedUnlabelled() async throws {
        let (handler, root, base) = try makeMediaFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let response = try await get(base + "tone.mp3", handler)
        #expect(response.headers[HTTPHeader("X-Vardek-Content-Type")] == "application/octet-stream")
        #expect(response.headers[.contentType] == "application/octet-stream")
    }

    @Test func aRangeOnAVerifiedSoundIsAnsweredWithExactlyThoseBytes() async throws {
        let (handler, root, base) = try makeMediaFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let whole = silentMP3(frames: 4)
        let cases: [(String, Range<Int>)] = [("bytes=0-1", 0..<2), ("bytes=4-9", 4..<10), ("bytes=0-\(whole.count - 1)", 0..<whole.count),
                                             ("bytes=\(whole.count - 2)-99999999", (whole.count - 2)..<whole.count)]
        for (range, expected) in cases {
            let response = try await handler.handleRequest(.make(path: base + "tone.mp3", range: range))
            #expect(response.statusCode.code == 206, Comment(rawValue: range))
            #expect(try await response.bodyData == whole.subdata(in: expected), Comment(rawValue: range))
            #expect(response.headers[HTTPHeader("Content-Range")] == "bytes \(expected.lowerBound)-\(expected.upperBound - 1)/\(whole.count)")
            // A slice is still a widget response: same policy, same inert outer type.
            #expect(response.headers[CSP]?.contains("sandbox allow-scripts") == true)
            #expect(response.headers[HTTPHeader("X-Content-Type-Options")] == "nosniff")
            #expect(response.headers[HTTPHeader("Cache-Control")] == "no-store")
            #expect(response.headers[.contentType] == "application/octet-stream")
            #expect(response.headers[HTTPHeader("Content-Disposition")] == "attachment")
        }
        let nested = try await handler.handleRequest(.make(path: base + "sounds/ding.mp3", range: "bytes=0-2"))
        #expect(nested.statusCode.code == 206)
        #expect(try await nested.bodyData == Data("ID3".utf8))
    }

    @Test func aRangeThatStartsPastTheEndIs416() async throws {
        let (handler, root, base) = try makeMediaFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let length = silentMP3(frames: 4).count
        let response = try await handler.handleRequest(.make(path: base + "tone.mp3", range: "bytes=\(length)-\(length + 1)"))
        #expect(response.statusCode == .rangeNotSatisfiable)
        #expect(try await response.bodyData.isEmpty)
        #expect(response.headers[HTTPHeader("Content-Range")] == "bytes */\(length)")
        #expect(response.headers[CSP]?.contains("sandbox allow-scripts") == true)
    }

    @Test func aRangeThatDoesNotParseGetsTheWholeFile() async throws {
        let (handler, root, base) = try makeMediaFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for range in ["bytes=0-", "bytes=-5", "bytes=5-2", "bytes=0-1,5-6", "items=0-1", "bytes=0-18446744073709551615",
                      "bytes=99999999999999999999-", "BYTES=0-1", "bytes= 0 - 1", ""] {
            let response = try await handler.handleRequest(.make(path: base + "tone.mp3", range: range))
            #expect(response.statusCode == .ok, Comment(rawValue: range))
            #expect(try await response.bodyData == silentMP3(frames: 4), Comment(rawValue: range))
            #expect(response.headers[HTTPHeader("Content-Range")] == nil, Comment(rawValue: range))
        }
    }

    /// Guard: only a verified sound is ever sliced. The entry document in particular is served
    /// with the bridge injected, so its bytes are not the stored file's.
    @Test func rangeIsIgnoredForEverythingThatIsNotAVerifiedSound() async throws {
        let (handler, root, base) = try makeMediaFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for file in ["index.html", "style.css", "fake.mp3", "bad name.mp3", "clip.webm", "list.m3u8", "clip.mp4"] {
            let plain = try await get(base + file, handler)
            let ranged = try await handler.handleRequest(.make(path: base + file, range: "bytes=0-1"))
            #expect(ranged.statusCode == .ok, Comment(rawValue: file))
            #expect(try await ranged.bodyData == plain.bodyData, Comment(rawValue: file))
            #expect(ranged.headers[HTTPHeader("Content-Range")] == nil, Comment(rawValue: file))
        }
    }

    /// Runs without WebKit, so CI covers the path a media element takes: the range crosses the
    /// private session and only the slice comes back.
    @Test func onlyTheSliceCrossesThePrivateSession() async throws {
        let (handler, root, base) = try makeMediaFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = NativeDaemonSession(handler: handler, hub: SubscriptionHub())
        let reply = await session.handle(IPCRequest(id: UUID().uuidString, operation: "http", clientID: nil, method: "GET",
                                                    path: base + "tone.mp3", headers: ["Range": "bytes=4-9"], body: nil))
        let whole = silentMP3(frames: 4)
        #expect(reply.status == 206)
        #expect(reply.body == whole.subdata(in: 4..<10))
        #expect(reply.headers["Content-Range"] == "bytes 4-9/\(whole.count)")
        // What the daemon says is what the shell's own check accepts.
        #expect(ByteRange(header: "bytes=4-9")?.contentRange(matching: reply.headers["Content-Range"] ?? "", bodyCount: reply.body.count)
                == "bytes 4-9/\(whole.count)")
    }

    /// Past the cap no sound is offered and none is sliced: one list decides both.
    @Test func anInstallationWithTooManySoundsOffersNone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-wfh-media-cap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let widget = root.appendingPathComponent("widgets/com.example.many")
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        try Data(#"{ "id": "com.example.many", "name": "Many" }"#.utf8).write(to: widget.appendingPathComponent("manifest.json"))
        try Data("<html><head></head><body>many</body></html>".utf8).write(to: widget.appendingPathComponent("index.html"))
        for index in 0...WidgetFileHandler.maxMediaFiles { try silentMP3(frames: 1).write(to: widget.appendingPathComponent("s\(index).mp3")) }
        let handler = try Self.handler(WidgetLibrary(bundledDir: root.appendingPathComponent("widgets"), userDir: root.appendingPathComponent("user-widgets")))
        let response = try await handler.handleRequest(.make(path: "/widgets/com.example.many/s0.mp3", range: "bytes=0-1"))
        #expect(try mediaDirective(response) == "media-src 'none'")
        #expect(response.statusCode == .ok)
        #expect(try await response.bodyData == silentMP3(frames: 1))
    }

    @Test func refusalsAreDecidedBeforeTheRangeIsRead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-wfh-media-user-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let widget = root.appendingPathComponent("user-widgets/addon")
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        try Data(#"{ "id": "org.example.addon", "name": "Addon" }"#.utf8).write(to: widget.appendingPathComponent("manifest.json"))
        try Data("<html><head></head><body>addon</body></html>".utf8).write(to: widget.appendingPathComponent("index.html"))
        try silentMP3(frames: 1).write(to: widget.appendingPathComponent("tone.mp3"))
        let library = WidgetLibrary(bundledDir: root.appendingPathComponent("widgets"), userDir: root.appendingPathComponent("user-widgets"))
        let installation = try #require(library.entry(id: "org.example.addon")).installationID
        let handler = try Self.handler(library)
        func status(_ path: String) async throws -> Int {
            try await handler.handleRequest(.make(path: path, range: "bytes=0-1")).statusCode.code
        }
        #expect(try await status("/widgets/org.example.addon/\(installation)/tone.mp3") == 403)
        #expect(try await status("/widgets/org.example.addon/\(String(repeating: "0", count: 64))/tone.mp3") == 409)
        #expect(try await status("/widgets/org.example.missing/tone.mp3") == 404)
    }

    @Test func symlinkEscapeIs404() async throws {
        let (handler, root) = try makeFixture()
        let widget = root.appendingPathComponent("widgets/com.vardek.clock")
        try FileManager.default.createSymbolicLink(
            at: widget.appendingPathComponent("escape.txt"),
            withDestinationURL: root.appendingPathComponent("secret.txt"))
        let response = try await get("/widgets/com.vardek.clock/escape.txt", handler)
        #expect(response.statusCode == .notFound)
    }
}
