import Foundation
import FlyingFox
import Network
import VardekIPC

// MARK: - Upstream seam types

public struct ProxyUpstreamRequest: Sendable {
    public var url: URL
    public var method: String
    public var headers: [String: String]
    public var body: Data?
    public var pinnedHostname: String?
    public init(url: URL, method: String, headers: [String: String], body: Data?, pinnedHostname: String? = nil) {
        self.url = url; self.method = method; self.headers = headers; self.body = body
        self.pinnedHostname = pinnedHostname
    }
}

public struct ProxyUpstreamResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: String
    /// The proxy cut the body at its size cap; `body` is only the start of it.
    public var truncated: Bool
    public init(status: Int, headers: [String: String], body: String, truncated: Bool = false) {
        self.status = status; self.headers = headers; self.body = body; self.truncated = truncated
    }
}

enum ProxyError: Error {
    case responseTooLarge
    case responseNotText
    case upstreamFailed
    case dnsResolutionFailed
}

// MARK: - Glob matching

/// Anchored glob match in the shape of micromatch.isMatch(url, pattern, { dot: true }):
/// `**` crosses `/`, `*` and `?` stay within a segment, everything else is literal. No wildcard
/// matches a line terminator. Dynamic programming over (pattern token, value scalar), so the
/// work is O(pattern × value) however hostile the pattern; the backtracking regex it replaced
/// took seconds on four wildcards over 250 characters and grew as n^wildcards.
/// Compared by Unicode scalar, so canonically equivalent spellings are not treated as equal.
/// ponytail: no character classes or {a,b} alternation — URL patterns don't need them.
/// A pattern over 1024 scalars or a value over 8192 never matches; a manifest glob is a few dozen
/// and a URL a few hundred, so the caps only bound the work. Raise them if a real widget needs it.
func matchGlob(_ pattern: String, _ value: String) -> Bool {
    let p = Array(pattern.unicodeScalars), v = Array(value.unicodeScalars)
    guard p.count <= 1024, v.count <= 8192 else { return false }

    func isLineTerminator(_ s: Unicode.Scalar) -> Bool {
        s == "\n" || s == "\r" || s == "\u{85}" || s == "\u{2028}" || s == "\u{2029}"
    }
    func withinSegment(_ s: Unicode.Scalar) -> Bool { s != "/" && !isLineTerminator(s) }

    // matches[j]: the tokens consumed so far match v[..<j].
    var matches = [Bool](repeating: false, count: v.count + 1)
    matches[0] = true
    var i = 0
    while i < p.count {
        var next = [Bool](repeating: false, count: v.count + 1)
        if p[i] == "*" {
            let crossesSlash = i + 1 < p.count && p[i + 1] == "*"
            for j in 0...v.count {
                let extend = j > 0 && next[j - 1] && (crossesSlash ? !isLineTerminator(v[j - 1]) : withinSegment(v[j - 1]))
                next[j] = matches[j] || extend
            }
            i += crossesSlash ? 2 : 1
        } else {
            for j in 1...max(v.count, 1) where j <= v.count && matches[j - 1] {
                switch p[i] {
                case "?": next[j] = withinSegment(v[j - 1])
                default: next[j] = v[j - 1] == p[i]
                }
            }
            i += 1
        }
        matches = next
    }
    return matches[v.count]
}

// MARK: - Structural authority check

/// `host` (lowercased) and effective port of an https URL or pattern.
private struct HTTPSAuthority: Equatable { let host: String; let port: Int }

private let ldhChars = Set("abcdefghijklmnopqrstuvwxyz0123456789.-")
private let digitChars = Set("0123456789")

/// Raw authority = text after "https://" up to the first "/" (or end). Returns nil
/// unless it is exactly `host` or `host:port`: LDH host characters (plus `*` when
/// `allowGlob`), no leading/trailing dot, port 1...65535. Rejects `?`, `#`, `@`,
/// `[`, `{` and everything else, so the glob and Foundation cannot disagree
/// about which host a URL names.
private func httpsAuthority(_ s: String, allowGlob: Bool) -> HTTPSAuthority? {
    guard s.hasPrefix("https://") else { return nil }
    let authority = s.dropFirst("https://".count).prefix { $0 != "/" }.lowercased()
    let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
    guard (1...2).contains(parts.count) else { return nil }
    let host = parts[0]
    guard !host.isEmpty, !host.hasPrefix("."), !host.hasSuffix("."),
          host.allSatisfy({ ldhChars.contains($0) || (allowGlob && $0 == "*") }) else { return nil }
    var port = 443
    if parts.count == 2 {
        guard (1...5).contains(parts[1].count), parts[1].allSatisfy({ digitChars.contains($0) }),
              let p = Int(parts[1]), (1...65535).contains(p) else { return nil }
        port = p
    }
    return HTTPSAuthority(host: String(host), port: port)
}

/// True when the URL's path has a `.` or `..` segment in any encoding (`%2e`, `%2f`, `%5c`,
/// a backslash, double-encoded). A path glob promises where a request lands; an upstream that
/// normalises dot segments would walk out of it. The query is not a path and is ignored.
func hasDotSegment(_ url: String) -> Bool {
    var path = String(url.dropFirst("https://".count).drop { $0 != "/" }.prefix { $0 != "?" && $0 != "#" })
    for _ in 0..<4 {
        if path.replacingOccurrences(of: "\\", with: "/").split(separator: "/", omittingEmptySubsequences: false)
            .contains(where: { $0 == "." || $0 == ".." }) { return true }
        guard let decoded = path.removingPercentEncoding, decoded != path else { return false }
        path = decoded
    }
    return true   // still changing after four decodes: refuse rather than guess
}

/// Allowlist decision for one manifest pattern. The whole-string glob still
/// applies (path/query shape), AND the URL's authority must be a plain
/// host[:port] whose host glob-matches the pattern's host and whose port equals
/// the pattern's (default 443). Closes `https://*.x.com/**` matching
/// `https://evil.com?.x.com/` (Foundation host = evil.com).
func proxyURLAllowed(_ pattern: String, _ url: String) -> Bool {
    guard !hasDotSegment(url),
          matchGlob(pattern, url),
          let p = httpsAuthority(pattern, allowGlob: true),
          let u = httpsAuthority(url, allowGlob: false),
          u.port == p.port, matchGlob(p.host, u.host),
          let comps = URLComponents(string: url),
          comps.user == nil, comps.password == nil, comps.fragment == nil,
          comps.host?.lowercased() == u.host, (comps.port ?? 443) == u.port else { return false }
    return true
}

/// `url` with its host replaced by the vetted address `ip`, so the connection goes to the address
/// that was checked and not to a second DNS answer. An IPv6 literal has to be bracketed:
/// `URLComponents.url` is nil for a bare one (`https://2606:4700::1/` does not parse), which made
/// every host with an AAAA record fail (issue #3). `URL.host` hands the bare literal back.
func proxyPinnedURL(replacingHostOf url: URL, with ip: String) -> URL? {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
    components.host = ip.contains(":") ? "[\(ip)]" : ip
    return components.url
}

/// The proxy's own host check, independent of the manifest rule in `ProxyPermission`.
/// Both layers stay: this one also covers a URL that reaches an allowed pattern but names an internal host.
func isInternalProxyHost(_ hostname: String) -> Bool {
    hostname == "localhost" || hostname.hasSuffix(".local") || isPrivateIP(hostname)
}

// MARK: - Private IP detection

func isPrivateIP(_ input: String) -> Bool {
    // Drop an IPv6 zone ("fe80::1%en0") — inet_pton rejects it.
    let ip = input.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? input
    var v4 = in_addr()
    if inet_pton(AF_INET, ip, &v4) == 1 { return isPrivateIPv4(UInt32(bigEndian: v4.s_addr)) }
    var v6 = in6_addr()
    if inet_pton(AF_INET6, ip, &v6) == 1 { return isPrivateIPv6(withUnsafeBytes(of: &v6) { Array($0) }) }
    // Dotless numeric literal — decimal (2130706433) or hex (0x7f000001).
    // ponytail: per-octet octal (0177.0.0.1) is not parsed here; getaddrinfo
    // normalizes it and the resolved-address check catches it.
    if let n = numericIPv4Literal(ip.lowercased()) { return isPrivateIPv4(n) }
    // Fail closed: hostnames never contain ':', so an unparseable one is a malformed address.
    return ip.contains(":")
}

/// `a` is host-order. Loopback, RFC 1918, link-local, 0/8, CGNAT 100.64/10,
/// IETF 192.0.0/24, documentation nets, multicast 224/4, reserved 240/4 (incl. broadcast).
/// ponytail: 198.18/15 deliberately NOT blocked — fake-IP VPNs map every name there.
private func isPrivateIPv4(_ a: UInt32) -> Bool {
    func inNet(_ net: UInt32, _ bits: UInt32) -> Bool { a >> (32 - bits) == net >> (32 - bits) }
    return inNet(0x0000_0000, 8) || inNet(0x0A00_0000, 8) || inNet(0x7F00_0000, 8)
        || inNet(0xA9FE_0000, 16) || inNet(0xAC10_0000, 12) || inNet(0xC0A8_0000, 16)
        || inNet(0x6440_0000, 10) || inNet(0xC000_0000, 24) || inNet(0xC000_0200, 24)
        || inNet(0xC633_6400, 24) || inNet(0xCB00_7100, 24) || inNet(0xE000_0000, 4)
        || inNet(0xF000_0000, 4)
}

/// One way a network writes IPv4 addresses as IPv6 (RFC 6052): a prefix, and where the four bytes go.
struct NAT64Network: Equatable, Sendable {
    /// Positions of the IPv4 bytes for prefixes of 32, 40, 48, 56, 64 and 96 bits. Byte 8 is never used.
    static let layouts = [[4, 5, 6, 7], [5, 6, 7, 9], [6, 7, 9, 10], [7, 9, 10, 11], [9, 10, 11, 12], [12, 13, 14, 15]]
    let prefix: [UInt8]
    let layout: [Int]

    func isPrivate(_ ip: String) -> Bool {
        guard let b = ipv6Bytes(ip), b.starts(with: prefix) else { return false }
        return isPrivateIPv4(layout.reduce(0) { $0 << 8 | UInt32(b[$1]) })
    }
}

final class NAT64Cache: @unchecked Sendable {
    private let lock = NSLock()
    private var networks: [NAT64Network] = []
    private var expires = ContinuousClock.now
    var value: [NAT64Network]? {
        lock.lock(); defer { lock.unlock() }
        return ContinuousClock.now < expires ? networks : nil
    }
    func store(_ found: [NAT64Network]) {
        lock.lock(); defer { lock.unlock() }
        networks = found; expires = .now + .seconds(60)
    }
    /// Never replaces an answer that still counts.
    func storeUnanswered() {
        lock.lock(); defer { lock.unlock() }
        guard ContinuousClock.now >= expires else { return }
        networks = []; expires = .now + .seconds(60)
    }
}

/// `addresses` are those of ipv4only.arpa, whose IPv4 addresses are 192.0.0.170 and 192.0.0.171.
func nat64Networks(in addresses: [String]) -> [NAT64Network] {
    addresses.compactMap(ipv6Bytes).flatMap { b in
        NAT64Network.layouts.filter { [[192, 0, 0, 170], [192, 0, 0, 171]].contains($0.map { b[$0] }) }
            .map { NAT64Network(prefix: Array(b.prefix($0[0] == 9 ? 8 : $0[0])), layout: $0) }
    }
}

private func ipv6Bytes(_ ip: String) -> [UInt8]? {
    var address = in6_addr()
    guard inet_pton(AF_INET6, ip, &address) == 1 else { return nil }
    return withUnsafeBytes(of: &address) { Array($0) }
}

/// 16 network-order bytes. Addresses that embed an IPv4 (mapped, compat, NAT64
/// 64:ff9b::/96, 6to4) are judged by that IPv4 so NAT64 of a PUBLIC host still
/// works on IPv6-only networks.
private func isPrivateIPv6(_ b: [UInt8]) -> Bool {
    func v4(_ i: Int) -> UInt32 { UInt32(b[i]) << 24 | UInt32(b[i+1]) << 16 | UInt32(b[i+2]) << 8 | UInt32(b[i+3]) }
    let first10Zero = b[0..<10].allSatisfy { $0 == 0 }
    if first10Zero && b[10] == 0xFF && b[11] == 0xFF { return isPrivateIPv4(v4(12)) }   // ::ffff:0:0/96 mapped
    if b[0..<8].allSatisfy({ $0 == 0 }) && b[8] == 0xFF && b[9] == 0xFF && b[10] == 0 && b[11] == 0 {
        return isPrivateIPv4(v4(12))                                                       // ::ffff:0:0:0/96 translated
    }
    if first10Zero && b[10] == 0 && b[11] == 0 { return isPrivateIPv4(v4(12)) }          // ::/96 (::, ::1, compat)
    if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xFF && b[3] == 0x9B {
        if b[4..<12].allSatisfy({ $0 == 0 }) { return isPrivateIPv4(v4(12)) }             // 64:ff9b::/96 NAT64
        if b[4] == 0 && b[5] == 1 { return true }                                          // 64:ff9b:1::/48 local NAT64
    }
    if b[0] == 0x20 && b[1] == 0x02 { return isPrivateIPv4(v4(2)) }                      // 2002::/16 6to4
    if b[0] == 0x01 && b[1] == 0x00 && b[2..<8].allSatisfy({ $0 == 0 }) { return true }  // 100::/64 discard
    if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0 && b[3] == 0 { return true }            // 2001::/32 Teredo
    if b[0] & 0xFE == 0xFC { return true }                                                // fc00::/7 ULA
    if b[0] == 0xFE && b[1] & 0xC0 == 0x80 { return true }                                // fe80::/10 link-local
    if b[0] == 0xFE && b[1] & 0xC0 == 0xC0 { return true }                                // fec0::/10 site-local
    if b[0] == 0xFF { return true }                                                       // ff00::/8 multicast
    return false
}

/// Parses a dotless numeric IPv4 literal. Returns the 32-bit big-endian value or nil.
private func numericIPv4Literal(_ s: String) -> UInt32? {
    guard !s.contains(".") else { return nil }
    if s.hasPrefix("0x"), let n = UInt32(s.dropFirst(2), radix: 16) { return n }
    if !s.isEmpty && s.allSatisfy({ $0.isNumber }), let n = UInt32(s) { return n }
    return nil
}

// MARK: - HTTP/1.1 framing helpers (package-internal for unit tests)

/// Serialises `req` into HTTP/1.1 wire bytes.
/// Forces `Connection: close` so the server signals EOF when the response is complete.
/// Recalculates `Content-Length` from `req.body`; any widget-supplied value is dropped.
/// Injects a default `User-Agent` if the caller did not supply one (CoinGecko requires one).
/// Throws `ProxyError.upstreamFailed` if the request target contains raw CR or LF.
func buildHTTPRequest(_ req: ProxyUpstreamRequest) throws -> Data {
    // Use percent-encoded path/query — Foundation's url.path decodes %0D%0A to raw CRLF.
    let comps = URLComponents(url: req.url, resolvingAgainstBaseURL: false)
    var target = comps?.percentEncodedPath ?? "/"
    if target.isEmpty { target = "/" }
    if let q = comps?.percentEncodedQuery, !q.isEmpty { target += "?" + q }
    // Belt-and-suspenders: reject any residual raw CRLF in the assembled target
    guard !target.contains("\r"), !target.contains("\n") else {
        throw ProxyError.upstreamFailed
    }

    var head = "\(req.method) \(target) HTTP/1.1\r\n"
    for (k, v) in req.headers {
        if k.lowercased() == "content-length" { continue }   // recalculated below
        head += "\(k): \(v)\r\n"
    }
    // Default User-Agent: required by some hosts (e.g. CoinGecko returns 403 without one).
    // Widget-supplied value wins; we only inject when no User-Agent is present at all.
    if !req.headers.keys.contains(where: { $0.lowercased() == "user-agent" }) {
        head += "User-Agent: Vardek/\(DaemonInfo.version)\r\n"
    }
    head += "Connection: close\r\n"
    if let body = req.body, !body.isEmpty {
        head += "Content-Length: \(body.count)\r\n"
    }
    head += "\r\n"

    var data = Data(head.utf8)
    if let body = req.body, !body.isEmpty { data.append(body) }
    return data
}

/// Decodes a chunked transfer-encoded body (RFC 7230 §4.1).
/// Format: `<hex-size>\r\n<data>\r\n` repeated; `0\r\n` as terminator. Trailers ignored.
/// Throws `ProxyError.upstreamFailed` on malformed framing.
///
/// `allowTruncatedTail: true` is for a body the proxy itself cut short at the 1 MB
/// response cap (readLoop below) — that cutoff always lands mid-chunk-stream, at
/// whatever byte happened to arrive last, never at a clean chunk boundary. Treating
/// that as a hard failure turned an intentional, expected truncation into a total
/// request failure nondeterministically (the exact cutoff byte varies with TCP
/// packet timing, so some requests happened to land on a boundary and succeeded
/// while others didn't) — surfaced as flaky "offline" errors on any host whose
/// response exceeds the cap. With the flag set, everything that arrived is returned,
/// including the start of an unfinished chunk (a server may send the whole body as one
/// chunk), matching how a Content-Length body is truncated in place by the same cap. The
/// default (`false`) stays strict — a malformed response, or one that ends before its
/// terminating `0` chunk, fails loud instead of passing for a complete one.
func decodeChunked(_ body: Data, allowTruncatedTail: Bool = false) throws -> Data {
    var result = Data()
    var i = body.startIndex
    let crlf = Data([0x0D, 0x0A])
    while i < body.endIndex {
        guard let lineEnd = body.range(of: crlf, in: i..<body.endIndex) else {
            if allowTruncatedTail { return result }
            throw ProxyError.upstreamFailed
        }
        let sizeLine = String(bytes: body[i..<lineEnd.lowerBound], encoding: .utf8) ?? ""
        // Strip chunk-extension (e.g. "a; name=value")
        let sizeHex = (sizeLine.components(separatedBy: ";").first ?? sizeLine)
            .trimmingCharacters(in: .whitespaces)
        // Not a truncation case — a size line that arrived complete but isn't valid hex
        // is corrupt framing, not a cap cutoff, so this always throws.
        guard let chunkSize = Int(sizeHex, radix: 16), chunkSize >= 0 else {
            throw ProxyError.upstreamFailed
        }
        let dataStart = lineEnd.upperBound
        if chunkSize == 0 { return result }  // last-chunk terminator
        // Guard overflow before addition: chunkSize near Int.max could trap on i + chunkSize
        guard chunkSize <= body.endIndex - dataStart else {
            guard allowTruncatedTail else { throw ProxyError.upstreamFailed }
            result.append(body[dataStart...])
            return result
        }
        let chunkEnd = dataStart + chunkSize
        result.append(body[dataStart..<chunkEnd])
        // Trailing CRLF after chunk data
        guard chunkEnd + 2 <= body.endIndex else {
            if allowTruncatedTail { return result }
            throw ProxyError.upstreamFailed
        }
        guard body[chunkEnd] == 0x0D, body[chunkEnd + 1] == 0x0A else { throw ProxyError.upstreamFailed }
        i = chunkEnd + 2
    }
    if allowTruncatedTail { return result }
    throw ProxyError.upstreamFailed   // the stream ended without its last chunk
}

/// Upstream text. A body cut by the byte cap may end inside a multi-byte character: those at
/// most 3 bytes are dropped. Anything else that is not UTF-8 is an error; it used to reach the
/// widget as an empty body with a success status.
private func responseText(_ data: Data, truncated: Bool) throws -> String {
    for dropped in 0...(truncated ? 3 : 0) {
        if let text = String(bytes: data.dropLast(dropped), encoding: .utf8) { return text }
    }
    throw ProxyError.responseNotText
}

/// How many 1xx responses may come before the real one.
private let maxInterimResponses = 8

/// Parses a complete HTTP/1.1 response from raw bytes (status line + headers + body).
/// Automatically decodes `Transfer-Encoding: chunked` bodies.
/// Throws `ProxyError.upstreamFailed` on malformed input.
/// `allowTruncatedTail`: `data` was cut short by the proxy's own byte cap; what arrived is
/// returned and marked `truncated`. Any other body that is shorter than its framing says is an
/// error, so a dropped connection never passes for a complete response.
/// `connectionLost`: the connection ended with an error, not a close, so a body delimited only
/// by the close has no known end and is refused.
/// `method`: a HEAD response carries the headers of a body it does not have.
func parseHTTPResponse(_ data: Data, allowTruncatedTail: Bool = false,
                       connectionLost: Bool = false, method: String = "GET") throws -> ProxyUpstreamResponse {
    let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])   // \r\n\r\n
    var bodyBytes = data[...]
    var lines: [String] = []
    var code = 0
    // Interim responses (100 Continue, 103 Early Hints) come before the real one: skip a few.
    // The bound is there because the upstream chooses how many it sends.
    for _ in 0...maxInterimResponses {
        guard let sepRange = bodyBytes.range(of: sep),
              let headerStr = String(bytes: bodyBytes[..<sepRange.lowerBound], encoding: .utf8) else {
            throw ProxyError.upstreamFailed
        }
        bodyBytes = bodyBytes[sepRange.upperBound...]
        lines = headerStr.components(separatedBy: "\r\n")
        // "HTTP/1.1 200 OK" — version SP status-code SP reason
        let parts = lines[0].split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let status = Int(parts[1]) else { throw ProxyError.upstreamFailed }
        code = status
        // 101 switches to a protocol this client never asks for: stop there, and fail below.
        if !(100..<200).contains(code) || code == 101 { break }
    }
    guard !(100..<200).contains(code) else { throw ProxyError.upstreamFailed }

    var headers: [String: String] = [:]
    var lengths = Set<String>()
    for line in lines.dropFirst() {
        guard !line.isEmpty, let colon = line.firstIndex(of: ":") else { continue }
        let key   = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
        let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        headers[key] = value
        if key.lowercased() == "content-length" { lengths.insert(value) }
    }

    // Decode chunked body if Transfer-Encoding: chunked (case-insensitive; Cloudflare uses this).
    let isChunked = headers.first(where: { $0.key.lowercased() == "transfer-encoding" })?
        .value.lowercased().contains("chunked") ?? false
    let bodyString: String
    var truncated = false
    var responseHeaders = headers
    if method == "HEAD" || code == 204 || code == 304 {
        bodyString = ""   // these never have a body, whatever the headers describe
    } else if isChunked {
        let decoded: Data
        do { decoded = try decodeChunked(Data(bodyBytes)) } catch {
            guard allowTruncatedTail else { throw error }
            decoded = try decodeChunked(Data(bodyBytes), allowTruncatedTail: true)
            truncated = true
        }
        bodyString = try responseText(decoded, truncated: truncated)
        // Strip stale headers: Transfer-Encoding and Content-Length no longer describe the decoded body
        responseHeaders = headers.filter { key, _ in
            let lowerKey = key.lowercased()
            return lowerKey != "transfer-encoding" && lowerKey != "content-length"
        }
    } else if let declared = lengths.first {
        // Two different lengths, or one that is not a plain number, describe no body at all.
        guard lengths.count == 1, declared.utf8.allSatisfy({ (48...57).contains($0) }),
              let length = Int(declared) else { throw ProxyError.upstreamFailed }
        truncated = bodyBytes.count < length
        guard !truncated || allowTruncatedTail else { throw ProxyError.upstreamFailed }
        bodyString = try responseText(Data(bodyBytes.prefix(length)), truncated: truncated)
    } else {
        // Delimited by the close alone: complete only if the server really closed.
        guard !connectionLost else { throw ProxyError.upstreamFailed }
        truncated = allowTruncatedTail
        bodyString = try responseText(Data(bodyBytes), truncated: truncated)
    }

    return ProxyUpstreamResponse(status: code, headers: responseHeaders, body: bodyString, truncated: truncated)
}

// MARK: - Ordered check pipeline
//
// The 7 request-shape/SSRF checks below are order-sensitive (ProxyHandlerTests
// has a test for the order): glob-matching the URL must run before secret
// substitution (Defense 4 vs 5a — otherwise a widget could smuggle a
// forbidden host past the allowlist via a secret value), and DNS must
// resolve exactly once with the result reused for the fetch (Defense 7 —
// re-resolving would reopen the TOCTOU DNS-rebinding window). Encoding the
// checks as an explicit ordered array — instead of a linear chain of guard
// statements — makes that order data: `checkPipelineOrderMatchesCanonicalSequence`
// in ProxyHandlerTests asserts the array itself, so an accidental reorder of
// the literal fails a test directly, not just the two specific regressions
// (`secretInUrlGlobCheckedBeforeResolution`, `ssrfDNSResolvedOnceAndFetchUsesIPNotHostname`)
// that already existed. The fetch and response-formatting steps (Defense 8-9)
// aren't order-sensitive against each other, so they stay as plain code
// after the pipeline runs.

// Pipeline steps don't return pass/fail: they throw an `HTTPRejection` (defined in
// InstallationAuthorization.swift) with a specific status and message, or let a lower-level
// throw propagate to be caught and re-mapped.

/// Threaded through the pipeline; each step reads what earlier steps set and
/// fills in its own fields. Force-unwrapped fields are only ever read after
/// the step that sets them has run — a step reading one out of order crashes
/// immediately in any test that exercises it, which is a stronger signal
/// than a silent wrong value would be.
struct ProxyPipelineContext {
    let rawBody: [String: Any]
    let authorization: InstallationAuthorization
    let secretStore: SecretStoring
    /// Set by "installation-gate"; `gate.stillValid()` re-checks after each await.
    var gate: InstallationAuthorization.Gate!
    var entry: WidgetLibraryEntry!
    var capacityLease: ProxyCapacity.Lease?
    var deadline = ContinuousClock.now

    var method = ""
    var widgetId = ""
    var urlStr = ""
    var manifest: WidgetManifest!
    var resolvedUrl = ""
    var resolvedHeaders: [String: String] = [:]
    var hostname = ""
    var pinnedURL: URL!
}

struct ProxyCheckStep {
    let name: String
    let run: @Sendable (ProxyHandler, inout ProxyPipelineContext) async throws -> Void
}

// MARK: - ProxyHandler

public final class ProxyHandler: Sendable {
    public typealias Fetch = @Sendable (ProxyUpstreamRequest) async throws -> ProxyUpstreamResponse
    /// Resolves a hostname to one or more IP strings; throws on failure.
    public typealias DNSResolver = @Sendable (String) throws -> [String]

    let fetch: Fetch
    let dnsResolver: DNSResolver
    // DaemonServer owns one handler shared by every installation and request.
    private let capacity = ProxyCapacity()
    private let nat64 = NAT64Cache()
    let requestTimeout: Double

    public init(
        fetch: @escaping Fetch = ProxyHandler.nwConnectionFetch,
        dnsResolver: @escaping DNSResolver = ProxyHandler.systemDNSResolver,
        requestTimeout: Double = 10
    ) {
        self.fetch = fetch
        self.dnsResolver = dnsResolver
        self.requestTimeout = min(10, max(0.001, requestTimeout))
    }

    // MARK: - Security constants

    static let allowedMethods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]

    // "expect" is here because the upstream client does not do 100-continue.
    static let blockedHeaders: Set<String> = [
        "host", "cookie", "set-cookie", "authorization",
        "proxy-authorization", "proxy-connection",
        "x-forwarded-for", "x-forwarded-host", "x-forwarded-proto",
        "x-real-ip", "forwarded",
        "connection", "keep-alive", "transfer-encoding", "te", "upgrade",
        "x-admin-token", "expect"
    ]

    // RFC 9110 §5.6.2 token characters, ASCII only.
    private static let tokenChars = Set("!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
    private static let maxHeaderCount = 64
    private static let maxHeaderBytes = 16 * 1024

    /// Rejects CTLs (incl. CR, LF, NUL, DEL) except HTAB.
    private static func isValidHeaderValue(_ v: String) -> Bool {
        v.unicodeScalars.allSatisfy { s in s.value == 0x09 || (s.value >= 0x20 && s.value != 0x7F) }
    }

    private static let droppedResponseHeaders: Set<String> = [
        "set-cookie", "set-cookie2", "connection", "keep-alive", "proxy-authenticate",
        "proxy-connection", "trailer", "transfer-encoding", "upgrade", "te",
    ]

    /// Upstream cookies and hop-by-hop headers never reach widget JavaScript.
    static func sanitizedResponseHeaders(_ h: [String: String]) -> [String: String] {
        h.filter { !droppedResponseHeaders.contains($0.key.lowercased()) }
    }

    // Unreserved chars (RFC 3986 §2.3) — encodeURIComponent equivalent for URL secret injection.
    private static let urlEncSafe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.!~*'()"))
    /// A declared secret the owner has not set. The request fails before any network call: an
    /// empty credential sent upstream is never what the owner intended and tells the provider
    /// something about the request shape. (A secret set to the empty string is "set".)
    private static let secretNotSet = HTTPRejection(HTTPStatusCode(412, phrase: "Precondition Failed"), "secret not set")
    // Matches {{secret:KEY}} anywhere in a string; group 1 = KEY
    private static let inlineSecretRe = try! NSRegularExpression(pattern: #"\{\{secret:([^}]+)\}\}"#)
    // Matches {{secret:KEY}} as the ENTIRE header value; group 1 = KEY
    private static let fullSecretRe   = try! NSRegularExpression(pattern: #"^\{\{secret:([^}]+)\}\}$"#)

    // MARK: - Ordered check pipeline (see the type declarations above)

    static let checkPipeline: [ProxyCheckStep] = [
        ProxyCheckStep(name: "method") { _, ctx in
            let rawMethod: String
            switch ctx.rawBody["method"] {
            case nil:              rawMethod = "GET"
            case let s as String:  rawMethod = s
            default:               throw HTTPRejection(.badRequest, "invalid HTTP method")
            }
            guard ProxyHandler.allowedMethods.contains(rawMethod.uppercased()) else {
                throw HTTPRejection(.badRequest, "invalid HTTP method")
            }
            ctx.method = rawMethod.uppercased()
        },

        ProxyCheckStep(name: "widgetId-charset") { _, ctx in
            guard let widgetId = ctx.rawBody["widgetId"] as? String, Identifier.isValid(widgetId, as: .widgetID) else {
                throw HTTPRejection(.badRequest, "invalid widgetId")
            }
            ctx.widgetId = widgetId
        },

        ProxyCheckStep(name: "url-scheme") { _, ctx in
            guard let urlStr = ctx.rawBody["url"] as? String, urlStr.hasPrefix("https://") else {
                throw HTTPRejection(.badRequest, "url must be an https:// string")
            }
            ctx.urlStr = urlStr
        },

        // One decision: the widget exists (404), the caller named its current installation
        // (409), and a user widget is approved (403) — captured as a gate that is re-checked
        // after each await (InstallationAuthorization.Gate).
        ProxyCheckStep(name: "installation-gate") { _, ctx in
            ctx.gate = try ctx.authorization.gate(
                ctx.widgetId, installation: ctx.rawBody["installationID"] as? String)
            ctx.entry = ctx.gate.entry
            ctx.manifest = ctx.gate.entry.manifest
        },

        // Glob-match the PLACEHOLDER url — before secret substitution. Must stay
        // before "resolve-secrets-in-url": matching the resolved (post-substitution)
        // URL instead would let a secret value smuggle a forbidden host past the
        // allowlist. Regression-tested directly: secretInUrlGlobCheckedBeforeResolution.
        ProxyCheckStep(name: "glob-allowlist") { _, ctx in
            guard ctx.manifest.permissions.proxy.contains(where: { proxyURLAllowed($0, ctx.urlStr) }) else {
                throw HTTPRejection(.forbidden, "proxy request not permitted")
            }
        },

        ProxyCheckStep(name: "resolve-secrets-in-url") { handler, ctx in
            do {
                let (url, keys, store, namespace) = (ctx.urlStr, ctx.manifest.permissions.secrets, ctx.secretStore, ctx.entry.secretNamespace)
                ctx.resolvedUrl = try await offPoolThrowing(on: keychainQueue) {
                    try handler.resolveSecrets(in: url, allowedKeys: keys, store: store, widgetId: namespace)
                }
            } catch let rejection as HTTPRejection {
                throw rejection
            } catch {
                throw HTTPRejection(.forbidden, "proxy request not permitted")
            }
        },

        ProxyCheckStep(name: "resolve-headers") { handler, ctx in
            // Cast handles both Swift-native [String: String] (tests) and NSDictionary (JSONSerialization).
            let inHeaders: [String: String] = {
                guard let h = ctx.rawBody["headers"] else { return [:] }
                if let d = h as? [String: String] { return d }
                if let d = h as? NSDictionary {
                    return d.reduce(into: [:]) { r, pair in
                        if let k = pair.key as? String, let v = pair.value as? String { r[k] = v }
                    }
                }
                return [:]
            }()
            do {
                let (keys, store, namespace) = (ctx.manifest.permissions.secrets, ctx.secretStore, ctx.entry.secretNamespace)
                ctx.resolvedHeaders = try await offPoolThrowing(on: keychainQueue) {
                    try handler.resolveHeaders(inHeaders, allowedKeys: keys, store: store, widgetId: namespace)
                }
            } catch let rejection as HTTPRejection {
                throw rejection
            } catch {
                throw HTTPRejection(.forbidden, "proxy request not permitted")
            }
        },

        // SSRF — resolve DNS ONCE, reject private IPs, pin a public IP. Eliminates
        // DNS rebinding between the check and the fetch.
        // Tested directly: ssrfDNSResolvedOnceAndFetchUsesIPNotHostname.
        ProxyCheckStep(name: "ssrf-dns-pin") { handler, ctx in
            guard let parsedURL = URL(string: ctx.resolvedUrl), let rawHost = parsedURL.host else {
                throw HTTPRejection(.badRequest, "url must be an https:// string")
            }
            // URL.host strips IPv6 brackets already on most platforms; guard handles the edge case
            let hostname = rawHost.hasPrefix("[") ? String(rawHost.dropFirst().dropLast()) : rawHost

            // Block internal names and numeric IPv4 literals (decimal/hex) and bare :: before DNS — no resolver needed
            if isInternalProxyHost(hostname) {
                throw HTTPRejection(.forbidden, "requests to internal hosts or network addresses are not allowed")
            }

            let resolvedIPs: [String]
            do {
                resolvedIPs = try await handler.resolveOffPool(hostname, lease: ctx.capacityLease!, deadline: ctx.deadline)
            } catch {
                throw HTTPRejection(.forbidden, "DNS resolution failed")
            }
            if resolvedIPs.contains(where: { isPrivateIP($0) }) {
                throw HTTPRejection(.forbidden, "requests to internal network addresses are not allowed")
            }
            if resolvedIPs.contains(where: { $0.contains(":") }) {
                let networks = await handler.currentNAT64Networks(lease: ctx.capacityLease!, deadline: ctx.deadline)
                if resolvedIPs.contains(where: { ip in networks.contains { $0.isPrivate(ip) } }) {
                    throw HTTPRejection(.forbidden, "requests to internal network addresses are not allowed")
                }
            }
            guard let pinnedIP = resolvedIPs.first(where: { !isPrivateIP($0) }) else {
                throw HTTPRejection(.forbidden, "requests to internal network addresses are not allowed")
            }

            // Rewrite URL host to pinned IP so the connection goes to this address, not a re-resolved one.
            guard let pinnedURL = proxyPinnedURL(replacingHostOf: parsedURL, with: pinnedIP) else {
                throw HTTPRejection(.badRequest, "url must be an https:// string")
            }

            ctx.hostname = hostname
            ctx.pinnedURL = pinnedURL
            // Inject Host header for correct virtual-host routing; widget Host header already stripped above
            // (RFC 9110 §7.2: a port other than the scheme's default is part of it).
            ctx.resolvedHeaders["Host"] = parsedURL.port.map { $0 == 443 ? hostname : "\(hostname):\($0)" } ?? hostname
        },
    ]

    // MARK: - Route handler

    /// Runs the (blocking) `getaddrinfo`-based resolver off the Swift-concurrency
    /// cooperative pool. Called directly inside an async route handler,
    /// `dnsResolver` would stall a cooperative thread for the whole resolve;
    /// several concurrent proxy calls with slow DNS could starve every route
    /// (shared pool). Same resolver, same result/error — only the thread differs,
    /// so the downstream SSRF checks are unchanged.
    private func resolveOffPool(_ hostname: String, lease: ProxyCapacity.Lease,
                                deadline: ContinuousClock.Instant) async throws -> [String] {
        let resolver = dnsResolver
        let pending = ProxyDNSResult()
        return try await Self.withProxyDeadline(deadline) {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    guard pending.install(continuation) else { return }
                    DispatchQueue.global(qos: .utility).async {
                        // Blocking getaddrinfo cannot be canceled. Its request slot stays held
                        // until it really exits, even after its caller times out or disconnects.
                        withExtendedLifetime(lease) {
                            pending.finish(Result { try resolver(hostname) })
                        }
                    }
                }
            } onCancel: { pending.finish(.failure(CancellationError())) }
        }
    }

    /// A network may translate IPv4 under an IPv6 prefix of its own, which nothing in the address shows.
    /// Asking for this name, whose IPv4 addresses are fixed, reveals the prefix (RFC 7050).
    ///
    /// An answer, or none within a second, counts for a minute: a network whose DNS never answers this
    /// name must not slow every request or use up the request slots. No answer means no such prefix is
    /// known, and the request goes on with the fixed checks. A prefix announced only by the router is not
    /// seen, and for up to a minute after the Mac changes networks the old answer still applies.
    private func currentNAT64Networks(lease: ProxyCapacity.Lease, deadline: ContinuousClock.Instant) async -> [NAT64Network] {
        if let known = nat64.value { return known }
        let limit = ContinuousClock.now + .seconds(1)
        do {
            let networks = nat64Networks(in: try await resolveOffPool("ipv4only.arpa", lease: lease, deadline: min(deadline, limit)))
            nat64.store(networks)
            return networks
        } catch {
            // A widget can arrange a request with hardly any time left, or cancel it. That says nothing
            // about the network, so only a question that had its full second may count as unanswered.
            if limit <= deadline, !Task.isCancelled { nat64.storeUnanswered() }
            return nat64.value ?? []
        }
    }

    /// Called from DaemonServer's POST /api/proxy route with the decoded JSON body.
    func handle(
        _ body: [String: Any],
        widgetLibrary: WidgetLibrary,
        secretStore: SecretStoring,
        approvalStore: WidgetApprovalStore? = nil
    ) async -> HTTPResponse {
        func err(_ code: HTTPStatusCode, _ msg: String) -> HTTPResponse {
            let d = (try? JSONSerialization.data(withJSONObject: ["error": msg])) ?? Data()
            return HTTPResponse(statusCode: code, headers: [.contentType: "application/json"], body: d)
        }

        // No approval store means nothing is approved: an empty in-memory store (no file) says so.
        // ponytail: `WidgetApprovalStore(url: nil)` has nothing to read, so it cannot throw.
        let authorization = InstallationAuthorization(
            library: widgetLibrary, approvals: approvalStore ?? (try! WidgetApprovalStore()), secrets: secretStore)
        var ctx = ProxyPipelineContext(rawBody: body, authorization: authorization, secretStore: secretStore)
        ctx.deadline = .now.advanced(by: .seconds(requestTimeout))
        defer { withExtendedLifetime(ctx.capacityLease) {} }
        do {
            for step in Self.checkPipeline {
                try Task.checkCancellation()
                guard ContinuousClock.now < ctx.deadline else { throw ProxyError.upstreamFailed }
                try await step.run(self, &ctx)
                if step.name == "installation-gate" {
                    guard let lease = capacity.acquire(widgetID: ctx.widgetId,
                                                       installationID: ctx.entry.installationID) else {
                        throw HTTPRejection(.tooManyRequests, "proxy capacity exhausted")
                    }
                    ctx.capacityLease = lease
                }
            }
        } catch let rejection as HTTPRejection {
            return err(rejection.status, rejection.message)
        } catch {
            return err(.badRequest, "invalid request")
        }
        func authorizationFailure() -> HTTPResponse? {
            do { try ctx.gate.stillValid(); return nil } catch { return HTTPRejection.response(for: error) }
        }
        // DNS yielded execution. Revalidate before sending any substituted secrets.
        if let failure = authorizationFailure() { return failure }
        let method = ctx.method, resolvedHeaders = ctx.resolvedHeaders
        let pinnedURL = ctx.pinnedURL!, hostname = ctx.hostname

        // Upstream body: strings go verbatim (fetch semantics); objects/arrays are
        // JSON-encoded. NSJSONSerialization raises an uncatchable ObjC exception on
        // scalar top-level values, so validate before encoding.
        let upstreamBodyData: Data?
        switch body["body"] {
        case nil, is NSNull:
            upstreamBodyData = nil
        case let s as String:
            upstreamBodyData = Data(s.utf8)
        case let v? where JSONSerialization.isValidJSONObject(v):
            upstreamBodyData = try? JSONSerialization.data(withJSONObject: v)
        default:
            return err(.badRequest, "invalid request body")
        }

        // Defense 8 + 9: fetch with 10s timeout, no redirects, 1 MB cap (all in urlSessionFetch)
        let upstream: ProxyUpstreamResponse
        do {
            let request = ProxyUpstreamRequest(url: pinnedURL, method: method,
                headers: resolvedHeaders, body: upstreamBodyData, pinnedHostname: hostname)
            upstream = try await Self.withProxyDeadline(ctx.deadline) { [fetch] in
                try Task.checkCancellation()
                return try await fetch(request)
            }
        } catch ProxyError.responseNotText {
            return err(.badGateway, "upstream response is not UTF-8 text")
        } catch {
            return err(.badGateway, "upstream request failed")
        }

        if let failure = authorizationFailure() { return failure }

        // Defense 9: return {status, headers, body, truncated}
        let out: [String: Any] = ["status": upstream.status, "body": upstream.body, "truncated": upstream.truncated,
                                   "headers": Self.sanitizedResponseHeaders(upstream.headers)]
        let responseData = (try? JSONSerialization.data(withJSONObject: out)) ?? Data()
        return HTTPResponse(statusCode: .ok, headers: [.contentType: "application/json"], body: responseData)
    }

    // MARK: - Private helpers

    /// Replaces every {{secret:KEY}} in `text`; throws if any KEY is invalid or not in allowedKeys.
    private func resolveSecrets(
        in text: String,
        allowedKeys: [String],
        store: SecretStoring,
        widgetId: String
    ) throws -> String {
        let ns = text as NSString
        let full = NSRange(0..<ns.length)
        let matches = Self.inlineSecretRe.matches(in: text, range: full)
        guard !matches.isEmpty else { return text }
        var parts: [String] = []
        var cursor = 0
        for m in matches {
            parts.append(ns.substring(with: NSRange(location: cursor,
                                                     length: m.range.location - cursor)))
            let key = ns.substring(with: m.range(at: 1))
            guard Identifier.isValid(key, as: .secretKey),
                  allowedKeys.contains(key) else {
                throw ProxyError.upstreamFailed
            }
            guard let raw = store.get(widgetId: widgetId, key: key) else { throw Self.secretNotSet }
            // ponytail: encodeURIComponent equivalent.
            // .urlQueryAllowed leaves '/', '@', '?' unencoded; restrict to unreserved chars (RFC 3986 §2.3).
            // Header path uses raw value (see resolveHeaders); only URL injection encodes.
            guard let encoded = raw.addingPercentEncoding(withAllowedCharacters: Self.urlEncSafe) else {
                throw ProxyError.upstreamFailed
            }
            parts.append(encoded)
            cursor = m.range.location + m.range.length
        }
        parts.append(ns.substring(from: cursor))
        return parts.joined()
    }

    /// Strips blocked headers, rejects CRLF, resolves whole-value {{secret:KEY}} placeholders.
    private func resolveHeaders(
        _ headers: [String: String],
        allowedKeys: [String],
        store: SecretStoring,
        widgetId: String
    ) throws -> [String: String] {
        var result: [String: String] = [:]
        var seen: Set<String> = []
        guard headers.count <= Self.maxHeaderCount,
              headers.reduce(0, { $0 + $1.key.utf8.count + $1.value.utf8.count }) <= Self.maxHeaderBytes else {
            throw ProxyError.upstreamFailed
        }
        for (k, v) in headers {
            // Defense 6a: names must be RFC 9110 tokens (rejects CR/LF, spaces, tabs,
            // empty); values reject CTLs except HTAB. Case-variant duplicates rejected.
            guard !k.isEmpty, k.allSatisfy({ Self.tokenChars.contains($0) }),
                  Self.isValidHeaderValue(v), seen.insert(k.lowercased()).inserted else {
                throw ProxyError.upstreamFailed
            }
            // Defense 6b: strip blocked headers (case-insensitive)
            guard !Self.blockedHeaders.contains(k.lowercased()) else { continue }
            // Defense 5: whole-value secret placeholder only
            let nsv = v as NSString
            if let m = Self.fullSecretRe.firstMatch(in: v, range: NSRange(0..<nsv.length)) {
                let key = nsv.substring(with: m.range(at: 1))
                guard Identifier.isValid(key, as: .secretKey),
                      allowedKeys.contains(key) else {
                    throw ProxyError.upstreamFailed
                }
                // Reject CRLF in the resolved secret value (the placeholder-text check above
                // only guards the raw header value before resolution, not the secret's content).
                guard let resolved = store.get(widgetId: widgetId, key: key) else { throw Self.secretNotSet }
                guard Self.isValidHeaderValue(resolved) else {
                    throw ProxyError.upstreamFailed
                }
                result[k] = resolved
            } else {
                result[k] = v
            }
        }
        return result
    }


    // MARK: - Production fetch: NWConnection with explicit SNI (Cloudflare-compatible)

    // MARK: - ResumeOnce guard
}

/// Guards a CheckedContinuation so only the first resume wins; all subsequent calls are no-ops.
/// CheckedContinuation double-resume is a hard trap ("SWIFT TASK CONTINUATION MISUSE"), so this
/// guard is what prevents daemon crashes when a timeout race fires as a completion arrives.
// ponytail: NSLock + Optional nil-out is the minimum correct pattern here; no atomics needed.
final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Error>?

    init(_ cont: CheckedContinuation<T, Error>) { self.cont = cont }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        let c = cont; cont = nil
        lock.unlock()
        c?.resume(with: result)
    }
}

extension ProxyHandler {
    /// NWConnection-backed upstream fetch — the production default.
    ///
    /// Security properties:
    /// - Connects to the pre-vetted `pinnedIP` from `req.url.host`; no re-resolution.
    /// - Sends explicit SNI = `req.pinnedHostname` via `sec_protocol_options_set_tls_server_name`,
    ///   satisfying Cloudflare and other CDN hosts that require SNI (RFC 6066 forbids SNI for IP
    ///   literals, so a URLSession connecting to an IP-literal URL would send no SNI).
    /// - Cert validated against the original hostname (not the IP), via `sec_protocol_options_set_verify_block`.
    /// - ALPN pinned to http/1.1 — the request/response framing below is hand-rolled HTTP/1.1;
    ///   an unpinned ALPN can negotiate h2 with a CDN and silently break the wire format.
    /// - Redirects NOT followed: a 3xx is returned as-is.
    /// - 1 MB body cap + 10 s wall-clock deadline.
    public static let nwConnectionFetch: Fetch = { req in
        let maxBytes = 1_048_576
        guard let hostname = req.pinnedHostname, let pinnedIP = req.url.host else {
            throw ProxyError.upstreamFailed
        }
        // UInt16(exactly:) — an out-of-range port must throw, never trap.
        let port: NWEndpoint.Port
        if let raw = req.url.port {
            guard let p = UInt16(exactly: raw).flatMap({ NWEndpoint.Port(rawValue: $0) }) else {
                throw ProxyError.upstreamFailed
            }
            port = p
        } else {
            port = .https
        }
        return try await withProxyTimeout(10) {
            try await nwFetch(
                pinnedIP: pinnedIP, hostname: hostname, port: port,
                req: req, maxBytes: maxBytes)
        }
    }

    private static func withProxyDeadline<T: Sendable>(
        _ deadline: ContinuousClock.Instant,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw ProxyError.upstreamFailed }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw ProxyError.upstreamFailed
            }
            defer { group.cancelAll() }
            let value = try await group.next()!
            // The sleeper can wake late, so the clock decides, not the race.
            guard ContinuousClock.now < deadline else { throw ProxyError.upstreamFailed }
            return value
        }
    }

    /// 10-second deadline via task-group race: first child wins, other is cancelled.
    private static func withProxyTimeout<T: Sendable>(
        _ seconds: Double,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw ProxyError.upstreamFailed
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private static func nwFetch(
        pinnedIP: String, hostname: String,
        port: NWEndpoint.Port,
        req: ProxyUpstreamRequest,
        maxBytes: Int
    ) async throws -> ProxyUpstreamResponse {
        // TLS options: explicit SNI + custom verify block that validates cert against hostname
        let tlsOpts = NWProtocolTLS.Options()
        // SNI — must be set before connection starts; hostname is a value-type capture, safe across threads
        sec_protocol_options_set_tls_server_name(tlsOpts.securityProtocolOptions, hostname)
        // Pin ALPN to http/1.1 — buildHTTPRequest/parseHTTPResponse below speak raw HTTP/1.1
        // wire format. Without this, ALPN is unrestricted and a CDN that offers h2 (Akamai,
        // Cloudflare, etc.) can nondeterministically negotiate HTTP/2 on the TLS handshake;
        // the server then receives a text HTTP/1.1 request line where it expects binary h2
        // framing and resets the connection — surfacing as an intermittent upstream failure.
        sec_protocol_options_add_tls_application_protocol(tlsOpts.securityProtocolOptions, "http/1.1")
        sec_protocol_options_set_verify_block(
            tlsOpts.securityProtocolOptions,
            { _, trustRef, complete in
                // Validate the server cert against the ORIGINAL hostname, not the pinned IP.
                // Without this, cert validation would fail for hostname certs presented by CDN edge nodes.
                let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
                let policy = SecPolicyCreateSSL(true, hostname as CFString)
                SecTrustSetPolicies(trust, [policy] as CFArray)
                var cfErr: CFError?
                complete(SecTrustEvaluateWithError(trust, &cfErr))
            },
            .global()
        )

        // Serial queue for state-handler calls — avoids concurrent mutation of captured state
        let nwQueue = DispatchQueue(label: "com.vardek.proxy.nw", qos: .userInitiated)
        let connection = NWConnection(
            host: NWEndpoint.Host(pinnedIP),
            port: port,
            using: NWParameters(tls: tlsOpts, tcp: NWProtocolTCP.Options()))

        // CONNECT — wait for .ready; cancel on task cancellation.
        // ResumeOnce ensures that if the timeout race fires a cancellation while the state
        // handler is mid-flight (or vice-versa), only the first resume reaches the
        // continuation — preventing the "SWIFT TASK CONTINUATION MISUSE" trap.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let once = ResumeOnce(cont)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.stateUpdateHandler = nil
                        once.resume(with: .success(()))
                    case .failed(let e):
                        connection.stateUpdateHandler = nil
                        once.resume(with: .failure(e))
                    case .cancelled:
                        connection.stateUpdateHandler = nil
                        once.resume(with: .failure(CancellationError()))
                    default: break
                    }
                }
                connection.start(queue: nwQueue)
            }
        } onCancel: { connection.cancel() }

        defer { connection.cancel() }

        // SEND HTTP/1.1 request
        let reqBytes = try buildHTTPRequest(req)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let once = ResumeOnce(cont)
                connection.send(content: reqBytes, completion: .contentProcessed { err in
                    if let err { once.resume(with: .failure(err)) }
                    else { once.resume(with: .success(())) }
                })
            }
        } onCancel: { connection.cancel() }

        // RECEIVE — read until server closes connection (Connection: close)
        var accumulated = Data()
        var wasTruncated = false
        var connectionLost = false
        readLoop: while true {
            do {
                let (chunk, isComplete): (Data?, Bool) = try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { cont in
                        let once = ResumeOnce(cont)
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
                            data, _, complete, error in
                            if let error { once.resume(with: .failure(error)) }
                            else { once.resume(with: .success((data, complete))) }
                        }
                    }
                } onCancel: { connection.cancel() }
                if let chunk { accumulated.append(chunk) }
                // Hit the size cap — stop reading and hand parseHTTPResponse/decodeChunked
                // whatever arrived so far; both tolerate a truncated tail. This must not
                // fall into the catch below, which is for connection-level errors only.
                if accumulated.count > maxBytes { wasTruncated = true; break readLoop }
                if isComplete { break readLoop }
            } catch is CancellationError { throw CancellationError() }
            catch {
                // Remote dropped the connection (ECONNRESET etc.). Some servers do that after a
                // complete response, so the framing decides whether everything arrived.
                connectionLost = true
                break readLoop
            }
        }

        return try parseHTTPResponse(accumulated, allowTruncatedTail: wasTruncated,
                                     connectionLost: connectionLost, method: req.method)
    }

    // MARK: - Production DNS resolver via getaddrinfo

    public static let systemDNSResolver: DNSResolver = { hostname in
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostname, nil, &hints, &res) == 0, let head = res else {
            throw ProxyError.dnsResolutionFailed
        }
        defer { freeaddrinfo(head) }
        var ips: [String] = []
        var ptr: UnsafeMutablePointer<addrinfo>? = head
        while let ai = ptr {
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if let sa = ai.pointee.ai_addr {
                switch Int32(ai.pointee.ai_family) {
                case AF_INET:
                    sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                        var a = p.pointee.sin_addr
                        inet_ntop(AF_INET, &a, &buf, socklen_t(INET6_ADDRSTRLEN))
                    }
                case AF_INET6:
                    sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                        var a = p.pointee.sin6_addr
                        inet_ntop(AF_INET6, &a, &buf, socklen_t(INET6_ADDRSTRLEN))
                    }
                default: break
                }
            }
            if buf[0] != 0, let ip = String(validatingCChars: buf) { ips.append(ip) }
            ptr = ai.pointee.ai_next
        }
        if ips.isEmpty { throw ProxyError.dnsResolutionFailed }
        return ips
    }
}
