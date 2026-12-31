# Architecture

Paths here are relative to the repo root.

Since 1.0.18 there is **no TCP listener in production**. EdgeShell launches the
bundled EdgeDaemon child over inherited pipes with mutual code-signature checks
(`docs/adr/0004-private-native-daemon-session.md`). Trusted pages load from
`vardek-app://local`; widgets from `vardek-widget://` (sandboxed, opaque
origin). Settings/Help run in-app only; there is no browser Admin.

- **EdgeDaemon** (`apps/edge-daemon/`) — private IPC session
  (`NativeDaemonSession`, `Sources/VardekIPC`). FlyingFox is kept as the
  in-process router; its TCP entry point is `#if DEBUG` for test fixtures only.
  `EdgeDaemonKit` holds the logic: `DaemonServer` (routes),
  `ConfigStore`/`ConfigWatcher` (hot-reloaded `config.json`),
  `WidgetLibrary`/`WidgetSnapshot`/`WidgetFileHandler` (immutable,
  digest-identified widget installations), `WidgetApprovalStore`
  (installation-bound approvals), `SensorPublisher`/`Sensors`/
  `AppleSiliconBackend`/`HIDTemperatures`, `ProxyHandler`/`ProxyCapacity`
  (outbound widget proxy: manifest allowlist, SSRF checks on resolved + pinned
  DNS, admission limits, shared 10 s deadline, 1 MB cap), `SecretStore` (macOS
  Keychain — API keys never touch `config.json` or widget code),
  `SubscriptionHub`/`WireProtocol` (live data), `ActionRunner` (Admin-authored
  macro actions), `HelperRunner` (widget helpers, ADR 0006), `BrightnessScheduler` + `DDCPowerController` (in-process
  DDC luminance/power over IOAVService), `TrustedUIAssets` (in-memory UI files).
- **EdgeShell** (`apps/edge-shell/`) — AppKit kiosk: `DaemonLauncher` +
  `NativeDaemonTrust` (child identity), `NativeDaemonClient`,
  `NativePageSchemeHandler`/`WidgetSchemeHandler`, `SecureWebHost`
  (main-frame-only native bridge, navigation policy, external-link confirm),
  `RestartPolicy` (supervised helper relaunch).

## Invariants to preserve

- **Recovery:** an IPC request past its 15 s deadline fails alone; 3 consecutive
  timeouts invalidate the session. Every relaunch goes through
  `DaemonLauncher.start` (fresh pipes, full signature checks) — never a network
  fallback, never adopting an existing process.
- **Paths:** `NativeDaemonSession` decodes the request path exactly once and
  refuses `.`/`..` segments and backslashes; scheme handlers must send still-encoded
  paths via `NativePageSchemeHandler.sessionPath(for:)`. Routes and file handlers
  never decode again (`a%2541` must not name a different file than the one asked for).
- **Identifiers:** widget/action/installation ids, secret keys, profile names,
  background file names and media paths are validated by `Identifier` (`VardekIPC`) only — never a
  local regex or character loop. A stricter rule must never block launch: unusable
  persisted entries are dropped or renamed on load, with a log line.
- **Authorization:** approvals and secrets go through `InstallationAuthorization`
  (lookup, approval, locking, the 404/409/403 vocabulary, cleanup of superseded
  keys in the same critical section). Routes parse the path and make one call; user
  widget secrets live under the digest-bound namespace, never the raw widget id.
- **Locks and the Keychain:** a Keychain call can wait for the user. `WidgetLibrary` and
  `WidgetApprovalStore` therefore hold their `changes` lock during one, and reads never wait for
  that lock. Ending a grant goes through `WidgetApprovalStore.whileEnding`, so it counts before
  the change gets its turn, and a grant that was still waiting is refused (`endings`). Routes call
  the Keychain only on `keychainQueue`; a rescan does it on its own queue.
- **Admin marker:** `X-Vardek-Admin` is read in one place (`DaemonServer.isAdmin`)
  and every route that only Admin calls goes through `adminGated`. A convention,
  not authentication — see ADR 0005 for the trust model and when to revisit it.
- **Config writes:** `GET /api/config` returns `X-Vardek-Revision`; Admin saves
  through `admin/config-edits.js` with `If-Match` (409 = stale, reload). Undo
  applies the inverse of one edit, never an old full snapshot.
- **Helpers:** no helper binaries remain (m1ddc/osascript-polling gone in
  1.0.22; `BoundedProcess` deleted). Never block an actor on a child process;
  Macro Pad actions go through `ActionRunner`'s own limits.
- **Proxy allowlist:** `proxyURLAllowed` checks the URL authority structurally,
  not just by glob — keep both.
- **Trusted-page CSP:** dashboard/Admin/Help run with
  `script-src 'self'` — no inline `<script>`, `on*=` attributes, or eval. Put
  Admin code in `admin/*.js`. The shell refuses HTML without that policy.
- **UI assets are a startup snapshot:** the daemon reads
  `dashboard/`, `admin/`, `docs-site/`, `MD files/` once; restart the daemon
  (re-run `make run-dev`) to see edits. Test fixtures must write assets before
  constructing `DaemonServer`.
- **No loopback:** only `vardek-app://local` is a trust root; both scheme
  handlers require the private session. Don't reintroduce http fallbacks.
- **Release identity:** designated requirements live in
  `Sources/VardekIPC/CodeIdentity.swift`; `scripts/make-release.sh` repeats
  them (a test keeps them equal).
- **Approval gates loading:** `WidgetFileHandler` refuses every file of a
  user installation that `InstallationAuthorization.isApproved` rejects (403), and the
  dashboard does not mount it. Approve, revoke (including one whose key deletion
  fails) and rescan broadcast `widgets`, so a running frame is torn down.
- **Revocation fails closed:** a revoke that cannot be saved removes the
  approvals file rather than leave the old grant on disk
  (`WidgetApprovalStore.persistRevocation`). In `runtime.js`, a failed `/api/widgets` read
  stops every user widget until a retry succeeds. Never keep the previous answer.
- **Request slots:** `IPCLimits` holds the shared total and the widget share.
  Any new shell request made for a widget must pass `forWidget: true`.
- **Widget egress:** a widget's `connect-src` names only the app's own origin.
  Never add a `permissions.proxy` host to it; scripts go through `/api/proxy`.
- **Widget media:** `WidgetFileHandler.mediaPaths(in:)` is the one list
  behind both `media-src` and the Range rule: an installation's own `.mp3` files by
  exact URL (`Identifier` kind `mediaPath`, leading-byte filter, at most 32 or none).
  Never add the origin, a folder, a `permissions.proxy` host, `data:`/`blob:` or a media
  MIME label (a labelled file loads through the wider `img-src`). `ByteRange`
  (`VardekIPC`) is the only range parser; the shell forwards a rebuilt range and nothing
  else from a widget request, and accepts a 206 only after
  `contentRange(matching:bodyCount:)`. `SecureWebHost.configure` requires a gesture
  before sound or video starts and turns off AirPlay. `post()` in `runtime.js` is the
  only path to a widget frame and hops through a `MessageChannel`, so a dashboard gesture
  (pager tap, swipe) is not handed to widgets: never call `contentWindow.postMessage`
  directly. The queue replaces its channel if the head stops moving (a dead WebKit
  network process kills port tasks). `configure` also turns off
  `SecureWebHost.removedWebFeatures` (speech synthesis, which WebKit does not gate on a
  gesture, speech recognition, audio descriptions, Managed Media Source, WebCodecs,
  Picture in Picture, Media Session) through WebKit's feature switches: not public API,
  so every step is checked and read back, and adding a name needs a real-WebKit test
  that the API is gone. A new format needs its
  own real-WebKit test that the container cannot make the media stack fetch elsewhere.
- **Owner files:** `config.json`, `widget-approvals.json`,
  `secret-lifecycle.json` and the shell's `display` read go through `BoundedFile.read`
  only (no-follow, non-blocking, regular file, `configLimit`/`stateLimit`).
  `OwnerOnlyFile.restrict` never follows a link; `ConfigWatcher` opens non-blocking
  and no-follow.
- **Manifest and library bounds:** `WidgetLibrary.validate` owns the
  `subscriptions`/`refreshInterval`/`canvas`/`sizes` limits and `rescan` the folder
  and byte caps. `vardek-widgets/validate.mjs` must enforce the same rules.
- **Child processes:** a timed-out action, a daemon that ignores SIGTERM and
  one that fails validation are killed by process group (`ActionProcess.enforce`,
  `Process.killGroup()`). Descriptors are read with POSIX `read`
  (`DescriptorReadBanTests`).
- **Daemon parent:** the release daemon is signed with a parent
  launch constraint (`scripts/vardek-daemon-parent.plist`), so the kernel kills it unless
  Vardek spawned it. `validateParent` is the second layer;
  keep both. Never sign the daemon without it, and never add a launcher that is not
  `com.vardek.app`.
- **Shell generation:** the daemon also requires `VardekShellGeneration` in the
  running parent's sealed Info.plist
  (`VardekCodeIdentity.shellGeneration`, `make-app.sh`). Never drop it.
- **Signed children:** the shell starts the daemon, and the daemon starts
  `LegacyKeyReader`, with `Process.requireAtLaunch`, so the kernel kills any other program before
  it runs. The cdhash check after the spawn is the second layer; keep both. The API
  needs macOS 14.4, hence the deployment target. Releases need 14.7.7, or 15.6 on macOS 15
  (`SupportedMacOS`, asked by the shell and the daemon).
- **Daemon identity and stored keys:** the daemon is signed as
  `com.vardek.daemon`, and its keys use the Keychain prefix `com.vardek.key.`. Never sign anything as
  `EdgeDaemon` except `LegacyKeyReader`, which `LegacyKeyMigration` starts to move old keys and
  which the kernel lets only the daemon start (`scripts/vardek-key-reader-parent.plist`). ADR 0004.
- **Mac access (ADR 0006):** a widget's helper runs only while `InstallationAuthorization.allowedHelpers()`
  lists it and the widget is placed. `HelperRunner.tick()` starts helpers and stops one whose
  access or placement ended: after any change to approvals, grants or the library, call it. Every
  `rescan` must be followed by `sweepSecrets()`, which deletes the grant of any installation the
  scan did not find, so the same files coming back are asked about again. The
  60 s limit, the output limit and shutdown stop one too. The program comes from the approved
  snapshot, never from disk. Output is never logged or saved. `permissions.helper` stays optional
  in `Permissions`: a field that is always written would change every installation ID and end
  every approval. Never add `helper` to `WidgetLibrary.dataChannels`. At shutdown the daemon sends
  SIGTERM to a running helper and exits without waiting (`TerminationSignal`; the shell signals
  the daemon right after closing the session). A helper that ignores SIGTERM keeps running, as
  does one whose daemon crashes or is killed with SIGKILL during a run.

## Web layer

The daemon supplies the web layer: `dashboard/` (grid/carousel runtime,
`src/runtime.js`) and `admin/` (Settings — all user-facing config happens
there, not in files). `dashboard/sdk/widget-sdk.js` is the xemd shim widgets
talk to; `dashboard/sdk/icue-shim.js` adds iCUE compatibility.

## Widgets

Widgets are plain web folders (`manifest.json` + `index.html`) rendered in
sandboxed opaque-origin iframes — scripts have no direct network (images, styles and
fonts may load from declared hosts). Requests go through
`xemd.proxy.fetch` → parent runtime → `/api/proxy` over the private session,
with `{{secret:KEY}}` placeholders substituted daemon-side from the Keychain.
Bundled widgets live in `widgets/`; user widgets in
`~/Library/Application Support/Vardek/widgets/`. `PUBLIC_EXCLUDE` in
`scripts/make-app.sh` lists bundled widgets excluded from the public app.

Widget IDs: `com.vardek.*` is reserved for bundled widgets and `installation.*`
for secret namespaces — the daemon refuses user widgets using either. Official
add-ons in `vardek-widgets` use `app.vardek.*` (renamed in 1.0.19; placements of
an unresolved `com.vardek.<name>` repoint automatically). Do not loosen the
reservation to "fix" an add-on — rename the add-on. `install-addon.sh` only
copies the folder; the user then presses **Rescan** and **Approve** in Admin.

## Contract and state

The widget contract (manifest format, bridge, permissions) is `AUTHORING.md` in
`vardekapp/vardek-widgets`. The config schema is `EdgeConfig.swift`, checked by
`ConfigStore`. Runtime user data: `~/Library/Application Support/Vardek/`.
Daemon diagnostics go to the shell's stderr (no log directory).

Now Playing was removed in 1.0.22; the Apple Events entitlement stays for Macro
Pad AppleScript actions only.
