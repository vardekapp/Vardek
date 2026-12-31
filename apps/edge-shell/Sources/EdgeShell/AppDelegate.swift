import AppKit
import EdgeShellKit
import VardekIPC
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private let arguments: ShellArguments
    private var dashboard: DashboardWindowController?
    private var statusItem: NSStatusItem?
    private lazy var settingsWindow = AuxWebWindowController(
        title: "Vardek Settings",
        url: URL(string: "vardek-app://local/admin")!,
        autosaveName: "VardekSettings")
    private lazy var helpWindow = AuxWebWindowController(
        title: "Vardek Help",
        url: URL(string: "vardek-app://local/docs")!,
        autosaveName: "VardekHelp")

    init(arguments: ShellArguments) {
        self.arguments = arguments
    }

    private let daemonLauncher = DaemonLauncher()
    private var nativeSession: NativeDaemonClient?
    private var sessionRestarts = RestartPolicy()
    private var restartWork: DispatchWorkItem?
    private let dashboardURL = URL(string: "vardek-app://local/")!

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The daemon would refuse too, but only the app can say why.
        if !arguments.development, !SupportedMacOS.includesThisMac {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Vardek needs a newer macOS"
            alert.informativeText = "This version of Vardek needs \(SupportedMacOS.description). Install the update in System Settings → General → Software Update, then open Vardek again."
            alert.runModal()
            exit(1)
        }
        NSWindow.allowsAutomaticWindowTabbing = false   // no Settings/Help tab merging
        MainMenu.install()

        let displays = DisplayEnumeration.current()
        let preference = arguments.displayPreference
            ?? Self.configDisplayPreference()
            ?? .auto
        guard let target = DisplayLocator.selectTarget(in: displays, preference: preference),
              let screen = DisplayEnumeration.screen(for: target.id) else {
            fputs("edge-shell: no display matches \(preference); try --list-displays\n", stderr)
            // A Finder launch has no Terminal: say why before quitting.
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Vardek can't find its display"
            alert.informativeText = """
                No connected display matches Vardek's display setting, and no Xeneon Edge is connected. \
                Connect the Edge and open Vardek again, or set "display" to "auto" in \
                ~/Library/Application Support/Vardek/config.json.
                """
            alert.runModal()
            exit(1)
        }
        if case .displayID(let id) = preference, target.id != id {
            fputs("edge-shell: display \(id) is not connected; using the Xeneon Edge [\(target.id)]\n", stderr)
        }

        print("edge-shell \(Vardek.version): dashboard on [\(target.id)] \(target.name) (\(target.pixelWidth)x\(target.pixelHeight))")
        let controller = DashboardWindowController(screen: screen)
        controller.window.delegate = self   // windowWillClose → quit

        controller.show()
        if !arguments.windowed {
            controller.enterFullScreen()
        }
        NSApp.activate(ignoringOtherApps: true)
        dashboard = controller
        controller.onRestartSession = { [weak self] in
            self?.sessionRestarts.reset()
            self?.startSession()
        }
        startSession()


        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(
            systemSymbolName: "rectangle.grid.2x2", accessibilityDescription: "Vardek")
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Admin", action: #selector(openSettings), keyEquivalent: "a")
            .target = self
        menu.addItem(withTitle: "Help", action: #selector(openHelp), keyEquivalent: "")
            .target = self
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit Vardek", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    /// Only the dashboard window (whose delegate we are) quits on close;
    /// Settings/Help windows just hide.
    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        daemonLauncher.stopIfSpawned(quitting: true)
    }

    /// Every (re)start goes through `DaemonLauncher.start`: fresh pipes and the
    /// full signature/code-hash validation. There is no network fallback.
    private func startSession() {
        restartWork?.cancel()
        // Built here, not inside the Task below: that Task holds self strongly for its whole run, and a
        // weak capture nested in it would contradict that. This one is the only capture, and it is weak,
        // so the callback the launcher keeps does not keep the delegate alive.
        let onSessionLost: @Sendable (NativeDaemonClient) -> Void = { [weak self] client in
            Task { @MainActor in self?.sessionLost(client) }
        }
        Task {
            do {
                let session = try await daemonLauncher.start(development: arguments.development, invalidated: onSessionLost)
                nativeSession = session
                dashboard?.load(dashboardAt: dashboardURL, session: session)
            } catch { sessionLost(nil) }
        }
    }

    /// `client` is the session that failed; a late callback from a session that
    /// has already been replaced (or one still being launched) is ignored.
    private func sessionLost(_ client: NativeDaemonClient?) {
        if let client, client !== nativeSession { return }
        nativeSession = nil
        daemonLauncher.stopIfSpawned()
        settingsWindow.invalidate()
        helpWindow.invalidate()
        guard let delay = sessionRestarts.nextDelay() else {
            dashboard?.sessionUnavailable(reconnecting: false)
            return
        }
        dashboard?.sessionUnavailable(reconnecting: true)
        let work = DispatchWorkItem { [weak self] in self?.startSession() }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    @objc func showAbout() {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Vardek",
            .applicationVersion: Vardek.version,
            .credits: NSAttributedString(
                string: "Local widget dashboard for the Corsair Xeneon Edge™\nhttps://github.com/vardekapp/Vardek",
                attributes: [.font: NSFont.systemFont(ofSize: 11)]),
        ])
    }

    @objc func openSettings() {
        guard let nativeSession else { return }
        settingsWindow.open(session: nativeSession)
    }

    @objc func checkForUpdates() {
        guard let nativeSession else { return }
        settingsWindow.open(session: nativeSession, hash: "system")
    }

    @objc func openHelp() {
        guard let nativeSession else { return }
        helpWindow.open(session: nativeSession)
    }

    @objc func reloadDashboard() {
        dashboard?.reload()
    }

    // MARK: Launch at Login (needs the installed bundle; no-ops under swift run)

    @objc func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change Launch at Login"
            alert.informativeText = Bundle.main.bundleIdentifier == nil
                ? "Launch at Login needs the installed Vardek.app (make app), not a dev binary."
                : error.localizedDescription
            alert.runModal()
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleLaunchAtLogin) {
            item.state = SMAppService.mainApp.status == .enabled ? .on : .off
        }
        // These all need the private session; greyed out instead of silently doing nothing.
        let needsSession: [Selector] = [#selector(openSettings), #selector(openHelp),
                                        #selector(checkForUpdates), #selector(reloadDashboard)]
        if let action = item.action, needsSession.contains(action) { return nativeSession != nil }
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Help", action: #selector(openHelp), keyEquivalent: "").target = self
        return menu
    }

    /// Reads `display` straight from config.json — the daemon may not be up yet,
    /// and this duplicates no daemon logic. nil when the file/field is unreadable.
    private static func configDisplayPreference() -> DisplayPreference? {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Vardek/config.json")
        return ConfigDisplay.preference(configURL: url)
    }
}
