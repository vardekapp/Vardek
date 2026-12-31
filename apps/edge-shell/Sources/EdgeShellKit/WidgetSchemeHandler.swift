import Foundation
import WebKit
import VardekIPC

/// Only a WebView with the native navigation policy installs this scheme.
/// HTTP widget bytes remain inert attachments in ordinary browsers.
@MainActor
public final class WidgetSchemeHandler: NSObject, WKURLSchemeHandler {
    public static let scheme = "vardek-widget"
    /// The in-process router's fixed authority. Nothing listens here in release
    /// builds; it only names the daemon's CSP origin, rewritten below.
    private let origin = URL(string: "http://127.0.0.1:8137")!
    private let session: NativeDaemonClient
    private var pending: [ObjectIdentifier: () -> Void] = [:]
    nonisolated private static let sdkPaths: Set<String> = ["/vardek.js", "/sdk/widget-sdk.js", "/sdk/icue-shim.js", "/sdk/canvas-fx.js"]

    public init(session: NativeDaemonClient) {
        self.session = session
        super.init()
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        // Bound the new native transport's in-flight state; never build a queue
        // on behalf of widget content.
        guard pending.count < 128 else {
            urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        guard let source = urlSchemeTask.request.url, let upstream = upstreamURL(for: source),
              urlSchemeTask.request.httpMethod == nil || urlSchemeTask.request.httpMethod == "GET" else {
            urlSchemeTask.didFailWithError(URLError(.unsupportedURL))
            return
        }
        let id = ObjectIdentifier(urlSchemeTask)
        let range = Self.forwardedRange(for: urlSchemeTask.request)
        let completion: (Result<(HTTPURLResponse, Data), Error>) -> Void = { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.pending.removeValue(forKey: id) != nil else { return }
                do {
                    let (response, bytes) = try result.get()
                    guard let nativeResponse = Self.nativeResponse(for: source, upstream: response, bodyCount: bytes.count,
                                                                   sent: range, daemonOrigin: self.originURLString) else {
                        throw URLError(.badServerResponse)
                    }
                    urlSchemeTask.didReceive(nativeResponse)
                    urlSchemeTask.didReceive(bytes)
                    urlSchemeTask.didFinish()
                } catch { urlSchemeTask.didFailWithError(error) }
            }
        }
        let session = self.session
        let task = Task {
            do {
                let result = try await session.request(method: "GET", path: NativePageSchemeHandler.sessionPath(for: upstream),
                                                       headers: range.map { ["Range": $0.header] }, forWidget: true)
                guard let response = HTTPURLResponse(url: upstream, statusCode: result.status, httpVersion: "HTTP/1.1", headerFields: result.headers) else { throw URLError(.badServerResponse) }
                completion(.success((response, result.body)))
            } catch { completion(.failure(error)) }
        }
        pending[id] = { task.cancel() }
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        pending.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?()
    }

    /// The one thing from a widget's request that crosses the private session: a byte range a
    /// media element asked for, rebuilt from parsed numbers. The widget's own text is never
    /// forwarded, no other request header is read, and SDK files are never sliced.
    nonisolated static func forwardedRange(for request: URLRequest) -> ByteRange? {
        guard let url = request.url, !sdkPaths.contains(url.path) else { return nil }
        return request.value(forHTTPHeaderField: "Range").flatMap { ByteRange(header: $0) }
    }

    /// The response WebKit gets for a daemon reply, or nil to fail the load. A whole file is
    /// answered as before, with no length or range header. A partial reply is accepted only for
    /// a range this handler sent, and only when it is exactly that range of the file; its
    /// headers are rebuilt here, never passed through. Every other status fails.
    nonisolated static func nativeResponse(for source: URL, upstream: HTTPURLResponse, bodyCount: Int,
                                           sent range: ByteRange?, daemonOrigin: String) -> HTTPURLResponse? {
        let isSDK = sdkPaths.contains(source.path)
        let originalType = upstream.value(forHTTPHeaderField: "X-Vardek-Content-Type")
            ?? upstream.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        var headers = ["Content-Type": originalType, "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"]
        switch upstream.statusCode {
        case 200: break
        case 206:
            guard !isSDK, let range, let contentRange = upstream.value(forHTTPHeaderField: "Content-Range")
                .flatMap({ range.contentRange(matching: $0, bodyCount: bodyCount) }) else { return nil }
            headers["Content-Range"] = contentRange
            headers["Content-Length"] = String(bodyCount)
            headers["Accept-Ranges"] = "bytes"
        default: return nil
        }
        if let policy = upstream.value(forHTTPHeaderField: "Content-Security-Policy") {
            headers["Content-Security-Policy"] = policy.replacingOccurrences(of: daemonOrigin, with: "vardek-widget://local")
        } else if !isSDK {
            // Missing sandbox policy is never a reason to serve a document.
            return nil
        }
        if isSDK { headers["Access-Control-Allow-Origin"] = "*" }
        return HTTPURLResponse(url: source, statusCode: upstream.statusCode, httpVersion: "HTTP/1.1", headerFields: headers)
    }

    private var originURLString: String {
        var parts = URLComponents(url: origin, resolvingAgainstBaseURL: false)!
        parts.path = ""; parts.query = nil; parts.fragment = nil
        return parts.url!.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    func upstreamURL(for source: URL) -> URL? {
        guard let parts = URLComponents(url: source, resolvingAgainstBaseURL: false),
              source.absoluteString.count <= 8192, parts.scheme == Self.scheme,
              parts.host == "local", parts.port == nil, parts.user == nil, parts.password == nil,
              WidgetNavigationPolicy.decodedPathComponents(parts.percentEncodedPath) != nil else { return nil }
        if !Self.sdkPaths.contains(parts.path) {
            // Resource cache queries carry no authority and are never forwarded.
            var document = parts
            document.query = nil
            guard WidgetNavigationPolicy.isWidgetURL(document.url) else { return nil }
        }
        var upstream = URLComponents(url: origin, resolvingAgainstBaseURL: false)!
        upstream.path = parts.path
        upstream.query = nil
        upstream.fragment = nil
        return upstream.url
    }
}
