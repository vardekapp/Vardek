import Foundation
import FlyingFox
import VardekIPC

public final class DaemonServer {
    public let port: UInt16
    public let repoRoot: URL
    let assets: TrustedUIAssets
    let configStore: ConfigStore
    let hub: SubscriptionHub
    let widgetLibrary: WidgetLibrary
    let secretStore: SecretStoring
    let proxyHandler: ProxyHandler
    let approvalStore: WidgetApprovalStore
    let authorization: InstallationAuthorization
    let helperRunner: HelperRunner
    let backgroundDir: URL
    public let actionRunner: ActionRunner
    /// Sensor reading names for GET /api/sensors (test seam; production reads HID).
    let sensorNames: @Sendable () -> [String]
    let brightness: BrightnessScheduler
    let ddcPower: DDCPowerController
    /// One thread each: DDC is one bus (`busLock` serialises it anyway), and two rescans gain nothing by overlapping.
    private static let ddcQueue = DispatchQueue(label: "vardek.ddc", qos: .userInitiated)
    private static let rescanQueue = DispatchQueue(label: "vardek.rescan", qos: .userInitiated)
    static func actionResponse(_ result: ActionRunResult) -> HTTPResponse {
        switch result {
        case .started: return HTTPResponse(statusCode: .noContent)
        case .busy: return HTTPResponse(statusCode: HTTPStatusCode(429, phrase: "Too Many Requests"))
        case .launchFailed: return HTTPResponse(statusCode: .internalServerError)
        case .invalid: return HTTPResponse(statusCode: .badRequest)
        }
    }

    let updateChecker: UpdateChecker
    /// Test seam: production default opens Finder via /usr/bin/open.
    /// Must be set before `run()` — the route closure captures the value at
    /// startup, so later mutations have no effect.
    public var revealHandler: @Sendable (URL) -> Void = { url in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url.path]
        try? process.run()
    }
    private let startedAt = Date()

    public init(port: UInt16, repoRoot: URL, configStore: ConfigStore,
                hub: SubscriptionHub, widgetLibrary: WidgetLibrary,
                secretStore: SecretStoring = KeychainSecretStore(),
                proxyHandler: ProxyHandler = ProxyHandler(),
                approvalStore: WidgetApprovalStore? = nil,
                secretLifecycleURL: URL? = nil,
                backgroundDir: URL? = nil,
                actionRunner: ActionRunner = ActionRunner(),
                helperLaunch: @escaping HelperRunner.Launch = HelperRunner.spawn,
                sensorNames: @escaping @Sendable () -> [String] = {
                    Array(HIDTemperatures.readAll().keys).sorted()
                },
                brightness: BrightnessScheduler = BrightnessScheduler(),
                ddcPower: DDCPowerController = DDCPowerController(),
                updateChecker: UpdateChecker = UpdateChecker(currentVersion: "0.0.0")) {
        self.port = port
        self.repoRoot = repoRoot
        self.assets = TrustedUIAssets(root: repoRoot)
        self.configStore = configStore
        self.hub = hub
        self.widgetLibrary = widgetLibrary
        self.secretStore = secretStore
        self.proxyHandler = proxyHandler
        let approvals = approvalStore ?? (try! WidgetApprovalStore())
        self.approvalStore = approvals
        self.authorization = InstallationAuthorization(
            library: widgetLibrary, approvals: approvals, secrets: secretStore, stateURL: secretLifecycleURL)
        self.helperRunner = HelperRunner(
            authorization: authorization, hub: hub,
            placed: { Set(configStore.config.widgets.filter(\.enabled).map(\.widgetId)) },
            launch: helperLaunch)
        self.backgroundDir = backgroundDir
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Vardek/background")
        self.actionRunner = actionRunner
        self.sensorNames = sensorNames
        self.brightness = brightness
        self.ddcPower = ddcPower
        self.updateChecker = updateChecker
    }

    /// Ends Mac access for widgets that changed or are gone since the last scan, deletes keys of
    /// installations that have been gone from disk for 7 days, and retries any revoke that could
    /// not be saved or whose key deletion failed. Safe to call at any time; never throws. Runs on a utility
    /// queue, off the caller's thread, because a locked Keychain must not delay launch. Only the
    /// authorization object crosses to that queue, not the server.
    public func sweepOrphanedSecretsInBackground() {
        let authorization = self.authorization
        DispatchQueue.global(qos: .utility).async { authorization.sweepSecrets() }
    }

    /// Starts running the helpers of widgets with Mac access. Returns at once.
    public func startHelpers() {
        let helperRunner = self.helperRunner
        Task { await helperRunner.runForever() }
    }

    /// Stops a running helper so that it does not outlive Vardek.
    public func stopHelpers() async { await helperRunner.stop() }

    /// The same on SIGTERM, then `exit`. The caller keeps the returned source alive.
    public func stopHelpersOnSIGTERM(exit: @escaping @Sendable () -> Void) -> DispatchSourceSignal {
        let helperRunner = self.helperRunner   // Sendable, unlike the server
        return TerminationSignal.install(stop: { await helperRunner.stop() }, exit: exit)
    }

    public func makeNativeSession() -> NativeDaemonSession {
        NativeDaemonSession(handler: makeHandler(), hub: hub)
    }

    #if DEBUG
    /// Isolated HTTP regression fixtures only. Executable startup always uses IPC.
    public func run() async throws {
        // .loopback(port:) resolves to sockaddr_in6 (IPv6 ::1); use sockaddr_in for 127.0.0.1
        let address = try sockaddr_in.inet(ip4: "127.0.0.1", port: port)
        let server = HTTPServer(address: address, handler: makeHandler())
        print("edge-daemon \(DaemonInfo.version) listening on http://127.0.0.1:\(port)")
        try await server.run()
    }
    #endif

    // ponytail: custom header forces CORS preflight for cross-origin callers; no OPTIONS handler
    // → browser blocks opaque-origin widget POSTs before they reach the handler.
    // Same-origin dashboard/admin pages pass freely (no preflight for same-origin).
    private static func requireRelayHeader(_ request: HTTPRequest) -> Bool {
        request.headers[HTTPHeader("X-Vardek-Relay")] == "1"
    }

    /// Max accepted request body. Config and proxy bodies are small JSON;
    /// this bounds memory against a runaway/hostile local caller. 413 otherwise.
    static let maxBodyBytes = 1_048_576   // 1 MB

    /// Reads the body, rejecting anything over `maxBodyBytes`. Checks the
    /// declared Content-Length first (cheap early reject) then the actual bytes.
    private static func boundedBody(_ request: HTTPRequest) async throws -> Data? {
        if let clStr = request.headers[HTTPHeader("Content-Length")],
           let cl = Int(clStr), cl > maxBodyBytes {
            return nil
        }
        let data = try await request.bodyData
        return data.count > maxBodyBytes ? nil : data
    }

    // 403 returned when relay header missing on gated routes
    private static let relayDenied: HTTPResponse = {
        let body = (try? JSONSerialization.data(withJSONObject: ["error": "relay header required"])) ?? Data()
        return HTTPResponse(statusCode: .forbidden,
                            headers: [.contentType: "application/json"], body: body)
    }()
    private static let payloadTooLarge = HTTPResponse(statusCode: HTTPStatusCode(413, phrase: "Payload Too Large"))
    private static let badRequest = HTTPResponse(statusCode: .badRequest)

    /// Route guard: every mutating route must
    /// pass the relay-header check before its body runs. Wrapping the check here
    /// makes a forgotten `requireRelayHeader` a compile-time impossibility for any
    /// route written against this helper, instead of a paste-it-right-every-time
    /// convention. Does not change what's checked — only where the check lives.
    private static func relayGated(
        _ request: HTTPRequest,
        _ handler: (HTTPRequest) async throws -> HTTPResponse
    ) async throws -> HTTPResponse {
        guard requireRelayHeader(request) else { return relayDenied }
        return try await handler(request)
    }

    /// Same relay gate, plus the bounded-body read every mutating-with-JSON-body
    /// route needs. `handler` only ever runs with a size-checked body in hand.
    private static func relayGatedBody(
        _ request: HTTPRequest,
        _ handler: (HTTPRequest, Data) async throws -> HTTPResponse
    ) async throws -> HTTPResponse {
        guard requireRelayHeader(request) else { return relayDenied }
        guard let body = try await boundedBody(request) else { return payloadTooLarge }
        return try await handler(request, body)
    }

    /// The Admin marker. THE ONLY place `X-Vardek-Admin` is read.
    /// It is a convention, not authentication: any script in the trusted origin can send it, and
    /// what keeps widgets and ordinary pages from doing so is CSP `script-src 'self'` plus a bridge
    /// that exists only in the trusted main frame (ADR 0005). Every route that only Admin calls
    /// goes through `adminGated`/`adminGatedBody`, so none can forget it.
    private static func isAdmin(_ request: HTTPRequest) -> Bool {
        request.headers[HTTPHeader("X-Vardek-Admin")] == "1"
    }

    /// Relay gate plus the Admin marker.
    private static func adminGated(
        _ request: HTTPRequest,
        _ handler: (HTTPRequest) async throws -> HTTPResponse
    ) async throws -> HTTPResponse {
        try await relayGated(request) { request in
            guard isAdmin(request) else { return HTTPResponse(statusCode: .forbidden) }
            return try await handler(request)
        }
    }

    /// `adminGated` plus the bounded-body read.
    private static func adminGatedBody(
        _ request: HTTPRequest,
        _ handler: (HTTPRequest, Data) async throws -> HTTPResponse
    ) async throws -> HTTPResponse {
        // Checked before the body is read, so a caller without the marker costs no buffering.
        guard requireRelayHeader(request) else { return relayDenied }
        guard isAdmin(request) else { return HTTPResponse(statusCode: .forbidden) }
        guard let body = try await boundedBody(request) else { return payloadTooLarge }
        return try await handler(request, body)
    }

    /// Splits the request path on "/" and returns the segments only if there are
    /// exactly `count` of them — the shape every `*`-wildcard route below expects
    /// before it trusts any individual segment as an id/name/key.
    private static func pathParts(_ request: HTTPRequest, count: Int) -> [String]? {
        let parts = request.path.split(separator: "/").map(String.init)
        return parts.count == count ? parts : nil
    }

    func makeHandler() -> RequestSecurityHandler {
        var server = RoutedHTTPHandler()
        let startedAt = self.startedAt
        let configStore = self.configStore
        let hub = self.hub
        let assets = self.assets
        let widgetLibrary = self.widgetLibrary
        let reveal = self.revealHandler
        let secretStore = self.secretStore
        let proxyHandler = self.proxyHandler
        let approvalStore = self.approvalStore

        // Gate the WebSocket handshake by Origin. Sandboxed widgets (opaque
        // origin) send `Origin: null`; a cross-site page sends its own origin.
        // The dashboard/admin load from the loopback bind → `Origin:
        // http://127.0.0.1:<port>`. The allowlist is pinned to that literal bind
        // (not the request's Host header) so DNS rebinding can't forge a match.
        // Blocking non-matching origins keeps the daemon's channels (config
        // carries action command text, plus sensors) reachable only from
        // the trusted loopback pages, not from widget JS. Absent Origin
        // (non-browser clients: tests, curl) is allowed — not a browser
        // cross-origin vector.
        server.appendRoute(
            "GET /ws",
            to: OriginGatedWSHandler(
                inner: .webSocket(HubWSHandler(hub: hub)), port: port))

        server.appendRoute("GET /api/status") { _ in
            HTTPResponse(
                statusCode: .ok,
                headers: [.contentType: "application/json"],
                body: DaemonInfo.statusJSON(startedAt: startedAt)
            )
        }

        server.appendRoute("GET /api/config") { request in
            // Command text goes only to Admin, which needs it to edit and save; everyone else gets the catalogue.
            let current = try configStore.currentJSONAndRevision(redacted: !DaemonServer.isAdmin(request))
            return HTTPResponse(
                statusCode: .ok,
                headers: [.contentType: "application/json", HTTPHeader("X-Vardek-Revision"): current.revision],
                body: current.json
            )
        }

        server.appendRoute("PUT /api/config") { request in
            // Config holds Macro Pad command text: only the trusted Admin writes it.
            try await DaemonServer.adminGatedBody(request) { request, body in
                do {
                    // If-Match is optional for compatibility; Admin always sends it.
                    let applied = try configStore.replaceWithRevision(
                        json: body, expectedRevision: request.headers[HTTPHeader("If-Match")])
                    if let payload = applied.config.broadcastPayload { await hub.broadcast(channel: "config", payloadJSON: payload) }
                    // The revision of this write, not whatever the store holds by now.
                    return HTTPResponse(statusCode: .noContent,
                                        headers: HTTPHeaders([HTTPHeader("X-Vardek-Revision"): applied.revision]))
                } catch ConfigError.conflict {
                    let body = try JSONSerialization.data(withJSONObject: [
                        "error": "Settings changed somewhere else. Your view has been refreshed; please try again."])
                    return HTTPResponse(statusCode: .conflict, headers: [.contentType: "application/json"], body: body)
                } catch let error as ConfigError {
                    let message: String
                    if case .invalid(let reason) = error { message = reason } else { message = "invalid" }
                    let body = try JSONSerialization.data(withJSONObject: ["error": message])
                    return HTTPResponse(
                        statusCode: .badRequest,
                        headers: [.contentType: "application/json"],
                        body: body
                    )
                }
            }
        }

        // Brightness (Phase 12) — auto-dimming over DDC. Only Admin calls it, so the
        // status read and the manual override write both require the Admin marker.
        let brightness = self.brightness
        server.appendRoute("GET /api/brightness") { request in
            try await DaemonServer.adminGated(request) { _ in
                struct Status: Encodable { let available: Bool; let current: Int? }
                let s = await offPool(on: DaemonServer.ddcQueue) { brightness.status() }   // resolves the Edge display number once
                let body = try JSONEncoder().encode(Status(available: s.available, current: s.current))
                return HTTPResponse(statusCode: .ok,
                                    headers: [.contentType: "application/json"], body: body)
            }
        }
        server.appendRoute("POST /api/brightness/set") { request in
            try await DaemonServer.adminGatedBody(request) { _, body in
                guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let value = obj["value"] as? Int, (0...100).contains(value) else {
                    return DaemonServer.badRequest
                }
                return await offPool(on: DaemonServer.ddcQueue) { brightness.setLuminance(value) }
                    ? HTTPResponse(statusCode: .noContent)
                    : HTTPResponse(statusCode: HTTPStatusCode(503, phrase: "Service Unavailable"))
            }
        }

        // Power (Phase 16) — panel status + power-ON over DDC VCP 0xD6. Both routes
        // are Admin-only, same posture as brightness. Power-OFF is deliberately not exposed: hardware testing
        // on the real Xeneon Edge showed writing VCP 0xD6=off drops the panel
        // off IOAVService entirely, leaving no software path to turn it back
        // on — a physical unplug/replug was required to recover. Off is
        // rejected here (not just hidden in Admin) so no other caller can
        // trigger it either; on/status stay because they're harmless and
        // proved correct against real hardware.
        let ddcPower = self.ddcPower
        server.appendRoute("GET /api/power") { request in
            try await DaemonServer.adminGated(request) { _ in
                struct Status: Encodable { let available: Bool; let on: Bool? }
                let s = await offPool(on: DaemonServer.ddcQueue) { ddcPower.status() }
                let body = try JSONEncoder().encode(Status(available: s.available, on: s.on))
                return HTTPResponse(statusCode: .ok,
                                    headers: [.contentType: "application/json"], body: body)
            }
        }
        server.appendRoute("POST /api/power/set") { request in
            try await DaemonServer.adminGatedBody(request) { _, body in
                guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let on = obj["on"] as? Bool else {
                    return DaemonServer.badRequest
                }
                guard on else { return DaemonServer.badRequest }
                return await offPool(on: DaemonServer.ddcQueue) { ddcPower.setPower(on: on) }
                    ? HTTPResponse(statusCode: .noContent)
                    : HTTPResponse(statusCode: HTTPStatusCode(503, phrase: "Service Unavailable"))
            }
        }

        // Software update (Phase 17) — manual check only, no polling. Admin-only;
        // hits GitHub's releases API for a fixed, trusted host, not
        // user-controlled input, so no proxy/SSRF handling needed here.
        let updateChecker = self.updateChecker
        server.appendRoute("GET /api/update/check") { request in
            try await DaemonServer.adminGated(request) { _ in
                let result = await updateChecker.check()
                let body = try JSONEncoder().encode(result)
                return HTTPResponse(statusCode: .ok,
                                    headers: [.contentType: "application/json"], body: body)
            }
        }

        // GET /api/sensors — available raw reading names. Admin-only: it uses it
        // for the gauge datalist.
        let sensorNames = self.sensorNames
        server.appendRoute("GET /api/sensors") { request in
            try await DaemonServer.adminGated(request) { _ in
                struct Envelope: Encodable { let sensors: [String] }
                return HTTPResponse(
                    statusCode: .ok,
                    headers: [.contentType: "application/json"],
                    body: try JSONEncoder().encode(Envelope(sensors: sensorNames())))
            }
        }

        // Display and touch-driver details: Admin-only.
        server.appendRoute("GET /api/system") { request in
            try await DaemonServer.adminGated(request) { _ in
                let launchAgents = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/LaunchAgents")
                return HTTPResponse(
                    statusCode: .ok,
                    headers: [.contentType: "application/json"],
                    body: try SystemInfo.json(
                        displays: SystemInfo.activeDisplays(),
                        touchDriver: SystemInfo.touchDriverStatus(
                            launchAgentsDir: launchAgents,
                            processGrep: { SystemInfo.isProcessRunning(matching: $0) }))
                )
            }
        }

        server.appendRoute("GET /") { _ in assets.response("dashboard/index.html") }
        server.appendRoute("GET /admin") { _ in assets.response("admin/index.html") }

        // Knowledge base: viewer at /docs, its assets under /docs-site/, raw
        // markdown notes (the "MD files" folder) under /docs-src/.
        server.appendRoute("GET /docs") { _ in assets.response("docs-site/index.html") }

        server.appendRoute("GET /api/docs") { _ in
            HTTPResponse(statusCode: .ok, headers: [.contentType: "application/json"],
                         body: try JSONSerialization.data(withJSONObject: ["docs": assets.docNames]))
        }

        server.appendRoute("GET /dashboard/*") { assets.response(for: $0, prefix: "/dashboard", folder: "dashboard") }
        server.appendRoute("GET /docs-site/*") { assets.response(for: $0, prefix: "/docs-site", folder: "docs-site") }
        server.appendRoute("GET /docs-src/*") { assets.response(for: $0, prefix: "/docs-src", folder: "MD files") }
        server.appendRoute("GET /admin/*") { assets.response(for: $0, prefix: "/admin", folder: "admin") }
        server.appendRoute("GET /widgets/*", to: WidgetFileHandler(library: widgetLibrary, authorization: self.authorization))

        // Widget-facing SDK scripts. CORS because sandboxed iframes have the
        // opaque origin 'null'. widget-sdk.js is imported as an ES module;
        // icue-shim.js / canvas-fx.js are classic scripts.
        let cors: [HTTPHeader: String] = [.init("Access-Control-Allow-Origin"): "*"]
        server.appendRoute("GET /vardek.js") { _ in assets.response("dashboard/vardek.js", headers: cors) }
        server.appendRoute("GET /sdk/widget-sdk.js") { _ in assets.response("dashboard/sdk/widget-sdk.js", headers: cors) }
        server.appendRoute("GET /sdk/icue-shim.js") { _ in assets.response("dashboard/sdk/icue-shim.js", headers: cors) }
        server.appendRoute("GET /sdk/canvas-fx.js") { _ in assets.response("dashboard/sdk/canvas-fx.js", headers: cors) }

        server.appendRoute("GET /api/widgets") { _ in
            HTTPResponse(
                statusCode: .ok,
                headers: [.contentType: "application/json"],
                body: try widgetLibrary.libraryJSON(approvalStore: approvalStore)
            )
        }

        // Bound here, not captured through `self`: route closures run concurrently and DaemonServer is not Sendable.
        let authorization = self.authorization
        let helperRunner = self.helperRunner
        server.appendRoute("POST /api/widgets/rescan") { request in
            try await DaemonServer.adminGated(request) { _ in
                await offPool(on: DaemonServer.rescanQueue) {   // hashes every widget file; keychain sweep too
                    widgetLibrary.rescan()
                    authorization.sweepSecrets()   // start (or finish) the 7-day clock for removed widgets
                }
                await helperRunner.tick()
                await hub.broadcast(channel: "widgets", payloadJSON: "{}")
                if let applied = try? configStore.adoptRenamedAddons(source: { widgetLibrary.entry(id: $0)?.source }),
                   let payload = applied.broadcastPayload {
                    await hub.broadcast(channel: "config", payloadJSON: payload)
                }
                return HTTPResponse(statusCode: .noContent)
            }
        }

        server.appendRoute("POST /api/widgets/reveal") { request in
            try await DaemonServer.adminGated(request) { _ in
                try? FileManager.default.createDirectory(
                    at: widgetLibrary.userDir, withIntermediateDirectories: true)
                reveal(widgetLibrary.userDir)
                return HTTPResponse(statusCode: .noContent)
            }
        }

        // GET /background/<file> — wallpaper images served only from backgroundDir.
        // Same filename rules as config validation + resolved-symlink prefix check
        // (WidgetFileHandler pattern): a symlink inside the dir can't escape it.
        let backgroundDir = self.backgroundDir
        server.appendRoute("GET /background/*") { request in
            // ["background", <file>]
            // The session already decoded the path once; decoding again would serve a
            // different file than the one named (a%2541.png -> aA.png).
            guard let parts = DaemonServer.pathParts(request, count: 2),
                  case let name = parts[1],
                  Identifier.isValid(name, as: .backgroundFilename) else {
                return HTTPResponse(statusCode: .notFound)
            }
            guard let data = readBackgroundFile(name, in: backgroundDir) else {
                return HTTPResponse(statusCode: .notFound)
            }
            let types = ["png": "image/png", "jpg": "image/jpeg",
                         "jpeg": "image/jpeg", "webp": "image/webp"]
            let contentType = types[URL(fileURLWithPath: name).pathExtension.lowercased()] ?? "application/octet-stream"
            return HTTPResponse(statusCode: .ok,
                                headers: [.contentType: contentType],
                                body: data)
        }

        // Field-copy + validate + persist lives in ConfigStore.activateProfile — this route only resolves the
        // name, broadcasts the result, and picks the HTTP status.
        @Sendable func activateProfile(named name: String) async throws -> HTTPResponse {
            guard let applied = try configStore.activateProfile(named: name) else {
                return HTTPResponse(statusCode: .notFound)
            }
            if let payload = applied.broadcastPayload { await hub.broadcast(channel: "config", payloadJSON: payload) }
            return HTTPResponse(statusCode: .noContent)
        }

        // POST /api/profiles/<name>/activate — Admin-only scene switch.
        server.appendRoute("POST /api/profiles/*") { request in
            try await DaemonServer.adminGated(request) { request in
                // ["api", "profiles", <name>, "activate"]
                guard let parts = DaemonServer.pathParts(request, count: 4), parts[3] == "activate",
                      !parts[2].isEmpty else {
                    return DaemonServer.badRequest
                }
                return try await activateProfile(named: parts[2])
            }
        }

        // Owner-authored touch actions run only through POST /api/widget-actions/... below
        // (the macro-pad's placement). There is deliberately no other route that runs one:
        // the old Admin-invoked POST /api/actions/<id>/run had no caller.
        let actionRunner = self.actionRunner

        server.appendRoute("POST /api/background/reveal") { request in
            try await DaemonServer.adminGated(request) { _ in
                try? FileManager.default.createDirectory(
                    at: backgroundDir, withIntermediateDirectories: true)
                reveal(backgroundDir)
                return HTTPResponse(statusCode: .noContent)
            }
        }

        // Widget ids (and action/instance ids, which share the rule) vs secret key names (UNIFI_KEY).
        let validIdent: @Sendable (String) -> Bool = { Identifier.isValid($0, as: .widgetID) }
        let validSecretKey: @Sendable (String) -> Bool = { Identifier.isValid($0, as: .secretKey) }

        // Every approval and secret decision — lookup, approval, locking, the 404/409/403 vocabulary —
        // lives in InstallationAuthorization; the routes below only parse the path and call it.
        // (`authorization` is bound once, above the rescan route, which also needs it.)
        @Sendable func failure(_ error: Error) -> HTTPResponse { HTTPRejection.response(for: error) }

        server.appendRoute("POST /api/widgets/*") { request in
            try await DaemonServer.adminGatedBody(request) { request, body in
                guard let parts = DaemonServer.pathParts(request, count: 4), validIdent(parts[2]),
                      ["approve", "migrate-secrets", "mac-access"].contains(parts[3]),
                      let obj = try? JSONSerialization.jsonObject(with: body) as? [String: String] else {
                    return DaemonServer.badRequest
                }
                do {
                    try await offPoolThrowing(on: keychainQueue) {
                        if parts[3] == "approve" {
                            try authorization.approve(parts[2], installation: obj["installationID"])
                        } else if parts[3] == "mac-access" {
                            try authorization.allowMacAccess(parts[2], installation: obj["installationID"])
                        } else {
                            try authorization.migrateLegacySecrets(parts[2], installation: obj["installationID"])
                        }
                    }
                    await helperRunner.tick()
                    await hub.broadcast(channel: "widgets", payloadJSON: "{}")
                    return HTTPResponse(statusCode: .noContent)
                } catch { return failure(error) }
            }
        }
        server.appendRoute("DELETE /api/widgets/*") { request in
            try await DaemonServer.adminGated(request) { request in
                guard let parts = DaemonServer.pathParts(request, count: 4), validIdent(parts[2]),
                      ["approval", "mac-access"].contains(parts[3]) else {
                    return DaemonServer.badRequest
                }
                let installation = request.headers[HTTPHeader("X-Vardek-Installation")]
                do {
                    try await offPoolThrowing(on: keychainQueue) {
                        if parts[3] == "approval" {
                            try authorization.revoke(parts[2], installation: installation)
                        } else {
                            try authorization.denyMacAccess(parts[2], installation: installation)
                        }
                    }
                    await helperRunner.tick()
                    await hub.broadcast(channel: "widgets", payloadJSON: "{}")
                    return HTTPResponse(statusCode: .noContent)
                } catch {
                    // revoke removes the grant before it can fail (a Keychain delete), so a failure
                    // still changes what is allowed to run: dashboards must drop the mounted frame.
                    // Turning Mac access off is the same: off in memory before saving can fail.
                    await helperRunner.tick()
                    await hub.broadcast(channel: "widgets", payloadJSON: "{}")
                    return failure(error)
                }
            }
        }
        server.appendRoute("GET /api/widgets/*") { request in
            try await DaemonServer.relayGated(request) { request in
                guard let parts = DaemonServer.pathParts(request, count: 4), validIdent(parts[2]), parts[3] == "helper" else {
                    return DaemonServer.badRequest
                }
                do {
                    let body = try await helperRunner.result(
                        parts[2], installation: request.headers[HTTPHeader("X-Vardek-Installation")])
                    return HTTPResponse(statusCode: .ok, headers: [.contentType: "application/json"], body: body)
                } catch { return failure(error) }
            }
        }
        server.appendRoute("POST /api/widget-actions/*") { request in
            try await DaemonServer.relayGated(request) { request in
                guard let parts = DaemonServer.pathParts(request, count: 5),
                      validIdent(parts[2]), validIdent(parts[3]), parts[4] == "run" else { return DaemonServer.badRequest }
                do {
                    let entry = try authorization.entry(parts[2], installation: request.headers[HTTPHeader("X-Vardek-Installation")])
                    guard entry.isBundled, entry.manifest.id == "com.vardek.macro-pad" else {
                        return HTTPResponse(statusCode: .forbidden)
                    }
                    // The action must be one this placement lists (settings.actions, comma-separated;
                    // empty means every action), so one pad cannot fire another pad's buttons.
                    guard let instanceID = request.headers[HTTPHeader("X-Vardek-Instance")],
                          validIdent(instanceID) else { return DaemonServer.badRequest }
                    guard let instance = configStore.config.widgets.first(where: {
                              $0.instanceId == instanceID && $0.widgetId == parts[2] && $0.enabled }) else {
                        return HTTPResponse(statusCode: .forbidden)
                    }
                    var listed: [String] = []
                    if case .string(let raw)? = instance.settings["actions"] {
                        listed = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    }
                    guard listed.isEmpty || listed.contains(parts[3]) else { return HTTPResponse(statusCode: .forbidden) }
                    guard let action = configStore.config.actions.first(where: { $0.id == parts[3] }) else {
                        return HTTPResponse(statusCode: .notFound)
                    }
                    if action.type == "profile" { return try await activateProfile(named: action.command) }
                    return Self.actionResponse(actionRunner.run(action))
                } catch { return failure(error) }
            }
        }
        server.appendRoute("GET /api/secrets/*") { request in
            try await DaemonServer.relayGated(request) { request in
                guard let parts = DaemonServer.pathParts(request, count: 3), validIdent(parts[2]) else { return DaemonServer.badRequest }
                do {
                    // widgets read their status unprivileged; Admin also sees legacy keys
                    let installation = request.headers[HTTPHeader("X-Vardek-Installation")]
                    let admin = DaemonServer.isAdmin(request)
                    let status = try await offPoolThrowing(on: keychainQueue) {
                        try authorization.secretStatus(parts[2], installation: installation, admin: admin)
                    }
                    let keys = status.keys.map { ["key": $0.key, "set": $0.isSet] as [String: Any] }
                    let data = try JSONSerialization.data(withJSONObject: [
                        "keys": keys, "legacyKeys": status.legacyKeys, "approved": status.approved])
                    return HTTPResponse(statusCode: .ok, headers: [.contentType: "application/json"], body: data)
                } catch { return failure(error) }
            }
        }
        server.appendRoute("PUT /api/secrets/*") { request in
            try await DaemonServer.adminGatedBody(request) { request, body in
                guard let parts = DaemonServer.pathParts(request, count: 4), validIdent(parts[2]), validSecretKey(parts[3]),
                      let obj = try? JSONSerialization.jsonObject(with: body) as? [String: String], let value = obj["value"] else {
                    return DaemonServer.badRequest
                }
                do {
                    try await offPoolThrowing(on: keychainQueue) {
                        try authorization.setSecret(parts[2], installation: obj["installationID"], key: parts[3], value: value)
                    }
                    await hub.broadcast(channel: "secrets", payloadJSON: #"{"widgetId":"\#(parts[2])"}"#)
                    return HTTPResponse(statusCode: .noContent)
                } catch { return failure(error) }
            }
        }
        server.appendRoute("DELETE /api/secrets/*") { request in
            try await DaemonServer.adminGated(request) { request in
                guard let parts = DaemonServer.pathParts(request, count: 4), validIdent(parts[2]), validSecretKey(parts[3]) else { return DaemonServer.badRequest }
                do {
                    let installation = request.headers[HTTPHeader("X-Vardek-Installation")]
                    try await offPoolThrowing(on: keychainQueue) {
                        try authorization.deleteSecret(parts[2], installation: installation, key: parts[3])
                    }
                    await hub.broadcast(channel: "secrets", payloadJSON: #"{"widgetId":"\#(parts[2])"}"#)
                    return HTTPResponse(statusCode: .noContent)
                } catch { return failure(error) }
            }
        }

        // POST /api/proxy — outbound HTTP proxy with allowlist + SSRF guards
        server.appendRoute("POST /api/proxy") { request in
            try await DaemonServer.relayGatedBody(request) { _, rawBody in
                guard let obj = try? JSONSerialization.jsonObject(with: rawBody) as? [String: Any] else {
                    let d = try JSONSerialization.data(withJSONObject: ["error": "invalid JSON"])
                    return HTTPResponse(statusCode: .badRequest,
                                        headers: [.contentType: "application/json"], body: d)
                }
                return await proxyHandler.handle(obj, widgetLibrary: widgetLibrary,
                                                 secretStore: secretStore, approvalStore: approvalStore)
            }
        }
        return RequestSecurityHandler(inner: server, policy: RequestSecurityPolicy(port: port))
    }
}
