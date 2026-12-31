import Foundation
import FlyingFox
import VardekIPC

/// One shell-owned daemon session. No listener or address discovery is involved.
public actor NativeDaemonSession {
    private struct Client {
        let hubID = UUID()
        var frames: [String] = []
        var bytes = 0
        var touched = Date()
    }
    private let handler: any HTTPHandler
    private let hub: SubscriptionHub
    private var clients: [UUID: Client] = [:]
    private var active = true
    private var running = false
    private var requests: [String: Task<Void, Never>] = [:]
    private static let channels: Set<String> = ["sensors", "config", "secrets", "widgets", "helper"]
    private static let maximumBody = 1024 * 1024
    // Base64 expansion must fit inside the 16 MiB wire frame, including JSON.
    private static let maximumResponse = 12 * 1024 * 1024 - 262144

    public init(handler: any HTTPHandler, hub: SubscriptionHub) {
        self.handler = handler; self.hub = hub
    }

    public func handle(_ request: IPCRequest) async -> IPCResponse {
        guard active, !Task.isCancelled else { return IPCResponse(id: request.id, status: 503) }
        guard UUID(uuidString: request.id) != nil, (request.body?.count ?? 0) <= Self.maximumBody else {
            return IPCResponse(id: request.id, status: 400)
        }
        if request.operation == "http" { return await http(request) }
        guard let rawID = request.clientID, let id = UUID(uuidString: rawID),
              request.method == nil, request.path == nil, request.headers == nil else {
            return IPCResponse(id: request.id, status: 400)
        }
        await expireClients()
        guard active else { return IPCResponse(id: request.id, status: 503) }
        switch request.operation {
        case "open":
            guard request.body == nil else { return IPCResponse(id: request.id, status: 400) }
            guard clients[id] == nil else { return IPCResponse(id: request.id, status: 409) }
            guard clients.count < 8 else { return IPCResponse(id: request.id, status: 429) }
            let client = Client()
            clients[id] = client
            enqueue(WireFrames.hello(channels: Self.channels.sorted(), arch: DaemonInfo.arch), for: id)
            await hub.register(client.hubID) { [weak self] frame in await self?.enqueue(frame, for: id, hubID: client.hubID) }
            // EOF or close may have interleaved while registering.
            if !active || clients[id]?.hubID != client.hubID { await hub.unregister(client.hubID) }
            return IPCResponse(id: request.id, status: active ? 204 : 503)
        case "poll":
            guard request.body == nil else { return IPCResponse(id: request.id, status: 400) }
            guard var client = clients[id] else { return IPCResponse(id: request.id, status: 404) }
            let frames = client.frames
            client.frames.removeAll(keepingCapacity: true); client.bytes = 0; client.touched = Date()
            clients[id] = client
            return IPCResponse(id: request.id, status: 200, headers: ["Content-Type": "application/json"],
                               body: (try? JSONEncoder().encode(frames)) ?? Data("[]".utf8))
        case "send":
            guard let client = clients[id] else { return IPCResponse(id: request.id, status: 404) }
            guard let data = request.body, let text = String(data: data, encoding: .utf8),
                  let message = ClientMessage.parse(text) else { return IPCResponse(id: request.id, status: 400) }
            clients[id]?.touched = Date()
            switch message {
            case .subscribe(let channels):
                guard channels.count <= 64 else { return IPCResponse(id: request.id, status: 400) }
                for channel in channels where !Self.channels.contains(channel) {
                    enqueue(WireFrames.error(code: "unknown-channel", message: "Unknown channel"), for: id)
                }
                await hub.subscribe(client.hubID, channels: channels.filter(Self.channels.contains))
            case .unsubscribe(let channels):
                guard channels.count <= 64 else { return IPCResponse(id: request.id, status: 400) }
                await hub.unsubscribe(client.hubID, channels: channels)
            }
            return IPCResponse(id: request.id, status: active ? 204 : 503)
        case "close":
            guard request.body == nil else { return IPCResponse(id: request.id, status: 400) }
            guard let client = clients.removeValue(forKey: id) else { return IPCResponse(id: request.id, status: 404) }
            await hub.unregister(client.hubID)
            return IPCResponse(id: request.id, status: 204)
        default: return IPCResponse(id: request.id, status: 400)
        }
    }

    private func http(_ request: IPCRequest) async -> IPCResponse {
        guard request.clientID == nil, let method = request.method,
              ["GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"].contains(method),
              let path = request.path, path.utf8.count <= 8192, path.hasPrefix("/"), !path.hasPrefix("//"),
              !path.contains("\\"), !path.contains("#"),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let components = URLComponents(string: path), components.scheme == nil, components.host == nil,
              components.percentEncodedPath.hasPrefix("/"),
              (request.headers?.count ?? 0) <= 64 else { return IPCResponse(id: request.id, status: 400) }
        // Routes and file handlers expect a DECODED path, as FlyingFox's HTTP
        // parser produced over TCP ("Vardek%20-%20Welcome.md" → a real filename).
        // Dot segments are refused outright — before or after decoding — so
        // nothing can walk out of a served directory, and decoded control
        // characters and backslashes are refused like raw ones.
        let decodedPath = components.path
        guard !decodedPath.split(separator: "/", omittingEmptySubsequences: false)
                .contains(where: { $0 == "." || $0 == ".." }),
              !decodedPath.contains("\\"),
              !decodedPath.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return IPCResponse(id: request.id, status: 400)
        }
        var headers: [HTTPHeader: String] = [.host: "127.0.0.1:8137", HTTPHeader("Origin"): "http://127.0.0.1:8137"]
        let dropped: Set<String> = ["host", "origin", "cookie", "authorization", "proxy-authorization", "connection", "upgrade", "transfer-encoding", "content-length"]
        for (name, value) in request.headers ?? [:] {
            guard name.utf8.count <= 128, value.utf8.count <= 8192,
                  name.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil,
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                return IPCResponse(id: request.id, status: 400)
            }
            if !dropped.contains(name.lowercased()) { headers[HTTPHeader(name)] = value }
        }
        let query = (components.queryItems ?? []).map { HTTPRequest.QueryItem(name: $0.name, value: $0.value ?? "") }
        let upstream = HTTPRequest(method: HTTPMethod(method), version: .http11, path: decodedPath,
                                   query: query, headers: headers, body: request.body ?? Data())
        do {
            let response = try await handler.handleRequest(upstream)
            guard case .httpBody(let sequence) = response.payload else { return IPCResponse(id: request.id, status: 400) }
            var body = Data()
            for try await chunk in sequence {
                try Task.checkCancellation()
                guard body.count + chunk.count <= Self.maximumResponse else { return IPCResponse(id: request.id, status: 502) }
                body.append(chunk)
            }
            guard active, !Task.isCancelled else { return IPCResponse(id: request.id, status: 503) }
            var output: [String: String] = [:]
            var headerBytes = 0
            for (name, value) in response.headers {
                headerBytes += name.rawValue.utf8.count + value.utf8.count
                guard headerBytes <= 32768 else { return IPCResponse(id: request.id, status: 502) }
                output[name.rawValue] = value
            }
            return IPCResponse(id: request.id, status: response.statusCode.code, headers: output, body: body)
        } catch { return IPCResponse(id: request.id, status: 502) }
    }

    private func enqueue(_ frame: String, for id: UUID, hubID: UUID? = nil) {
        guard active, var client = clients[id], hubID == nil || client.hubID == hubID,
              frame.utf8.count <= Self.maximumBody else { return }
        let bytes = frame.utf8.count
        while !client.frames.isEmpty && (client.frames.count >= 64 || client.bytes + bytes > Self.maximumBody) {
            client.bytes -= client.frames.removeFirst().utf8.count
        }
        client.frames.append(frame); client.bytes += bytes
        clients[id] = client
    }

    private func expireClients() async {
        let expired = clients.filter { Date().timeIntervalSince($0.value.touched) > 60 }
        for id in expired.keys { clients[id] = nil }
        for client in expired.values { await hub.unregister(client.hubID) }
    }

    public func invalidate() async {
        active = false
        let ids = clients.values.map(\.hubID); clients.removeAll()
        for task in requests.values { task.cancel() }
        requests.removeAll()
        for id in ids { await hub.unregister(id) }
    }

    public func run(input: FileHandle, output: FileHandle) async throws {
        guard !running, active else { throw IPCFraming.Failure.invalidLength }
        running = true
        let io = SessionIO(input: input, output: output)
        do {
            while active, let bytes = try await io.read() {
                let request = try JSONDecoder().decode(IPCRequest.self, from: bytes)
                if requests[request.id] != nil {
                    try await io.write(IPCResponse(id: request.id, status: 409))
                } else if requests.count >= IPCLimits.requests {
                    try await io.write(IPCResponse(id: request.id, status: 429))
                } else {
                    requests[request.id] = Task { [weak self] in
                        guard let self else { return }
                        let response = await self.handle(request)
                        await self.finish(response, io: io)
                    }
                }
            }
            io.invalidate()
            await invalidate()
        } catch {
            io.invalidate()
            await invalidate()
            throw error
        }
    }

    private func finish(_ response: IPCResponse, io: SessionIO) async {
        guard active else { return }
        do { try await io.write(response) }
        catch { io.invalidate(); await invalidate() }
        requests[response.id] = nil
    }
}

/// Blocking descriptor IO stays off Swift's cooperative executor. Output writes
/// have one serial owner and remain bounded by `IPCLimits.requests`.
private final class SessionIO: @unchecked Sendable {
    // A close is deferred while a read or write is in flight, so a descriptor number is never reused under one.
    private let input: GuardedHandle
    private let output: GuardedHandle
    private let reader = DispatchQueue(label: "vardek.ipc.read")
    private let writer = DispatchQueue(label: "vardek.ipc.write")
    private let lock = NSLock()
    private var valid = true
    init(input: FileHandle, output: FileHandle) { self.input = GuardedHandle(input); self.output = GuardedHandle(output) }
    private func isValid() -> Bool { lock.lock(); defer { lock.unlock() }; return valid }
    func invalidate() {
        lock.lock(); valid = false; lock.unlock()
        input.close()
        output.close()
    }
    func read() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            reader.async {
                do { continuation.resume(returning: try self.input.use { try IPCFraming.read(from: $0) } ?? nil) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
    func write(_ response: IPCResponse) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writer.async {
                do {
                    guard self.isValid() else { throw CancellationError() }
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.withoutEscapingSlashes]
                    let data = try encoder.encode(response)
                    guard try self.output.use({ try IPCFraming.write(data, to: $0) }) != nil else { throw CancellationError() }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}
