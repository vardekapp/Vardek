import AppKit
import Foundation
import FlyingFox
import WebKit
import Testing
@testable import EdgeDaemonKit
import EdgeShellKit
import VardekIPC

/// Real WebKit enforcement: response headers alone cannot prove isolation.
// Needs a window server session for WKWebView; a headless runner traps instead
// of failing. Skipped there, always run on a real Mac.
@Suite(.serialized, .enabled(if: TestHost.canRunWebKit))
@MainActor
struct WidgetBrowserSecurityTests {
    /// Browser fixture: `base` is the trusted page (`vardek-app://local/` over the
    /// private session, or the DEBUG TCP listener when `native` is false);
    /// `capture` is a loopback receiver that must never get a request.
    struct Browser {
        let view: WKWebView
        let base: URL
        let capture: URL
        let log: ScriptLog
        /// Every `/widgets/` request the daemon answered over the private session,
        /// as `"<path> <Range or -> <status>"`.
        let requests: ScriptLog
    }

    /// Serves the owned redirect fixture over the private session; everything
    /// else goes to the real daemon routes.
    private struct RedirectFixture: HTTPHandler {
        let inner: any HTTPHandler
        let capture: URL
        let log: ScriptLog
        let requests: ScriptLog
        func handleRequest(_ request: HTTPRequest) async throws -> HTTPResponse {
            if request.path.hasPrefix("/widgets/test/"), request.path.hasSuffix("/redirect.html") {
                log.append("redirect")
                return HTTPResponse(statusCode: .found, headers: HTTPHeaders([.location: capture.absoluteString]))
            }
            let response = try await inner.handleRequest(request)
            if request.path.hasPrefix("/widgets/") {
                requests.append("\(request.path) \(request.headers[.range] ?? "-") \(response.statusCode.code)")
            }
            return response
        }
    }

    /// `realDashboard` serves the shipped dashboard runtime instead of the fixture parent page,
    /// with the `test` widget on page 0 and `other` on page 1.
    func withBrowser(native: Bool = true, approveLink: Bool = false, bundledSmoke: Bool = false, realDashboard: Bool = false,
                     extraFiles: [String: Data] = [:], widgetLoadScript: String = "",
                     _ body: (Browser) async throws -> Void) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vardek-browser-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let widget = root.appendingPathComponent("widgets/test")
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("dashboard"), withIntermediateDirectories: true)
        try Data(#"{"id":"test","name":"Test","entry":"./index.html"}"#.utf8)
            .write(to: widget.appendingPathComponent("manifest.json"))
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repo.deleteLastPathComponent() }
        // Explicit test-only override to exercise the assembled bundle's exact assets.
        if let assets = ProcessInfo.processInfo.environment["VARDEK_TEST_ASSET_ROOT"] {
            repo = URL(fileURLWithPath: assets, isDirectory: true)
        }
        try FileManager.default.copyItem(at: repo.appendingPathComponent("dashboard/vardek.js"),
                                        to: root.appendingPathComponent("dashboard/vardek.js"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("dashboard/sdk"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repo.appendingPathComponent("dashboard/sdk/widget-sdk.js"),
                                        to: root.appendingPathComponent("dashboard/sdk/widget-sdk.js"))
        if bundledSmoke {
            for folder in try FileManager.default.contentsOfDirectory(at: repo.appendingPathComponent("widgets"), includingPropertiesForKeys: nil) {
                try FileManager.default.copyItem(at: folder, to: root.appendingPathComponent("widgets").appendingPathComponent(folder.lastPathComponent))
            }
            for asset in ["icue-shim.js", "canvas-fx.js"] {
                try FileManager.default.copyItem(at: repo.appendingPathComponent("dashboard/sdk/\(asset)"), to: root.appendingPathComponent("dashboard/sdk/\(asset)"))
            }
        }
        let attackCases = browserNavigationAttacks.enumerated().map { "case '\($0.offset)': { \($0.element); break; }" }.joined(separator: "\n").replacingOccurrences(of: "</script>", with: "<\\/script>")
        let probe = """
        window.probe = {scriptRan: true, sdkLoaded: !!window.Vardek, ownScriptRan: window.ownScriptRan === true, otherScriptRan: window.otherScriptRan === true, configReadable: false, mutationAccepted: false};
        addEventListener('message', async e => {
          if(e.data.attack) { window.escaped=false; try { switch(e.data.attack) { \(attackCases) } } catch (_) {} parent.postMessage({attempted:true}, '*'); }
          if(e.data.ping) parent.postMessage({pong:true, escaped:window.escaped === true}, '*');
          if(e.data.media) {
            const m = e.data.media, el = document.createElement(m.tag || 'audio');
            const state = {id:m.id, playing:false, error:0, rejected:'', violations:[]};
            const report = () => parent.postMessage({media:state}, '*');
            document.addEventListener('securitypolicyviolation', v => { state.violations.push(v.effectiveDirective); report(); });
            el.addEventListener('error', () => { state.error = el.error ? el.error.code : -1; report(); });
            el.addEventListener('timeupdate', () => { if(el.currentTime > 0) { state.playing = true; report(); } });
            el.src = m.src === 'blob:' ? URL.createObjectURL(new Blob([new Uint8Array([255, 251, 144, 196])])) : m.src;
            document.body.appendChild(el);
            el.play().catch(err => { state.rejected = err.name; report(); });
          }
          if(e.data.rangeFetch) fetch(e.data.rangeFetch.src, {headers:{Range:e.data.rangeFetch.range}}).catch(() => {})
            .then(() => parent.postMessage({rangeFetched:true}, '*'));
          if(e.data.nativeProbe) {
            try { await window.webkit.messageHandlers.vardekHost.postMessage({method:'bootstrap'}); parent.postMessage({nativeAllowed:true}, '*'); }
            catch (_) { parent.postMessage({nativeDenied:true}, '*'); }
          }
        });
        if(window.Vardek) Vardek.subscribe('test', data => {
          parent.postMessage({relayReady: Vardek.ready && Vardek.settings.test === 'ok' && data.value === 42}, '*');
        });
        Promise.all([
          fetch('/api/config').then(r => { probe.configReadable = r.ok; }).catch(() => {}),
          fetch('/api/widgets/rescan', {method:'POST', headers:{'X-Vardek-Relay':'1'}})
            .then(r => { probe.mutationAccepted = r.status === 204; }).catch(() => {})
        ]).then(() => { probe.done = true; parent.postMessage({probe: probe}, '*'); });
        \(widgetLoadScript)
        """
        try Data("window.ownScriptRan = true;".utf8).write(to: widget.appendingPathComponent("own.js"))
        let other = root.appendingPathComponent("widgets/other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data(#"{"id":"other","name":"Other"}"#.utf8).write(to: other.appendingPathComponent("manifest.json"))
        try Data("window.otherScriptRan = true;".utf8).write(to: other.appendingPathComponent("other.js"))
        // Keyed by path under the widgets folder: "test/tone.mp3", "other/tone.mp3".
        for (path, data) in extraFiles { try data.write(to: root.appendingPathComponent("widgets").appendingPathComponent(path)) }
        let html = """
        <html><head><script src="./own.js"></script><script src="/widgets/other/other.js"></script></head><body><script>\(probe)</script><script type="module">
        import {xemd} from '/sdk/widget-sdk.js';
        const settings = await xemd.settings.get();
        parent.postMessage({moduleReady: settings.test === 'ok'}, '*');
        </script></body></html>
        """
        for name in ["index.html", "secondary.html", "secondary.htm"] {
            try Data(html.utf8).write(to: widget.appendingPathComponent(name))
        }
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\"><script><![CDATA[\(probe)]]></script></svg>".utf8)
            .write(to: widget.appendingPathComponent("secondary.svg"))
        // Unsandboxed parent: only the response policy can isolate its child.
        // Trusted pages run no inline script (CSP), so the parent logic is a file.
        let parentScript = """
        addEventListener('message', e => {
          if(e.source !== document.getElementById('widget').contentWindow) return;
          if(e.data.attempted) window.attempted = true;
          if(e.data.pong) { window.pong = true; window.escaped = e.data.escaped; }
          if(e.data.media) (window.media ||= {})[e.data.media.id] = e.data.media;
          if(e.data.rangeFetched) window.rangeFetched = true;
          if(e.data.loadMedia) window.loadMedia = Object.assign(window.loadMedia || {}, e.data.loadMedia);
          if(e.data.nativeDenied) window.nativeDenied = true;
          if(e.data.nativeAllowed) window.nativeAllowed = true;
          if(e.data.probe) window.probe = Object.assign({},e.data.probe,{opaque:e.origin==='null'});
          if(e.data.smokeError) (window.smokeErrors ||= []).push(e.data.smokeError);
          if(e.data.smokeResult) window.smokeResult = e.data.smokeResult;
          if(e.data.vardek === 'ready') {
            window.widgetReady = true;
            e.source.postMessage({vardek:'init',settings:window.smokeSettings || {test:'ok'},size:{width:640,height:480},actions:[],instanceId:'test-1'}, '*');
            e.source.postMessage({vardek:'data',channel:'test',payload:{value:42}}, '*');
          }
          if(e.data.type === 'xemd:request' && e.data.method === 'settings.get')
            e.source.postMessage({type:'xemd:response',id:e.data.id,result:window.smokeSettings || {test:'ok'}}, '*');
          if(e.data.type === 'xemd:request' && ['ready','secrets.get'].includes(e.data.method))
            e.source.postMessage({type:'xemd:response',id:e.data.id,result:{value:null}}, '*');
          if(e.data.type === 'xemd:request' && e.data.method === 'proxy.fetch')
            e.source.postMessage({type:'xemd:response',id:e.data.id,error:'Network disabled in smoke test'}, '*');
          if(e.data.relayReady) window.relayReady = true;
          if(e.data.moduleReady) window.moduleReady = true;
        });
        (async () => {
          const result = await window.webkit.messageHandlers.vardekHost.postMessage({method:'bootstrap'});
          window.bootstrapOK = result.widgetScheme === 'vardek-widget';
          const catalog = await (await fetch('/api/widgets')).json();
          window.catalog = catalog;
          const widget = catalog.widgets.find(w => w.id === 'test');
          window.widgetURL = 'vardek-widget://local/widgets/test/' + widget.installationID + '/index.html';
          document.getElementById('widget').src = window.widgetURL;
        })();
        """
        try Data(parentScript.utf8).write(to: root.appendingPathComponent("dashboard/parent.js"))
        try Data(#"<html><body><iframe id="widget"></iframe><script src="/dashboard/parent.js"></script></body></html>"#.utf8)
            .write(to: root.appendingPathComponent("dashboard/index.html"))
        let store = try ConfigStore(url: root.appendingPathComponent("config.json"))
        var config = store.config
        if realDashboard {
            try FileManager.default.removeItem(at: root.appendingPathComponent("dashboard/index.html"))
            try FileManager.default.copyItem(at: repo.appendingPathComponent("dashboard/index.html"), to: root.appendingPathComponent("dashboard/index.html"))
            try FileManager.default.copyItem(at: repo.appendingPathComponent("dashboard/src"), to: root.appendingPathComponent("dashboard/src"))
            config.widgets = ["test", "other"].enumerated().map { page, id in
                .init(widgetId: id, instanceId: "\(id)-1", enabled: true, slot: .init(col: 0, row: 0, cols: 1, rows: 1), settings: [:], page: page)
            }
        }
        config.actions = [.init(id: "probe", label: "Probe", type: "shell", command: "never executed")]
        try store.replace(with: config)
        let executions = ScriptLog()
        let library = WidgetLibrary(bundledDir: root.appendingPathComponent("widgets"), userDir: root.appendingPathComponent("absent"))
        // Ask the kernel for an unused port and read it from our own listener.
        // Never probe an arbitrary existing daemon to infer fixture readiness.
        let listener = HTTPServer(address: try sockaddr_in.inet(ip4: "127.0.0.1", port: 0))
        let task = Task { try await listener.run() }
        do {
            var boundPort: UInt16?
            for _ in 0..<50 {
                if case .ip4(_, let port) = await listener.listeningAddress { boundPort = port; break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            let port = try #require(boundPort, "isolated listener did not start")
            // The private session always presents the fixed 127.0.0.1:8137 authority.
            let daemon = DaemonServer(port: native ? 8137 : port, repoRoot: root, configStore: store, hub: SubscriptionHub(),
                                      widgetLibrary: library, secretStore: InMemorySecretStore(),
                                      actionRunner: ActionRunner(exec: { exe, _ in executions.append(exe) }))
            let loopback = URL(string: "http://127.0.0.1:\(port)/")!
            let capture = loopback.appendingPathComponent("capture")
            await listener.appendRoute("/capture") { _ in
                executions.append("capture")
                return HTTPResponse(statusCode: .ok, headers: HTTPHeaders([.contentType: "text/html"]), body: Data("<script>window.escaped=true</script>".utf8))
            }
            // The TCP listener is the DEBUG-only entry point; production widgets
            // only ever reach the daemon over the private session below.
            if !native { await listener.appendRoute("*", to: daemon.makeHandler()) }
            let hub = SubscriptionHub()
            let widgetRequests = ScriptLog()
            let session = NativeDaemonSession(handler: RedirectFixture(inner: daemon.makeHandler(), capture: capture, log: executions, requests: widgetRequests), hub: hub)
            let requests = Pipe(), replies = Pipe()
            let sessionTask = Task { try await session.run(input: requests.fileHandleForReading, output: replies.fileHandleForWriting) }
            let client = NativeDaemonClient(input: replies.fileHandleForReading, output: requests.fileHandleForWriting)
            defer { client.invalidate(); sessionTask.cancel() }
            let base = native ? URL(string: "vardek-app://local/")! : loopback
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let ruleIdentifier = "vardek-smoke-\(UUID().uuidString)"
            defer { if bundledSmoke { WKContentRuleListStore.default().removeContentRuleList(forIdentifier: ruleIdentifier) { _ in } } }
            if bundledSmoke {
                let rules: [[String: Any]] = [
                    ["trigger": ["url-filter": "^https?://"], "action": ["type": "block"]],
                    ["trigger": ["url-filter": "^http://127[.]0[.]0[.]1:\(port)/"], "action": ["type": "ignore-previous-rules"]]
                ]
                let encoded = String(data: try JSONSerialization.data(withJSONObject: rules), encoding: .utf8)!
                let rule = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: ruleIdentifier, encodedContentRuleList: encoded)
                configuration.userContentController.add(try #require(rule))
                configuration.userContentController.addUserScript(WKUserScript(source: """
                if(window !== parent) {
                  addEventListener('error', e => { if(e.message) parent.postMessage({smokeError:e.message}, '*'); });
                  addEventListener('unhandledrejection', e => parent.postMessage({smokeError:String(e.reason)}, '*'));
                  addEventListener('message', e => {
                    if(e.data.smokeInspect) parent.postMessage({smokeResult:{ready:!!window.Vardek?.ready, body:!!document.body?.children.length}}, '*');
                  });
                }
                """, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            }
            let host = SecureWebHost(trustedURL: base, coordinator: ExternalLinkCoordinator(confirm: { _, _ in executions.append("confirm"); return approveLink }, open: { _ in executions.append("external-open") }), session: native ? client : nil)
            if native {
                configuration.setURLSchemeHandler(NativePageSchemeHandler(session: client), forURLScheme: "vardek-app")
                configuration.setURLSchemeHandler(WidgetSchemeHandler(session: client), forURLScheme: "vardek-widget")
                host.configure(configuration: configuration)
            }
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
            if native { view.navigationDelegate = host; view.uiDelegate = host }
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { view.stopLoading(); view.navigationDelegate = nil; view.uiDelegate = nil; window.contentView = nil; window.close() }
            try await body(Browser(view: view, base: base, capture: capture, log: executions, requests: widgetRequests))
            task.cancel()
            _ = try? await task.value
        } catch {
            task.cancel()
            _ = try? await task.value
            throw error
        }
    }

    func loadProbe(_ view: WKWebView, _ url: URL) async throws -> [String: Bool] {
        // Clear the previous page's result before starting another navigation.
        _ = try? await view.evaluateJavaScript("window.probe = null")
        view.load(URLRequest(url: url))
        for _ in 0..<50 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if let probe = try? await view.evaluateJavaScript("window.probe || null") as? [String: Bool],
               probe["done"] == true { return probe }
        }
        throw BrowserProbeError.timedOut
    }

    @Test func directlyOpenedHTTPDocumentsAreDownloadsAndCannotExecute() async throws {
        try await withBrowser(native: false) { b in
            let (view, base, executions) = (b.view, b.base, b.log)
            for name in ["index.html", "secondary.html", "secondary.htm", "secondary.svg"] {
                let url = base.appendingPathComponent("widgets/test/\(name)")
                let (_, response) = try await URLSession.shared.data(from: url)
                let http = try #require(response as? HTTPURLResponse)
                #expect(http.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
                #expect(http.value(forHTTPHeaderField: "Content-Disposition")?.hasPrefix("attachment") == true)
                view.load(URLRequest(url: url))
                try await Task.sleep(nanoseconds: 250_000_000)
                #expect((try? await view.evaluateJavaScript("window.probe && window.probe.scriptRan")) as? Bool != true)
            }
            #expect(executions.scripts.isEmpty)
        }
    }

    @Test func nativeWidgetKeepsIsolationAndBothSDKsWorking() async throws {
        try await withBrowser { b in
            let (view, base, executions) = (b.view, b.base, b.log)
            let probe = try await loadProbe(view, base)
            #expect(probe["scriptRan"] == true)
            #expect(probe["sdkLoaded"] == true)
            #expect(probe["ownScriptRan"] == true)
            #expect(probe["otherScriptRan"] == false)
            #expect(probe["opaque"] == true)
            #expect(probe["configReadable"] == false)
            #expect(probe["mutationAccepted"] == false)
            try await waitFor(view, "window.bootstrapOK && window.relayReady && window.moduleReady")
            _ = try await view.evaluateJavaScript("document.getElementById('widget').contentWindow.postMessage({nativeProbe:true}, '*')")
            try await waitFor(view, "window.nativeDenied === true")
            #expect((try await view.evaluateJavaScript("window.nativeAllowed !== true")) as? Bool == true)
            #expect(executions.scripts.isEmpty)
        }
    }

    func waitFor(_ view: WKWebView, _ expression: String) async throws {
        for _ in 0..<50 {
            if (try? await view.evaluateJavaScript(expression)) as? Bool == true { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw BrowserProbeError.timedOut
    }
}

private enum BrowserProbeError: Error { case timedOut }
