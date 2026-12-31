import AppKit
import WebKit

@MainActor
public final class ExternalLinkCoordinator {
    public static let shared = ExternalLinkCoordinator()
    private var pending = false
    private let confirm: (String, URL) async -> Bool
    private let open: (URL) -> Void

    public init(confirm: @escaping (String, URL) async -> Bool = ExternalLinkCoordinator.confirmWithAlert,
                open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.confirm = confirm
        self.open = open
    }

    public func request(widgetID: String, destination: String) async -> Bool {
        guard !pending, let url = WidgetNavigationPolicy.externalURL(destination) else { return false }
        pending = true
        defer { pending = false }
        guard await confirm(widgetID, url), !Task.isCancelled else { return false }
        open(url)
        return true
    }

    public static func confirmWithAlert(_ widgetID: String, _ url: URL) async -> Bool {
        let alert = NSAlert()
        alert.messageText = "Open external link?"
        alert.informativeText = "Requested by: \(widgetID)\n\n\(url.absoluteString)"
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Open Link")
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].keyEquivalent = ""
        if let window = NSApp.keyWindow {
            return await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0 == .alertSecondButtonReturn) }
            }
        }
        return false
    }
}

@MainActor
public final class SecureWebHost: NSObject, WKNavigationDelegate, WKUIDelegate {
    public let policy: WidgetNavigationPolicy
    public var onLoad: (() -> Void)?
    /// WebContent crashed or was killed (memory pressure). Owners reload their
    /// own fixed trusted URL — never `webView.url`.
    public var onContentProcessTerminated: (() -> Void)?
    private let coordinator: ExternalLinkCoordinator
    private let session: NativeDaemonClient?
    private let clientID = UUID().uuidString

    public init(trustedURL: URL, allowWidgets: Bool = true, coordinator: ExternalLinkCoordinator? = nil, session: NativeDaemonClient? = nil) {
        self.session = session
        self.policy = WidgetNavigationPolicy(trustedURL: trustedURL, allowWidgets: allowWidgets)
        self.coordinator = coordinator ?? .shared
        super.init()
    }

    /// WebKit features no page in this web view gets. None is governed by a CSP directive or by
    /// the playback gesture rule, and no widget or trusted page needs one:
    /// speech synthesis makes sound with no gesture at all; speech recognition listens; audio
    /// descriptions can be spoken by WebKit itself; Managed Media Source and WebCodecs play
    /// media a script builds, which `media-src` never sees; Picture in Picture and the Media
    /// Session put a widget's media outside its tile (a floating window, the system Now
    /// Playing). Do not add `VideoPresentationModeAPIEnabled`: turning it off stops
    /// ordinary `<audio>` playback, which a real-WebKit test showed.
    static let removedWebFeatures = [
        "SpeechSynthesisAPIEnabled", "SpeechRecognitionEnabled", "AudioDescriptionsEnabled",
        "ExtendedAudioDescriptionsEnabled", "ManagedMediaSourceEnabled",
        "WebCodecsVideoEnabled", "WebCodecsAudioEnabled", "PictureInPictureAPIEnabled", "MediaSessionEnabled",
    ]

    /// Turns `removedWebFeatures` off through WebKit's own feature switches and returns the
    /// ones it could not turn off (empty when all are off).
    ///
    /// The switches are not public API and no public setting covers these features. So every
    /// step is checked: the selectors must exist with exactly the expected argument types, a
    /// feature is looked up by name, and each one is read back after it is set. A WebKit that
    /// differs in any of that is left untouched and cannot crash here; the caller reports what
    /// stayed on, and real-WebKit tests fail on the machine that builds a release.
    @discardableResult
    static func removeWebFeatures(from preferences: WKPreferences) -> [String] {
        let list = NSSelectorFromString("_features"), key = NSSelectorFromString("key")
        let set = NSSelectorFromString("_setEnabled:forFeature:"), get = NSSelectorFromString("_isEnabledForFeature:")
        // An encoding with its stack offsets removed: "v@:B@" is void (self, _cmd, BOOL, id).
        // ObjC BOOL is a real bool on arm64 and a signed char on Intel; `ObjCBool` matches
        // only the one this build runs as, so only that one is accepted.
        func shape(_ method: Method?) -> String {
            method.flatMap { method_getTypeEncoding($0) }.map { String(cString: $0).filter { !$0.isNumber } } ?? ""
        }
        #if arch(x86_64)
        let bool = "c"
        #else
        let bool = "B"
        #endif
        guard shape(class_getClassMethod(WKPreferences.self, list)) == "@@:",
              let features = WKPreferences.perform(list)?.takeUnretainedValue() as? [NSObject],
              let setter = class_getInstanceMethod(WKPreferences.self, set), shape(setter) == "v@:\(bool)@",
              let getter = class_getInstanceMethod(WKPreferences.self, get), shape(getter) == "\(bool)@:@"
        else { return removedWebFeatures }
        typealias Setter = @convention(c) (AnyObject, Selector, ObjCBool, AnyObject) -> Void
        typealias Getter = @convention(c) (AnyObject, Selector, AnyObject) -> ObjCBool
        let turnOff = unsafeBitCast(method_getImplementation(setter), to: Setter.self)
        let isOn = unsafeBitCast(method_getImplementation(getter), to: Getter.self)
        return removedWebFeatures.filter { name in
            guard let feature = features.first(where: {
                // `key` must be a plain object getter before it is called.
                shape(class_getInstanceMethod(type(of: $0), key)) == "@@:"
                    && $0.perform(key)?.takeUnretainedValue() as? String == name
            }) else { return true }
            turnOff(preferences, set, false, feature)
            return isOn(preferences, get, feature).boolValue
        }
    }

    public func configure(configuration: WKWebViewConfiguration) {
        // Widget code is untrusted: no sound and no video starts until a user gesture reaches
        // the frame, and playback cannot be sent to another device. WebKit's defaults are the
        // opposite (no gesture needed, AirPlay on). WebKit passes a gesture along a postMessage
        // made inside its handler, so the dashboard runtime posts to widgets through a
        // MessageChannel hop (runtime.js `post`); without it a pager tap would unlock every
        // widget it messages. The fullscreen line pins WebKit's default.
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.preferences.isElementFullscreenEnabled = false
        let kept = Self.removeWebFeatures(from: configuration.preferences)
        if !kept.isEmpty {
            fputs("edge-shell: this WebKit kept \(kept.joined(separator: ", ")) on; widgets are less confined\n", stderr)
        }
        configuration.userContentController.addScriptMessageHandler(WeakHostHandler(self), contentWorld: .page, name: "vardekHost")
        if session != nil {
            configuration.userContentController.addScriptMessageHandler(WeakHostHandler(self), contentWorld: .page, name: "vardekTransport")
            configuration.userContentController.addUserScript(WKUserScript(source: NativeBridgeScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
    }

    // The handlers carry `@MainActor @Sendable` because the SDK declares them so (WK_SWIFT_UI_ACTOR);
    // without it Swift 6 treats the method as a near miss of the delegate requirement.
    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        // The SDK declares `sourceFrame` non-optional, but WebKit on the macOS 27 SDK reports nil for a load
        // the app started itself. Reading it as a Swift property then traps the whole shell at launch
        // (EXC_BREAKPOINT bridging a nil `request`), so it is read through KVC, which can say nil.
        let sourceFrame = action.value(forKey: "sourceFrame") as? WKFrameInfo
        let allowed = policy.allowsNavigation(
            destination: action.request.url,
            sourceFrame: sourceFrame.map { (url: $0.request.url, isMain: $0.isMainFrame) },
            targetIsMain: action.targetFrame?.isMainFrame)
        decisionHandler(allowed ? .allow : .cancel)
        // A link click always has a source frame; a nil one never opens the external-link prompt.
        if !allowed, !policy.allowWidgets, action.navigationType == .linkActivated,
           let sourceFrame, sourceFrame.isMainFrame, policy.isTrusted(sourceFrame.request.url),
           let url = action.request.url {
            Task { _ = await coordinator.request(widgetID: "Vardek", destination: url.absoluteString) }
        }
    }

    public func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(policy.allowsResponse(url: response.response.url, isMain: response.isForMainFrame) ? .allow : .cancel)
    }

    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    /// No page here uses the camera or the microphone. WebKit's default is to ask the user.
    public func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                        initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onLoad?() }
    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { onContentProcessTerminated?() }

    /// The bridge answers only the trusted main frame: its request URL must be the
    /// trusted page AND WebKit's own security origin must be `vardek-app://local`,
    /// so a document that merely reports a trusted URL can't reach the daemon.
    private func isTrustedFrame(_ frame: WKFrameInfo) -> Bool {
        let origin = frame.securityOrigin
        return frame.isMainFrame && policy.isTrusted(frame.request.url)
            && origin.protocol == "vardek-app" && origin.host == "local" && origin.port == 0
    }

    fileprivate func handle(_ message: WKScriptMessage, reply: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        if message.name == "vardekTransport" {
            guard isTrustedFrame(message.frameInfo), let session, let body = message.body as? [String: Any],
                  let operation = body["operation"] as? String,
                  ["http", "open", "send", "poll", "close"].contains(operation),
                  policy.allowsTransport(operation: operation, method: body["method"] as? String, path: body["path"] as? String),
                  let data = Data(base64Encoded: body["body"] as? String ?? ""), data.count <= 1_048_576 else {
                reply(nil, "Untrusted transport request"); return
            }
            Task {
                do {
                    if operation == "open" {
                        _ = try await session.request(operation: "close", clientID: clientID)
                    }
                    let path = body["path"] as? String
                    // Calls a widget can cause (its proxy fetch, which a slow upstream can hold for
                    // seconds, and its helper read) leave the other slots to Settings and the dashboard.
                    let result = try await session.request(operation: operation, clientID: operation == "http" ? nil : clientID,
                        method: body["method"] as? String, path: path,
                        headers: body["headers"] as? [String: String], body: body["body"] == nil ? nil : data,
                        forWidget: NativeDaemonClient.isWidgetTraffic(path: path))
                    reply(["status": result.status, "headers": result.headers, "body": result.body.base64EncodedString()], nil)
                } catch { reply(nil, "Daemon session unavailable") }
            }
            return
        }
        guard isTrustedFrame(message.frameInfo), policy.allowWidgets, let body = message.body as? [String: Any], let method = body["method"] as? String else {
            reply(nil, "Untrusted host request"); return
        }
        if method == "bootstrap" { reply(["widgetScheme": "vardek-widget"], nil); return }
        guard method == "openLink", let id = body["widgetID"] as? String, WidgetNavigationPolicy.validWidgetID(id),
              let installation = body["installationID"] as? String, WidgetNavigationPolicy.validInstallationID(installation),
              let destination = body["url"] as? String else { reply(nil, "Invalid host request"); return }
        Task {
            let opened = await coordinator.request(widgetID: id, destination: destination)
            reply(["opened": opened], nil)
        }
    }
}

@MainActor
private final class WeakHostHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var host: SecureWebHost?
    init(_ host: SecureWebHost) { self.host = host }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let host else { replyHandler(nil, "Host unavailable"); return }
        host.handle(message, reply: replyHandler)
    }
}
