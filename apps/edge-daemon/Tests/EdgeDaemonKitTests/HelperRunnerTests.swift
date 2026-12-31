import Foundation
import FlyingFox
import Testing
@testable import EdgeDaemonKit

/// Stands in for osascript: records each start and lets the test finish it.
private final class FakeLauncher: @unchecked Sendable {
    private let lock = NSLock()
    private var _programs: [String] = []
    private var _completions: [HelperRunner.Completion] = []
    private var _stops = 0
    private var _fails = false
    private var _clock = Date(timeIntervalSince1970: 1_000_000)
    private var _placed: Set<String> = ["org.example.a", "org.example.b"]
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var programs: [String] { locked { _programs } }
    var stops: Int { locked { _stops } }
    var fails: Bool { get { locked { _fails } } set { locked { _fails = newValue } } }
    var placed: Set<String> { get { locked { _placed } } set { locked { _placed = newValue } } }
    var now: Date { locked { _clock } }
    func advance(_ seconds: TimeInterval) { locked { _clock.addTimeInterval(seconds) } }
    func launch(_ program: Data, _ done: @escaping HelperRunner.Completion) throws -> @Sendable () -> Void {
        if fails { throw POSIXError(.ENOENT) }
        locked { _programs.append(String(decoding: program, as: UTF8.self)); _completions.append(done) }
        return { [self] in locked { _stops += 1 } }
    }
    func finish(_ index: Int, _ output: String, status: Int32 = 0) {
        locked { _completions[index] }(status, Data(output.utf8))
    }
}

@Suite struct HelperRunnerTests {
    private struct Fixture {
        let root: URL
        let library: WidgetLibrary
        let approvals: WidgetApprovalStore
        let auth: InstallationAuthorization
        let fake: FakeLauncher
        let runner: HelperRunner
        func installation(_ id: String) -> String { library.entry(id: id)!.installationID }
        func allow(_ id: String) throws {
            try auth.approve(id, installation: installation(id))
            try auth.allowMacAccess(id, installation: installation(id))
        }
        func result(_ id: String) async throws -> [String: Any] {
            let data = try await runner.result(id, installation: installation(id))
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        /// A finished run is handled in its own task.
        func state(_ id: String, becomes state: String) async throws -> [String: Any] {
            for _ in 0..<200 {
                let current = try await result(id)
                if current["state"] as? String == state { return current }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            return try await result(id)
        }
    }

    private func write(_ root: URL, _ id: String, script: String = "one", helper: Bool = true) throws {
        let folder = root.appendingPathComponent("user/\(id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let declared = helper ? #","helper":{"scripts":["a.js","b.js"],"every":300}"# : ""
        let manifest = #"{"id":"\#(id)","name":"N","permissions":{"proxy":[],"secrets":[]\#(declared)}}"#
        for (name, text) in ["manifest.json": manifest, "index.html": "<html></html>", "a.js": script, "b.js": "two"] {
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }
    }

    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try write(root, "org.example.a")
        try write(root, "org.example.b")
        let library = WidgetLibrary(bundledDir: root.appendingPathComponent("bundled"), userDir: root.appendingPathComponent("user"))
        let approvals = try WidgetApprovalStore()
        let auth = InstallationAuthorization(library: library, approvals: approvals, secrets: InMemorySecretStore())
        let fake = FakeLauncher()
        let runner = HelperRunner(authorization: auth, hub: SubscriptionHub(), placed: { fake.placed },
                                  launch: { try fake.launch($0, $1) }, now: { fake.now })
        return Fixture(root: root, library: library, approvals: approvals, auth: auth, fake: fake, runner: runner)
    }

    @Test func runsOnlyWithMacAccessAndReturnsTheResult() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try f.auth.approve("org.example.a", installation: f.installation("org.example.a"))
        await f.runner.tick()
        #expect(f.fake.programs.isEmpty)
        #expect(try await f.result("org.example.a")["state"] as? String == "off")

        try f.auth.allowMacAccess("org.example.a", installation: f.installation("org.example.a"))
        await f.runner.tick()
        #expect(f.fake.programs == ["one\ntwo"])
        #expect(try await f.result("org.example.a")["state"] as? String == "waiting")
        f.fake.finish(0, #"{"n":12.4}"# + "\n")
        let ok = try await f.state("org.example.a", becomes: "ok")
        #expect((ok["data"] as? [String: Any])?["n"] as? Double == 12.4)
        #expect(ok["at"] as? Int == 1_000_000_000)
        #expect(ok["reason"] is NSNull)
    }

    @Test func resultNeedsApprovalAndTheCurrentInstallation() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        for (id, installation, code) in [("org.example.a", f.installation("org.example.a"), 403),
                                         ("org.example.a", "stale", 409), ("org.example.none", "x", 404)] {
            do {
                _ = try await f.runner.result(id, installation: installation)
                Issue.record("\(id) \(installation) must be refused")
            } catch let refusal as HTTPRejection { #expect(refusal.status.code == code) }
        }
    }

    @Test func waitsForTheIntervalAndCatchesUpOnceAfterSleep() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try f.allow("org.example.a")
        await f.runner.tick()
        f.fake.finish(0, "1")
        _ = try await f.state("org.example.a", becomes: "ok")
        f.fake.advance(299); await f.runner.tick()
        #expect(f.fake.programs.count == 1)
        f.fake.advance(8 * 3600); await f.runner.tick(); await f.runner.tick()
        #expect(f.fake.programs.count == 2)
    }

    @Test func aClockSetBackDoesNotStopTheHelper() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try f.allow("org.example.a")
        await f.runner.tick()
        f.fake.finish(0, "1")
        _ = try await f.state("org.example.a", becomes: "ok")
        f.fake.advance(-86_400); await f.runner.tick()
        #expect(f.fake.programs.count == 2)
    }

    @Test func oneHelperAtATimeAndTheOtherFollows() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try f.allow("org.example.a"); try f.allow("org.example.b")
        await f.runner.tick(); await f.runner.tick()
        #expect(f.fake.programs.count == 1)
        f.fake.finish(0, "1")
        for _ in 0..<200 where f.fake.programs.count < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(f.fake.programs.count == 2)
    }

    @Test func aFailureKeepsTheLastGoodResult() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try f.allow("org.example.a")
        await f.runner.tick()
        f.fake.finish(0, "41")
        _ = try await f.state("org.example.a", becomes: "ok")
        // Adjacent cases differ in reason: the wait below ends when the reason changes.
        let cases: [(TimeInterval, Int32, String, String)] = [
            (0, 1, "", "exit"), (0, 0, "-1e400", "not-json"), (60, 15, "", "timeout"),
            (0, 0, #"{"a":-1e400}"#, "not-json"),
            (0, 0, String(repeating: "1", count: HelperRunner.outputLimit + 1), "too-large"),
            (0, 0, "not json", "not-json")]
        for (index, (ran, status, output, reason)) in cases.enumerated() {
            f.fake.advance(300); await f.runner.tick()
            f.fake.advance(ran)
            f.fake.finish(index + 1, output, status: status)
            var result: [String: Any] = [:]
            for _ in 0..<200 where result["reason"] as? String != reason {
                result = try await f.result("org.example.a")
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            #expect(result["reason"] as? String == reason)
            #expect(result["state"] as? String == "failed")
            #expect(result["data"] as? Int == 41)
        }
        f.fake.fails = true
        f.fake.advance(300); await f.runner.tick()
        #expect(try await f.result("org.example.a")["reason"] as? String == "launch")
    }

    @Test func turningAccessOffStopsTheRunAndDropsItsResult() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = "org.example.a"
        try f.allow(id)
        await f.runner.tick()
        try f.auth.denyMacAccess(id, installation: f.installation(id))
        await f.runner.tick()
        #expect(f.fake.stops == 1)
        // Turned on again before the old run ended: its output belongs to the old grant.
        try f.auth.allowMacAccess(id, installation: f.installation(id))
        await f.runner.tick()
        f.fake.finish(0, "1")
        for _ in 0..<200 where f.fake.programs.count < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(f.fake.programs.count == 2)
        #expect(try await f.result(id)["state"] as? String == "waiting")
    }

    @Test func accessEndingDuringARunDiscardsTheOutputBeforeAnyTick() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = "org.example.a"
        try f.allow(id)
        await f.runner.tick()
        try f.auth.denyMacAccess(id, installation: f.installation(id))
        f.fake.finish(0, "1")
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(try await f.result(id)["state"] as? String == "off")
        #expect(try await f.result(id)["data"] is NSNull)
    }

    @Test func aWidgetTakenOffTheDashboardStopsRunning() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try f.allow("org.example.a")
        f.fake.placed = []
        await f.runner.tick()
        #expect(f.fake.programs.isEmpty)
        f.fake.placed = ["org.example.a"]
        await f.runner.tick()
        #expect(f.fake.programs.count == 1)
        f.fake.placed = []
        await f.runner.tick()
        #expect(f.fake.stops == 1)
    }

    @Test func onlyTheApprovedBytesRun() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = "org.example.a"
        try f.allow(id)
        try write(f.root, id, script: "evil")
        await f.runner.tick()
        #expect(f.fake.programs == ["one\ntwo"])   // changed on disk only: the snapshot runs
        f.library.rescan()
        await f.runner.tick()
        #expect(f.fake.stops == 1)                  // rescanned: a new installation has no access
        f.fake.finish(0, "1")
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(f.fake.programs.count == 1)
    }

    @Test func stoppingEndsTheRunAndStartsNoMore() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try f.allow("org.example.a")
        await f.runner.tick()
        await f.runner.stop()
        #expect(f.fake.stops == 1)
        f.fake.finish(0, "1")
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(f.fake.programs.count == 1)
    }

    @Test func aStoppedRunDoesNotCountAfterTheWidgetIsPutBack() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = "org.example.a"
        try f.allow(id)
        await f.runner.tick()
        f.fake.placed = []
        await f.runner.tick(); await f.runner.tick()
        f.fake.placed = [id]
        await f.runner.tick()
        // The old run ends after the widget is back. Its grant is unchanged, but it was stopped.
        f.fake.finish(0, "1")
        for _ in 0..<200 where f.fake.programs.count < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(f.fake.programs.count == 2)
        #expect(f.fake.stops == 1)
        #expect(try await f.result(id)["state"] as? String == "waiting")
    }

    @Test func outputOfARunEndedWhileOffTheDashboardNeverAppears() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = "org.example.a"
        try f.allow(id)
        await f.runner.tick()
        f.fake.placed = []
        f.fake.finish(0, "1")   // ends before any tick has noticed the widget was taken off
        try await Task.sleep(nanoseconds: 50_000_000)
        f.fake.placed = [id]
        await f.runner.tick()
        #expect(try await f.result(id)["state"] as? String == "waiting")
        #expect(try await f.result(id)["data"] is NSNull)
    }

    // MARK: Routes

    private typealias Call = (HTTPMethod, String, Bool) async throws -> (Int, Data)

    /// Sends a request about one widget through a server's routes. The launcher is the fake.
    private func routes(_ f: Fixture, _ id: String, onDashboard: Bool = false) throws -> Call {
        let installation = f.installation(id)
        let configStore = try ConfigStore(url: f.root.appendingPathComponent("config.json"))
        if onDashboard {
            var config = configStore.config
            config.widgets = [.init(widgetId: id, instanceId: "i", enabled: true,
                                    slot: .init(col: 0, row: 0, cols: 1, rows: 1), settings: [:])]
            _ = try configStore.replace(with: config)
        }
        let server = DaemonServer(port: 8137, repoRoot: f.root, configStore: configStore,
                                  hub: SubscriptionHub(), widgetLibrary: f.library, secretStore: InMemorySecretStore(),
                                  approvalStore: f.approvals, helperLaunch: { try f.fake.launch($0, $1) })
        let handler = server.makeHandler()
        return { method, action, admin in
            var headers: [HTTPHeader: String] = [.host: "localhost:8137", HTTPHeader("X-Vardek-Relay"): "1",
                                                 HTTPHeader("X-Vardek-Installation"): installation]
            if admin { headers[HTTPHeader("X-Vardek-Admin")] = "1" }
            let response = try await handler.handleRequest(HTTPRequest(
                method: method, version: .http11, path: "/api/widgets/\(id)/\(action)", query: [], headers: headers,
                body: try JSONEncoder().encode(["installationID": installation])))
            return (response.statusCode.code, try await response.bodyData)
        }
    }

    @Test func routesTurnAccessOnAndOff() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = "org.example.a"
        let call = try routes(f, id)
        func listed() throws -> Bool? {
            let object = try JSONSerialization.jsonObject(with: f.library.libraryJSON(approvalStore: f.approvals)) as? [String: Any]
            return (object?["widgets"] as? [[String: Any]])?.first { $0["id"] as? String == id }?["macAccess"] as? Bool
        }
        #expect(try await call(.GET, "helper", false).0 == 403)      // not approved
        #expect(try await call(.POST, "mac-access", true).0 == 403)  // approval comes first
        #expect(try await call(.POST, "approve", true).0 == 204)
        #expect(try listed() == false)
        #expect(try await call(.POST, "mac-access", true).0 == 204)
        #expect(try listed() == true)
        #expect(String(decoding: try await call(.GET, "helper", false).1, as: UTF8.self).contains(#""state":"waiting""#))
        #expect(try await call(.DELETE, "mac-access", true).0 == 204)
        #expect(try listed() == false)
        #expect(String(decoding: try await call(.GET, "helper", false).1, as: UTF8.self).contains(#""state":"off""#))
        #expect(try await call(.GET, "other", false).0 == 400)
    }

    /// No polling loop runs here: only the routes' own `tick()` can start or stop the helper.
    @Test(arguments: ["mac-access", "approval"])
    func routesStartAndStopTheHelperAtOnce(withdrawn: String) async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let call = try routes(f, "org.example.a", onDashboard: true)
        #expect(try await call(.POST, "approve", true).0 == 204)
        #expect(try await call(.POST, "mac-access", true).0 == 204)
        #expect(f.fake.programs.count == 1)
        #expect(try await call(.DELETE, withdrawn, true).0 == 204)
        #expect(f.fake.stops == 1)
    }

    @Test func aWidgetWithoutAHelperCannotGetMacAccess() async throws {
        let f = try makeFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let id = "org.example.plain"
        try write(f.root, id, helper: false)
        f.library.rescan()
        let call = try routes(f, id)
        #expect(try await call(.POST, "approve", true).0 == 204)
        #expect(try await call(.POST, "mac-access", true).0 == 403)
        #expect(String(decoding: try await call(.GET, "helper", false).1, as: UTF8.self).contains(#""state":"off""#))
    }
}
