import Foundation

/// How many requests the private session carries at once. The shell and the daemon enforce the
/// same total. Work done for widgets may use only `widgetRequests` of it, so widgets, however
/// busy, always leave slots for the dashboard and Settings: approving, revoking and refreshing.
public enum IPCLimits {
    public static let requests = 40
    public static let widgetRequests = 32
}

public struct IPCRequest: Codable, Sendable {
    public let id: String
    public let operation: String
    public let clientID: String?
    public let method: String?
    public let path: String?
    public let headers: [String: String]?
    public let body: Data?

    public init(id: String, operation: String, clientID: String? = nil, method: String? = nil,
                path: String? = nil, headers: [String: String]? = nil, body: Data? = nil) {
        self.id = id; self.operation = operation; self.clientID = clientID
        self.method = method; self.path = path; self.headers = headers; self.body = body
    }
}

public struct IPCResponse: Codable, Sendable {
    public let id: String
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(id: String, status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.id = id; self.status = status; self.headers = headers; self.body = body
    }
}
