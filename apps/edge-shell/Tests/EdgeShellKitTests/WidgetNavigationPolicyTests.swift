import Foundation
import Testing
import VardekIPC
@testable import EdgeShellKit

@Suite struct WidgetNavigationPolicyTests {
    let main = URL(string: "vardek-app://local/")!
    let widget = URL(string: "vardek-widget://local/widgets/example.clock/" + String(repeating: "a", count: 64) + "/index.html")!

    /// WebKit finds the camera and microphone answer by selector. A near miss compiles and silently
    /// brings back WebKit's default, which asks the user.
    @MainActor @Test func hostAnswersCaptureRequestsItself() {
        let host = SecureWebHost(trustedURL: main)
        #expect(host.responds(to: NSSelectorFromString(
            "webView:requestMediaCapturePermissionForOrigin:initiatedByFrame:type:decisionHandler:")))
    }

    @Test func onlyTrustedParentCanCreateWidgetDocuments() {
        let policy = WidgetNavigationPolicy(trustedURL: main)
        #expect(policy.allowsNavigation(destination: main, source: nil, sourceIsMain: true, targetIsMain: true))
        #expect(policy.allowsNavigation(destination: widget, source: main, sourceIsMain: true, targetIsMain: false))
        #expect(!policy.allowsNavigation(destination: widget, source: widget, sourceIsMain: false, targetIsMain: false))
        #expect(!policy.allowsNavigation(destination: widget, source: main, sourceIsMain: false, targetIsMain: false))
        #expect(!policy.allowsNavigation(destination: widget, source: main, sourceIsMain: true, targetIsMain: nil))
        #expect(!policy.allowsNavigation(destination: main, source: widget, sourceIsMain: false, targetIsMain: true))
        #expect(!WidgetNavigationPolicy(trustedURL: main, allowWidgets: false).allowsResponse(url: widget, isMain: false))
    }

    /// WebKit reports no source frame for a load the app started itself (`webView.load`). That is not a
    /// page asking to navigate, so it may load the trusted page and nothing else.
    @Test func aLoadWithNoSourceFrameMayOnlyOpenTheTrustedPage() {
        let policy = WidgetNavigationPolicy(trustedURL: main)
        #expect(policy.allowsNavigation(destination: main, sourceFrame: nil, targetIsMain: true))
        #expect(!policy.allowsNavigation(destination: URL(string: "vardek-app://local/other"), sourceFrame: nil, targetIsMain: true))
        #expect(!policy.allowsNavigation(destination: URL(string: "https://example.com/"), sourceFrame: nil, targetIsMain: true))
        #expect(!policy.allowsNavigation(destination: nil, sourceFrame: nil, targetIsMain: true))
        #expect(!policy.allowsNavigation(destination: widget, sourceFrame: nil, targetIsMain: false))   // no widget document without a trusted parent
        #expect(!policy.allowsNavigation(destination: main, sourceFrame: nil, targetIsMain: nil))
    }

    @Test func helpMayOnlyReadItsOwnPages() {
        let help = WidgetNavigationPolicy(trustedURL: URL(string: "vardek-app://local/docs")!, allowWidgets: false)
        #expect(help.allowsTransport(operation: "http", method: "GET", path: "/api/docs"))
        #expect(help.allowsTransport(operation: "http", method: "GET", path: "/docs-src/Widgets/A%20page.md"))
        for path in ["/api/config", "/api/secrets/x", "/api/docs/../config", "/docs-srcx", nil] {
            #expect(!help.allowsTransport(operation: "http", method: "GET", path: path))
        }
        #expect(!help.allowsTransport(operation: "http", method: "PUT", path: "/api/docs"))
        #expect(!help.allowsTransport(operation: "http", method: nil, path: "/api/docs"))
        for operation in ["open", "send", "poll", "close"] {
            #expect(!help.allowsTransport(operation: operation, method: "GET", path: "/api/docs"))
        }
        for (page, allowed) in [("", true), ("admin", true), ("other", false)] {
            let policy = WidgetNavigationPolicy(trustedURL: main.appendingPathComponent(page))
            #expect(policy.allowsTransport(operation: "open", method: nil, path: nil) == allowed)
        }
    }

    @Test func aRealSourceFrameIsJudgedExactlyAsBefore() {
        let policy = WidgetNavigationPolicy(trustedURL: main)
        #expect(policy.allowsNavigation(destination: main, sourceFrame: (url: nil, isMain: true), targetIsMain: true))
        #expect(!policy.allowsNavigation(destination: main, sourceFrame: (url: widget, isMain: false), targetIsMain: true))
        #expect(policy.allowsNavigation(destination: widget, sourceFrame: (url: main, isMain: true), targetIsMain: false))
        #expect(!policy.allowsNavigation(destination: widget, sourceFrame: (url: widget, isMain: false), targetIsMain: false))
    }

    /// Ids typed by widget JavaScript reach the shell undecoded; a regex `$` would accept a trailing newline.
    @Test func hostRequestIdentifiersRefuseTrailingNewlineAndLookalikes() {
        let digest = String(repeating: "a", count: 64)
        #expect(WidgetNavigationPolicy.validWidgetID("example.clock"))
        #expect(WidgetNavigationPolicy.validInstallationID(digest))
        for bad in ["example.clock\n", "..", ".hidden", "a b", "caf\u{e9}", String(repeating: "a", count: 129)] {
            #expect(!WidgetNavigationPolicy.validWidgetID(bad), Comment(rawValue: bad.debugDescription))
        }
        for bad in [digest + "\n", String(digest.dropLast()), digest.uppercased()] {
            #expect(!WidgetNavigationPolicy.validInstallationID(bad), Comment(rawValue: bad.debugDescription))
        }
    }

    @Test func mainPageAllowsOnlyExactURLAndFragment() {
        let policy = WidgetNavigationPolicy(trustedURL: main)
        #expect(policy.isTrusted(URL(string: main.absoluteString + "#page")))
        for value in ["vardek-app://local/admin", "vardek-app://local/?x=1", "vardek-app://other/", "vardek-app://local:1/", "vardek-app://evil@local/",
                      "http://127.0.0.1:8137/", "http://localhost:8137/", "file:///tmp/index.html", "data:text/html,hello",
                      "blob:vardek-app://local/a", "javascript:alert(1)"] {
            #expect(!policy.isTrusted(URL(string: value)), Comment(rawValue: value))
            #expect(!policy.allowsResponse(url: URL(string: value), isMain: true))
        }
        #expect(!WidgetNavigationPolicy(trustedURL: URL(string: "https://example.com/")!).isTrusted(URL(string: "https://example.com/")))
        // The pre-1.0.18 loopback page is no longer a trust root.
        let loopback = URL(string: "http://127.0.0.1:8137/")!
        #expect(!WidgetNavigationPolicy(trustedURL: loopback).isTrusted(loopback))
    }

    @Test func widgetURLsRequireUnambiguousVersionedPaths() {
        #expect(WidgetNavigationPolicy.isWidgetURL(widget))
        #expect(WidgetNavigationPolicy.isWidgetURL(URL(string: widget.absoluteString.replacingOccurrences(of: "index.html", with: "my%20clock/caf%C3%A9.html"))))
        for value in [widget.absoluteString + "?x=1", widget.absoluteString.replacingOccurrences(of: "local/", with: "local:8137/"), widget.absoluteString.replacingOccurrences(of: "index.html", with: "../index.html"), widget.absoluteString.replacingOccurrences(of: "index.html", with: "%2e%2e/index.html"), widget.absoluteString.replacingOccurrences(of: "index.html", with: "sub//index.html"), widget.absoluteString.replacingOccurrences(of: "vardek-widget", with: "http"), "vardek-widget://local/widgets/example.clock/index.html"] {
            #expect(!WidgetNavigationPolicy.isWidgetURL(URL(string: value)), Comment(rawValue: value))
        }
    }

    @Test func externalURLsRejectUnsafeAndMisleadingInputs() {
        #expect(WidgetNavigationPolicy.externalURL("https://example.com/docs?q=hello#help") != nil)
        #expect(WidgetNavigationPolicy.externalURL("http://example.com:8080/") != nil)
        for value in ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,hello", "https://user:password@example.com/", "https://example.com/\n", "https://example.com/%0aevil", "https://example.com:0/", "https://example.com:65536/", "https://example.com\\@evil.test/", "https:///", "https://example.com/a b"] {
            #expect(WidgetNavigationPolicy.externalURL(value) == nil, Comment(rawValue: value))
        }
    }
}

@Suite @MainActor struct ExternalLinkCoordinatorTests {
    @Test func cancelAndUnsafeRequestsOpenNothing() async {
        var confirmations = 0
        var opened: [URL] = []
        let coordinator = ExternalLinkCoordinator(confirm: { _, _ in confirmations += 1; return false }, open: { opened.append($0) })
        #expect(!(await coordinator.request(widgetID: "example.clock", destination: "https://example.com/")))
        #expect(!(await coordinator.request(widgetID: "example.clock", destination: "file:///tmp/test")))
        #expect(confirmations == 1)
        #expect(opened.isEmpty)
    }

    @Test func eachOpeningRequiresFreshConfirmationAndFloodIsRejected() async throws {
        var continuation: CheckedContinuation<Bool, Never>?
        var confirmations = 0
        var opened: [URL] = []
        let coordinator = ExternalLinkCoordinator(confirm: { _, _ in
            confirmations += 1
            return await withCheckedContinuation { continuation = $0 }
        }, open: { opened.append($0) })
        let first = Task { await coordinator.request(widgetID: "example.clock", destination: "https://example.com/") }
        for _ in 0..<50 {
            if continuation != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try #require(continuation != nil)
        for _ in 0..<100 {
            #expect(!(await coordinator.request(widgetID: "example.clock", destination: "https://other.example/")))
        }
        #expect(confirmations == 1)
        continuation?.resume(returning: true)
        #expect(await first.value)
        #expect(opened == [URL(string: "https://example.com/")!])
        continuation = nil
        let second = Task { await coordinator.request(widgetID: "example.clock", destination: "https://example.com/") }
        for _ in 0..<50 {
            if continuation != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try #require(continuation != nil)
        #expect(confirmations == 2)
        continuation?.resume(returning: false)
        #expect(!(await second.value))
        #expect(opened.count == 1)
    }
}

@Suite @MainActor struct WidgetSchemeHandlerTests {
    @Test func transportAcceptsOnlySnapshotResourcesAndKnownSDKs() throws {
        let requests = Pipe(), replies = Pipe()
        let handler = WidgetSchemeHandler(session: NativeDaemonClient(input: replies.fileHandleForReading, output: requests.fileHandleForWriting))
        let path = "/widgets/example.clock/" + String(repeating: "a", count: 64) + "/my%20clock.js"
        let source = try #require(URL(string: "vardek-widget://local" + path + "?cache=1#part"))
        #expect(handler.upstreamURL(for: source)?.absoluteString == "http://127.0.0.1:8137" + path)
        #expect(handler.upstreamURL(for: URL(string: "vardek-widget://local/sdk/widget-sdk.js")!) != nil)
        for value in ["vardek-widget://local/api/config", "vardek-widget://local/widgets/example.clock/index.html",
                      "vardek-widget://local/sdk/%252e%252e/api/config", "vardek-widget://evil/sdk/widget-sdk.js",
                      "vardek-widget://user@local/sdk/widget-sdk.js", "vardek-widget://local:8137/sdk/widget-sdk.js",
                      "https://local/sdk/widget-sdk.js", "vardek-widget://local/sdk/../api/config"] {
            #expect(handler.upstreamURL(for: URL(string: value)!) == nil, Comment(rawValue: value))
        }
    }

    private static let sound = URL(string: "vardek-widget://local/widgets/example.clock/" + String(repeating: "a", count: 64) + "/tone.mp3")!
    private static let sdk = URL(string: "vardek-widget://local/sdk/widget-sdk.js")!
    private static let policy = "sandbox allow-scripts; media-src http://127.0.0.1:8137/widgets/x/tone.mp3"

    private func upstream(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "http://127.0.0.1:8137/x")!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    /// The widget controls every header of its own request. One thing crosses the session: a
    /// range rebuilt from parsed numbers. Never the widget's text, never another header.
    @Test func onlyARebuiltRangeIsForwarded() {
        var request = URLRequest(url: Self.sound)
        request.setValue("bytes=007-0010", forHTTPHeaderField: "Range")
        request.setValue("credential", forHTTPHeaderField: "Cookie")
        request.setValue("1", forHTTPHeaderField: "X-Vardek-Admin")
        #expect(WidgetSchemeHandler.forwardedRange(for: request)?.header == "bytes=7-10")
        for hostile in ["bytes=0-", "bytes=-5", "bytes=0-1,5-6", "bytes=5-2", "bytes=0-1\r\nX-Vardek-Admin: 1", ""] {
            request.setValue(hostile, forHTTPHeaderField: "Range")
            #expect(WidgetSchemeHandler.forwardedRange(for: request) == nil, Comment(rawValue: hostile.debugDescription))
        }
        #expect(WidgetSchemeHandler.forwardedRange(for: URLRequest(url: Self.sound)) == nil)
        var sdk = URLRequest(url: Self.sdk)
        sdk.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        #expect(WidgetSchemeHandler.forwardedRange(for: sdk) == nil)
    }

    @Test func aWholeFileReplyNeverCarriesRangeHeaders() throws {
        let reply = upstream(200, ["X-Vardek-Content-Type": "text/css", "Content-Security-Policy": Self.policy,
                                   "Content-Range": "bytes 0-1/10", "Content-Length": "2", "Accept-Ranges": "bytes"])
        let native = try #require(WidgetSchemeHandler.nativeResponse(for: Self.sound, upstream: reply, bodyCount: 2,
                                                                     sent: ByteRange(header: "bytes=0-1"), daemonOrigin: "http://127.0.0.1:8137"))
        #expect(native.statusCode == 200)
        #expect(native.allHeaderFields as? [String: String] == [
            "Content-Type": "text/css", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff",
            "Content-Security-Policy": "sandbox allow-scripts; media-src vardek-widget://local/widgets/x/tone.mp3"])
    }

    @Test func aPartialReplyIsAcceptedOnlyForTheRangeThatWasSent() throws {
        let sent = ByteRange(header: "bytes=4-9")
        let good = ["X-Vardek-Content-Type": "application/octet-stream", "Content-Security-Policy": Self.policy, "Content-Range": "bytes 04-9/0020"]
        let native = try #require(WidgetSchemeHandler.nativeResponse(for: Self.sound, upstream: upstream(206, good), bodyCount: 6,
                                                                     sent: sent, daemonOrigin: "http://127.0.0.1:8137"))
        #expect(native.statusCode == 206)
        #expect(native.allHeaderFields as? [String: String] == [
            "Content-Type": "application/octet-stream", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff",
            "Content-Security-Policy": "sandbox allow-scripts; media-src vardek-widget://local/widgets/x/tone.mp3",
            "Content-Range": "bytes 4-9/20", "Content-Length": "6", "Accept-Ranges": "bytes"])

        func refused(_ status: Int, _ headers: [String: String], count: Int = 6, sent: ByteRange? = sent, source: URL = Self.sound) -> Bool {
            WidgetSchemeHandler.nativeResponse(for: source, upstream: upstream(status, headers), bodyCount: count,
                                               sent: sent, daemonOrigin: "http://127.0.0.1:8137") == nil
        }
        #expect(refused(206, good, sent: nil))                                   // nothing was asked for
        #expect(refused(206, good, count: 5))                                    // short body
        #expect(refused(206, good, count: 7))
        #expect(refused(206, good.merging(["Content-Range": "bytes 0-5/20"]) { $1 }))   // another range
        #expect(refused(206, good.merging(["Content-Range": "bytes 4-9/-9223372036854775808"]) { $1 }))
        #expect(refused(206, good.filter { $0.key != "Content-Range" }))
        #expect(refused(206, good.filter { $0.key != "Content-Security-Policy" }))
        #expect(refused(206, good, source: Self.sdk))                            // SDK files are never sliced
        for status in [201, 204, 301, 302, 304, 403, 404, 409, 416, 500, 502] {
            #expect(refused(status, good), Comment(rawValue: "\(status)"))
        }
        #expect(refused(200, good.filter { $0.key != "Content-Security-Policy" }))
    }

    @Test func sdkRepliesKeepTheirCrossOriginHeader() throws {
        let native = try #require(WidgetSchemeHandler.nativeResponse(for: Self.sdk, upstream: upstream(200, ["Content-Type": "application/javascript"]),
                                                                     bodyCount: 3, sent: nil, daemonOrigin: "http://127.0.0.1:8137"))
        #expect(native.allHeaderFields as? [String: String] == [
            "Content-Type": "application/javascript", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff",
            "Access-Control-Allow-Origin": "*"])
    }
}
