import AppKit
import Foundation
import WebKit
import Testing
import FlyingFox
import VardekIPC
import Darwin
import EdgeShellKit
@testable import EdgeDaemonKit

private actor NativeAssetRequests {
    var paths: Set<String> = []
    func record(_ path: String) { paths.insert(path) }
}

/// Exercise real routes/assets while excluding hardware, processes, and user data.
private struct NativeAssetHandler: HTTPHandler {
    let inner: any HTTPHandler
    let requests: NativeAssetRequests
    func handleRequest(_ request: HTTPRequest) async throws -> HTTPResponse {
        await requests.record(request.path)
        let body: String?
        switch request.path {
        case "/api/system": body = #"{"displays":[],"touchDriver":{"installed":false,"running":false}}"#
        case "/api/brightness", "/api/power": body = #"{"available":false}"#
        default: body = nil
        }
        if let body { return HTTPResponse(statusCode: .ok, headers: HTTPHeaders([.contentType: "application/json"]), body: Data(body.utf8)) }
        return try await inner.handleRequest(request)
    }
}

// Needs a window server session for WKWebView and NSApplication; a headless
// runner traps instead of failing. Skipped there, always run on a real Mac.
@Suite(.serialized, .enabled(if: TestHost.canRunWebKit)) @MainActor
struct NativeHostSecurityTests {
    private func fixture(_ body: (WKWebView, NativeDaemonClient, NativeDaemonSession) async throws -> Void) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dashboard = root.appendingPathComponent("dashboard")
        let widget = root.appendingPathComponent("widgets/probe")
        try FileManager.default.createDirectory(at: dashboard, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        try Data(#"{"id":"probe","name":"Probe"}"#.utf8).write(to: widget.appendingPathComponent("manifest.json"))
        try Data("""
        <html><body>Widget<script>
        window.webkit.messageHandlers.vardekTransport.postMessage({operation:'http',method:'GET',path:'/api/config'})
          .then(() => parent.postMessage('escaped','*'), () => parent.postMessage('denied','*'));
        </script></body></html>
        """.utf8).write(to: widget.appendingPathComponent("index.html"))
        try Data("// fixture bridge asset".utf8).write(to: dashboard.appendingPathComponent("vardek.js"))
        try Data("""
        addEventListener('message', e => {window.childResult=e.data;window.childOrigin=e.origin});
        window.framesSeen=[];
        fetch('/api/status').then(r => r.json()).then(s => window.statusOK=!!s);
        const ws=new WebSocket('ws://local/ws');
        ws.onopen=()=>ws.send(JSON.stringify({type:'subscribe',channels:['config']}));
        ws.onmessage=e=>window.framesSeen.push(JSON.parse(e.data));
        fetch('/api/widgets').then(r=>r.json()).then(s=>{
          const w=s.widgets[0]; const frame=document.createElement('iframe');frame.sandbox='allow-scripts';
          frame.src='vardek-widget://local/widgets/'+w.id+'/'+w.installationID+'/index.html';document.body.appendChild(frame);
        });
        """.utf8).write(to: dashboard.appendingPathComponent("fixture.js"))
        try Data(#"<html><body><div id="ready">Native fixture</div><script src="/dashboard/fixture.js"></script></body></html>"#.utf8)
            .write(to: dashboard.appendingPathComponent("index.html"))
        let store = try ConfigStore(url: root.appendingPathComponent("config.json"))
        // A historical port setting must not become a new network authority.
        var config = store.config
        config.daemon.port = 18139
        try store.replace(with: config)
        let hub = SubscriptionHub()
        await hub.broadcast(channel: "config", payloadJSON: "{\"fixture\":true}")
        let server = DaemonServer(port: 8137, repoRoot: root, configStore: store, hub: hub,
            widgetLibrary: WidgetLibrary(bundledDir: root.appendingPathComponent("widgets"), userDir: root.appendingPathComponent("absent")),
            secretStore: InMemorySecretStore(), actionRunner: ActionRunner(exec: { _, _ in }))
        let session = NativeDaemonSession(handler: server.makeHandler(), hub: hub)
        let requests = Pipe(), replies = Pipe()
        let task = Task { try await session.run(input: requests.fileHandleForReading, output: replies.fileHandleForWriting) }
        let client = NativeDaemonClient(input: replies.fileHandleForReading, output: requests.fileHandleForWriting)
        let url = URL(string: "vardek-app://local/")!
        let host = SecureWebHost(trustedURL: url, session: client)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        host.configure(configuration: configuration)
        configuration.setURLSchemeHandler(NativePageSchemeHandler(session: client), forURLScheme: "vardek-app")
        configuration.setURLSchemeHandler(WidgetSchemeHandler(session: client), forURLScheme: "vardek-widget")
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
        view.navigationDelegate = host; view.uiDelegate = host
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { view.stopLoading(); view.navigationDelegate=nil; view.uiDelegate=nil; window.contentView=nil; window.close(); client.invalidate(); task.cancel() }
        view.load(URLRequest(url: url))
        try await body(view, client, session)
        withExtendedLifetime(host) {}
    }

    private func wait(_ view: WKWebView, _ expression: String) async throws {
        for _ in 0..<100 {
            if (try? await view.evaluateJavaScript(expression)) as? Bool == true { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        Issue.record("Native host condition did not become true: \(expression)")
        throw URLError(.timedOut)
    }

    @Test func privateTransportLoadsUIAndEventsButRejectsWidgetBridge() async throws {
        try await fixture { view, _, _ in
            try await wait(view, "window.statusOK === true && window.framesSeen?.some(f=>f.channel==='config') && window.childResult==='denied'")
            #expect((try await view.evaluateJavaScript("window.childOrigin")) as? String == "null")
            #expect(view.url?.scheme == "vardek-app")
            // Reopening the page must replace its subscription instead of failing duplicate-open.
            view.reload()
            try await wait(view, "window.statusOK === true && window.framesSeen?.some(f=>f.channel==='config')")
        }
    }

    @Test func deadSessionCannotServeNewUIOrAPI() async throws {
        try await fixture { view, client, _ in
            try await wait(view, "window.statusOK === true")
            client.invalidate()
            do {
                _ = try await client.request(method: "GET", path: "/api/status")
                Issue.record("Invalidated session must reject new requests")
            } catch { }
            _ = try await view.evaluateJavaScript("window.rejected=false;fetch('/api/config').catch(()=>window.rejected=true);void 0")
            try await wait(view, "window.rejected === true")
        }
    }

    private func assetFixture(path: String, _ body: (WKWebView, ConfigStore, SubscriptionHub, NativeAssetRequests) async throws -> Void) async throws {
        _ = NSApplication.shared
        var assets = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { assets.deleteLastPathComponent() }
        if let override = ProcessInfo.processInfo.environment["VARDEK_TEST_ASSET_ROOT"] {
            assets = URL(fileURLWithPath: override, isDirectory: true)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-native-assets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("widgets"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for directory in ["dashboard", "admin", "docs-site"] {
            try FileManager.default.copyItem(at: assets.appendingPathComponent(directory), to: root.appendingPathComponent(directory))
        }
        // The shipped Help set (make-app copies docs-public to "MD files").
        // Source tree has docs-public; a staged app bundle (VARDEK_TEST_ASSET_ROOT) has "MD files".
        let helpSet = ["docs-public", "MD files"].map { assets.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
        if let helpSet { try FileManager.default.copyItem(at: helpSet, to: root.appendingPathComponent("MD files")) }
        // Its own widget, so the test does not need the ones Vardek ships.
        let clock = root.appendingPathComponent("widgets/com.vardek.clock")
        try FileManager.default.createDirectory(at: clock, withIntermediateDirectories: true)
        try Data(#"{"id":"com.vardek.clock","name":"Clock","version":"1.0.0","entry":"index.html","sizes":[{"cols":1,"rows":1}]}"#.utf8)
            .write(to: clock.appendingPathComponent("manifest.json"))
        try Data("<!doctype html><html><head><meta charset=\"utf-8\"></head><body><script>document.body.textContent=new Date().toLocaleTimeString()</script></body></html>".utf8)
            .write(to: clock.appendingPathComponent("index.html"))
        let store = try ConfigStore(url: root.appendingPathComponent("config.json"))
        var config = store.config
        config.widgets = [.init(widgetId: "com.vardek.clock", instanceId: "native-clock", enabled: true,
                                slot: .init(col: 0, row: 0, cols: 1, rows: 1), settings: [:])]
        config.grid.gutterPx = 8
        try store.replace(with: config)
        let hub = SubscriptionHub()
        await hub.broadcast(channel: "config", payloadJSON: String(decoding: try store.currentJSON(), as: UTF8.self))
        let server = DaemonServer(port: 8137, repoRoot: root, configStore: store, hub: hub,
            widgetLibrary: WidgetLibrary(bundledDir: root.appendingPathComponent("widgets"), userDir: root.appendingPathComponent("absent")),
            secretStore: InMemorySecretStore(), approvalStore: try WidgetApprovalStore(),
            backgroundDir: root.appendingPathComponent("background"), actionRunner: ActionRunner(exec: { _, _ in }), sensorNames: { [] })
        server.revealHandler = { _ in }
        let recorded = NativeAssetRequests()
        let session = NativeDaemonSession(handler: NativeAssetHandler(inner: server.makeHandler(), requests: recorded), hub: hub)
        let requests = Pipe(), replies = Pipe()
        let task = Task { try await session.run(input: requests.fileHandleForReading, output: replies.fileHandleForWriting) }
        let client = NativeDaemonClient(input: replies.fileHandleForReading, output: requests.fileHandleForWriting)
        let url = URL(string: "vardek-app://local" + path)!
        let host = SecureWebHost(trustedURL: url, allowWidgets: path == "/", session: client)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(WKUserScript(source: """
        window.nativeAssetErrors=[];window.nativeWidgetReady=false;
        const reportNativeAssetError = text => {
          if (self===top) nativeAssetErrors.push(text);
          else parent.postMessage({nativeAssetError:text}, '*');
        };
        addEventListener('error', e => reportNativeAssetError(e.message || 'resource load error'), true);
        document.addEventListener('securitypolicyviolation', e => reportNativeAssetError('CSP ' + e.violatedDirective + ' ' + e.blockedURI));
        addEventListener('unhandledrejection', e => reportNativeAssetError(String(e.reason)));
        addEventListener('message', e => {
          if(e.data && e.data.vardek==='ready') window.nativeWidgetReady=e.origin==='null';
          if(e.data && e.data.nativeAssetError) nativeAssetErrors.push(e.data.nativeAssetError);
        });
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        host.configure(configuration: configuration)
        configuration.setURLSchemeHandler(NativePageSchemeHandler(session: client), forURLScheme: "vardek-app")
        configuration.setURLSchemeHandler(WidgetSchemeHandler(session: client), forURLScheme: "vardek-widget")
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 760), configuration: configuration)
        view.navigationDelegate = host; view.uiDelegate = host
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { view.stopLoading(); view.navigationDelegate=nil; view.uiDelegate=nil; window.contentView=nil; window.close(); client.invalidate(); task.cancel() }
        view.load(URLRequest(url: url))
        try await body(view, store, hub, recorded)
        #expect((try await view.evaluateJavaScript("window.nativeAssetErrors")) as? [String] == [])
        #expect(view.url?.scheme == "vardek-app")
        #expect((try await view.evaluateJavaScript("performance.getEntriesByType('resource').every(r=>r.name.startsWith('vardek-app:') || r.name.startsWith('vardek-widget:') || r.name.startsWith('data:'))")) as? Bool == true)
        withExtendedLifetime(host) {}
    }

    @Test func actualDashboardBootsClockAndReceivesLiveConfigOverIPC() async throws {
        try await assetFixture(path: "/") { view, store, hub, recorded in
            try await wait(view, "!document.getElementById('boot') && document.querySelector('.widget-cell iframe') && window.nativeWidgetReady")
            #expect((try await view.evaluateJavaScript("document.getElementById('grid').style.gap")) as? String == "8px")
            var updated = store.config
            updated.grid.gutterPx = 14
            try store.replace(with: updated)
            await hub.broadcast(channel: "config", payloadJSON: String(decoding: try store.currentJSON(), as: UTF8.self))
            try await wait(view, "document.getElementById('grid').style.gap === '14px'")
            let paths = await recorded.paths
            #expect(paths.contains("/dashboard/src/runtime.js"))
            #expect(paths.contains("/api/config") && paths.contains("/api/widgets"))
            #expect(paths.contains("/vardek.js"))
            #expect(paths.contains { $0.hasPrefix("/widgets/com.vardek.clock/") && $0.hasSuffix("/index.html") })
        }
    }

    @Test func actualAdminBootsStatusAndConfigAndReceivesLiveConfigOverIPC() async throws {
        try await assetFixture(path: "/admin") { view, store, hub, recorded in
            try await wait(view, "document.getElementById('status-table').textContent.includes('version') && document.getElementById('config').textContent.includes('native-clock') && document.getElementById('ws-text').textContent.includes('connected') && document.getElementById('sys-displays').children.length > 0")
            #expect((try await view.evaluateJavaScript("Array.from(document.querySelectorAll('#status-table .kv')).find(row=>row.querySelector('.k').textContent==='version').querySelector('.v').textContent")) as? String == DaemonInfo.version)
            var updated = store.config
            updated.carousel.intervalSec = 47
            try store.replace(with: updated)
            await hub.broadcast(channel: "config", payloadJSON: String(decoding: try store.currentJSON(), as: UTF8.self))
            try await wait(view, "JSON.parse(document.getElementById('config').textContent).carousel.intervalSec === 47 && document.getElementById('w-interval').value === '47'")
            #expect((try await view.evaluateJavaScript("document.getElementById('w-error').hidden && document.getElementById('sys-error').hidden")) as? Bool == true)
            let paths = await recorded.paths
            #expect(paths.contains("/admin") && paths.contains("/api/status") && paths.contains("/api/config"))
            #expect(paths.contains("/admin/tab-channels.js"))
        }
    }

    @Test func actualAdminSavesWithRevisionAndRefusesStaleEdits() async throws {
        try await assetFixture(path: "/admin") { view, store, _, _ in
            try await wait(view, "document.getElementById('config').textContent.includes('native-clock')")
            let setInterval = { (value: Int) in
                "(() => { const i = document.getElementById('w-interval'); i.value = '\(value)'; i.dispatchEvent(new Event('change')); })()"
            }
            // A normal save goes through the revision-checked path.
            _ = try await view.evaluateJavaScript(setInterval(41))
            try await wait(view, "document.getElementById('w-error').hidden === true")
            for _ in 0..<50 where store.config.carousel.intervalSec != 41 { try await Task.sleep(for: .milliseconds(50)) }
            #expect(store.config.carousel.intervalSec == 41)
            // Another writer changes config with no broadcast: Admin's revision is now stale.
            var other = store.config
            other.carousel.intervalSec = 99
            try store.replace(with: other)
            _ = try await view.evaluateJavaScript(setInterval(42))
            try await wait(view, "document.getElementById('w-error').hidden === false && document.getElementById('w-error').textContent.includes('changed somewhere else')")
            #expect(store.config.carousel.intervalSec == 99)   // not silently overwritten
            // The conflict refreshed Admin's view to the latest config.
            try await wait(view, "JSON.parse(document.getElementById('config').textContent).carousel.intervalSec === 99")
        }
    }

    @Test func actualHelpViewerLoadsPagesWhoseNamesContainSpaces() async throws {
        try await assetFixture(path: "/docs") { view, _, _, recorded in
            // Every Help page name has spaces ("Vardek - Getting Started").
            try await wait(view, "document.querySelectorAll('nav a, #nav a, [data-doc]').length > 0 && document.body.textContent.length > 200 && !document.body.textContent.includes('Failed to load')")
            let failed = try await view.evaluateJavaScript("document.body.textContent.includes('Failed to load')") as? Bool
            #expect(failed == false)
            let paths = await recorded.paths
            #expect(paths.contains { $0.hasPrefix("/docs-src/") && $0.contains(" ") })
        }
    }

    @Test func staleResponseCannotCompleteFreshSessionRequest() async throws {
        let oldRequests = Pipe(), oldReplies = Pipe()
        let old = NativeDaemonClient(input: oldReplies.fileHandleForReading, output: oldRequests.fileHandleForWriting)
        let oldTask = Task { try await old.request(method: "GET", path: "/api/status") }
        let staleRequest = try await readRequest(oldRequests.fileHandleForReading)
        old.invalidate()
        try oldReplies.fileHandleForWriting.close()
        try oldRequests.fileHandleForReading.close()
        do { _ = try await oldTask.value; Issue.record("Old session request unexpectedly completed") } catch { }

        let requests = Pipe(), replies = Pipe()
        let fresh = NativeDaemonClient(input: replies.fileHandleForReading, output: requests.fileHandleForWriting)
        defer { fresh.invalidate(); try? requests.fileHandleForReading.close(); try? replies.fileHandleForWriting.close() }
        let freshTask = Task { try await fresh.request(method: "GET", path: "/api/status") }
        let freshRequest = try await readRequest(requests.fileHandleForReading)
        #expect(freshRequest.id != staleRequest.id)
        try IPCFraming.write(JSONEncoder().encode(IPCResponse(id: staleRequest.id, status: 200, body: Data("stale".utf8))), to: replies.fileHandleForWriting)
        try IPCFraming.write(JSONEncoder().encode(IPCResponse(id: freshRequest.id, status: 200, body: Data("fresh".utf8))), to: replies.fileHandleForWriting)
        let response = try await freshTask.value
        #expect(response.id == freshRequest.id)
        #expect(response.body == Data("fresh".utf8))
    }

    private func readRequest(_ handle: FileHandle) async throws -> IPCRequest {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    guard Darwin.poll(&descriptor, 1, 5000) > 0,
                          let bytes = try IPCFraming.read(from: handle) else { throw URLError(.timedOut) }
                    continuation.resume(returning: try JSONDecoder().decode(IPCRequest.self, from: bytes))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    @Test func unsignedReplacementAndUntrustedParentAreRejected() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("app")
        defer { try? FileManager.default.removeItem(at: root) }
        let daemon = root.appendingPathComponent("Contents/MacOS/EdgeDaemon")
        try FileManager.default.createDirectory(at: daemon.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fake daemon".utf8).write(to: daemon)
        #expect(throws: (any Error).self) { try NativeDaemonTrust.validatedChildRequirement(app: root, daemon: daemon) }
        #expect(throws: (any Error).self) { try BundledWidgetTrust.validateParent(resourceRoot: root.appendingPathComponent("Contents/Resources")) }
    }
}
