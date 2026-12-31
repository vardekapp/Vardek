import Foundation
import VardekIPC

/// Document navigation is narrower than the resource policy: only the trusted
/// parent may create a widget document. A widget never initiates navigation.
public struct WidgetNavigationPolicy {
    public let trustedURL: URL
    public let allowWidgets: Bool

    public init(trustedURL: URL, allowWidgets: Bool = true) {
        self.trustedURL = trustedURL
        self.allowWidgets = allowWidgets
    }

    public func isTrusted(_ url: URL?) -> Bool {
        guard let url, var actual = URLComponents(url: url, resolvingAgainstBaseURL: false),
              var expected = URLComponents(url: trustedURL, resolvingAgainstBaseURL: false),
              expected.scheme == "vardek-app", expected.host == "local", expected.port == nil,
              expected.user == nil, expected.password == nil,
              actual.user == nil, actual.password == nil else { return false }
        actual.fragment = nil
        expected.fragment = nil
        return actual == expected
    }

    public func allowsNavigation(destination: URL?, source: URL?, sourceIsMain: Bool, targetIsMain: Bool?) -> Bool {
        guard let targetIsMain else { return false }
        if targetIsMain { return sourceIsMain && isTrusted(destination) }
        return allowWidgets && sourceIsMain && isTrusted(source) && Self.isWidgetURL(destination)
    }

    /// `sourceFrame` is nil when WebKit reports no frame behind the navigation, which is a load the app
    /// started itself (`webView.load`), not a page asking to navigate. The app is the main frame's
    /// parent, so that case is judged as coming from the main frame: it opens the trusted page, and
    /// without a trusted source URL it can never create a widget document.
    public func allowsNavigation(destination: URL?, sourceFrame: (url: URL?, isMain: Bool)?, targetIsMain: Bool?) -> Bool {
        allowsNavigation(destination: destination, source: sourceFrame?.url,
                         sourceIsMain: sourceFrame?.isMain ?? true, targetIsMain: targetIsMain)
    }

    /// What a trusted page may ask the daemon for. Help only reads its own pages, so it gets nothing
    /// else; the dashboard and Settings are judged by the daemon's routes. A new page gets nothing.
    public func allowsTransport(operation: String, method: String?, path: String?) -> Bool {
        switch trustedURL.path {
        case "", "/", "/admin": return true
        case "/docs":
            guard operation == "http", method == "GET", let path else { return false }
            return path == "/api/docs" || path.hasPrefix("/docs-src/")   // the daemon refuses dot segments
        default: return false
        }
    }

    public func allowsResponse(url: URL?, isMain: Bool) -> Bool {
        isMain ? isTrusted(url) : allowWidgets && Self.isWidgetURL(url)
    }

    // The rules live in VardekIPC so the shell and the daemon cannot drift apart.
    public static func validWidgetID(_ value: String) -> Bool {
        Identifier.isValid(value, as: .widgetID)
    }

    public static func validInstallationID(_ value: String) -> Bool {
        Identifier.isValid(value, as: .installationID)
    }

    public static func isWidgetURL(_ url: URL?) -> Bool {
        guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "vardek-widget", parts.host == "local", parts.port == nil,
              parts.user == nil, parts.password == nil, parts.query == nil,
              let path = decodedPathComponents(parts.percentEncodedPath) else { return false }
        guard path.count >= 5, path[0].isEmpty, path[1] == "widgets",
              validWidgetID(path[2]), validInstallationID(path[3]) else { return false }
        return true
    }

    /// Decode each component once, so escaped separators cannot alter routing.
    public static func decodedPathComponents(_ encodedPath: String) -> [String]? {
        let encoded = encodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard encoded.first?.isEmpty == true else { return nil }
        var result = [""]
        for component in encoded.dropFirst() {
            guard let decoded = String(component).removingPercentEncoding,
                  !decoded.isEmpty, decoded != ".", decoded != "..",
                  !decoded.contains("/"), !decoded.contains("\\"), !decoded.contains("%"),
                  !decoded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
            result.append(decoded)
        }
        return result
    }

    public static func externalURL(_ value: String) -> URL? {
        guard value.utf8.count <= 2048, !value.contains("\\"),
              !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
              let parts = URLComponents(string: value), ["http", "https"].contains(parts.scheme ?? ""),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              let url = parts.url else { return nil }
        // Encoded controls are misleading in confirmation UI as well.
        guard !(value.removingPercentEncoding ?? value).unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return url
    }
}
