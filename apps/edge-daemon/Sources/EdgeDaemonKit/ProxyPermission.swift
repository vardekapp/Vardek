import Foundation

/// Validates a manifest HTTPS origin and path glob before it can enter CSP.
/// The original glob remains unchanged for the proxy's full-URL allowlist.
struct ProxyPermission {
    let origin: String

    init?(_ pattern: String) {
        guard pattern.hasPrefix("https://"),
              pattern.unicodeScalars.allSatisfy({ (33...126).contains($0.value) }),
              !pattern.contains(where: { "\\;#\"'<>".contains($0) }) else { return nil }
        let rest = pattern.dropFirst(8)
        let authority = String(rest.prefix { $0 != "/" })
        guard !authority.isEmpty else { return nil }
        // Names only. An IP literal, a single-label or local-only name, or a wildcard over a
        // whole TLD would reach the widget's CSP (images, styles, fonts), which WebKit loads
        // directly, outside the proxy's SSRF checks.
        guard !authority.hasPrefix("[") else { return nil }
        let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        let host = String(parts[0])
        let port: String? = parts.count == 2 ? String(parts[1]) : nil
        let domain = host.hasPrefix("*.") ? String(host.dropFirst(2)) : host
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        let alphanumeric = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        guard domain.count <= 253, labels.count >= 2,
              labels.allSatisfy({ label in
                  !label.isEmpty && label.count <= 63
                      && alphanumeric.contains(label.first!) && alphanumeric.contains(label.last!)
                      && label.allSatisfy { alphanumeric.contains($0) || $0 == "-" }
              }),
              let tld = labels.last?.lowercased(),
              !tld.allSatisfy({ $0 >= "0" && $0 <= "9" }),   // dotted/decimal IPv4 forms
              tld != "local", tld != "localhost" else { return nil }
        if let port {
            guard !port.isEmpty, port.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let number = Int(port), (1...65535).contains(number) else { return nil }
        }
        origin = "https://\(authority)"
    }
}
