import Foundation
import FlyingFox
import UniformTypeIdentifiers

/// The trusted UI (dashboard, Admin, Help) read once from the validated
/// resource root. Requests are dictionary lookups: nothing on disk can be
/// swapped in after the signed bundle was checked, and no request path ever
/// becomes a filesystem path (so `..` has nothing to walk).
struct TrustedUIAssets: Sendable {
    static let folders = ["dashboard", "admin", "docs-site", "MD files"]
    let files: [String: Data]   // "admin/index.html", "MD files/Widgets/X.md"

    init(root: URL) {
        var files: [String: Data] = [:]
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        for folder in Self.folders {
            var base = root.appendingPathComponent(folder, isDirectory: true).resolvingSymlinksInPath()
            // A source checkout keeps the Help pages in docs-public; make-app.sh ships them as "MD files".
            if folder == "MD files", !FileManager.default.fileExists(atPath: base.path) {
                base = root.appendingPathComponent("docs-public", isDirectory: true).resolvingSymlinksInPath()
            }
            guard let walk = FileManager.default.enumerator(at: base, includingPropertiesForKeys: keys,
                                                            options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in walk {
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true, values.isSymbolicLink != true,
                      let data = try? Data(contentsOf: url) else { continue }
                let relative = url.resolvingSymlinksInPath().path.dropFirst(base.path.count + 1)
                files[folder + "/" + relative] = data
            }
        }
        self.files = files
    }

    /// Help page names (without `.md`) for `GET /api/docs`.
    var docNames: [String] {
        files.keys.filter { $0.hasPrefix("MD files/") && $0.hasSuffix(".md") }
            .map { String($0.dropFirst("MD files/".count).dropLast(3)) }
            .sorted()
    }

    func response(_ key: String, headers: [HTTPHeader: String] = [:]) -> HTTPResponse {
        guard let data = files[key] else { return HTTPResponse(statusCode: .notFound) }
        var headers = headers
        headers[.contentType] = headers[.contentType] ?? Self.contentType(key)
        return HTTPResponse(statusCode: .ok, headers: HTTPHeaders(headers), body: data)
    }

    /// Serves `<prefix>/<rest>` from `folder/<rest>` (request paths are already decoded).
    func response(for request: HTTPRequest, prefix: String, folder: String) -> HTTPResponse {
        guard request.path.hasPrefix(prefix + "/") else { return HTTPResponse(statusCode: .notFound) }
        return response(folder + "/" + request.path.dropFirst(prefix.count + 1))
    }

    static func contentType(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == "js" { return "application/javascript" }
        if ext == "md" { return "text/markdown; charset=utf-8" }
        return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
    }
}
