import Foundation

public enum DaemonInfo {
    public static let version = "1.0.0"
    public static let protocolVersion = 1

    public static var arch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    public static var backendName: String {
        #if arch(arm64)
        return "appleSilicon"
        #else
        return "intel"
        #endif
    }

    public static func statusJSON(startedAt: Date, now: Date = Date()) -> Data {
        let object: [String: Any] = [
            "version": version,
            "protocolVersion": protocolVersion,
            "arch": arch,
            "backend": backendName,
            "uptimeSec": Int(now.timeIntervalSince(startedAt)),
        ]
        return try! JSONSerialization.data(withJSONObject: object)
    }
}
