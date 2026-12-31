import Foundation
import Darwin
import EdgeDaemonKit

var requestedRoot: URL?
var development = false
var nativeSession = false
var appVersion = "0.0.0"
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--native-session":
        nativeSession = true
    case "--root":
        if let value = arguments.next() { requestedRoot = URL(fileURLWithPath: value) }
    case "--development":
        #if DEBUG
        development = true
        #else
        FileHandle.standardError.write(Data("--development is unavailable in release builds. Use make run-daemon for isolated debug development.\n".utf8))
        exit(EXIT_FAILURE)
        #endif
    case "--app-version":
        if let value = arguments.next() { appVersion = value }
    default:
        break
    }
}

// Privileged production data is never served by a discoverable loopback listener.
var inputStat = stat(), outputStat = stat()
guard nativeSession, fstat(STDIN_FILENO, &inputStat) == 0, fstat(STDOUT_FILENO, &outputStat) == 0,
      (inputStat.st_mode & S_IFMT) == S_IFIFO, (outputStat.st_mode & S_IFMT) == S_IFIFO else {
    FileHandle.standardError.write(Data("EdgeDaemon requires private native-session pipes. Start Vardek, or use make run-dev for authenticated development.\n".utf8))
    exit(EXIT_FAILURE)
}
let requestFD = dup(STDIN_FILENO)
let nullInput = open("/dev/null", O_RDONLY)
guard requestFD >= 0, nullInput >= 0, fcntl(requestFD, F_SETFD, FD_CLOEXEC) == 0,
      dup2(nullInput, STDIN_FILENO) >= 0 else { exit(EXIT_FAILURE) }
close(nullInput)
let sessionInput = FileHandle(fileDescriptor: requestFD, closeOnDealloc: true)
let responseFD = dup(STDOUT_FILENO)
guard responseFD >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { exit(EXIT_FAILURE) }
guard fcntl(responseFD, F_SETFD, FD_CLOEXEC) == 0 else { exit(EXIT_FAILURE) }
let sessionOutput = FileHandle(fileDescriptor: responseFD, closeOnDealloc: true)

// Validate trust before opening configuration, approvals, or the Keychain.
let root: URL
if development {
    root = requestedRoot ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
} else {
    do {
        root = try BundledWidgetTrust.validatedResourceRoot(
            executable: BundledWidgetTrust.runningExecutableURL(), requestedRoot: requestedRoot)
        try BundledWidgetTrust.validateParent(resourceRoot: root)
    } catch {
        FileHandle.standardError.write(Data("EdgeDaemon: \(error). Install the vendor-signed release application, or use make run-daemon for isolated debug development. Ad-hoc make app builds and standalone release daemons cannot use production data.\n".utf8))
        exit(EXIT_FAILURE)
    }
}
let secretStore = development ? KeychainSecretStore(namespace: "com.vardek.development.secret") : KeychainSecretStore()
// Before anything can ask for a key. Only the first launch after an update has something to move.
let keyReader = root.deletingLastPathComponent().appendingPathComponent("MacOS/LegacyKeyReader")
let keysMoved = development || LegacyKeyMigration.run(into: secretStore, reader: keyReader)
let supportDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent(development ? "Vardek Development" : "Vardek")
// A build that does not include the default widgets starts with an empty page.
var firstConfig = EdgeConfig.default
firstConfig.widgets.removeAll {
    !FileManager.default.fileExists(atPath: root.appendingPathComponent("widgets/\($0.widgetId)/manifest.json").path)
}
let configStore = try ConfigStore(url: supportDirectory.appendingPathComponent("config.json"), initial: firstConfig)
// Internal router authority only; no listener is opened. Preserve old config bytes.
let port: UInt16 = 8137
let hub = SubscriptionHub()
let watcher = ConfigWatcher(store: configStore) { newConfig in
    guard let payload = newConfig.broadcastPayload else { return }
    Task { await hub.broadcast(channel: "config", payloadJSON: payload) }
}
watcher.start()
let backend: SensorBackend = AppleSiliconBackend()
let publisher = SensorPublisher(backend: backend, hub: hub)
publisher.start()
let approvalStore = try WidgetApprovalStore(url: supportDirectory.appendingPathComponent("widget-approvals.json"))
let widgetLibrary = WidgetLibrary(
    bundledDir: root.appendingPathComponent("widgets"),
    userDir: supportDirectory.appendingPathComponent("widgets")
)
// Point placements of add-ons renamed com.vardek.* → app.vardek.* at the
// installed renamed copies before the first config broadcast below.
_ = try? configStore.adoptRenamedAddons(source: { widgetLibrary.entry(id: $0)?.source })
let ddcPower = DDCPowerController()
let brightnessScheduler = BrightnessScheduler(ddc: ddcPower)
brightnessScheduler.start {
    guard let b = configStore.config.brightness else { return nil }
    return BrightnessScheduler.Schedule(
        day: b.day, night: b.night, dayStart: b.dayStart, nightStart: b.nightStart)
}
let updateChecker = UpdateChecker(currentVersion: appVersion)
let server = DaemonServer(
    port: port, repoRoot: root, configStore: configStore, hub: hub, widgetLibrary: widgetLibrary,
    secretStore: secretStore, approvalStore: approvalStore,
    secretLifecycleURL: supportDirectory.appendingPathComponent("secret-lifecycle.json"),
    backgroundDir: supportDirectory.appendingPathComponent("background"),
    brightness: brightnessScheduler, ddcPower: ddcPower, updateChecker: updateChecker)
// Retry any revoke whose key deletion failed and start/finish the 7-day clock for removed
// widgets. Off the launch path: a locked Keychain must not delay the dashboard.
server.sweepOrphanedSecretsInBackground()
if !keysMoved {
    // At login the Keychain can still be locked. Try once more, so keys are not missing until the
    // next launch; the "widgets" frame makes the dashboard ask again which keys are set.
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 60) {
        LegacyKeyMigration.run(into: secretStore, reader: keyReader)   // may have moved only some
        Task { await hub.broadcast(channel: "widgets", payloadJSON: "{}") }
    }
}
// Seed the hub's last "config" frame at startup so a client that connects (or
// reconnects after a daemon restart) immediately gets the current config on
// subscribe and reconciles — otherwise it renders a stale grid until the next
// config change. Mirrors the ConfigWatcher broadcast closure above.
if let payload = configStore.config.broadcastPayload {
    await hub.broadcast(channel: "config", payloadJSON: payload)
}
let session = server.makeNativeSession()
// Before any helper can start. Held here, as a global, so that the source stays alive.
// _exit: the session end below can be in exit() at the same moment, and two exit() calls at once
// are undefined for atexit handlers.
let termination = server.stopHelpersOnSIGTERM(exit: { _exit(EXIT_SUCCESS) })
server.startHelpers()
do {
    try await session.run(input: sessionInput, output: sessionOutput)
} catch {
    await server.stopHelpers()
    throw error
}
await server.stopHelpers()
