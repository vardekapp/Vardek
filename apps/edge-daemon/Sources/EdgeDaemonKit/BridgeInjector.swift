import Foundation

public enum BridgeInjector {
    public static let scriptTag = "<script src=\"/vardek.js\"></script>"
    public static let icueScriptTag = "<script src=\"/sdk/icue-shim.js\"></script>"

    /// Inserts the bridge script tag(s) right after the first `<head ...>` open tag
    /// (case-insensitive). Without a `<head>`, prepends to the document.
    /// `extraScripts` are appended after the bridge tag in order supplied.
    public static func inject(into html: String, extraScripts: [String] = []) -> String {
        // `<head` followed by whitespace-attrs or an immediate `>`; `[^>]*` cannot
        // cross into `<header>` because that would require matching `er...` after
        // either whitespace or `>`.
        let pattern = "<head(\\s[^>]*)?>"
        let toInject = ([scriptTag] + extraScripts).joined()
        guard let range = html.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else {
            return toInject + html
        }
        var result = html
        result.insert(contentsOf: toInject, at: range.upperBound)
        return result
    }
}
