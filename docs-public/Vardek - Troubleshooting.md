---
tags: [vardek, help]
---

# Troubleshooting

## Dashboard shows "Starting Vardek…" or "Reconnecting…"

Vardek runs a background helper that it starts and checks itself. "Starting" is
normal for a second or two at launch. If the helper stops or stops responding,
Vardek restarts it automatically (up to five times in five minutes) and the
dashboard shows "Reconnecting to Vardek's background helper…" meanwhile. Settings
and Help are greyed out in the menu until it is back.

## Dashboard shows "background helper stopped responding" with a Restart button

Automatic restarts ran out. Press **Restart**. If it keeps happening, quit and
reopen Vardek. The app owns its helper and private session; an unrelated local
listener is never reused.

## Panel opens on the wrong display

Vardek picks the display running exactly 2560×720. If the Edge is set to a different resolution, restore it in System Settings → Displays. You can also pin a display in Settings → System.

## A widget shows no data

- Live-data widgets reach the internet only for their declared hosts, so check your network.
- Key-based widgets (add-on widgets like UniFi Network need one; none of the bundled widgets do) need their API key entered in the widget's settings. A missing key shows an auth prompt in the widget; a widget that doesn't check first shows an error such as “secret not set” or “offline” until you enter the key. Vardek never sends a request with an empty key.

## Touch stopped working

Usually the Accessibility or Input Monitoring grant was lost (a driver re-install rebuilds it); see [[Vardek - Touch Setup]], which also shows how to check both grants. Unplugging and replugging the panel's USB-C also helps.

## No CPU/GPU temperatures

Temperatures come from Apple Silicon sensors. On Intel Macs the load/memory/network readings work but temperature tiles stay empty.

## Launched app is hidden behind the panel

macOS reopens apps at their last window position. Exit fullscreen (green button), drag the app's window to your main display, and re-enter fullscreen. The position sticks.

## Start fresh

Quit Vardek and delete `~/Library/Application Support/Vardek/` (your layout, wallpaper and installed widgets; Keychain keys are kept). Relaunch for a clean default.

## Dashboard says “Open Vardek”

Open the native app to display widgets. Open Settings inside the native app (⌘,); browser Settings is disabled. Do not bypass
the sandbox or restore direct HTML widget serving to enable browser dashboards.

## Widget needs approval or legacy-key migration

Since 1.0.26 an add-on or widget of your own loads only after you approve it. Until
then its cell stays empty and the dashboard shows "needs approval in Settings"; a
widget whose files changed needs approving again.
Review its current permissions in Settings, approve the intended installation,
and explicitly migrate keys if offered. Canceling preserves the existing keys.
A reserved `com.vardek.*` or `installation.*` ID, or a duplicate ID, is a scan error,
not a reason to weaken validation. Ask the widget author for a unique ID outside the
reserved prefixes. If the widget is an official add-on named `com.vardek.<name>`,
install the renamed `app.vardek.<name>` copy from `vardekapp/vardek-widgets`.

## Approval storage error

Preserve configuration, widget files, and Keychain entries. Resolve the reported
storage/permissions issue and retry. A failed revocation denies the current session
but may leave the saved grant on disk; retry successfully before restarting. Do
not delete credentials, reset configuration, or install an old version as
a recovery shortcut. Keep the affected widget disabled while investigating.

## Update check failed or macro action is busy

Retry an update check later; failure does not mean the app is current. A macro can
be busy because of the 500 ms debounce, an existing process for the same action,
or eight running actions overall. No extra launches are queued. Commands are not
automatically killed after a timeout; inspect intentional long-running commands
before retrying. A launch failure is reported separately from busy.

## Settings says "changed somewhere else"

Your change was based on settings that had changed in the meantime (for example
a profile switch from the Macro Pad, or a second Settings window). Nothing was
overwritten. Settings has reloaded the latest version; make your change again.

## Private daemon session unavailable

Press **Restart** on the dashboard, or quit and reopen Vardek. Use an intact vendor-signed installation; unsigned or
modified production bundles and daemons launched by another parent are rejected.
Do not open a local HTTP service as a workaround. Development requires `make run-dev`
or `make run` from the source checkout; the shell starts the matching DEBUG daemon
with separate data and Keychain storage. No production credential reset is needed.

## Widget proxy is busy

Requests above four per installation or sixteen per daemon are rejected immediately.
A stalled operating-system DNS lookup can retain its slot after timeout; wait for
resolver recovery rather than increasing limits or disabling private-address checks.
