import Foundation
import WebKit

/// Privileged documents are loaded only through the owned daemon's connected IPC.
/// API access uses a main-frame-only message bridge, never this resource handler.
@MainActor
public final class NativePageSchemeHandler: NSObject, WKURLSchemeHandler {
    private let session: NativeDaemonClient
    private var pending: [ObjectIdentifier: Task<Void, Never>] = [:]
    public init(session: NativeDaemonClient) { self.session = session }

    /// First path components trusted pages actually load (dashboard/index.html,
    /// admin/index.html, docs-site/index.html + background images). Widget files
    /// and SDK/shim scripts belong to the `vardek-widget` scheme only; serving
    /// them here would put third-party bytes in the bridge-holding origin.
    nonisolated private static let servableRoots: Set<String> = ["", "admin", "docs", "dashboard", "docs-site", "docs-src", "background"]

    /// Path to send over the private session: still percent-encoded. The daemon
    /// session decodes exactly once (and refuses dot segments), so sending the
    /// decoded `url.path` would double-decode and break names with spaces.
    nonisolated public static func sessionPath(for url: URL) -> String {
        let encoded = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        return encoded.isEmpty ? "/" : encoded
    }

    nonisolated public static func isServable(_ url: URL) -> Bool {
        guard url.scheme == "vardek-app", url.host == "local", url.port == nil,
              url.user == nil, url.password == nil else { return false }
        let first = url.path.split(separator: "/").first.map(String.init) ?? ""
        return servableRoots.contains(first)
    }

    public func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard pending.count < 128, let url = task.request.url, Self.isServable(url),
              task.request.httpMethod == nil || task.request.httpMethod == "GET" else {
            task.didFailWithError(URLError(.unsupportedURL)); return
        }
        let id = ObjectIdentifier(task)
        pending[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await session.request(method: "GET", path: Self.sessionPath(for: url))
                guard pending[id] != nil, !Task.isCancelled else { return }
                guard result.status == 200,
                      let response = HTTPURLResponse(url: url, statusCode: result.status, httpVersion: "HTTP/1.1",
                                                     headerFields: try Self.responseHeaders(result.headers)) else {
                    throw URLError(.badServerResponse)
                }
                pending.removeValue(forKey: id)
                task.didReceive(response); task.didReceive(result.body); task.didFinish()
            } catch {
                if pending.removeValue(forKey: id) != nil { task.didFailWithError(URLError(.cannotLoadFromNetwork)) }
            }
        }
    }
    /// A trusted document is never rendered without the daemon's script policy;
    /// every response is uncached and unsniffed.
    nonisolated static func responseHeaders(_ upstream: [String: String]) throws -> [String: String] {
        var headers = upstream
        let value = { (name: String) in upstream.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value }
        if value("Content-Type")?.lowercased().hasPrefix("text/html") == true {
            let directives = (value("Content-Security-Policy") ?? "").split(separator: ";")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard directives.filter({ $0.hasPrefix("script-src") }) == ["script-src 'self'"],
                  directives.contains("frame-ancestors 'none'") else { throw URLError(.badServerResponse) }
        }
        headers["X-Content-Type-Options"] = "nosniff"
        headers["Cache-Control"] = "no-store"
        return headers
    }

    public func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        pending.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }
}
