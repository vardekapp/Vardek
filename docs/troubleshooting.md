# Troubleshooting

## Dashboard shows "waiting for daemon…"

The background service didn't start or is still starting. It usually resolves in
a couple of seconds. If it persists:

- Check the log: `~/Library/Logs/Vardek/daemon.log`.
- Since 1.0.18 the service runs as a private child of the app and no longer uses
  a network port. If the app was modified or is not the signed release, the
  service refuses to start. Reinstall from the official DMG.

## Panel opens on the wrong display

Vardek picks the display running exactly 2560×720. If the Edge is set to a
different resolution, restore it in System Settings → Displays. You can also pin
a display in Settings → System.

## A widget shows no data

- Live-data widgets reach the internet only for their declared hosts — check
  your network.
- Key-based widgets (add-on widgets like UniFi Network need one; none of the
  bundled widgets do) need their API key entered in the widget's settings — a
  missing key shows an auth prompt in the widget.

## A widget's cell is empty ("needs approval in Settings")

Since 1.0.26 an add-on or a widget of your own loads only after you approve it.
Open Admin (⌘A) → **Widgets**, review it, and click **Approve**. A widget whose
files changed (for example after an update) needs approving again. Bundled
widgets need no approval.

## Touch stopped working

Usually the Accessibility or Input Monitoring grant was lost (a driver
re-install rebuilds it) — see [Touch setup](touch-driver.md), which also shows
how to check both grants. Unplugging and replugging the panel's
USB-C also helps.

## No CPU/GPU temperatures

Temperatures come from Apple Silicon sensors. On Intel Macs the load/memory/
network readings work but temperature tiles stay empty.

## Launched app is hidden behind the panel

macOS reopens apps at their last window position. Exit fullscreen (green
button), drag the app's window to your main display, re-enter fullscreen — the
position sticks.

## Start fresh

Quit Vardek and delete `~/Library/Application Support/Vardek/` (your layout,
wallpaper and installed widgets — Keychain keys are kept). Relaunch for a clean
default.
