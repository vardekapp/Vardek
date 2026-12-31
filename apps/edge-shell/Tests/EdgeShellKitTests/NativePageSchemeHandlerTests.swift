import Foundation
import Testing
@testable import EdgeShellKit

@Suite struct NativePageSchemeHandlerTests {
    @Test func servesOnlyTrustedUIPaths() {
        for s in ["vardek-app://local/", "vardek-app://local/admin", "vardek-app://local/docs",
                  "vardek-app://local/dashboard/src/runtime.js", "vardek-app://local/admin/session-reducer.js",
                  "vardek-app://local/docs-site/app.js", "vardek-app://local/docs-src/Help.md",
                  "vardek-app://local/background/a.png"] {
            #expect(NativePageSchemeHandler.isServable(URL(string: s)!), Comment(rawValue: s))
        }
        for s in ["vardek-app://local/widgets/example.clock/" + String(repeating: "a", count: 64) + "/index.js",
                  "vardek-app://local/api/config", "vardek-app://local/ws", "vardek-app://local/sdk/widget-sdk.js",
                  "vardek-app://local/vardek.js", "vardek-app://local/API/config", "vardek-app://other/",
                  "vardek-app://local:1/", "vardek-app://u@local/", "https://local/"] {
            #expect(!NativePageSchemeHandler.isServable(URL(string: s)!), Comment(rawValue: s))
        }
    }

    @Test func sessionPathStaysPercentEncodedForASingleDecode() {
        #expect(NativePageSchemeHandler.sessionPath(for: URL(string: "vardek-app://local/background/my%20photo.png")!)
                == "/background/my%20photo.png")
        #expect(NativePageSchemeHandler.sessionPath(for: URL(string: "vardek-app://local")!) == "/")
        #expect(NativePageSchemeHandler.sessionPath(for: URL(string: "vardek-widget://local/widgets/a/b/x%20y.png")!)
                == "/widgets/a/b/x%20y.png")
    }
}

@Suite struct NativePageResponseHeaderTests {
    @Test func htmlRequiresStrictScriptPolicy() throws {
        let strict = "default-src 'none'; script-src 'self'; frame-ancestors 'none'"
        let ok = try NativePageSchemeHandler.responseHeaders(["content-type": "text/html", "Content-Security-Policy": strict])
        #expect(ok["X-Content-Type-Options"] == "nosniff" && ok["Cache-Control"] == "no-store")
        for policy in [nil, "frame-ancestors 'none'", "script-src 'self' 'unsafe-inline'; frame-ancestors 'none'",
                       "script-src 'self'; script-src *; frame-ancestors 'none'", "script-src 'self'"] {
            var headers = ["Content-Type": "text/html; charset=utf-8"]
            headers["Content-Security-Policy"] = policy
            #expect(throws: URLError.self) { try NativePageSchemeHandler.responseHeaders(headers) }
        }
        // Scripts, styles, and images don't carry a document policy.
        #expect(try NativePageSchemeHandler.responseHeaders(["Content-Type": "application/javascript"])["Cache-Control"] == "no-store")
    }
}
