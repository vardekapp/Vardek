import AppKit
import WebKit
import EdgeShellKit

@MainActor
final class DashboardWindowController {
    let window: NSWindow
    private let screen: NSScreen
    private var webView: WKWebView?
    private var host: SecureWebHost?
    private var dashboardURL: URL?
    private var retry: DispatchWorkItem?
    private let waiting = NSTextField(labelWithString: "Starting Vardek…")
    private let restartButton = NSButton(title: "Restart", target: nil, action: nil)
    private var restartAction: (() -> Void)?
    /// Called when the user asks to restart the background helper.
    var onRestartSession: (() -> Void)?
    // WebContent crash recovery: a few quick reloads, then ask the user.
    private var contentRecovery = RestartPolicy(delays: [0.5, 1, 2], window: 60)

    init(screen: NSScreen) {
        self.screen = screen
        window = NSWindow(
            contentRect: screen.visibleFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.collectionBehavior = [.fullScreenPrimary]
        window.title = "Vardek"
        window.minSize = NSSize(width: 640, height: 240)
        window.isOpaque = true
        window.backgroundColor = .black
        window.setFrameAutosaveName("VardekDashboard")

        let content = NSView(frame: NSRect(origin: .zero, size: screen.visibleFrame.size))
        window.contentView = content
        waiting.textColor = .secondaryLabelColor
        waiting.translatesAutoresizingMaskIntoConstraints = false
        waiting.alignment = .center
        content.addSubview(waiting)
        restartButton.bezelStyle = .rounded
        restartButton.target = self
        restartButton.action = #selector(restartPressed)
        restartButton.isHidden = true
        restartButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(restartButton)
        NSLayoutConstraint.activate([
            waiting.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            waiting.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            restartButton.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            restartButton.topAnchor.constraint(equalTo: waiting.bottomAnchor, constant: 16)
        ])
    }

    @objc private func restartPressed() {
        restartButton.isHidden = true
        restartAction?()
    }

    private func showMessage(_ text: String, restart: (() -> Void)? = nil) {
        waiting.stringValue = text
        waiting.isHidden = false
        restartAction = restart
        restartButton.isHidden = restart == nil
        if let webView { window.contentView?.addSubview(restartButton, positioned: .above, relativeTo: webView) }
    }

    func reload() {
        retry?.cancel()
        if let url = dashboardURL { webView?.load(URLRequest(url: url)) }
    }

    func load(dashboardAt url: URL, session: NativeDaemonClient) {
        guard WidgetNavigationPolicy(trustedURL: url).isTrusted(url) else {
            retry?.cancel()
            waiting.stringValue = "Vardek requires its local daemon. File and remote dashboards are disabled."
            waiting.isHidden = false
            return
        }
        if dashboardURL != url || webView == nil {
            retry?.cancel()
            webView?.removeFromSuperview()
            dashboardURL = url
            let host = SecureWebHost(trustedURL: url, session: session)
            let configuration = WKWebViewConfiguration()
            host.configure(configuration: configuration)
            configuration.websiteDataStore = .nonPersistent()
            configuration.setURLSchemeHandler(NativePageSchemeHandler(session: session), forURLScheme: "vardek-app")
            configuration.setURLSchemeHandler(WidgetSchemeHandler(session: session), forURLScheme: "vardek-widget")
            let view = WKWebView(frame: window.contentView!.bounds, configuration: configuration)
            view.autoresizingMask = [.width, .height]
            view.navigationDelegate = host
            view.uiDelegate = host
            window.contentView?.addSubview(view, positioned: .below, relativeTo: waiting)
            self.webView = view
            self.host = host
            host.onLoad = { [weak self] in
                self?.waiting.isHidden = true
                self?.restartButton.isHidden = true
                self?.retry?.cancel()
            }
            host.onContentProcessTerminated = { [weak self] in
                guard let self else { return }
                if let delay = self.contentRecovery.nextDelay() {
                    self.showMessage("Reloading the dashboard…")
                    self.retry?.cancel()
                    let retry = DispatchWorkItem { [weak self] in self?.reload() }
                    self.retry = retry
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
                } else {
                    self.showMessage("The dashboard stopped unexpectedly.") { [weak self] in
                        self?.contentRecovery.reset()
                        self?.reload()
                    }
                }
            }
        }
        reload()
    }

    /// Clears the trusted view. While an automatic restart is pending the user
    /// sees "Reconnecting…"; once retries are used up, a Restart button.
    func sessionUnavailable(reconnecting: Bool) {
        retry?.cancel()
        dashboardURL = nil
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        host = nil
        if reconnecting {
            showMessage("Reconnecting to Vardek's background helper…")
        } else {
            showMessage("Vardek's background helper stopped responding.") { [weak self] in
                self?.showMessage("Restarting…")
                self?.onRestartSession?()
            }
        }
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
    }

    /// Native fullscreen on the target display. Re-anchors the frame first so
    /// an autosaved windowed frame on another display can't hijack the Space.
    func enterFullScreen() {
        guard !window.styleMask.contains(.fullScreen) else { return }
        window.setFrame(screen.visibleFrame, display: true)
        window.toggleFullScreen(nil)
    }
}
