import Foundation
import Testing
import VardekIPC
@testable import EdgeShellKit

/// Fake daemon on real pipes: answers every request except path "/hang".
private final class FakeDaemon: @unchecked Sendable {
    let requests = Pipe(), replies = Pipe()
    init() {
        let input = requests.fileHandleForReading, output = replies.fileHandleForWriting
        DispatchQueue.global().async {
            while let bytes = try? IPCFraming.read(from: input),
                  let request = try? JSONDecoder().decode(IPCRequest.self, from: bytes) {
                guard request.path != "/hang" else { continue }
                let reply = IPCResponse(id: request.id, status: request.path == "/busy" ? 429 : 200)
                guard let data = try? JSONEncoder().encode(reply) else { return }
                try? IPCFraming.write(data, to: output)
            }
        }
    }
    func client(timeout: TimeInterval, invalidated: @escaping @Sendable (NativeDaemonClient) -> Void = { _ in }) -> NativeDaemonClient {
        NativeDaemonClient(input: replies.fileHandleForReading, output: requests.fileHandleForWriting,
                           requestTimeout: timeout, invalidated: invalidated)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock(); private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

@Suite struct NativeDaemonClientTests {
    @Test func oneSlowRequestTimesOutWithoutKillingTheSession() async throws {
        let daemon = FakeDaemon()
        let invalidated = Flag()
        let client = daemon.client(timeout: 0.2) { _ in invalidated.set() }
        await #expect(throws: URLError.self) { _ = try await client.request(method: "GET", path: "/hang") }
        let ok = try await client.request(method: "GET", path: "/api/status")
        #expect(ok.status == 200)
        #expect(!invalidated.isSet)
    }

    @Test func consecutiveTimeoutsInvalidateAHungDaemon() async throws {
        let daemon = FakeDaemon()
        let invalidated = Flag()
        let client = daemon.client(timeout: 0.1) { _ in invalidated.set() }
        for _ in 0..<NativeDaemonClient.maxConsecutiveTimeouts {
            _ = try? await client.request(method: "GET", path: "/hang")
        }
        #expect(invalidated.isSet)
    }

    /// A 429 only proves the daemon's read loop is alive; its handlers may all be hung.
    @Test func busyRepliesDoNotMaskAHungDaemon() async throws {
        let daemon = FakeDaemon()
        let invalidated = Flag()
        let client = daemon.client(timeout: 0.1) { _ in invalidated.set() }
        for _ in 0..<NativeDaemonClient.maxConsecutiveTimeouts {
            _ = try? await client.request(method: "GET", path: "/hang")
            _ = try? await client.request(method: "GET", path: "/busy")
        }
        #expect(invalidated.isSet)
    }

    /// Closing the descriptor under a blocked write frees its number for reuse while the write is still going.
    @Test func invalidateLeavesTheOutputOpenUntilAnInFlightWriteEnds() async throws {
        let requests = Pipe(), replies = Pipe()
        let outputFD = requests.fileHandleForWriting.fileDescriptor
        let client = NativeDaemonClient(input: replies.fileHandleForReading, output: requests.fileHandleForWriting,
                                        requestTimeout: 30)
        let request = Task { try await client.request(method: "POST", path: "/x", body: Data(count: 4 * 1024 * 1024)) }
        try await Task.sleep(for: .milliseconds(200))   // nobody reads, so the write is blocked on a full pipe
        client.invalidate()
        #expect(fcntl(outputFD, F_GETFD) != -1)
        let reader = requests.fileHandleForReading
        await Task.detached { while let chunk = try? reader.read(upToCount: 65536), !chunk.isEmpty {} }.value
        #expect((try? requests.fileHandleForWriting.write(contentsOf: Data([0]))) == nil)   // closed by the writer
        _ = try? await request.value
    }

    @Test func invalidationReportsWhichClient() async throws {
        let daemon = FakeDaemon()
        let box = ClientBox()
        let client = daemon.client(timeout: 5) { box.set($0) }
        client.invalidate()
        #expect(box.value === client)
    }

    @Test func cancelledRequestFreesItsSlot() async throws {
        let daemon = FakeDaemon()
        let client = daemon.client(timeout: 30)
        let hung = Task { try await client.request(method: "GET", path: "/hang") }
        try await Task.sleep(for: .milliseconds(50))
        hung.cancel()
        await #expect(throws: CancellationError.self) { _ = try await hung.value }
        #expect(client.pendingCount == 0)
    }

    private func hang(_ client: NativeDaemonClient, forWidget: Bool) -> Task<Void, Never> {
        Task { _ = try? await client.request(method: "GET", path: "/hang", forWidget: forWidget) }
    }

    private func waitForPending(_ client: NativeDaemonClient, _ count: Int) async throws {
        for _ in 0..<200 where client.pendingCount != count { try await Task.sleep(for: .milliseconds(10)) }
        try #require(client.pendingCount == count)
    }

    @Test func onlyProxyAndHelperReadsCountAsWidgetTraffic() {
        for path in ["/api/proxy", "/api/widgets/user.one/helper", "/api/widgets/user%2Eone%20b/helper"] {
            #expect(NativeDaemonClient.isWidgetTraffic(path: path), "\(path)")
        }
        for path in ["/api/widgets", "/api/widgets/user.one/approval", "/api/widgets/user.one/mac-access",
                     "/api/widgets/rescan", "/api/widgets//helper", "/api/widgets/a/b/helper", "/api/config"] {
            #expect(!NativeDaemonClient.isWidgetTraffic(path: path), "\(path)")
        }
        #expect(!NativeDaemonClient.isWidgetTraffic(path: nil))
    }

    /// Widgets that fill every slot they may use cannot stop the owner revoking one of them.
    @Test func busyWidgetsLeaveSlotsForTrustedRequests() async throws {
        let client = FakeDaemon().client(timeout: 30)
        defer { client.invalidate() }
        for _ in 0..<IPCLimits.widgetRequests { _ = hang(client, forWidget: true) }
        try await waitForPending(client, IPCLimits.widgetRequests)
        await #expect(throws: URLError.self) { _ = try await client.request(method: "GET", path: "/ok", forWidget: true) }
        #expect(try await client.request(method: "DELETE", path: "/api/widgets/x/approval").status == 200)
    }

    /// The daemon is still working on a load WebKit cancelled, so its slot is not free yet.
    @Test func cancelledWidgetLoadsKeepTheirSlotUntilTheDaemonAnswers() async throws {
        let client = FakeDaemon().client(timeout: 30)
        defer { client.invalidate() }
        let loads = (0..<IPCLimits.widgetRequests).map { _ in hang(client, forWidget: true) }
        try await waitForPending(client, IPCLimits.widgetRequests)
        // Replies come in order, so this one proves every load above reached the daemon.
        _ = try await client.request(method: "GET", path: "/ok")
        for load in loads { load.cancel() }
        try await waitForPending(client, 0)
        await #expect(throws: URLError.self) { _ = try await client.request(method: "GET", path: "/ok", forWidget: true) }
        #expect(try await client.request(method: "GET", path: "/ok").status == 200)
    }

    @Test func answeredWidgetRequestsFreeTheirSlots() async throws {
        let client = FakeDaemon().client(timeout: 30)
        defer { client.invalidate() }
        for _ in 0..<(IPCLimits.widgetRequests * 2) {
            #expect(try await client.request(method: "GET", path: "/ok", forWidget: true).status == 200)
        }
    }
}

private final class ClientBox: @unchecked Sendable {
    private let lock = NSLock(); private var client: NativeDaemonClient?
    func set(_ c: NativeDaemonClient) { lock.lock(); client = c; lock.unlock() }
    var value: NativeDaemonClient? { lock.lock(); defer { lock.unlock() }; return client }
}
