# Building Vardek

You need a Mac with macOS 14.4 or later (a release build needs 14.7.7, or 15.6 on macOS 15), Xcode, and Node.js for the JavaScript tests.

The version in the code is that of the latest release. The code may already contain changes that
ship with the next one.

## Run it

```sh
make run-dev         # in a window on your main display
make run             # fullscreen on the Xeneon Edge, or the first display
make list-displays
```

These are debug builds. They keep their settings in
`~/Library/Application Support/Vardek Development/` and use their own Keychain items, so
they never touch an installed Vardek. You do not need an Apple Developer account.

The dashboard starts empty. Open Settings (⌘,), go to **Widgets**, and add the sample
widget **Hello**.

The app reads `dashboard/`, `admin/`, `docs-site/` and `docs-public/` once at launch. Restart it to see a
change in those folders.

## Test it

```sh
make test                    # all Swift tests
make test FILTER=ProxyHandler
node --test dashboard/src/*.test.js admin/*.test.js
```

## What is not in this repository

The widgets that come with the official app (Clock, Weather, Macro Pad and others) are
Jorge Laurel's own work and are not open source. `widgets/` holds a small sample instead.
Every folder in `widgets/` is built into the app. How to write one is described in
[AUTHORING.md](https://github.com/vardekapp/vardek-widgets/blob/main/AUTHORING.md).

Some code only has a purpose with one of those widgets. Macro Pad is the main one: the
daemon runs the user's own actions only for a widget built into the app with the ID
`com.vardek.macro-pad`.

## Distribute your own version

The [license](../LICENSE) lets you change Vardek and share your version. Keep
[NOTICE](../NOTICE) and the license with it, say that you changed the files, and give your
version its own name and icon.

A release build talks only to a daemon signed by the same developer, so `make app` alone
gives an app that does not start. Your own release needs a Developer ID certificate and the
changes below. Search for the old value in the whole repository each time; tests repeat
some of them.

| What | Old value | Where it matters most |
|---|---|---|
| Apple team ID | `MK87JP6GTY` | `CodeIdentity.swift`, both `scripts/*-parent.plist` files, `scripts/make-release.sh` |
| App identifier | `com.vardek.app` | the same files, `scripts/make-app.sh`, `DaemonLauncher.swift` |
| Daemon identifier | `com.vardek.daemon` | `CodeIdentity.swift`, `vardek-key-reader-parent.plist`, `make-release.sh` (the `REQ_` line and the `codesign` line) |
| Keychain items | `com.vardek.key`, `com.vardek.development` | `SecretStore.swift`, `EdgeDaemon/main.swift` |
| Data folders | `Vardek`, `Vardek Development` | `EdgeDaemon/main.swift`, `DaemonServer.swift`, `EdgeShell/AppDelegate.swift` |
| Name of the app and its main program | `Vardek` | `make-app.sh`, `make-release.sh`, `BundledWidgetTrust.swift` (`MacOS/Vardek`), the menus and windows in `EdgeShell/`, `SecureWebHost.swift`, `scripts/generate-dmg-background.swift`, the text in `admin/`, `dashboard/`, `docs-site/` and `docs-public/` |
| Icon | | `scripts/generate-icon.swift` |
| Update check and links | `vardekapp/Vardek` | `UpdateChecker.swift`, `admin/update-state.js`, `AppDelegate.swift` |
| Notarization profile | `vardek-notary` | `make-release.sh` |

You can leave the `Vardek` object that widgets use, and the `vardek-app` and
`vardek-widget` URL schemes, so that existing widgets keep working.

`LegacyKeyReader` only moves API keys that Vardek 1.0.28 and earlier saved. Your version has
none. To remove it, delete it and `LegacyKeyMigration`, and what the compiler and
`ReleaseScriptTests` then point at in `Package.swift`, `EdgeDaemon/main.swift` and the scripts.

`make test` checks that the team ID and the identifiers agree between the code and the
scripts. Then run `make release`. It also needs `brew install create-dmg`.
