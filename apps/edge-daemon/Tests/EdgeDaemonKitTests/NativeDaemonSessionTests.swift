import Foundation
import Darwin
import Testing
import FlyingFox
import VardekIPC
@testable import EdgeDaemonKit

private actor NativeRequests {
    var values: [HTTPRequest] = []
    func append(_ value: HTTPRequest) { values.append(value) }
}
private struct NativeEchoHandler: HTTPHandler {
    let recorder: NativeRequests
    var responseBytes = 0
    var delay = false
    func handleRequest(_ request: HTTPRequest) async throws -> HTTPResponse {
        await recorder.append(request)
        if delay { try await Task.sleep(nanoseconds: 30_000_000_000) }
        return HTTPResponse(statusCode: .ok, headers: [.contentType: "application/json"], body: Data(repeating: 255, count: responseBytes))
    }
}

@Suite struct NativeDaemonSessionTests {
    private func request(_ operation: String = "http", client: String? = nil,
                         method: String? = "GET", path: String? = "/api/config", headers: [String: String]? = nil,
                         body: Data? = nil) -> IPCRequest {
        IPCRequest(id: UUID().uuidString, operation: operation, clientID: client, method: method,
                   path: path, headers: headers, body: body)
    }

    @Test func requestsUsePrivateHandlerAndPinnedSyntheticAuthority() async throws {
        let capture = NativeRequests()
        let session = NativeDaemonSession(handler: NativeEchoHandler(recorder: capture), hub: SubscriptionHub())
        let response = await session.handle(request(method: "POST", path: "/api/config?test=hello%20world", headers: [
            "HOST": "evil.example", "Origin": "null", "COOKIE": "credential", "Authorization": "Bearer fake",
            "X-Vardek-Relay": "1", "Content-Type": "application/json"
        ], body: Data("{}".utf8)))
        #expect(response.status == 200)
        let values = await capture.values
        let received = try #require(values.first)
        #expect(received.path == "/api/config")
        #expect(received.query.first?.value == "hello world")
        #expect(received.headers[.host] == "127.0.0.1:8137")
        #expect(received.headers[HTTPHeader("Origin")] == "http://127.0.0.1:8137")
        #expect(received.headers[.cookie] == nil)
        #expect(received.headers[.authorization] == nil)
        #expect(received.headers[HTTPHeader("X-Vardek-Relay")] == "1")
        #expect(try await received.bodyData == Data("{}".utf8))
        await session.invalidate()
        #expect(await session.handle(request()).status == 503)
    }

    @Test func percentEncodedPathsAreDecodedLikeTheHTTPParser() async throws {
        // Help pages ("Vardek - Welcome.md") are requested as %20-encoded paths.
        let capture = NativeRequests()
        let session = NativeDaemonSession(handler: NativeEchoHandler(recorder: capture), hub: SubscriptionHub())
        #expect(await session.handle(request(path: "/docs-src/Vardek%20-%20Welcome.md")).status == 200)
        let received = try #require(await capture.values.first)
        #expect(received.path == "/docs-src/Vardek - Welcome.md")
    }

    @Test func dotSegmentsAreRejectedBeforeAndAfterDecoding() async {
        let capture = NativeRequests()
        let session = NativeDaemonSession(handler: NativeEchoHandler(recorder: capture), hub: SubscriptionHub())
        for path in ["/docs-src/../secret", "/docs-src/%2E%2E/secret", "/docs-src/..%2Fsecret",
                     "/docs-src/./x", "/docs-src/a%00b.md", "/docs-src/a%0Ab.md", "/docs-src/a%5Cb.md"] {
            #expect(await session.handle(request(path: path)).status == 400, Comment(rawValue: path))
        }
        #expect(await capture.values.isEmpty)
    }

    @Test func rejectsMalformedAndOversizedRequestsWithoutCallingHandler() async {
        let capture = NativeRequests()
        let session = NativeDaemonSession(handler: NativeEchoHandler(recorder: capture), hub: SubscriptionHub())
        for path in ["https://example.com/", "//example.com/", "/api/config#fragment", "/api/\\config", "/api/\nconfig"] {
            #expect(await session.handle(request(path: path)).status == 400)
        }
        #expect(await session.handle(request(method: "CONNECT")).status == 400)
        #expect(await session.handle(request(headers: ["x-test": "a\r\nb"])).status == 400)
        // ICU's `$` also matches before a final newline.
        #expect(await session.handle(request(headers: ["x-test\n": "a"])).status == 400)
        #expect(await session.handle(request(body: Data(count: 1024 * 1024 + 1))).status == 400)
        #expect(await session.handle(IPCRequest(id: "bad", operation: "http", method: "GET", path: "/")).status == 400)
        #expect(await session.handle(request("unknown", client: UUID().uuidString, method: nil, path: nil)).status == 400)
        #expect(await capture.values.isEmpty)
    }

    @Test func rejectsOversizedResponse() async {
        let session = NativeDaemonSession(handler: NativeEchoHandler(recorder: NativeRequests(), responseBytes: 12 * 1024 * 1024), hub: SubscriptionHub())
        #expect(await session.handle(request()).status == 502)
    }

    @Test func clientsAndEventQueuesAreBoundedAndCloseUnsubscribes() async throws {
        let hub = SubscriptionHub()
        let session = NativeDaemonSession(handler: NativeEchoHandler(recorder: NativeRequests()), hub: hub)
        let ids = (0..<9).map { _ in UUID().uuidString }
        for id in ids.prefix(8) {
            #expect(await session.handle(request("open", client: id, method: nil, path: nil)).status == 204)
        }
        #expect(await session.handle(request("open", client: ids[8], method: nil, path: nil)).status == 429)
        #expect(await session.handle(request("open", client: ids[0], method: nil, path: nil)).status == 409)
        let hello = await session.handle(request("poll", client: ids[0], method: nil, path: nil))
        #expect(try JSONDecoder().decode([String].self, from: hello.body).first?.contains("hello") == true)
        let subscribe = Data(#"{"type":"subscribe","channels":["sensors"]}"#.utf8)
        #expect(await session.handle(request("send", client: ids[0], method: nil, path: nil, body: subscribe)).status == 204)
        #expect(await hub.subscriberCount(of: "sensors") == 1)
        for index in 0..<100 { await hub.broadcast(channel: "sensors", payloadJSON: "\(index)") }
        let poll = await session.handle(request("poll", client: ids[0], method: nil, path: nil))
        let frames = try JSONDecoder().decode([String].self, from: poll.body)
        #expect(frames.count == 64)
        #expect(frames.last?.contains("\"payload\":99") == true)
        for _ in 0..<3 { await hub.broadcast(channel: "sensors", payloadJSON: "\"" + String(repeating: "a", count: 600_000) + "\"") }
        let bounded = await session.handle(request("poll", client: ids[0], method: nil, path: nil))
        #expect(try JSONDecoder().decode([String].self, from: bounded.body).count == 1)
        await hub.broadcast(channel: "sensors", payloadJSON: "\"" + String(repeating: "b", count: 1_100_000) + "\"")
        let dropped = await session.handle(request("poll", client: ids[0], method: nil, path: nil))
        #expect(try JSONDecoder().decode([String].self, from: dropped.body).isEmpty)
        #expect(await session.handle(request("close", client: ids[0], method: nil, path: nil)).status == 204)
        #expect(await hub.subscriberCount(of: "sensors") == 0)
        #expect(await session.handle(request("poll", client: ids[0], method: nil, path: nil)).status == 404)
        await session.invalidate()
    }

    @Test func wireRunRejectsOverloadAndEOFInvalidatesOutstandingWork() async throws {
        let capture = NativeRequests()
        let session = NativeDaemonSession(handler: NativeEchoHandler(recorder: capture, delay: true), hub: SubscriptionHub())
        let incoming = Pipe(), outgoing = Pipe()
        let run = Task { try await session.run(input: incoming.fileHandleForReading, output: outgoing.fileHandleForWriting) }
        defer { try? incoming.fileHandleForWriting.close(); try? outgoing.fileHandleForReading.close(); run.cancel() }
        for _ in 0..<IPCLimits.requests { try IPCFraming.write(JSONEncoder().encode(request()), to: incoming.fileHandleForWriting) }
        for _ in 0..<100 {
            if await capture.values.count == IPCLimits.requests { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try #require(await capture.values.count == IPCLimits.requests)
        let extra = request()
        try IPCFraming.write(JSONEncoder().encode(extra), to: incoming.fileHandleForWriting)
        let bytes = try await readWithDeadline(outgoing.fileHandleForReading)
        let response = try JSONDecoder().decode(IPCResponse.self, from: bytes)
        #expect(response.id == extra.id)
        #expect(response.status == 429)
        try incoming.fileHandleForWriting.close()
        try await run.value
        #expect(await session.handle(request()).status == 503)
    }

    private func readWithDeadline(_ handle: FileHandle) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    guard Darwin.poll(&descriptor, 1, 5000) > 0,
                          let bytes = try IPCFraming.read(from: handle) else { throw POSIXError(.ETIMEDOUT) }
                    continuation.resume(returning: bytes)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

@Suite struct IPCFramingTests {
    private func withFile(_ body: (FileHandle) throws -> Void) throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-ipc-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: path.path, contents: nil)
        let handle = try FileHandle(forUpdating: path)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: path) }
        try body(handle)
    }

    @Test func roundTripAndCleanEOF() throws {
        try withFile { handle in
            try IPCFraming.write(Data("hello".utf8), to: handle)
            try handle.seek(toOffset: 0)
            #expect(try IPCFraming.read(from: handle) == Data("hello".utf8))
            #expect(try IPCFraming.read(from: handle) == nil)
        }
    }

    @Test func rejectsZeroOversizeAndTruncation() throws {
        for bytes in [Data([0, 0, 0, 0]), Data([2, 0, 0, 0]), Data([0, 1]), Data([0, 0, 0, 3, 65])] {
            try withFile { handle in
                try handle.write(contentsOf: bytes)
                try handle.seek(toOffset: 0)
                #expect(throws: (any Error).self) { try IPCFraming.read(from: handle) }
            }
        }
        try withFile { handle in
            #expect(throws: IPCFraming.Failure.self) { try IPCFraming.write(Data(), to: handle) }
        }
    }

    @Test func closedPipeReportsErrorWithoutSIGPIPE() throws {
        let pipe = Pipe()
        try pipe.fileHandleForReading.close()
        defer { try? pipe.fileHandleForWriting.close() }
        #expect(throws: (any Error).self) { try IPCFraming.write(Data([1]), to: pipe.fileHandleForWriting) }
    }
}
