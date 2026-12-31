import Foundation
import CryptoKit
import FlyingFox
import VardekIPC

/// The largest background image `/background/*` will serve.
let maxBackgroundBytes = 50 * 1024 * 1024

/// Reads one background image from `dir`, or nil if it is not a plain, ordinary file.
///
/// The file is opened once, without following a symlink (`O_NOFOLLOW`), relative to the
/// directory, and everything is decided from that open descriptor — so nothing can be swapped in
/// between a check and the read. It must be a regular file (a FIFO would block the read forever),
/// have exactly one link (a hard link would make any file the user can read look like a
/// wallpaper), and fit `maxBackgroundBytes`. `name` must already be a validated single path
/// component (`Identifier.backgroundFilename`: no `/`, no leading `.`).
///
/// `dir` itself is resolved on every request, not once at startup, because the folder may
/// legitimately sit behind a symlink (macOS `/tmp` → `/private/tmp`); only the file is refused if
/// it is one.
func readBackgroundFile(_ name: String, in dir: URL) -> Data? {
    let directory = open(dir.resolvingSymlinksInPath().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard directory >= 0 else { return nil }
    defer { close(directory) }
    let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
          info.st_size >= 0, info.st_size <= maxBackgroundBytes else { return nil }
    var data = Data(count: Int(info.st_size))
    var offset = 0
    while offset < data.count {
        let count = data.count - offset
        let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, count) }
        if n <= 0 { return nil }   // an error, or the file shrank under us: refuse
        offset += n
    }
    return data
}

/// Serves `GET /widgets/<id>/<relative-path>` across bundled + user widget dirs
/// from the validated in-memory installation snapshot. Injects the JS
/// bridge into the manifest's entry file at serve time.
struct WidgetFileHandler: HTTPHandler {
    let library: WidgetLibrary
    /// Decides whether an installation may be served at all (bundled, or approved by the owner).
    let authorization: InstallationAuthorization

    private static let contentTypes: [String: String] = [
        "html": "text/html; charset=utf-8", "htm": "text/html; charset=utf-8", "js": "application/javascript",
        "css": "text/css", "json": "application/json", "png": "image/png",
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
        "svg": "image/svg+xml", "webp": "image/webp", "woff2": "font/woff2",
        "txt": "text/plain",
    ]

    func handleRequest(_ request: HTTPRequest) async throws -> HTTPResponse {
        // The private session decodes the path exactly once before routing, so
        // this must not decode again. Still untrusted: dot segments are refused below.
        let components = request.path.split(separator: "/").map(String.init)
        // ["widgets", "<id>", <relative components...>]
        guard components.count >= 3, components[0] == "widgets" else {
            return HTTPResponse(statusCode: .notFound)
        }
        let id = components[1]
        var relativeComponents = Array(components.dropFirst(2))
        guard !relativeComponents.contains(".."), !relativeComponents.contains("."),
              let widget = library.entry(id: id) else {
            return HTTPResponse(statusCode: .notFound)
        }
        // A SHA-256 component selects a specific installation. Legacy document
        // paths remain available, but the dashboard always uses versioned paths.
        if let version = relativeComponents.first, version.count == 64,
           version.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            guard version == widget.installationID else { return HTTPResponse(statusCode: .conflict) }
            relativeComponents.removeFirst()
        }
        // An unapproved user installation is not served: its document would run with a CSP that
        // names the hosts its own manifest asks for, before the owner has reviewed them. This is
        // the one function every widget byte passes through, so the rule lives here.
        guard authorization.isApproved(widget) else { return HTTPResponse(statusCode: .forbidden) }
        let relativePath = relativeComponents.joined(separator: "/")
        guard var data = widget.files[relativePath] else { return HTTPResponse(statusCode: .notFound) }
        let ext = (relativePath as NSString).pathExtension.lowercased()
        let contentType = Self.contentTypes[ext] ?? "application/octet-stream"
        if relativePath == widget.manifest.entry {
            let html = String(decoding: data, as: UTF8.self)
            let extras = widget.manifest.compat == "icue" ? [BridgeInjector.icueScriptTag] : []
            data = Data(BridgeInjector.inject(into: html, extraScripts: extras).utf8)
        }
        // Authorize only the inline script bodies present in the approved
        // document. unsafe-inline also permits javascript: document replacement
        // in WebKit, which does not call the navigation delegate for that path.
        guard let hashes = Self.inlineScriptHashes(in: ["html", "htm"].contains(ext)
            ? String(decoding: data, as: UTF8.self) : "") else {
            return HTTPResponse(statusCode: HTTPStatusCode(413, phrase: "Too Many Inline Scripts"))
        }
        // Attach policy to every response: secondary documents and direct
        // navigation must not rely on the dashboard's iframe attribute.
        let origin = request.headers[.host].flatMap { Self.hostOrigin($0) } ?? "'self'"
        // ponytail: the list is rebuilt per response (one pass over at most 1,024 file names);
        // store it on the installation if a profile ever shows it.
        let media = Self.mediaPaths(in: widget.files)
        var headers: HTTPHeaders = [
            .contentType: "application/octet-stream",
            HTTPHeader("Content-Disposition"): "attachment",
            HTTPHeader("X-Vardek-Content-Type"): contentType,
            HTTPHeader("Content-Security-Policy"): Self.contentSecurityPolicy(
                daemonOrigin: origin, proxyGlobs: widget.manifest.permissions.proxy,
                widgetScriptPath: "/widgets/\(widget.manifest.id)/\(widget.installationID)/", inlineHashes: hashes,
                mediaPaths: media),
            HTTPHeader("X-Content-Type-Options"): "nosniff",
            HTTPHeader("Cache-Control"): "no-store",
        ]
        // A media element reads a sound in many small ranges. Only a verified sound is sliced,
        // only for the one range form `ByteRange` accepts, and every header is built from
        // numbers: nothing from the request is echoed. Any other Range is not an error, it is
        // ignored, and the whole file is the answer as before. A media element cannot play
        // from that answer (it has no length), so playback depends on WebKit asking in the
        // closed form, which is the only form it has been seen to send. The entry document is
        // never on the list (it is .html, a sound is .mp3), so injected bytes are never sliced.
        if media.contains(relativePath), let range = request.headers[.range].flatMap({ ByteRange(header: $0) }) {
            guard let slice = range.clamped(to: data.count) else {
                headers[HTTPHeader("Content-Range")] = "bytes */\(data.count)"
                return HTTPResponse(statusCode: .rangeNotSatisfiable, headers: headers)
            }
            headers[HTTPHeader("Content-Range")] = "bytes \(slice.lowerBound)-\(slice.upperBound)/\(data.count)"
            // Counted from the start, not indexed: correct whatever the Data's own indices are.
            return HTTPResponse(statusCode: .partialContent, headers: headers,
                                body: Data(data.dropFirst(slice.lowerBound).prefix(slice.count)))
        }
        return HTTPResponse(statusCode: .ok, headers: headers, body: data)
    }

    /// The most sounds one installation may offer to a media element. Past it none are offered,
    /// so the files that play never depend on sort order.
    static let maxMediaFiles = 32

    /// The files of an installation that a media element may load: the one list behind both the
    /// `media-src` directive and the Range rule. A file is on it only if its path is a
    /// `mediaPath` (safe to write into the policy, `.mp3`) and its first bytes are an ID3 tag or
    /// an MPEG audio sync word. The byte check is a filter, not proof of a format: it keeps a
    /// plain playlist or another container from reaching a demuxer under an `.mp3` name, but
    /// anything that starts the same way passes (AAC in ADTS does, and plays).
    static func mediaPaths(in files: [String: Data]) -> [String] {
        let paths = files.filter { path, data in
            guard Identifier.isValid(path, as: .mediaPath) else { return false }
            let head = Array(data.prefix(3))
            return head == Array("ID3".utf8) || (head.count >= 2 && head[0] == 0xFF && head[1] & 0xE0 == 0xE0)
        }.keys.sorted()
        return paths.count <= maxMediaFiles ? paths : []
    }

    /// CSP for every widget response, including documents opened outside an iframe.
    /// The document runs in an opaque-origin sandbox, so
    /// `'self'` does NOT match its daemon-served scripts/styles — the daemon origin
    /// is listed explicitly. Hosts the widget declared in `permissions.proxy` are
    /// allowed for images, styles and fonts, never for `connect`; every other host — arbitrary
    /// XHR/Image/WebSocket/sendBeacon exfil that bypasses the shim's fetch relay —
    /// is blocked. Inline script bodies are individually authorized by SHA-256.
    /// The sandbox directive is mandatory even when the dashboard also
    /// supplies an iframe sandbox attribute. This does not confine navigation to
    /// external documents; host-level navigation enforcement is separate.
    ///
    /// `media-src` names the installation's own verified sounds file by file
    /// (`mediaPaths(in:)`) and nothing else: never the origin or the folder (another widget's
    /// clip, a playlist, another container), never a declared host (a direct stream outside the
    /// proxy's checks, with bytes the owner never approved), never `data:` or `blob:`. The
    /// web view adds its own rules (`SecureWebHost.configure`).
    static func contentSecurityPolicy(daemonOrigin: String, proxyGlobs: [String],
                                      widgetScriptPath: String, inlineHashes: [String] = [],
                                      mediaPaths: [String] = []) -> String {
        // `permissions.proxy` is the widget's declared host allowlist; honor it across the
        // style, image and font directives (a widget may load a stylesheet, font, or image
        // from a host it also talks to — e.g. a font CDN). Undeclared hosts stay blocked,
        // which is the egress lock. `connect-src` and media never get a host: a script that
        // connects directly skips the proxy's address checks, path globs, size cap and
        // approval re-checks. `xemd.proxy.fetch` (and the iCUE fetch shim) is the way out.
        let hosts = proxyHostSources(from: proxyGlobs)
        let external = hosts.isEmpty ? "" : " " + hosts.joined(separator: " ")
        // Pin executable subresources to this installation. A broad daemon
        // origin would let an approved document import another widget's code.
        let paths = [widgetScriptPath, "/vardek.js", "/sdk/widget-sdk.js",
                     "/sdk/icue-shim.js", "/sdk/canvas-fx.js"]
        let scripts = daemonOrigin == "'self'" ? "" : paths.map { daemonOrigin + $0 }.joined(separator: " ")
        let media = mediaPaths.isEmpty || daemonOrigin == "'self'" ? "'none'"
            : mediaPaths.map { daemonOrigin + widgetScriptPath + $0 }.joined(separator: " ")
        return [
            "sandbox allow-scripts",
            "default-src 'none'",
            "script-src \(scripts) \(inlineHashes.joined(separator: " "))",
            "script-src-attr 'none'",
            "style-src \(daemonOrigin) 'unsafe-inline'\(external)",
            "img-src \(daemonOrigin) data:\(external)",
            "font-src \(daemonOrigin) data:\(external)",
            "media-src \(media)",
            "connect-src \(daemonOrigin)",
            "base-uri 'none'",
            "form-action 'none'",
        ].joined(separator: "; ")
    }

    /// Hash raw script text after the HTML parser's newline normalization.
    /// Hashes authorize script elements; no unsafe-inline/unsafe-hashes means
    /// event attributes and javascript: navigations remain denied. The bound
    /// keeps an imported document from producing an unbounded response header.
    static func inlineScriptHashes(in html: String) -> [String]? {
        let normalized = html.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        // Count candidates before matching: malformed unclosed tags must not
        // cause an unbounded number of overlapping scans to the end of HTML.
        var remainder = normalized.startIndex..<normalized.endIndex
        var candidates = 0
        while let opening = normalized.range(of: "<script", options: .caseInsensitive, range: remainder) {
            candidates += 1
            guard candidates <= 128 else { return nil }
            remainder = opening.upperBound..<normalized.endIndex
        }
        let pattern = #"(?is)<script\b(?:"[^"]*"|'[^']*'|[^'">])*?>(.*?)</script\s*>"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        let source = normalized as NSString
        var hashes = Set<String>()
        var count = 0
        expression.enumerateMatches(in: normalized, range: NSRange(location: 0, length: source.length)) { match, _, stop in
            guard let match else { return }
            count += 1
            if count > 128 { stop.pointee = true; return }
            let body = source.substring(with: match.range(at: 1))
            let digest = Data(SHA256.hash(data: Data(body.utf8))).base64EncodedString()
            hashes.insert("'sha256-\(digest)'")
        }
        return count <= 128 ? hashes.sorted() : nil
    }

    /// Builds `http://<host>` only when `host` is a bare `host[:port]` — letters,
    /// digits, `.`, `-`, `:`. Rejects anything else (spaces, `;`, `,`, control
    /// chars) so the Host header can't inject CSP directives. Returns nil on
    /// mismatch (caller falls back to `'self'`).
    static func hostOrigin(_ host: String) -> String? {
        guard !host.isEmpty else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-:"))
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return "http://\(host)"
    }

    /// Maps a proxy glob (`https://api.example.com/**`) to a CSP host-source
    /// (`https://api.example.com`): scheme + host[:port], path/glob stripped. A
    /// wildcard host (`https://*.example.com/**`) is preserved verbatim — CSP
    /// accepts `*.example.com`. Invalid permission syntax is never inserted.
    static func proxyHostSources(from globs: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for glob in globs {
            guard let origin = ProxyPermission(glob)?.origin else { continue }
            if seen.insert(origin).inserted { out.append(origin) }
        }
        return out
    }
}
