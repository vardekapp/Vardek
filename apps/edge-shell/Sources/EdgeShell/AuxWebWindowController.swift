import AppKit
import WebKit
import EdgeShellKit

/// A secondary titled window hosting a WKWebView — used for Settings (admin)
/// and Help (knowledge base). Created lazily, kept alive across closes;
/// reopening just brings it back.
@MainActor
final class AuxWebWindowController: NSObject {
    private let title: String
    private let url: URL
    private let autosaveName: String
    private var window: NSWindow?
    private var webView: WKWebView?
    private var host: SecureWebHost?
    private var contentRecovery = RestartPolicy(delays: [0.5, 1, 2], window: 60)

    init(title: String, url: URL, autosaveName: String) {
        self.title = title
        self.url = url
        self.autosaveName = autosaveName
    }

    /// Opens the window, optionally navigating straight to a URL fragment
    /// (e.g. "system" for the Admin System tab) — reloads the existing
    /// window if already open rather than spawning a second one.
    func open(session: NativeDaemonClient, hash: String? = nil) {
        let target = hash.map { url.appendingFragment($0) } ?? url
        if let window {
            if hash != nil { webView?.load(URLRequest(url: target)) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = false   // controller owns it; close = hide
        window.center()
        window.setFrameAutosaveName(autosaveName)

        let host = SecureWebHost(trustedURL: url, allowWidgets: false, session: session)
        let configuration = WKWebViewConfiguration()
        host.configure(configuration: configuration)
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(NativePageSchemeHandler(session: session), forURLScheme: "vardek-app")
        let webView = WKWebView(frame: window.contentLayoutRect, configuration: configuration)
        webView.autoresizingMask = [.width, .height]
        webView.uiDelegate = host
        webView.navigationDelegate = host
        host.onContentProcessTerminated = { [weak self] in
            guard let self, let delay = self.contentRecovery.nextDelay() else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.webView?.load(URLRequest(url: self.url))   // fixed trusted URL only
            }
        }
        self.host = host
        window.contentView = webView
        webView.load(URLRequest(url: target))

        self.window = window
        self.webView = webView
        window.makeKeyAndOrderFront(nil)
    }
    func invalidate() {
        webView?.stopLoading()
        window?.contentView = nil
        window?.close()
        webView = nil; host = nil; window = nil
    }

}

private extension URL {
    func appendingFragment(_ fragment: String) -> URL {
        var components = URLComponents(url: self, resolvingAgainstBaseURL: false)
        components?.fragment = fragment
        return components?.url ?? self
    }
}
