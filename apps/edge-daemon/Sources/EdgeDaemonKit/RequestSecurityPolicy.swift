import Foundation
import FlyingFox

/// Browser request boundaries, pinned to the actual loopback listener.
/// This is not local-client authentication: absent Origin remains supported.
struct RequestSecurityPolicy: Sendable {
    private let authorities: Set<String>
    private let origins: Set<String>

    init(port: UInt16) {
        var authorities: Set<String> = ["127.0.0.1:\(port)", "localhost:\(port)"]
        if port == 80 { authorities.formUnion(["127.0.0.1", "localhost"]) }
        self.authorities = authorities
        self.origins = Set(authorities.map { "http://\($0)" })
    }

    func allowsAuthority(host: String?) -> Bool {
        guard let host else { return false }
        return authorities.contains(host.lowercased())
    }

    func allowsBrowserOrigin(origin: String?) -> Bool {
        guard let origin else { return true }
        return origins.contains(origin)
    }

    func allowsOrigins(in headers: HTTPHeaders) -> Bool {
        let values = headers.values(for: HTTPHeader("Origin"))
        return values.count <= 1 && allowsBrowserOrigin(origin: values.first)
    }

    func allows(_ request: HTTPRequest) -> Bool {
        let hosts = request.headers.values(for: .host)
        guard hosts.count == 1, allowsAuthority(host: hosts.first),
              request.target.path().hasPrefix("/"),
              !request.target.path().hasPrefix("//") else { return false }

        // Opaque-origin widget asset GETs must remain usable. All API reads,
        // WebSocket upgrades, and mutations require a trusted browser Origin.
        // Match FlyingFox's component comparison, including mixed-case paths.
        let firstComponent = request.path.split(separator: "/").first.map(String.init) ?? ""
        let sensitive = firstComponent.caseInsensitiveCompare("api") == .orderedSame
            || firstComponent.caseInsensitiveCompare("ws") == .orderedSame
            || ![HTTPMethod.GET, .HEAD, .OPTIONS].contains(request.method)
        return !sensitive || allowsOrigins(in: request.headers)
    }
}

/// Wrap the whole router, including static files and unknown routes, rather
/// than relying on each route author to remember a guard.
struct RequestSecurityHandler: HTTPHandler {
    let inner: RoutedHTTPHandler
    let policy: RequestSecurityPolicy

    /// CSP for trusted UI documents (dashboard, Admin, Help). Scripts only from
    /// the app's own files — no inline or eval'd script — so injected markup
    /// can't run in the bridge-holding origin. Only the dashboard may frame
    /// widgets. Inline style stays allowed (style attributes throughout Admin).
    static func trustedDocumentPolicy(framesWidgets: Bool) -> String {
        [
            "default-src 'none'", "script-src 'self'", "style-src 'self' 'unsafe-inline'",
            "img-src 'self' data:", "font-src 'self' data:", "connect-src 'self'",
            "frame-src " + (framesWidgets ? "vardek-widget:" : "'none'"),
            "base-uri 'none'", "form-action 'none'", "object-src 'none'", "frame-ancestors 'none'",
        ].joined(separator: "; ")
    }

    func handleRequest(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard policy.allows(request) else { return HTTPResponse(statusCode: .forbidden) }
        var response = try await inner.handleRequest(request)
        // Trusted UI documents get the strict policy (which also forbids being
        // framed). Widget documents carry their own sandbox CSP.
        if !request.path.hasPrefix("/widgets/"),
           response.headers[.contentType]?.lowercased().hasPrefix("text/html") == true {
            response.headers[HTTPHeader("Content-Security-Policy")] =
                Self.trustedDocumentPolicy(framesWidgets: request.path == "/")
        }
        return response
    }
}
