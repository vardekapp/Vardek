import Foundation

/// Manual update check against the public releases repo (vardekapp/Vardek).
/// No polling, no background timer — a check only happens when the user asks
/// for one (Admin "Check for Updates" button, or the menu item that opens
/// Admin to the System tab). The user decides install vs. ignore; this type
/// never downloads or installs anything, it only reports what's available.
public final class UpdateChecker: @unchecked Sendable {
    public enum State: String, Encodable { case upToDate, updateAvailable, failed }

    public struct Result: Encodable, Equatable {
        public let currentVersion: String
        public let state: State
        public var available: Bool { state == .updateAvailable }
        public let errorCode: String?

        private enum CodingKeys: String, CodingKey {
            case currentVersion, state, available, errorCode, latestVersion, notes, releaseURL
        }
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(currentVersion, forKey: .currentVersion)
            try container.encode(state, forKey: .state)
            try container.encode(available, forKey: .available)
            try container.encodeIfPresent(errorCode, forKey: .errorCode)
            try container.encodeIfPresent(latestVersion, forKey: .latestVersion)
            try container.encodeIfPresent(notes, forKey: .notes)
            try container.encodeIfPresent(releaseURL, forKey: .releaseURL)
        }
        public let latestVersion: String?
        public let notes: String?
        public let releaseURL: String?
    }

    private let currentVersion: String
    private let fetchLatestRelease: @Sendable () async -> (version: String, notes: String, url: String)?

    public init(currentVersion: String,
                fetchLatestRelease: (@Sendable () async -> (version: String, notes: String, url: String)?)? = nil) {
        self.currentVersion = currentVersion
        self.fetchLatestRelease = fetchLatestRelease ?? { await Self.fetchFromGitHub() }
    }

    /// Inject raw HTTP results for deterministic failure tests without network access.
    public convenience init(currentVersion: String,
                            fetchHTTP: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.init(currentVersion: currentVersion, fetchLatestRelease: { await Self.fetchFromGitHub(fetchHTTP: fetchHTTP) })
    }

    public func check() async -> Result {
        guard Self.parts(currentVersion) != nil, let latest = await fetchLatestRelease(),
              Self.parts(latest.version) != nil, Self.validReleaseURL(latest.url) else {
            return Result(currentVersion: currentVersion, state: .failed, errorCode: "checkFailed",
                          latestVersion: nil, notes: nil, releaseURL: nil)
        }
        let isNewer = Self.isNewer(latest.version, than: currentVersion)
        return Result(currentVersion: currentVersion, state: isNewer ? .updateAvailable : .upToDate, errorCode: nil,
                      latestVersion: isNewer ? latest.version : nil,
                      notes: isNewer ? latest.notes : nil,
                      releaseURL: isNewer ? latest.url : nil)
    }

    private static func parts(_ value: String) -> [Int]? {
        guard value.utf8.count <= 64 else { return nil }
        let stripped = value.hasPrefix("v") ? String(value.dropFirst()) : value
        let components = stripped.split(separator: ".", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let numbers = components.compactMap { Int($0) }
        return numbers.count == components.count ? numbers : nil
    }

    static func validReleaseURL(_ value: String) -> Bool {
        guard value.utf8.count <= 2048, value.utf8.allSatisfy({ (33...126).contains($0) }),
              value.range(of: #"^https://github\.com/vardekapp/Vardek/releases/(latest|tag/[A-Za-z0-9._-]+)$"#, options: .regularExpression) != nil else { return false }
        return !value.contains("\n") && !value.contains("\r")
    }

    /// Numeric version comparison; callers must distinguish invalid data from success.
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let a = parts(candidate), let b = parts(current) else { return false }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    static let maxResponseBytes = 256 * 1024
    static let maxNotesCharacters = 8 * 1024

    static func allowsRedirect(to url: URL?) -> Bool {
        url?.scheme == "https" && url?.host?.lowercased() == "api.github.com"
    }

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            UpdateChecker.allowsRedirect(to: request.url) ? request : nil
        }
    }

    /// Ephemeral (no shared cookies/cache), 10 s for the whole transfer — not an
    /// idle timeout — and redirects only within api.github.com.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 10
        return URLSession(configuration: configuration, delegate: RedirectGuard(), delegateQueue: nil)
    }()

    private static func fetchFromGitHub(fetchHTTP: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await session.data(for: $0) }) async -> (version: String, notes: String, url: String)? {
        guard let url = URL(string: "https://api.github.com/repos/vardekapp/Vardek/releases/latest") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Vardek-update-check", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10
        guard let (data, response) = try? await fetchHTTP(request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count <= maxResponseBytes,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let htmlURL = json["html_url"] as? String else { return nil }
        let notes = String(((json["body"] as? String) ?? "").prefix(maxNotesCharacters))
        return (tag, notes, htmlURL)
    }
}
