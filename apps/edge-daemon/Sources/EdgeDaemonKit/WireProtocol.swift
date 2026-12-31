import Foundation

public enum ClientMessage: Equatable {
    case subscribe([String])
    case unsubscribe([String])

    public static func parse(_ text: String) -> ClientMessage? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        switch type {
        case "subscribe":
            guard let channels = object["channels"] as? [String] else { return nil }
            return .subscribe(channels)
        case "unsubscribe":
            guard let channels = object["channels"] as? [String] else { return nil }
            return .unsubscribe(channels)
        default:
            return nil
        }
    }
}

public enum WireFrames {
    public static func hello(channels: [String], arch: String) -> String {
        serialize([
            "type": "hello",
            "protocolVersion": DaemonInfo.protocolVersion,
            "channels": channels,
            "arch": arch,
        ])
    }

    /// `channel` is always a server-controlled constant ("sensors", "config", ...),
    /// never client input — safe to interpolate into the JSON frame directly.
    public static func data(channel: String, payloadJSON: String, ts: Int) -> String {
        "{\"type\":\"data\",\"channel\":\"\(channel)\",\"ts\":\(ts),\"payload\":\(payloadJSON)}"
    }

    public static func error(code: String, message: String) -> String {
        serialize(["type": "error", "code": code, "message": message])
    }

    private static func serialize(_ object: [String: Any]) -> String {
        // Invariant: callers pass only JSON-encodable literals (String/Int/[String]).
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"type":"error","code":"internal","message":"frame serialization failed"}"#
        }
        return text
    }
}
