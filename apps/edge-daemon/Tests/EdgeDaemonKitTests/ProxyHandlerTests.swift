import Foundation
import Network
import Testing
import FlyingFox
@testable import EdgeDaemonKit

// Sendable box for capturing mutable state inside @Sendable closures
private final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

// MARK: - Helpers

/// Parses the JSON body of an HTTPResponse.
private func json(_ r: consuming HTTPResponse) async throws -> [String: Any] {
    let d = try await r.bodyData
    return try #require(try JSONSerialization.jsonObject(with: d) as? [String: Any])
}

/// Builds an in-memory WidgetLibrary with a single manifest.
private func makeLibrary(
    widgetId: String,
    proxyPatterns: [String],
    secrets: [String] = []
) throws -> WidgetLibrary {
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("proxy-test-lib-\(UUID().uuidString)")
    let widgetDir = tmp.appendingPathComponent(widgetId)
    try FileManager.default.createDirectory(at: widgetDir, withIntermediateDirectories: true)
    let manifest: [String: Any] = [
        "id": widgetId,
        "name": "Test",
        "permissions": ["proxy": proxyPatterns, "secrets": secrets]
    ]
    let data = try JSONSerialization.data(withJSONObject: manifest)
    try data.write(to: widgetDir.appendingPathComponent("manifest.json"))
    try Data("<html></html>".utf8).write(to: widgetDir.appendingPathComponent("index.html"))
    let userDir = tmp.appendingPathComponent("user")
    try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
    return WidgetLibrary(bundledDir: tmp, userDir: userDir)
}

/// Fake DNS: always resolves to a public IP unless the test provides its own.
private let publicDNS: ProxyHandler.DNSResolver = { _ in ["93.184.216.34"] }
/// Fake DNS: always resolves to a private IP.
private let privateDNS: ProxyHandler.DNSResolver = { _ in ["192.168.1.1"] }

/// Fake fetch: returns the given response once; panics on re-use.
private func onceFetch(_ resp: ProxyUpstreamResponse) -> ProxyHandler.Fetch {
    { _ in resp }
}

private let okFetch: ProxyHandler.Fetch = { _ in
    ProxyUpstreamResponse(status: 200, headers: [:], body: "ok")
}

// MARK: - Tests

@Suite(.serialized)
struct ProxyHandlerTests {

    // ────────────────────────────────────────────────
    // MARK: Defense 1 — method validation
    // ────────────────────────────────────────────────

    @Test func invalidMethodReturns400() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/",
                                 "method": "EVIL"], widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 400)
        let body = try await json(r)
        #expect((body["error"] as? String)?.contains("method") == true)
    }

    @Test func missingMethodDefaultsToGET() async throws {
        let capturedMethod = Box<String?>(nil)
        let h = ProxyHandler(fetch: { req in capturedMethod.value = req.method; return .init(status: 200, headers: [:], body: "") },
                             dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 200)
        #expect(capturedMethod.value == "GET")
    }

    @Test func nonStringMethodReturns400() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/",
                                 "method": 42], widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 400)
    }

    @Test func allAllowedMethodsAccepted() async throws {
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        for m in ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"] {
            let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
            let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/",
                                     "method": m], widgetLibrary: lib, secretStore: InMemorySecretStore())
            #expect(r.statusCode.code == 200, "method \(m) should be allowed")
        }
    }

    // ────────────────────────────────────────────────
    // MARK: Defense 2 — widgetId charset + manifest existence
    // ────────────────────────────────────────────────

    @Test func invalidWidgetIdReturns400() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: [])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w<script>", "url": "https://example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 400)
    }

    @Test func emptyWidgetIdReturns400() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: [])
        let r = await h.handleActiveInstallation(["widgetId": "", "url": "https://example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 400)
    }

    // A5: the proxy now shares ConfigStore.isValidIdent (ASCII-only). A homoglyph
    // id (Cyrisllic 'с' + Greek letters) must be rejected — the old Unicode
    // CharacterSet.alphanumerics validator would have admitted it.
    @Test func homoglyphWidgetIdReturns400() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: [])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.\u{0441}\u{03B1}", "url": "https://example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 400)
    }

    @Test func unknownWidgetIdReturns404() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: [])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.other", "url": "https://example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 404)
    }

    // ────────────────────────────────────────────────
    // MARK: Defense 3 — https:// scheme required
    // ────────────────────────────────────────────────

    @Test func httpUrlReturns400() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "http://example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 400)
    }

    @Test func missingUrlReturns400() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 400)
    }

    // ────────────────────────────────────────────────
    // MARK: Defense 4 — glob allowlist
    // ────────────────────────────────────────────────

    @Test func globAcceptsMatchingUrl() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w",
                                  proxyPatterns: ["https://api.coingecko.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w",
                                 "url": "https://api.coingecko.com/api/v3/coins"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 200)
    }

    @Test func globRejectsEvilSuffix() async throws {
        // api.coingecko.com.evil.com must NOT match api.coingecko.com/**
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w",
                                  proxyPatterns: ["https://api.coingecko.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w",
                                 "url": "https://api.coingecko.com.evil.com/api/v3/coins"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 403)
    }

    @Test func globRejectsAtUserInfo() async throws {
        // https://api.coingecko.com@evil.com/foo must NOT match
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w",
                                  proxyPatterns: ["https://api.coingecko.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w",
                                 "url": "https://api.coingecko.com@evil.com/foo"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 403)
    }

    @Test func globRejectsDomainInPath() async throws {
        // https://evil.com/api.coingecko.com must NOT match api.coingecko.com/**
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w",
                                  proxyPatterns: ["https://api.coingecko.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w",
                                 "url": "https://evil.com/api.coingecko.com"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 403)
    }

    @Test func globSingleStarDoesNotCrossSlash() async throws {
        // * in a segment must NOT match across /
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w",
                                  proxyPatterns: ["https://api.coingecko.com/*"])
        // Single path segment: ok
        let r1 = await h.handleActiveInstallation(["widgetId": "com.test.w",
                                  "url": "https://api.coingecko.com/simple"],
                                widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r1.statusCode.code == 200)
        // Two segments: must be rejected
        let r2 = await h.handleActiveInstallation(["widgetId": "com.test.w",
                                  "url": "https://api.coingecko.com/simple/price"],
                                widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r2.statusCode.code == 403)
    }

    // ────────────────────────────────────────────────
    // MARK: Defense 4b — structural authority (wildcard-host bypass)
    // ────────────────────────────────────────────────

    @Test func wildcardHostBypassRejected() async throws {
        let fetched = Box(false)
        let h = ProxyHandler(fetch: { _ in fetched.value = true; return .init(status: 200, headers: [:], body: "") },
                             dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://*.wikipedia.org/**"])
        for url in ["https://evil.com?.wikipedia.org/x",
                    "https://evil.com#.wikipedia.org/",
                    "https://u@evil.com?.wikipedia.org/",
                    "https://evil.com:8443?.wikipedia.org/",
                    "https://evil.com:99999?.wikipedia.org/",
                    "https://{{secret:K}}.wikipedia.org/",
                    "https://en.wikipedia.org./x",
                    "https://en.wikipedia.org:8443/x"] {
            let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": url],
                widgetLibrary: lib, secretStore: InMemorySecretStore())
            #expect(r.statusCode.code == 403, Comment(rawValue: url))
        }
        #expect(!fetched.value)
    }

    @Test func wildcardHostLegitimateSubdomainAccepted() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://*.wikipedia.org/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w",
            "url": "https://en.wikipedia.org/api/rest_v1/feed/featured/2026/09/27?x=1"],
            widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 200)
    }

    @Test func proxyURLAllowedUnit() {
        #expect(proxyURLAllowed("https://*.wikipedia.org/**", "https://en.wikipedia.org/a"))
        #expect(proxyURLAllowed("https://api.example.com:8443/**", "https://api.example.com:8443/a"))
        #expect(!proxyURLAllowed("https://api.example.com:8443/**", "https://api.example.com/a"))
        #expect(!proxyURLAllowed("https://*.wikipedia.org/**", "https://wikipedia.org/a"))
        #expect(!proxyURLAllowed("https://*.wikipedia.org/**", "https://evil.com?.wikipedia.org/a"))
        #expect(!proxyURLAllowed("https://api.example.com/**", "https://api.example.com/a#frag"))
        #expect(!proxyURLAllowed("https://*.example.com/**", "https://a.example.com:0/a"))
    }

    @Test func proxyURLAllowedRefusesDotSegmentsInEveryEncoding() {
        // A path glob is a promise about where the request lands; "../" would let the upstream walk out of it.
        let pattern = "https://api.ui.com/ea/**"
        let escaping = [
            "https://api.ui.com/ea/../../other",
            "https://api.ui.com/ea/./x",
            "https://api.ui.com/ea/x/..",
            "https://api.ui.com/ea/%2e%2e/other",
            "https://api.ui.com/ea/%2E%2E/other",
            "https://api.ui.com/ea/.%2e/x",
            "https://api.ui.com/ea/..%2fother",
            "https://api.ui.com/ea/..%5Cother",
            "https://api.ui.com/ea/..\\other",
            "https://api.ui.com/ea/%252e%252e/other",
            "https://api.ui.com/ea/x/../y?z=1",
        ]
        for url in escaping { #expect(!proxyURLAllowed(pattern, url), Comment(rawValue: url)) }
    }

    @Test func proxyURLAllowedKeepsOrdinaryDots() {
        let pattern = "https://api.ui.com/ea/**"
        let fine = [
            "https://api.ui.com/ea/a.b/c..d",
            "https://api.ui.com/ea/.hidden/...",
            "https://api.ui.com/ea/v1.2/file.json",
            "https://api.ui.com/ea/x?next=../y",                 // a query value is not a path
            "https://api.ui.com/ea/{{secret:TOKEN}}/data",
            "https://api.ui.com/ea/100%25/done",                  // a literal percent sign
        ]
        for url in fine { #expect(proxyURLAllowed(pattern, url), Comment(rawValue: url)) }
    }

    // ────────────────────────────────────────────────
    // MARK: Upstream body encoding
    // ────────────────────────────────────────────────

    @Test func stringBodySentVerbatim() async throws {
        let sent = Box<Data?>(nil)
        let h = ProxyHandler(fetch: { req in sent.value = req.body; return .init(status: 200, headers: [:], body: "") },
                             dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/",
            "method": "POST", "body": #"{"a":1}"#], widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 200)
        #expect(sent.value == Data(#"{"a":1}"#.utf8))
    }

    @Test func objectBodyStillJSONEncoded() async throws {
        let sent = Box<Data?>(nil)
        let h = ProxyHandler(fetch: { req in sent.value = req.body; return .init(status: 200, headers: [:], body: "") },
                             dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        _ = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/",
            "method": "POST", "body": ["a": 1]], widgetLibrary: lib, secretStore: InMemorySecretStore())
        let obj = try JSONSerialization.jsonObject(with: try #require(sent.value)) as? [String: Int]
        #expect(obj == ["a": 1])
    }

    @Test func scalarBodiesRejectedNotCrash() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        for value: Any in [42, true, 3.5] {
            let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/",
                "method": "POST", "body": value], widgetLibrary: lib, secretStore: InMemorySecretStore())
            #expect(r.statusCode.code == 400)
        }
    }

    // ────────────────────────────────────────────────
    // MARK: Header syntax + response filtering
    // ────────────────────────────────────────────────

    @Test func nonTokenHeaderNamesRejected() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        for headers in [["Host ": "evil.com"], ["Content-Length\t": "5"], ["X A": "1"], ["": "1"],
                        ["X-Ok": "a\u{0}b"], ["X-Ok": "a\u{7f}"],
                        ["X-Dup": "1", "x-dup": "2"]] {
            let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/",
                "headers": headers], widgetLibrary: lib, secretStore: InMemorySecretStore())
            #expect(r.statusCode.code == 403, Comment(rawValue: "\(headers)"))
        }
    }

    @Test func tabAndNormalValuesAccepted() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/",
            "headers": ["Accept": "application/json", "X-Tab": "a\tb"]],
            widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 200)
    }

    @Test func expectHeaderStripped() async throws {
        let sent = Box<[String: String]>([:])
        let h = ProxyHandler(fetch: { req in sent.value = req.headers; return .init(status: 200, headers: [:], body: "") },
                             dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        _ = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/",
            "headers": ["Expect": "100-continue"]], widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(!sent.value.keys.contains { $0.lowercased() == "expect" })
    }

    @Test func responseSetCookieAndHopByHopStripped() async throws {
        let h = ProxyHandler(fetch: { _ in .init(status: 200, headers: [
            "Set-Cookie": "s=1", "Connection": "close", "Keep-Alive": "x",
            "Content-Type": "application/json", "ETag": "\"1\""], body: "{}") }, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/"],
            widgetLibrary: lib, secretStore: InMemorySecretStore())
        let hdrs = try #require(try await json(r)["headers"] as? [String: String])
        #expect(Set(hdrs.keys) == ["Content-Type", "ETag"])
    }

    @Test func noAllowlistEntryReturns403() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: [])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 403)
    }

    // ────────────────────────────────────────────────
    // MARK: Defense 5 — secret resolution
    // ────────────────────────────────────────────────

    @Test func secretNotInPermissionsReturns403() async throws {
        // {{secret:UNLISTED_KEY}} is in the url pattern glob but key not in permissions.secrets
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w",
                                  proxyPatterns: ["https://api.example.com/**"],
                                  secrets: []) // UNLISTED_KEY not declared
        let store = InMemorySecretStore()
        let r = await h.handleActiveInstallation(
            ["widgetId": "com.test.w",
             "url": "https://api.example.com/data?key={{secret:UNLISTED_KEY}}"],
            widgetLibrary: lib, secretStore: store)
        #expect(r.statusCode.code == 403)
    }

    @Test func secretInUrlGlobCheckedBeforeResolution() async throws {
        // The placeholder url should fail glob first, BEFORE we try to resolve the secret
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w",
                                  proxyPatterns: ["https://allowed.com/**"],
                                  secrets: ["KEY"])
        let store = InMemorySecretStore()
        try store.set(widgetId: "com.test.w", key: "KEY", value: "secret-value")
        // url with placeholder is NOT in allowed.com/**
        let r = await h.handleActiveInstallation(
            ["widgetId": "com.test.w",
             "url": "https://evil.com/{{secret:KEY}}"],
            widgetLibrary: lib, secretStore: store)
        #expect(r.statusCode.code == 403)
    }

    @Test func secretInUrlResolvesAndFetches() async throws {
        let capturedURL = Box<URL?>(nil)
        let h = ProxyHandler(
            fetch: { req in capturedURL.value = req.url; return .init(status: 200, headers: [:], body: "") },
            dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w",
                                  proxyPatterns: ["https://api.example.com/**"],
                                  secrets: ["API_KEY"])
        let store = InMemorySecretStore()
        try store.set(widgetId: "com.test.w", key: "API_KEY", value: "abc123")
        let r = await h.handleActiveInstallation(
            ["widgetId": "com.test.w",
             "url": "https://api.example.com/data?key={{secret:API_KEY}}"],
            widgetLibrary: lib, secretStore: store)
        #expect(r.statusCode.code == 200)
        // URL host is rewritten to the pinned IP (publicDNS always returns 93.184.216.34)
        #expect(capturedURL.value?.absoluteString == "https://93.184.216.34/data?key=abc123")
    }

    @Test func secretInHeaderResolvesWhenWholeValue() async throws {
        let capturedHeaders = Box<[String: String]>([:])
        let h = ProxyHandler(
            fetch: { req in capturedHeaders.value = req.headers; return .init(status: 200, headers: [:], body: "") },
            dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w",
                                  proxyPatterns: ["https://api.example.com/**"],
                                  secrets: ["TOKEN"])
        let store = InMemorySecretStore()
        try store.set(widgetId: "com.test.w", key: "TOKEN", value: "bearer-xyz")
        let r = await h.handleActiveInstallation(
            ["widgetId": "com.test.w",
             "url": "https://api.example.com/data",
             "headers": ["X-Token": "{{secret:TOKEN}}"]],
            widgetLibrary: lib, secretStore: store)
        #expect(r.statusCode.code == 200)
        #expect(capturedHeaders.value["X-Token"] == "bearer-xyz")
    }

    @Test func secretInHeaderNotAllowedKeyReturns403() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w",
                                  proxyPatterns: ["https://api.example.com/**"],
                                  secrets: []) // TOKEN not declared
        let r = await h.handleActiveInstallation(
            ["widgetId": "com.test.w",
             "url": "https://api.example.com/data",
             "headers": ["X-Token": "{{secret:TOKEN}}"]],
            widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 403)
    }

    /// A manifest declaring a key {{secret:KEY}} cannot name is refused at load, so the widget
    /// does not exist for the proxy at all (the proxy keeps its own key check as defense in depth).
    @Test func manifestDeclaringInvalidSecretKeyIsRefusedBeforeTheProxySeesIt() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w",
                                  proxyPatterns: ["https://api.example.com/**"],
                                  secrets: ["bad-key"])
        #expect(lib.entry(id: "com.test.w") == nil)
        let r = await h.handleActiveInstallation(
            ["widgetId": "com.test.w",
             "url": "https://api.example.com/data?k={{secret:bad-key}}"],
            widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 404)
    }

    // ────────────────────────────────────────────────
    // MARK: Defense 6 — blocked headers + CRLF
    // ────────────────────────────────────────────────

    @Test func blockedHeadersStripped() async throws {
        let capturedHeaders = Box<[String: String]>([:])
        let h = ProxyHandler(
            fetch: { req in capturedHeaders.value = req.headers; return .init(status: 200, headers: [:], body: "") },
            dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://api.example.com/**"])
        let r = await h.handleActiveInstallation(
            ["widgetId": "com.test.w",
             "url": "https://api.example.com/",
             "headers": [
                 "Host": "evil.com",
                 "Cookie": "session=abc",
                 "Authorization": "Bearer tok",
                 "X-Custom": "keep-me",
                 "Connection": "keep-alive",
                 "X-Admin-Token": "admin",
             ]],
            widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 200)
        // Widget-supplied Host is stripped; we inject the pinned hostname instead
        #expect(capturedHeaders.value["Host"] == "api.example.com")
        #expect(capturedHeaders.value["Cookie"] == nil)
        #expect(capturedHeaders.value["Authorization"] == nil)
        #expect(capturedHeaders.value["Connection"] == nil)
        #expect(capturedHeaders.value["X-Admin-Token"] == nil)
        #expect(capturedHeaders.value["X-Custom"] == "keep-me")
    }

    @Test func crlfInHeaderNameReturns403() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://api.example.com/**"])
        let r = await h.handleActiveInstallation(
            ["widgetId": "com.test.w",
             "url": "https://api.example.com/",
             "headers": ["X-Evil\r\nInjected": "value"]],
            widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 403)
    }

    @Test func crlfInHeaderValueReturns403() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://api.example.com/**"])
        let r = await h.handleActiveInstallation(
            ["widgetId": "com.test.w",
             "url": "https://api.example.com/",
             "headers": ["X-Header": "value\r\nX-Injected: evil"]],
            widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 403)
    }

    // ────────────────────────────────────────────────
    // MARK: Defense 7 — SSRF
    // ────────────────────────────────────────────────

    // The manifest layer refuses internal hosts at load, so the handler's own SSRF check
    // (layer 2) is proven on its predicate, and a manifest naming one loads no widget.
    @Test func ssrfBlocksLocalhost() {
        #expect(isInternalProxyHost("localhost"))
        #expect(!isInternalProxyHost("api.example.com"))
    }

    @Test func manifestWithInternalHostLoadsNoWidgetSoProxyReturns404() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        for host in ["https://localhost/**", "https://server.local/**", "https://2130706433/**", "https://[::]/**"] {
            let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: [host])
            let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://api.example.com/"],
                                   widgetLibrary: lib, secretStore: InMemorySecretStore())
            #expect(r.statusCode.code == 404, Comment(rawValue: host))
        }
    }

    @Test func ssrfBlocksDotLocal() {
        #expect(isInternalProxyHost("server.local"))
    }

    @Test func ssrfBlocksPrivateIPFromDNS() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: privateDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 403)
    }

    @Test func ssrfBlocksMappedV6() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: { _ in ["::ffff:192.168.1.1"] })
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 403)
    }

    @Test func ssrfBlocksLoopbackIPv6() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: { _ in ["::1"] })
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 403)
    }

    @Test func ssrfDNSFailureReturns403() async throws {
        let h = ProxyHandler(fetch: okFetch, dnsResolver: { _ in throw ProxyError.dnsResolutionFailed })
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 403)
    }

    @Test func ssrfBlocksWhenAnyDNSRecordPrivate() async throws {
        // DNS returns two records: one public, one private.
        // Any private record in the set must cause a 403 — the all-records check is the hardening.
        let mixedDNS: ProxyHandler.DNSResolver = { _ in ["93.184.216.34", "10.0.0.5"] }
        let h = ProxyHandler(fetch: okFetch, dnsResolver: mixedDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 403)
    }

    // ────────────────────────────────────────────────
    // MARK: Defense 8 — redirect not followed / size cap / timeout
    // ────────────────────────────────────────────────

    @Test func redirectNotFollowed302PassedThrough() async throws {
        // Fake fetch returns 302; the route must return 302 without a second fetch call.
        let callCount = Box(0)
        let h = ProxyHandler(
            fetch: { _ in
                callCount.value += 1
                return ProxyUpstreamResponse(
                    status: 302,
                    headers: ["Location": "http://192.168.1.1/admin"],
                    body: "")
            },
            dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://api.example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://api.example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        // Fetch called exactly once — no redirect following by the route handler
        #expect(callCount.value == 1)
        let obj = try await json(r)
        #expect(obj["status"] as? Int == 302)
    }

    @Test func upstreamErrorReturns502() async throws {
        let h = ProxyHandler(
            fetch: { _ in throw ProxyError.upstreamFailed },
            dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://api.example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://api.example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 502)
    }

    @Test func responseTooLargeContentLengthReturns502() async throws {
        // Fake fetch throwing responseTooLarge simulates content-length > 1 MB rejection.
        let h = ProxyHandler(
            fetch: { _ in throw ProxyError.responseTooLarge },
            dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://api.example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://api.example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 502)
    }

    @Test func responseTooLargeStreamedBytesReturns502() async throws {
        // Fake fetch throwing responseTooLarge simulates streamed-bytes cap
        // (covers the case where Content-Length is absent — the byte-count guard fires).
        let h = ProxyHandler(
            fetch: { _ in throw ProxyError.responseTooLarge },
            dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://api.example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://api.example.com/"],
                               widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 502)
    }

    // ────────────────────────────────────────────────
    // MARK: Defense 9 — happy path + response forwarding
    // ────────────────────────────────────────────────

    @Test func successfulFetchReturnsStatusHeadersBody() async throws {
        let h = ProxyHandler(
            fetch: { _ in
                ProxyUpstreamResponse(
                    status: 200,
                    headers: ["Content-Type": "application/json"],
                    body: #"{"price":42}"#)
            },
            dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://api.coingecko.com/**"])
        let r = await h.handleActiveInstallation(
            ["widgetId": "com.test.w", "url": "https://api.coingecko.com/api/v3/coins"],
            widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 200)
        let obj = try await json(r)
        #expect(obj["status"] as? Int == 200)
        #expect(obj["body"] as? String == #"{"price":42}"#)
        let hdrs = obj["headers"] as? [String: String]
        #expect(hdrs?["Content-Type"] == "application/json")
    }

    // ────────────────────────────────────────────────
    // MARK: Secret URL encoding
    // ────────────────────────────────────────────────

    @Test func secretUrlEncodingPercentEncodesSpecialChars() async throws {
        // Secret value contains path-traversal, @, and ? — all must be encoded before URL injection.
        // Fails pre-fix (raw value injected unchanged); passes after encodeURIComponent-equivalent encoding.
        let capturedURL = Box<URL?>(nil)
        let h = ProxyHandler(
            fetch: { req in capturedURL.value = req.url; return .init(status: 200, headers: [:], body: "") },
            dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w",
                                  proxyPatterns: ["https://api.example.com/**"],
                                  secrets: ["PATH"])
        let store = InMemorySecretStore()
        try store.set(widgetId: "com.test.w", key: "PATH", value: "../evil@host?inject=1")
        let r = await h.handleActiveInstallation(
            ["widgetId": "com.test.w",
             "url": "https://api.example.com/data/{{secret:PATH}}/end"],
            widgetLibrary: lib, secretStore: store)
        #expect(r.statusCode.code == 200)
        let urlStr = capturedURL.value?.absoluteString ?? ""
        #expect(urlStr.contains("..%2F"), "path-traversal '/' must be percent-encoded")
        #expect(!urlStr.contains("../"), "raw '../' must not appear in fetched URL")
    }

    // ────────────────────────────────────────────────
    // MARK: matchGlob unit tests
    // ────────────────────────────────────────────────

    @Test func matchGlobDoubleStarCrossesSlash() {
        #expect(matchGlob("https://api.coingecko.com/**",
                           "https://api.coingecko.com/api/v3/coins") == true)
        #expect(matchGlob("https://api.coingecko.com/**",
                           "https://api.coingecko.com/") == true)
    }

    @Test func matchGlobSingleStarDoesNotCrossSlash() {
        #expect(matchGlob("https://api.example.com/*",
                           "https://api.example.com/simple") == true)
        #expect(matchGlob("https://api.example.com/*",
                           "https://api.example.com/simple/price") == false)
    }

    @Test func matchGlobHandlesMixedStarsAcrossSlashes() {
        // `**` must be able to give back what `*` cannot take; a greedy single-backtrack matcher fails here.
        #expect(matchGlob("https://x.com/**/*.json", "https://x.com/a/b/c.json"))
        #expect(matchGlob("https://x.com/**/*.json", "https://x.com/a/c.json"))
        #expect(!matchGlob("https://x.com/*/c.json", "https://x.com/a/b/c.json"))
        #expect(matchGlob("https://x.com/a?c", "https://x.com/abc"))
        #expect(!matchGlob("https://x.com/a?c", "https://x.com/a/c"))
        #expect(matchGlob("https://x.com/**", "https://x.com/"))
        #expect(!matchGlob("https://x.com/v1/**", "https://x.com/v2/a"))
    }

    @Test func matchGlobTreatsRegexMetacharactersAsLiterals() {
        #expect(matchGlob("https://x.com/a.b", "https://x.com/a.b"))
        #expect(!matchGlob("https://x.com/a.b", "https://x.com/aXb"))
        #expect(matchGlob("https://x.com/(a)|[b]{c}+^$\\", "https://x.com/(a)|[b]{c}+^$\\"))
        #expect(!matchGlob("https://x.com/a|b", "https://x.com/a"))
    }

    @Test func matchGlobDoesNotLetWildcardsOrAnchorsCrossLineBreaks() {
        #expect(!matchGlob("https://x.com/**", "https://x.com/a\nb"))
        #expect(!matchGlob("https://x.com/a", "https://x.com/a\n"))    // `$` used to accept one trailing newline
        #expect(!matchGlob("https://x.com/*", "https://x.com/a\rb"))
    }

    @Test func matchGlobIsLinearInTheInputSize() {
        // Four wildcards over 250 characters took the regex engine many seconds (time grows as n^stars).
        let pattern = "https://a.com/" + String(repeating: "**a", count: 4)
        let value = "https://a.com/" + String(repeating: "a", count: 250) + "b"
        let start = ContinuousClock.now
        let matched = matchGlob(pattern, value)
        let elapsed = ContinuousClock.now - start
        #expect(!matched)
        #expect(elapsed < .milliseconds(500), "took \(elapsed)")
    }

    @Test func matchGlobRefusesOversizedPatternsAndValues() {
        // A manifest glob is a few dozen characters and a URL a few hundred; the caps bound the work.
        #expect(matchGlob("https://x.com/**", "https://x.com/" + String(repeating: "a", count: 8000)))
        #expect(!matchGlob("https://x.com/**", "https://x.com/" + String(repeating: "a", count: 8200)))
        let longPattern = "https://x.com/" + String(repeating: "a", count: 1100)
        #expect(!matchGlob(longPattern, longPattern))
    }

    @Test func matchGlobRejectsEvilSuffix() {
        #expect(matchGlob("https://api.coingecko.com/**",
                           "https://api.coingecko.com.evil.com/api/v3/coins") == false)
    }

    @Test func matchGlobRejectsAtUserInfo() {
        #expect(matchGlob("https://api.coingecko.com/**",
                           "https://api.coingecko.com@evil.com/foo") == false)
    }

    @Test func matchGlobRejectsDomainInPath() {
        #expect(matchGlob("https://api.coingecko.com/**",
                           "https://evil.com/api.coingecko.com") == false)
    }

    @Test func globAcceptsPathTraversalRawString() {
        // matchGlob operates on the raw placeholder URL (before secret substitution).
        // Host is still constrained to api.ui.com; the glob correctly matches the raw string.
        // matchGlob is a string matcher and does not judge ../; proxyURLAllowed refuses dot segments
        // (proxyURLAllowedRefusesDotSegmentsInEveryEncoding).
        #expect(matchGlob("https://api.ui.com/ea/**",
                           "https://api.ui.com/ea/../../other") == true)
    }

    // ────────────────────────────────────────────────
    // MARK: isPrivateIP unit tests
    // ────────────────────────────────────────────────

    @Test func privateIPv4Ranges() {
        for ip in ["127.0.0.1", "10.0.0.1", "172.16.0.1", "172.31.255.255",
                   "192.168.1.1", "169.254.0.1", "0.0.0.0",
                   "0.1.2.3",           // 0.0.0.0/8 (any 0. prefix)
                   "100.64.0.1",        // CGNAT 100.64.0.0/10
                   "100.127.255.255"] { // CGNAT upper bound
            #expect(isPrivateIP(ip) == true, "\(ip) should be private")
        }
    }

    @Test func publicIPv4NotPrivate() {
        for ip in ["93.184.216.34", "8.8.8.8", "172.15.0.1", "172.32.0.1",
                   "100.63.0.1",        // just below CGNAT range
                   "100.128.0.1"] {     // just above CGNAT range
            #expect(isPrivateIP(ip) == false, "\(ip) should be public")
        }
    }

    @Test func privateIPv6Ranges() {
        for ip in ["::1", "fe80::1", "fc00::1", "fd12:3456::1", "::ffff:192.168.1.1"] {
            #expect(isPrivateIP(ip) == true, "\(ip) should be private")
        }
    }

    @Test func privateRangesByteLevel() {
        for ip in ["64:ff9b::a00:1", "64:ff9b::7f00:1", "64:ff9b:1::1", "2002:0a00:0001::1", "2002:c0a8:0101::",
                   "fe90::1", "febf::1", "fec0::1", "ff02::1", "224.0.0.1", "239.255.255.250",
                   "240.0.0.1", "255.255.255.255", "192.0.0.8", "::ffff:10.0.0.1", "::10.0.0.1",
                   "100::1", "2001::1", "::ffff:0:10.0.0.1", "::ffff:0:c0a8:101", "fe80::1%en0", "fe80::1%25en0", "::gggg"] {
            #expect(isPrivateIP(ip), Comment(rawValue: ip))
        }
        // NAT64 / 6to4 of a public IPv4 must stay public (IPv6-only networks);
        // 198.18/15 stays allowed deliberately (fake-IP VPNs use it for every name).
        for ip in ["64:ff9b::5db8:d822", "::ffff:0:8.8.8.8", "2002:5db8:d822::1", "8.8.8.8", "2606:4700::1111", "198.18.0.1"] {
            #expect(!isPrivateIP(ip), Comment(rawValue: ip))
        }
    }

    @Test func publicIPv6NotPrivate() {
        for ip in ["2001:db8::1", "2606:4700::1"] {
            #expect(isPrivateIP(ip) == false, "\(ip) should be public")
        }
    }

    // ────────────────────────────────────────────────
    // MARK: DNS-rebind fix — IP pinning
    // ────────────────────────────────────────────────

    @Test func ssrfDNSResolvedOnceAndFetchUsesIPNotHostname() async throws {
        // Verifies the TOCTOU fix: DNS is resolved exactly once per request,
        // and the fetch URL targets the pinned IP (not re-resolved hostname).
        // A TTL-0 attacker cannot swap to a private IP between check and fetch.
        let callCount = Box(0)
        let capturedURL = Box<URL?>(nil)
        let resolver: ProxyHandler.DNSResolver = { _ in
            callCount.value += 1
            return ["93.184.216.34"]
        }
        let h = ProxyHandler(
            fetch: { req in capturedURL.value = req.url; return .init(status: 200, headers: [:], body: "") },
            dnsResolver: resolver)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        _ = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/data"],
                           widgetLibrary: lib, secretStore: InMemorySecretStore())
        // DNS resolved exactly once — no second resolution at fetch time
        #expect(callCount.value == 1)
        // Fetch targets pinned IP, not the hostname
        #expect(capturedURL.value?.host == "93.184.216.34")
    }

    /// The examples of RFC 6052, section 2.4, one for each prefix length.
    @Test(arguments: ["2001:db8:c000:221::", "2001:db8:1c0:2:21::", "2001:db8:122:c000:2:2100::", "2001:db8:122:3c0:0:221::",
                      "2001:db8:122:344:c0:2:2100::", "2001:db8:122:344::192.0.2.33"])
    func everyNAT64LayoutIsRead(example: String) throws {
        var address = in6_addr()
        try #require(inet_pton(AF_INET6, example, &address) == 1)
        let bytes = withUnsafeBytes(of: &address) { Array($0) }
        #expect(NAT64Network.layouts.contains { layout in
            layout.map { bytes[$0] } == [192, 0, 2, 33]
                && NAT64Network(prefix: Array(bytes.prefix(layout[0] == 9 ? 8 : layout[0])), layout: layout).isPrivate(example)   // 192.0.2.0/24 is blocked
        })
    }

    /// 192.0.0.170 in each layout, as a network with that prefix length answers for ipv4only.arpa.
    @Test(arguments: ["2001:db8:c000:aa::", "2001:db8:1c0:0:aa::", "2001:db8:122:c000:0:aa00::", "2001:db8:122:3c0:0:aa::",
                      "2001:db8:122:344:c0:0:aa00::", "2001:db8:122:344::192.0.0.170"])
    func theNetworksPrefixIsFound(answer: String) {
        #expect(nat64Networks(in: ["192.0.0.170", answer]).contains { $0.isPrivate(answer) })
        #expect(nat64Networks(in: ["2001:db8:122:344::1"]).isEmpty)
    }

    /// The prefix is asked for once, and a network that does not answer does not stop requests.
    @Test func anUnansweredNAT64QuestionNeitherBlocksNorRepeats() async throws {
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let asked = Box(0)
        let h = ProxyHandler(fetch: { _ in .init(status: 200, headers: [:], body: "") }, dnsResolver: { name in
            guard name == "ipv4only.arpa" else { return ["2606:4700::1111"] }
            asked.value += 1
            Thread.sleep(forTimeInterval: 3)
            throw ProxyError.dnsResolutionFailed
        })
        let start = ContinuousClock.now
        for _ in 0..<2 {
            let response = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/data"],
                                                            widgetLibrary: lib, secretStore: InMemorySecretStore())
            #expect(response.statusCode.code == 200)
        }
        #expect(ContinuousClock.now - start < .seconds(2.5))   // the resolver above takes 3 s
        #expect(asked.value == 1)
    }

    /// A widget whose own DNS is slow must not be able to switch the check off for the next request.
    @Test func aQuestionCutShortIsNotCountedAsUnanswered() async throws {
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let asked = Box(0)
        let h = ProxyHandler(fetch: { _ in .init(status: 200, headers: [:], body: "") }, dnsResolver: { name in
            guard name == "ipv4only.arpa" else { return ["2a00:1:2:3::c0a8:101"] }
            asked.value += 1
            if asked.value == 1 { Thread.sleep(forTimeInterval: 1.5) }
            return ["2a00:1:2:3::c000:aa"]
        }, requestTimeout: 0.9)
        var last = 0
        for _ in 0..<2 {
            last = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/data"],
                                                    widgetLibrary: lib, secretStore: InMemorySecretStore()).statusCode.code
        }
        #expect(asked.value == 2 && last == 403)
        let cache = NAT64Cache(), found = nat64Networks(in: ["2a00:1:2:3::c000:aa"])
        cache.store(found)
        cache.storeUnanswered()
        #expect(cache.value == found && !found.isEmpty)
    }

    @Test func aPrivateAddressBehindTheNetworksOwnNAT64PrefixIsRefused() async throws {
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        for (target, prefixKnown, status) in [("2a00:1:2:3::c0a8:101", true, 403), ("2a00:1:2:3::808:808", true, 200),
                                              ("2a00:1:2:3::c0a8:101", false, 200)] {
            let h = ProxyHandler(fetch: { _ in .init(status: 200, headers: [:], body: "") }, dnsResolver: { name in
                guard name == "ipv4only.arpa" else { return [target] }
                return prefixKnown ? ["192.0.0.170", "2a00:1:2:3::c000:aa"] : ["192.0.0.170"]
            })
            let response = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/data"],
                                                            widgetLibrary: lib, secretStore: InMemorySecretStore())
            #expect(response.statusCode.code == status, "\(target) \(prefixKnown)")
        }
    }

    @Test func pinnedURLReplacesOnlyTheHost() throws {
        let original = try #require(URL(string: "https://example.com:8443/a/b?x=1&y=2#frag"))
        let v4 = try #require(proxyPinnedURL(replacingHostOf: original, with: "93.184.216.34"))
        #expect(v4.absoluteString == "https://93.184.216.34:8443/a/b?x=1&y=2#frag")
        let v6 = try #require(proxyPinnedURL(replacingHostOf: original, with: "2606:4700::6810:84e5"))
        #expect(v6.absoluteString == "https://[2606:4700::6810:84e5]:8443/a/b?x=1&y=2#frag")
        #expect(v6.host == "2606:4700::6810:84e5")   // URL.host hands back the bare literal
        #expect(v6.port == 8443)
        #expect(v6.path == "/a/b")
    }

    @Test func pinnedURLWithoutAPortKeepsNone() throws {
        let original = try #require(URL(string: "https://example.com/data"))
        let v6 = try #require(proxyPinnedURL(replacingHostOf: original, with: "2001:db8::1"))
        #expect(v6.absoluteString == "https://[2001:db8::1]/data")
        #expect(v6.port == nil)
    }

    @Test func theNetworkLayerReadsThePinnedIPv6HostAsAnIPv6Address() throws {
        // nwConnectionFetch connects to `url.host`, the bare literal; Network.framework has to take it as IPv6.
        let url = try #require(proxyPinnedURL(replacingHostOf: URL(string: "https://example.com/a")!,
                                              with: "2606:4700::6810:84e5"))
        let host = NWEndpoint.Host(try #require(url.host))
        guard case .ipv6(let address) = host else { Issue.record("not read as IPv6: \(host)"); return }
        #expect(address == IPv6Address("2606:4700::6810:84e5"))
    }

    // Issue #3: the pinned URL was built by assigning an unbracketed IPv6 literal to URLComponents.host,
    // which leaves `.url` nil, so every host with an AAAA record failed with "url must be an https:// string".
    @Test func aHostWithOnlyAnIPv6AddressIsFetchedAtThatAddress() async throws {
        let captured = Box<ProxyUpstreamRequest?>(nil)
        let h = ProxyHandler(
            fetch: { req in captured.value = req; return .init(status: 200, headers: [:], body: "ok") },
            dnsResolver: { _ in ["2606:4700::6810:84e5"] })
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/data?x=1"],
                           widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 200)
        #expect(captured.value?.url.host == "2606:4700::6810:84e5")
        #expect(captured.value?.url.path == "/data")
        #expect(captured.value?.url.query == "x=1")
        #expect(captured.value?.pinnedHostname == "example.com")
    }

    @Test func anIPv6PinnedRequestKeepsAnExplicitPort() async throws {
        let captured = Box<ProxyUpstreamRequest?>(nil)
        let h = ProxyHandler(
            fetch: { req in captured.value = req; return .init(status: 200, headers: [:], body: "ok") },
            dnsResolver: { _ in ["2606:4700::6810:84e5"] })
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com:8443/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com:8443/data"],
                           widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 200)
        #expect(captured.value?.url.host == "2606:4700::6810:84e5")
        #expect(captured.value?.url.port == 8443)
    }

    @Test func ssrfPinnedRequestHasHostHeader() async throws {
        // Verifies the Host header is injected so the upstream server routes correctly
        let capturedHeaders = Box<[String: String]>([:])
        let h = ProxyHandler(
            fetch: { req in capturedHeaders.value = req.headers; return .init(status: 200, headers: [:], body: "") },
            dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        _ = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/"],
                           widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(capturedHeaders.value["Host"] == "example.com")
    }

    @Test func ssrfPinnedRequestCarriesPinnedHostname() async throws {
        // Verifies pinnedHostname is set on the upstream request (used by urlSessionFetch TLS delegate)
        let capturedPinnedHostname = Box<String?>(nil)
        let h = ProxyHandler(
            fetch: { req in capturedPinnedHostname.value = req.pinnedHostname; return .init(status: 200, headers: [:], body: "") },
            dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://api.example.com/**"])
        _ = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://api.example.com/data"],
                           widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(capturedPinnedHostname.value == "api.example.com")
    }

    // ────────────────────────────────────────────────
    // MARK: isPrivateIP — extended: ::, numeric IPv4 literals
    // ────────────────────────────────────────────────

    @Test func isPrivateIPNumericLiterals() {
        #expect(isPrivateIP("::") == true)          // all-zeros IPv6
        #expect(isPrivateIP("2130706433") == true)   // decimal 127.0.0.1
        #expect(isPrivateIP("0x7f000001") == true)   // hex 127.0.0.1
        #expect(isPrivateIP("3232235521") == true)   // decimal 192.168.1.1
        #expect(isPrivateIP("167772161") == true)    // decimal 10.0.0.1
        // Public IP in decimal must not be blocked
        #expect(isPrivateIP("1568547362") == false)  // decimal 93.184.216.34
    }

    @Test func ssrfBlocksDecimalIPv4AsURLHost() {
        // https://2130706433/ is decimal 127.0.0.1
        #expect(isInternalProxyHost("2130706433"))
        #expect(!isInternalProxyHost("1568547362"))   // decimal 93.184.216.34, public
    }

    @Test func ssrfBlocksBareDoubleColonAsURLHost() {
        // https://[::] is the all-zeros IPv6 unspecified address
        #expect(isInternalProxyHost("::"))
    }

    // ────────────────────────────────────────────────
    // MARK: buildHTTPRequest unit tests
    // ────────────────────────────────────────────────

    @Test func buildHTTPRequestGETNoBody() throws {
        let req = ProxyUpstreamRequest(
            url: URL(string: "https://93.184.216.34/api/v3/coins?limit=10")!,
            method: "GET",
            headers: ["Host": "api.example.com", "X-Token": "tok"],
            body: nil,
            pinnedHostname: "api.example.com")
        let raw = String(data: try buildHTTPRequest(req), encoding: .utf8)!
        // Request line
        #expect(raw.hasPrefix("GET /api/v3/coins?limit=10 HTTP/1.1\r\n"))
        // Headers present
        #expect(raw.contains("Host: api.example.com\r\n"))
        #expect(raw.contains("X-Token: tok\r\n"))
        // Connection: close injected
        #expect(raw.contains("Connection: close\r\n"))
        // No Content-Length for a GET without body
        #expect(!raw.contains("Content-Length"))
        // Ends with blank line
        #expect(raw.hasSuffix("\r\n\r\n"))
    }

    @Test func buildHTTPRequestPOSTWithBody() throws {
        let body = Data(#"{"q":1}"#.utf8)
        let req = ProxyUpstreamRequest(
            url: URL(string: "https://93.184.216.34/post")!,
            method: "POST",
            headers: ["Host": "api.example.com", "Content-Type": "application/json"],
            body: body,
            pinnedHostname: "api.example.com")
        let raw = String(data: try buildHTTPRequest(req), encoding: .utf8)!
        #expect(raw.hasPrefix("POST /post HTTP/1.1\r\n"))
        #expect(raw.contains("Content-Length: \(body.count)\r\n"))
        #expect(raw.contains("Content-Type: application/json\r\n"))
        // Body follows double-CRLF
        let parts = raw.components(separatedBy: "\r\n\r\n")
        #expect(parts.count >= 2)
        #expect(parts[1] == #"{"q":1}"#)
    }

    @Test func buildHTTPRequestStripsWidgetContentLength() throws {
        // Widget-supplied Content-Length must be dropped; value is recalculated from body
        let body = Data("hello".utf8)
        let req = ProxyUpstreamRequest(
            url: URL(string: "https://93.184.216.34/post")!,
            method: "POST",
            headers: ["Host": "h.com", "Content-Length": "9999"],  // wrong, must be replaced
            body: body,
            pinnedHostname: "h.com")
        let raw = String(data: try buildHTTPRequest(req), encoding: .utf8)!
        // Only one Content-Length, and it matches the real body size
        let occurrences = raw.components(separatedBy: "Content-Length:").count - 1
        #expect(occurrences == 1)
        #expect(raw.contains("Content-Length: \(body.count)\r\n"))
    }

    @Test func buildHTTPRequestEmptyPathBecomesSlash() throws {
        let req = ProxyUpstreamRequest(
            url: URL(string: "https://93.184.216.34")!,
            method: "GET", headers: ["Host": "h.com"], body: nil, pinnedHostname: "h.com")
        let raw = String(data: try buildHTTPRequest(req), encoding: .utf8)!
        #expect(raw.hasPrefix("GET / HTTP/1.1\r\n"))
    }

    // ────────────────────────────────────────────────
    // MARK: CRLF injection via URL path
    // ────────────────────────────────────────────────

    @Test func buildHTTPRequestEncodedCRLFInPathStaysEncoded() throws {
        // I-1: %0D%0A in the URL path must NOT decode to raw CR/LF in the request line.
        // Foundation's url.path percent-decodes, so the old code injected raw CRLF here.
        // The fix uses percentEncodedPath, preserving the encoding.
        let url = URL(string: "https://93.184.216.34/x%0D%0AX-Injected:%20evil")!
        let req = ProxyUpstreamRequest(url: url, method: "GET", headers: ["Host": "h.com"], body: nil)
        let data = try buildHTTPRequest(req)
        let raw = String(data: data, encoding: .utf8)!
        let requestLine = raw.components(separatedBy: "\r\n").first ?? ""
        // Target must retain the percent-encoding — no raw CR or LF in the request line
        #expect(!requestLine.contains("\r"))
        #expect(!requestLine.contains("\n"))
        #expect(requestLine.contains("%0D") || requestLine.contains("%0A"),
                "encoded sequences must be preserved in the request target")
    }

    // ────────────────────────────────────────────────
    // MARK: CRLF in resolved secret header value
    // ────────────────────────────────────────────────

    @Test func secretValueWithCRLFInHeaderRejected() async throws {
        // A stored secret whose value contains CR/LF must be rejected even though
        // the raw placeholder text passes the header-CRLF guard before resolution.
        let h = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w",
                                  proxyPatterns: ["https://api.example.com/**"],
                                  secrets: ["EVIL_TOKEN"])
        let store = InMemorySecretStore()
        try store.set(widgetId: "com.test.w", key: "EVIL_TOKEN",
                      value: "legit\r\nX-Injected: evil")
        let r = await h.handleActiveInstallation(
            ["widgetId": "com.test.w",
             "url": "https://api.example.com/data",
             "headers": ["X-Api-Token": "{{secret:EVIL_TOKEN}}"]],
            widgetLibrary: lib, secretStore: store)
        // Must be rejected — not forwarded to upstream
        #expect(r.statusCode.code == 403)
    }

    // ────────────────────────────────────────────────
    // MARK: parseHTTPResponse unit tests
    // ────────────────────────────────────────────────

    @Test func parseHTTPResponse200WithHeadersAndBody() throws {
        let raw = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nX-Foo: bar\r\n\r\n{\"price\":42}"
        let resp = try parseHTTPResponse(Data(raw.utf8))
        #expect(resp.status == 200)
        #expect(resp.headers["Content-Type"] == "application/json")
        #expect(resp.headers["X-Foo"] == "bar")
        #expect(resp.body == #"{"price":42}"#)
    }

    @Test func parseHTTPResponse302NoBody() throws {
        let raw = "HTTP/1.1 302 Found\r\nLocation: https://other.com/\r\n\r\n"
        let resp = try parseHTTPResponse(Data(raw.utf8))
        #expect(resp.status == 302)
        #expect(resp.headers["Location"] == "https://other.com/")
        #expect(resp.body == "")
    }

    @Test func parseHTTPResponse500() throws {
        let raw = "HTTP/1.1 500 Internal Server Error\r\n\r\nerror"
        let resp = try parseHTTPResponse(Data(raw.utf8))
        #expect(resp.status == 500)
        #expect(resp.body == "error")
    }

    @Test func parseHTTPResponseMalformedThrows() {
        // No \r\n\r\n separator → should throw
        let raw = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n"
        #expect(throws: (any Error).self) { try parseHTTPResponse(Data(raw.utf8)) }
    }

    @Test func parseHTTPResponseBadStatusLineThrows() {
        let raw = "BOGUS\r\n\r\nbody"
        #expect(throws: (any Error).self) { try parseHTTPResponse(Data(raw.utf8)) }
    }

    // ────────────────────────────────────────────────
    // MARK: decodeChunked + parseHTTPResponse chunked
    // ────────────────────────────────────────────────

    @Test func decodeChunkedConcatenatesChunks() throws {
        // Two chunks of 7 bytes each: "chunk 1" + "chunk 2"
        let raw = "7\r\nchunk 1\r\n7\r\nchunk 2\r\n0\r\n\r\n"
        let decoded = try decodeChunked(Data(raw.utf8))
        #expect(String(bytes: decoded, encoding: .utf8) == "chunk 1chunk 2")
    }

    @Test func decodeChunkedHandlesChunkExtension() throws {
        // Chunk-extensions (after ';') must be stripped per RFC 7230 §4.1.1
        let raw = "5;ext=ignored\r\nhello\r\n0\r\n\r\n"
        let decoded = try decodeChunked(Data(raw.utf8))
        #expect(String(bytes: decoded, encoding: .utf8) == "hello")
    }

    @Test func parseHTTPResponseDecodesChunkedBody() throws {
        // Mimics a Cloudflare-proxied response: chunked body wrapping JSON
        // chunk size c (12 dec) = {"ok":true}\n  ← 12 bytes
        let raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: application/json\r\n\r\n" +
                  "c\r\n{\"ok\":true}\n\r\n0\r\n\r\n"
        let resp = try parseHTTPResponse(Data(raw.utf8))
        #expect(resp.status == 200)
        #expect(resp.body == "{\"ok\":true}\n")
    }

    @Test func parseHTTPResponseIdentityBodyUnchanged() throws {
        // No Transfer-Encoding header → body returned verbatim (regression guard)
        let raw = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"plain\":1}"
        let resp = try parseHTTPResponse(Data(raw.utf8))
        #expect(resp.body == "{\"plain\":1}")
    }

    @Test func parseHTTPResponseChunkedStripsStaleHeaders() throws {
        // After decoding chunked body, Transfer-Encoding and Content-Length must be removed
        let raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 999\r\nContent-Type: text/html\r\n\r\n" +
                  "5\r\nhello\r\n0\r\n\r\n"
        let resp = try parseHTTPResponse(Data(raw.utf8))
        #expect(resp.status == 200)
        #expect(resp.body == "hello")
        // Stale headers must be removed
        #expect(resp.headers["Transfer-Encoding"] == nil)
        #expect(resp.headers["Content-Length"] == nil)
        // Other headers preserved
        #expect(resp.headers["Content-Type"] == "text/html")
    }

    @Test func decodeChunkedMalformedHexThrows() {
        // "gg" is not valid hex → must throw
        let raw = "gg\r\nbody\r\n0\r\n\r\n"
        #expect(throws: (any Error).self) { try decodeChunked(Data(raw.utf8)) }
    }

    @Test func decodeChunkedTruncatedDataThrows() {
        // Declared size (ff = 255) larger than available data → must throw
        let raw = "ff\r\nshort\r\n0\r\n\r\n"
        #expect(throws: (any Error).self) { try decodeChunked(Data(raw.utf8)) }
    }

    @Test func decodeChunkedOverflowGuardThrows() {
        // Chunk size 0x7fffffffffffffff (Int.max/2 + ...) is valid hex but would overflow on i + chunkSize.
        // Guard must catch this and throw before trap.
        let raw = "7fffffffffffffff\r\nshort\r\n0\r\n\r\n"
        #expect(throws: (any Error).self) { try decodeChunked(Data(raw.utf8)) }
    }

    @Test func parseHTTPResponseChunkedMalformedThrows() {
        // Transfer-Encoding: chunked but body framing is garbage → must throw
        let raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nZZZZZ\r\n"
        #expect(throws: (any Error).self) { try parseHTTPResponse(Data(raw.utf8)) }
    }

    // Regression: the 1 MB response cap in nwFetch's readLoop always cuts a chunked
    // body mid-stream, never at a clean chunk boundary. Before allowTruncatedTail,
    // that incomplete tail hit the same throws as genuine malformed input above,
    // turning an intentional cap truncation into a total request failure that
    // varied run to run with the exact cutoff byte — reproduced as CISA KEV's
    // flaky "offline" error once its feed grew past 1 MB.
    @Test func decodeChunkedAllowTruncatedTailReturnsPartialOnIncompleteChunk() throws {
        // Second chunk declares 7 bytes but only 4 are present, and its declared size
        // line itself is mid-write ("thr" instead of "7") — mimics a cap cutoff mid-chunk.
        let raw = "7\r\nchunk 1\r\nthr"
        let decoded = try decodeChunked(Data(raw.utf8), allowTruncatedTail: true)
        #expect(String(bytes: decoded, encoding: .utf8) == "chunk 1")
    }

    @Test func decodeChunkedAllowTruncatedTailStillThrowsOnMalformedHex() {
        // allowTruncatedTail tolerates an incomplete tail, not corrupt framing from
        // the very first chunk — "gg" is never valid hex regardless of the flag.
        let raw = "gg\r\nbody\r\n0\r\n\r\n"
        #expect(throws: (any Error).self) { try decodeChunked(Data(raw.utf8), allowTruncatedTail: true) }
    }

    @Test func parseHTTPResponseAllowTruncatedTailReturnsPartialBody() throws {
        // Same cap-cutoff shape as above, through the full parseHTTPResponse path.
        let raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" +
                  "7\r\nchunk 1\r\nthr"
        let resp = try parseHTTPResponse(Data(raw.utf8), allowTruncatedTail: true)
        #expect(resp.status == 200)
        #expect(resp.body == "chunk 1")
        #expect(resp.truncated)
    }

    /// A server may send its whole body as one chunk; the cap must not turn that into nothing.
    @Test func aChunkCutByTheCapKeepsWhatArrived() throws {
        let raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nff\r\nstart of it"
        let resp = try parseHTTPResponse(Data(raw.utf8), allowTruncatedTail: true)
        #expect(resp.body == "start of it" && resp.truncated)
    }

    @Test(arguments: [
        "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7\r\npartial\r\n",   // no last chunk
        "HTTP/1.1 200 OK\r\nContent-Length: 7\r\ncontent-length: 8\r\n\r\npartial",
        "HTTP/1.1 200 OK\r\nContent-Length: +7\r\n\r\npartial",
        "HTTP/1.1 101 Switching Protocols\r\n\r\nHTTP/1.1 200 OK\r\n\r\nhi",
        "HTTP/1.1 103 Early Hints\r\n\r\n",   // and nothing after it
    ])
    func anIncompleteOrContradictoryResponseIsAnError(raw: String) {
        #expect(throws: (any Error).self) { try parseHTTPResponse(Data(raw.utf8)) }
    }

    /// Some servers drop the connection right after a complete response.
    @Test func aLostConnectionCountsOnlyIfTheFramingSaysTheBodyIsComplete() throws {
        for complete in ["Content-Length: 2\r\n\r\nhi", "Transfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\n"] {
            let resp = try parseHTTPResponse(Data("HTTP/1.1 200 OK\r\n\(complete)".utf8), connectionLost: true)
            #expect(resp.body == "hi" && !resp.truncated)
        }
        #expect(throws: (any Error).self) {
            try parseHTTPResponse(Data("HTTP/1.1 200 OK\r\n\r\nhi".utf8), connectionLost: true)
        }
    }

    @Test func responsesWithoutABodyAreNotTooShort() throws {
        let head = Data("HTTP/1.1 200 OK\r\nContent-Length: 5000\r\n\r\n".utf8)
        #expect(try parseHTTPResponse(head, method: "HEAD").status == 200)
        #expect(try parseHTTPResponse(Data("HTTP/1.1 304 Not Modified\r\nContent-Length: 5000\r\n\r\n".utf8)).status == 304)
    }

    /// The cap cuts at a byte, not a character. Every cut must keep the text before it.
    @Test func aCapInsideACharacterDoesNotEmptyTheBody() throws {
        let body = Data("ab€😀".utf8)   // 2 + 3 + 4 bytes
        for (cut, text) in [(2, "ab"), (3, "ab"), (4, "ab"), (5, "ab€"), (6, "ab€"), (7, "ab€"), (8, "ab€")] {
            let raw = Data("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n".utf8) + body.prefix(cut)
            let resp = try parseHTTPResponse(raw, allowTruncatedTail: true)
            #expect(resp.body == text && resp.truncated)
        }
        let whole = try parseHTTPResponse(Data("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n".utf8) + body, allowTruncatedTail: true)
        #expect(whole.body == "ab€😀" && !whole.truncated)   // over the cap, yet all there
    }

    @Test func interimResponsesAreSkipped() throws {
        let raw = "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: </a.css>\r\n\r\nHTTP/1.1 200 OK\r\nX-A: b\r\n\r\nhi"
        let resp = try parseHTTPResponse(Data(raw.utf8))
        #expect(resp.status == 200 && resp.body == "hi")
        #expect(resp.headers == ["X-A": "b"])
        // The upstream picks the number, so it is bounded.
        let flood = String(repeating: "HTTP/1.1 100 Continue\r\n\r\n", count: 9) + "HTTP/1.1 200 OK\r\n\r\nhi"
        #expect(throws: (any Error).self) { try parseHTTPResponse(Data(flood.utf8)) }
    }

    @Test func aBodyThatIsNotTextIsAnErrorNotAnEmptySuccess() async throws {
        let h = ProxyHandler(fetch: { _ in
            try parseHTTPResponse(Data("HTTP/1.1 200 OK\r\n\r\n".utf8) + Data([0xFF, 0xD8, 0xFF]))
        }, dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/a.jpg"],
                                                 widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(r.statusCode.code == 502)
        #expect(try await json(r)["error"] as? String == "upstream response is not UTF-8 text")
    }

    @Test func truncationIsReportedToTheWidget() async throws {
        let h = ProxyHandler(fetch: onceFetch(.init(status: 200, headers: [:], body: "start", truncated: true)), dnsResolver: publicDNS)
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://example.com/**"])
        let r = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": "https://example.com/"],
                                                 widgetLibrary: lib, secretStore: InMemorySecretStore())
        #expect(try await json(r)["truncated"] as? Bool == true)
    }

    @Test func hostHeaderNamesANonDefaultPort() async throws {
        let lib = try makeLibrary(widgetId: "com.test.w", proxyPatterns: ["https://api.example.com:8443/**",
            "https://api.example.com:443/**", "https://api.example.com/**"])
        for (url, host) in [("https://api.example.com:8443/x", "api.example.com:8443"),
                            ("https://api.example.com:443/x", "api.example.com"),
                            ("https://api.example.com/x", "api.example.com")] {
            let sent = Box<ProxyUpstreamRequest?>(nil)
            let h = ProxyHandler(fetch: { sent.value = $0; return .init(status: 200, headers: [:], body: "") }, dnsResolver: publicDNS)
            _ = await h.handleActiveInstallation(["widgetId": "com.test.w", "url": url], widgetLibrary: lib, secretStore: InMemorySecretStore())
            #expect(sent.value?.headers["Host"] == host, "\(url)")
            #expect(sent.value?.pinnedHostname == "api.example.com")   // TLS name: never a port
        }
    }

    // ────────────────────────────────────────────────
    // MARK: Production redirect-blocking (loopback, no real external network)
    // ────────────────────────────────────────────────

    // ────────────────────────────────────────────────
    // MARK: BUG 2 — default User-Agent
    // ────────────────────────────────────────────────

    @Test func buildHTTPRequestAddsDefaultUserAgentWhenAbsent() throws {
        let req = ProxyUpstreamRequest(
            url: URL(string: "https://93.184.216.34/api/v3/simple/price")!,
            method: "GET",
            headers: ["Host": "api.coingecko.com"],
            body: nil,
            pinnedHostname: "api.coingecko.com")
        let raw = String(data: try buildHTTPRequest(req), encoding: .utf8)!
        #expect(raw.contains("User-Agent: Vardek/"), "default User-Agent must be injected")
    }

    @Test func buildHTTPRequestPreservesCallerSuppliedUserAgent() throws {
        let req = ProxyUpstreamRequest(
            url: URL(string: "https://93.184.216.34/api")!,
            method: "GET",
            headers: ["Host": "api.example.com", "User-Agent": "MyWidget/2.0"],
            body: nil,
            pinnedHostname: "api.example.com")
        let raw = String(data: try buildHTTPRequest(req), encoding: .utf8)!
        #expect(raw.contains("User-Agent: MyWidget/2.0\r\n"), "caller-supplied User-Agent must win")
        // Only one User-Agent header
        #expect(raw.components(separatedBy: "User-Agent:").count == 2, "exactly one User-Agent header")
    }

    @Test func buildHTTPRequestUserAgentCaseInsensitive() throws {
        // "user-agent" (lowercase) from a widget must suppress the default injection;
        // the caller-supplied lowercase header must still appear once.
        let req = ProxyUpstreamRequest(
            url: URL(string: "https://93.184.216.34/api")!,
            method: "GET",
            headers: ["user-agent": "custom/1"],
            body: nil)
        let raw = String(data: try buildHTTPRequest(req), encoding: .utf8)!
        // Exactly one user-agent header in the wire bytes (case-insensitive count)
        let uaCount = raw.lowercased().components(separatedBy: "user-agent:").count - 1
        #expect(uaCount == 1, "exactly one user-agent header; found \(uaCount)")
        #expect(raw.contains("user-agent: custom/1\r\n"), "caller-supplied value must be forwarded verbatim")
    }

    // ────────────────────────────────────────────────
    // MARK: BUG 1 — ResumeOnce guard
    // ────────────────────────────────────────────────
    //
    // The NWConnection fetch crash is a timing race: timeout fires as a completion
    // arrives → the same CheckedContinuation gets resumed twice → Swift traps with
    // "SWIFT TASK CONTINUATION MISUSE". The race is non-deterministic and requires
    // real network latency, so it cannot be triggered reliably in a unit test
    // (fast localhost tests always pass; the daemon crashed under real-network load).
    //
    // What we CAN deterministically prove: ResumeOnce allows only the first resume
    // call to reach the continuation. The second and third calls are silent no-ops,
    // so the continuation is NEVER double-resumed regardless of race timing.

    @Test func resumeOnceFirstSuccessWins() async throws {
        let value = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
            let once = ResumeOnce(cont)
            once.resume(with: .success(42))
            once.resume(with: .success(99))            // must be silently dropped
            once.resume(with: .failure(CancellationError()))  // must be silently dropped
        }
        #expect(value == 42)
    }

    @Test func resumeOnceFirstFailureWins() async throws {
        do {
            _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
                let once = ResumeOnce(cont)
                once.resume(with: .failure(CancellationError()))
                once.resume(with: .success(42))        // must be silently dropped
            }
            Issue.record("expected throw")
        } catch is CancellationError { /* expected */ }
    }

    @Test func resumeOnceConcurrentCallsNeverDoubleFire() async throws {
        // Hammer ResumeOnce from many tasks simultaneously — only one must win.
        // Absence of a "SWIFT TASK CONTINUATION MISUSE" trap IS the pass condition.
        for _ in 0..<200 {
            let value = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
                let once = ResumeOnce(cont)
                // Simulate timeout + completion arriving concurrently
                for v in 0..<10 {
                    Task { once.resume(with: .success(v)) }
                }
            }
            // value is whichever task won the race — we just need it to be in range and not crash
            #expect((0..<10).contains(value))
        }
    }

    // ────────────────────────────────────────────────
    // MARK: Check pipeline order
    // ────────────────────────────────────────────────

    /// Asserts the pipeline's literal order directly, so an accidental reorder of
    /// the array fails here — not just via the two order-sensitive regressions
    /// (secretInUrlGlobCheckedBeforeResolution, ssrfDNSResolvedOnceAndFetchUsesIPNotHostname)
    /// that happen to catch a *dangerous* reorder but not just any reorder.
    @Test func checkPipelineOrderMatchesCanonicalSequence() {
        #expect(ProxyHandler.checkPipeline.map(\.name) == [
            "method",
            "widgetId-charset",
            "url-scheme",
            "installation-gate",
            "glob-allowlist",
            "resolve-secrets-in-url",
            "resolve-headers",
            "ssrf-dns-pin",
        ])
    }

}

// Existing pipeline tests use bundled fixtures; supply the same frame identity
// the trusted runtime now captures when creating each iframe.
private extension ProxyHandler {
    func handleActiveInstallation(_ body: [String: Any], widgetLibrary: WidgetLibrary,
                                 secretStore: SecretStoring) async -> HTTPResponse {
        var identified = body
        if let id = body["widgetId"] as? String {
            identified["installationID"] = widgetLibrary.entry(id: id)?.installationID
        }
        return await handle(identified, widgetLibrary: widgetLibrary, secretStore: secretStore)
    }
}

@Suite(.serialized)
struct ProxyInstallationTests {
    private func fixture() throws -> (URL, WidgetLibrary, WidgetApprovalStore, InMemorySecretStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("user/widget")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"id":"example.widget","name":"Test","permissions":{"proxy":["https://api.example.com/**"],"secrets":["TOKEN"]}}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        try Data("<html>original</html>".utf8).write(to: folder.appendingPathComponent("index.html"))
        let library = WidgetLibrary(bundledDir: root.appendingPathComponent("bundled"), userDir: root.appendingPathComponent("user"))
        return (root, library, try WidgetApprovalStore(), InMemorySecretStore())
    }

    private func request(_ entry: WidgetLibraryEntry) -> [String: Any] {
        ["widgetId": entry.manifest.id, "installationID": entry.installationID,
         "url": "https://api.example.com/data", "headers": ["X-Token": "{{secret:TOKEN}}"]]
    }

    @Test func userRequiresApprovalAndLegacySecretsAreNeverAdopted() async throws {
        let (root, library, approvals, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try #require(library.entry(id: "example.widget"))
        let captured = Box<String?>(nil)
        let handler = ProxyHandler(fetch: { request in
            captured.value = request.headers["X-Token"]
            return ProxyUpstreamResponse(status: 200, headers: [:], body: "ok")
        }, dnsResolver: publicDNS)
        try secrets.set(widgetId: entry.manifest.id, key: "TOKEN", value: "legacy-secret")
        let denied = await handler.handle(request(entry), widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
        #expect(denied.statusCode.code == 403)
        #expect(captured.value == nil)
        try approvals.approve(widgetID: entry.manifest.id, installationID: entry.installationID)
        // Approved, but the installation has no TOKEN (the legacy one is not adopted): the request
        // fails before any network call rather than sending an empty credential.
        let permitted = await handler.handle(request(entry), widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
        #expect(permitted.statusCode.code == 412)
        #expect(captured.value == nil)
        try secrets.set(widgetId: entry.secretNamespace, key: "TOKEN", value: "installation-secret")
        let scoped = await handler.handle(request(entry), widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
        #expect(scoped.statusCode.code == 200)
        #expect(captured.value == "installation-secret")
        try approvals.revoke(widgetID: entry.manifest.id)
        let revoked = await handler.handle(request(entry), widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
        #expect(revoked.statusCode.code == 403)
    }

    /// A declared secret that is not set is an error, never an empty credential sent upstream —
    /// in a header, in the URL, or in both.
    @Test func missingSecretFailsBeforeAnyNetworkCall() async throws {
        let (root, library, approvals, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try #require(library.entry(id: "example.widget"))
        try approvals.approve(widgetID: entry.manifest.id, installationID: entry.installationID)
        let called = Box<Bool>(false)
        let handler = ProxyHandler(fetch: { _ in
            called.value = true
            return ProxyUpstreamResponse(status: 200, headers: [:], body: "ok")
        }, dnsResolver: publicDNS)
        var inUrl = request(entry)
        inUrl["headers"] = [String: String]()
        inUrl["url"] = "https://api.example.com/data?k={{secret:TOKEN}}"
        for body in [request(entry), inUrl] {
            let result = await handler.handle(body, widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
            #expect(result.statusCode.code == 412)
            #expect((String(data: try await result.bodyData, encoding: .utf8) ?? "").contains("secret not set"))
        }
        #expect(!called.value)
        try secrets.set(widgetId: entry.secretNamespace, key: "TOKEN", value: "")   // set, even if empty, is not "missing"
        let empty = await handler.handle(request(entry), widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
        #expect(empty.statusCode.code == 200)
    }

    @Test func replacementRejectsOldFramesAndNewContentNeedsApproval() async throws {
        let (root, library, approvals, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try #require(library.entry(id: "example.widget"))
        try approvals.approve(widgetID: original.manifest.id, installationID: original.installationID)
        try Data("<html>changed</html>".utf8).write(to: original.folder.appendingPathComponent("index.html"))
        library.rescan()
        let changed = try #require(library.entry(id: "example.widget"))
        let handler = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let stale = await handler.handle(request(original), widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
        #expect(stale.statusCode.code == 409)
        let unapproved = await handler.handle(request(changed), widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
        #expect(unapproved.statusCode.code == 403)
        // Permission-only edits also produce a new grant identity.
        try approvals.approve(widgetID: changed.manifest.id, installationID: changed.installationID)
        let manifestURL = original.folder.appendingPathComponent("manifest.json")
        let manifest = try String(contentsOf: manifestURL, encoding: .utf8)
        try manifest.replacingOccurrences(of: "api.example.com", with: "other.example.com").write(to: manifestURL, atomically: true, encoding: .utf8)
        library.rescan()
        let destinationChanged = try #require(library.entry(id: "example.widget"))
        let denied = await handler.handle(request(destinationChanged), widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
        #expect(denied.statusCode.code == 403)
    }

    @Test func replacementDuringFetchDiscardsResponse() async throws {
        let (root, library, approvals, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try #require(library.entry(id: "example.widget"))
        try approvals.approve(widgetID: entry.manifest.id, installationID: entry.installationID)
        try secrets.set(widgetId: entry.secretNamespace, key: "TOKEN", value: "t")   // the request names {{secret:TOKEN}}
        let path = entry.folder.appendingPathComponent("index.html")
        let handler = ProxyHandler(fetch: { _ in
            try Data("changed during request".utf8).write(to: path)
            library.rescan()
            return ProxyUpstreamResponse(status: 200, headers: [:], body: "sensitive upstream data")
        }, dnsResolver: publicDNS)
        let result = await handler.handle(request(entry), widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
        #expect(result.statusCode.code == 409)
        #expect(!(String(data: try await result.bodyData, encoding: .utf8) ?? "").contains("sensitive upstream data"))
    }

    @Test func revocationDuringDNSPreventsFetch() async throws {
        let (root, library, approvals, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try #require(library.entry(id: "example.widget"))
        try approvals.approve(widgetID: entry.manifest.id, installationID: entry.installationID)
        try secrets.set(widgetId: entry.secretNamespace, key: "TOKEN", value: "t")   // the request names {{secret:TOKEN}}
        let fetched = Box(false)
        let handler = ProxyHandler(fetch: { _ in
            fetched.value = true
            return ProxyUpstreamResponse(status: 200, headers: [:], body: "unexpected")
        }, dnsResolver: { _ in
            try approvals.revoke(widgetID: "example.widget")
            return ["93.184.216.34"]
        })
        let result = await handler.handle(request(entry), widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
        #expect(result.statusCode.code == 403)
        #expect(!fetched.value)
    }

    @Test func revokeAndReapproveDuringFetchDiscardsResponse() async throws {
        let (root, library, approvals, secrets) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try #require(library.entry(id: "example.widget"))
        let installationID = entry.installationID
        try approvals.approve(widgetID: "example.widget", installationID: installationID)
        try secrets.set(widgetId: entry.secretNamespace, key: "TOKEN", value: "t")   // the request names {{secret:TOKEN}}
        let handler = ProxyHandler(fetch: { _ in
            try approvals.revoke(widgetID: "example.widget")
            try approvals.approve(widgetID: "example.widget", installationID: installationID)
            return ProxyUpstreamResponse(status: 200, headers: [:], body: "sensitive")
        }, dnsResolver: publicDNS)
        let result = await handler.handle(request(entry), widgetLibrary: library, secretStore: secrets, approvalStore: approvals)
        #expect(result.statusCode.code == 403)
    }

    @Test func missingInstallationIDIsRejectedEvenForBundledWidgets() async throws {
        let library = try makeLibrary(widgetId: "example.widget", proxyPatterns: ["https://api.example.com/**"])
        let handler = ProxyHandler(fetch: okFetch, dnsResolver: publicDNS)
        let result = await handler.handle(["widgetId": "example.widget", "url": "https://api.example.com/data"], widgetLibrary: library, secretStore: InMemorySecretStore())
        #expect(result.statusCode.code == 409)
    }
}

/// A deliberately uncancellable resolver, with bounded waits to avoid hanging the suite.
private final class HeldProxyDNS: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var count = 0
    var started: Int { lock.lock(); defer { lock.unlock() }; return count }
    func resolve(_ host: String) -> [String] {
        lock.lock(); count += 1; lock.unlock()
        _ = gate.wait(timeout: .now() + 5)
        return ["93.184.216.34"]
    }
    func release(_ count: Int) { for _ in 0..<count { gate.signal() } }
}

@Suite(.serialized)
struct ProxyBoundsTests {
    private func waitFor(_ predicate: () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("Timed out waiting for injected resolver")
    }

    @Test func installationLimitIncludesCancelledDNSUntilWorkersExit() async throws {
        let dns = HeldProxyDNS()
        defer { dns.release(20) }
        let handler = ProxyHandler(fetch: okFetch, dnsResolver: { dns.resolve($0) })
        let library = try makeLibrary(widgetId: "test.bounds", proxyPatterns: ["https://example.com/**"])
        let tasks = (0..<4).map { _ in Task {
            await handler.handleActiveInstallation(["widgetId": "test.bounds", "url": "https://example.com/"],
                widgetLibrary: library, secretStore: InMemorySecretStore())
        } }
        try await waitFor { dns.started == 4 }
        let rejected = await handler.handleActiveInstallation(["widgetId": "test.bounds", "url": "https://example.com/"],
            widgetLibrary: library, secretStore: InMemorySecretStore())
        #expect(rejected.statusCode.code == 429)
        for task in tasks { task.cancel() }
        for task in tasks { #expect(await task.value.statusCode.code != 200) }
        let stillFull = await handler.handleActiveInstallation(["widgetId": "test.bounds", "url": "https://example.com/"],
            widgetLibrary: library, secretStore: InMemorySecretStore())
        #expect(stillFull.statusCode.code == 429)
        #expect(dns.started == 4)
        dns.release(5)
        // Poll admission after the blocking workers have actually returned.
        var recovered = false
        for _ in 0..<100 {
            let response = await handler.handleActiveInstallation(["widgetId": "test.bounds", "url": "https://example.com/"],
                widgetLibrary: library, secretStore: InMemorySecretStore())
            if response.statusCode.code == 200 { recovered = true; break }
            #expect(response.statusCode.code == 429)
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(recovered)
    }

    @Test func slowDNSTimesOutWithoutStartingFetch() async throws {
        let dns = HeldProxyDNS()
        defer { dns.release(4) }
        let fetched = Box(false)
        let handler = ProxyHandler(fetch: { _ in fetched.value = true; return .init(status: 200, headers: [:], body: "") },
            dnsResolver: { dns.resolve($0) }, requestTimeout: 0.05)
        let library = try makeLibrary(widgetId: "test.deadline", proxyPatterns: ["https://example.com/**"])
        let start = ContinuousClock.now
        for _ in 0..<4 {
            let response = await handler.handleActiveInstallation(["widgetId": "test.deadline", "url": "https://example.com/"],
                widgetLibrary: library, secretStore: InMemorySecretStore())
            #expect(response.statusCode.code != 200)
        }
        #expect(start.duration(to: .now) < .seconds(2))
        #expect(!fetched.value)
        #expect(dns.started == 4)
        let saturated = await handler.handleActiveInstallation(["widgetId": "test.deadline", "url": "https://example.com/"],
            widgetLibrary: library, secretStore: InMemorySecretStore())
        #expect(saturated.statusCode.code == 429)
        #expect(dns.started == 4)
    }

    @Test func dnsAndFetchShareOneDeadline() async throws {
        let handler = ProxyHandler(fetch: { _ in
            try await Task.sleep(for: .milliseconds(400))
            return .init(status: 200, headers: [:], body: "")
        }, dnsResolver: { _ in
            Thread.sleep(forTimeInterval: 0.1)
            return ["93.184.216.34"]
        }, requestTimeout: 0.4)
        let library = try makeLibrary(widgetId: "test.total", proxyPatterns: ["https://example.com/**"])
        let response = await handler.handleActiveInstallation(["widgetId": "test.total", "url": "https://example.com/"],
            widgetLibrary: library, secretStore: InMemorySecretStore())
        #expect(response.statusCode.code == 502)
    }

    @Test func globalLimitAndReleaseAcrossInstallations() {
        let capacity = ProxyCapacity()
        var leases: [ProxyCapacity.Lease] = []
        for installation in 0..<4 {
            for _ in 0..<4 {
                let lease = capacity.acquire(widgetID: "widget", installationID: "\(installation)")
                #expect(lease != nil)
                if let lease { leases.append(lease) }
            }
        }
        #expect(capacity.acquire(widgetID: "another", installationID: "new") == nil)
        leases.removeLast()
        #expect(capacity.acquire(widgetID: "another", installationID: "new") != nil)
        leases.removeAll()
        #expect(capacity.acquire(widgetID: "widget", installationID: "0") != nil)
    }
}
