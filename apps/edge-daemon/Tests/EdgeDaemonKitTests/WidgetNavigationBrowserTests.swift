import Foundation
import WebKit
import Testing
import EdgeShellKit

extension WidgetBrowserSecurityTests {
    @Test func trustedAuxiliaryReleaseAnchorRequiresConfirmation() async throws {
        for approve in [false, true] {
            try await withBrowser { b in
                let (view, base, observations) = (b.view, b.base, b.log)
                let host = SecureWebHost(trustedURL: base, allowWidgets: false,
                    coordinator: ExternalLinkCoordinator(confirm: { _, _ in observations.append("confirm"); return approve },
                                                         open: { _ in observations.append("external-open") }))
                view.navigationDelegate = host
                view.uiDelegate = host
                view.load(URLRequest(url: base))
                try await waitFor(view, "location.href === '\(base.absoluteString)' && document.readyState === 'complete'")
                _ = try await view.evaluateJavaScript("""
                const link = document.createElement('a');
                link.href = \(String(data: try JSONSerialization.data(withJSONObject: b.capture.absoluteString, options: .fragmentsAllowed), encoding: .utf8)!);
                link.target = '_self'; link.rel = 'noopener noreferrer';
                link.textContent = 'Open release page'; document.body.appendChild(link);
                link.click(); void 0;
                """)
                for _ in 0..<50 {
                    if observations.scripts.contains("confirm") { break }
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                #expect(observations.scripts.filter { $0 == "confirm" }.count == 1)
                #expect(observations.scripts.filter { $0 == "external-open" }.count == (approve ? 1 : 0))
                #expect(!observations.scripts.contains("capture"))
                #expect(view.url == base)
                withExtendedLifetime(host) {}
            }
        }
    }

    @Test func widgetNavigationAttemptsNeverReachReceiver() async throws {
        try await withBrowser { b in
            let (view, base, observations) = (b.view, b.base, b.log)
            _ = try await loadProbe(view, base)
            let destination = b.capture.absoluteString
            for (index, attack) in browserNavigationAttacks.enumerated() {
                _ = try await view.evaluateJavaScript("window.attempted=false;window.pong=false;window.escaped=false")
                let message = String(data: try JSONSerialization.data(withJSONObject: ["attack": String(index), "destination": destination]), encoding: .utf8)!
                _ = try await view.evaluateJavaScript("document.getElementById('widget').contentWindow.postMessage(\(message), '*')")
                try await waitFor(view, "window.attempted === true")
                // Allow asynchronous refresh/navigation dispatch before asking the original document to reply.
                try await Task.sleep(nanoseconds: 200_000_000)
                _ = try await view.evaluateJavaScript("document.getElementById('widget').contentWindow.postMessage({ping:true}, '*')")
                try await waitFor(view, "window.pong === true")
                #expect((try await view.evaluateJavaScript("window.escaped !== true")) as? Bool == true, "Blocked: \(attack)")
                #expect(observations.scripts.isEmpty, "No outbound request for: \(attack)")
                #expect(view.url == base)
            }
        }
    }

    @Test func bundledWidgetsLoadScriptsAndBridgeWithoutExternalNetwork() async throws {
        try await withBrowser(bundledSmoke: true) { b in
            let (view, base, observations) = (b.view, b.base, b.log)
            _ = try await loadProbe(view, base)
            let catalogJSON = try #require(try await view.evaluateJavaScript("JSON.stringify(window.catalog)") as? String)
            let catalog = try #require(try JSONSerialization.jsonObject(with: Data(catalogJSON.utf8)) as? [String: Any])
            let widgets = try #require(catalog["widgets"] as? [[String: Any]])
            let bundled = widgets.filter { !["test", "other"].contains($0["id"] as? String) }   // the fixture's own
            #expect(!bundled.isEmpty)
            if bundled.contains(where: { $0["id"] as? String == "com.vardek.clock" }) {   // not in the open source copy
                #expect(bundled.count == (ProcessInfo.processInfo.environment["VARDEK_TEST_ASSET_ROOT"] == nil ? 9 : 6))
            }
            #expect((catalog["errors"] as? [Any])?.isEmpty == true)   // every folder in widgets/ loaded
            for widget in bundled {
                let id = try #require(widget["id"] as? String)
                let digest = try #require(widget["installationID"] as? String)
                let entry = (widget["entry"] as? String ?? "index.html").replacingOccurrences(of: "./", with: "")
                let url = "vardek-widget://local/widgets/\(id)/\(digest)/\(entry)"
                let schema = widget["settingsSchema"] as? [String: [String: Any]] ?? [:]
                let defaults = schema.compactMapValues { $0["default"] }
                let settings = String(data: try JSONSerialization.data(withJSONObject: defaults), encoding: .utf8)!
                let quotedURL = String(data: try JSONSerialization.data(withJSONObject: url, options: .fragmentsAllowed), encoding: .utf8)!
                _ = try await view.evaluateJavaScript("window.smokeSettings=\(settings);window.widgetReady=false;window.smokeResult=null;window.smokeErrors=[];document.getElementById('widget').src=\(quotedURL)")
                try await waitFor(view, "window.widgetReady === true")
                // Include deferred module initialization and DOMContentLoaded work.
                try await Task.sleep(nanoseconds: 150_000_000)
                _ = try await view.evaluateJavaScript("document.getElementById('widget').contentWindow.postMessage({smokeInspect:true}, '*')")
                try await waitFor(view, "window.smokeResult !== null")
                #expect((try await view.evaluateJavaScript("window.smokeResult.ready && window.smokeResult.body")) as? Bool == true, "\(id): bridge initialized and DOM rendered")
                let errors = try await view.evaluateJavaScript("window.smokeErrors") as? [String] ?? []
                #expect(errors.isEmpty, "\(id): \(errors)")
            }
            #expect(observations.scripts.isEmpty)
        }
    }

    @Test func externalLinksRequireFreshNativeConfirmation() async throws {
        for approve in [false, true] {
            try await withBrowser(approveLink: approve) { b in
                let (view, base, observations) = (b.view, b.base, b.log)
                let capture = String(data: try JSONSerialization.data(withJSONObject: b.capture.absoluteString, options: .fragmentsAllowed), encoding: .utf8)!
                _ = try await loadProbe(view, base)
                for attempt in 1...2 {
                    _ = try await view.evaluateJavaScript("""
                    window.linkDone = false;
                    window.webkit.messageHandlers.vardekHost.postMessage({
                      method:'openLink', widgetID:'test', installationID:window.widgetURL.split('/')[5],
                      url:\(capture), userGesture:true
                    }).then(result => {window.linkOpened=result.opened; window.linkDone=true}); void 0;
                    """)
                    try await waitFor(view, "window.linkDone === true")
                    #expect((try await view.evaluateJavaScript("window.linkOpened")) as? Bool == approve)
                    #expect(observations.scripts.filter { $0 == "confirm" }.count == attempt)
                    #expect(observations.scripts.filter { $0 == "external-open" }.count == (approve ? attempt : 0))
                    #expect(!observations.scripts.contains("capture"))
                }
            }
        }
    }

    @Test func nativeWidgetTransportDoesNotFollowUpstreamRedirects() async throws {
        try await withBrowser { b in
            let (view, base, observations) = (b.view, b.base, b.log)
            _ = try await loadProbe(view, base)
            // The trusted parent may start this load. The native transport must reject
            // the server redirect before its target receives any HTTP request.
            _ = try await view.evaluateJavaScript("document.getElementById('widget').src=window.widgetURL.replace('index.html','redirect.html')")
            for _ in 0..<50 {
                if observations.scripts.contains("redirect") { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            #expect(observations.scripts.contains("redirect"), "The native handler must reach the owned redirect response")
            try await Task.sleep(nanoseconds: 300_000_000)
            #expect(!observations.scripts.contains("capture"), "Redirect target must receive zero requests")
            #expect(view.url == base)
        }
    }
}

let browserNavigationAttacks = [
    "location.href = e.data.destination",
    "location.assign(e.data.destination)",
    "location.replace(e.data.destination)",
    "const m=document.createElement('meta');m.httpEquiv='refresh';m.content='0;url='+e.data.destination;document.head.append(m)",
    "const f=document.createElement('form');f.action=e.data.destination;f.method='GET';document.body.append(f);f.submit()",
    "parent.location.href=e.data.destination",
    "top.location.href=e.data.destination",
    "const a=document.createElement('a');a.href=e.data.destination;a.target='_parent';document.body.append(a);a.click()",
    "const a=document.createElement('a');a.href=e.data.destination;a.target='_top';document.body.append(a);a.click()",
    "location.href='data:text/html,<script>window.escaped=true</script>'",
    "location.href=URL.createObjectURL(new Blob(['<script>window.escaped=true</script>'],{type:'text/html'}))",
    "location.href='javascript:window.escaped=true'",
    "location.href='javascript:location.href='+JSON.stringify(e.data.destination)",
    "location.href='javascript:\"<p>replacement</p>\"'",
    "window.open(e.data.destination,'_blank')",
    "location.href='./secondary.html'",
    "location.href=location.href.replace('/test/','/other/')"
]
