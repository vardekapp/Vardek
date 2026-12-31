# Vardek

A local, Mac-native widget dashboard for the **Corsair Xeneon Edge™** touchscreen
(the 2560×720 USB-C secondary panel).

**Website:** [vardek.app](https://vardek.app) · **Download:** [latest release](https://github.com/vardekapp/Vardek/releases/latest) · **vs iCUE:** [comparison](https://vardek.app/vs-icue/)

![Vardek dashboard — macro buttons, system sensors, and clock on the Xeneon Edge](assets/screenshots/dashboard.png)

## What it is

Corsair ships the Xeneon Edge™ widget layer only for Windows, through iCUE. On
macOS the 2560×720 panel arrives as a blank second display. Vardek rebuilds
that widget layer natively for the Mac: a full-screen, touch-driven grid of
six bundled widgets plus any Vardek-format add-on you drop in, running
entirely on your machine. Free, macOS 14.7.7+, signed and notarized by Apple.

## Local-first

Whatever can run on your machine does. Clocks, the day/night terminator,
life-progress bars, and more are pure local math with no network at all; others
(like the ISS tracker) fetch only a tiny bit of data and compute the rest
on-device. When a widget does need live data — weather, launches, earthquakes —
it makes only the exact API calls its manifest lists, and nothing else leaves
your Mac. API keys live in the macOS Keychain, never in a plaintext config file.

There is one exception, and it is off unless you turn it on: a widget you give
[Mac access](#mac-access).

## Requirements

- macOS 14.7.7 or later (on macOS 15: 15.6 or later)
- Apple Silicon Mac (CPU/GPU temperature sensors are Apple Silicon-only)
- A Corsair Xeneon Edge™ over USB-C (optional — Vardek also runs on any display
  so you can try it)

## Install

1. Download `Vardek-<version>.dmg` from the [latest release](https://github.com/vardekapp/Vardek/releases/latest).
2. Open it and drag **Vardek** to **Applications**.
3. Launch Vardek. The app is signed and notarized by Apple.

Verify the download against `SHA256SUMS.txt` (attached to each release) if you like:

```
shasum -a 256 -c SHA256SUMS.txt
```

## Update

<a name="upgrading-to-1029"></a>
<a name="upgrading-to-1028"></a>
<a name="upgrading-to-1027"></a>
<a name="upgrading-to-1026"></a>
<a name="upgrading-to-1025"></a>
<a name="upgrading-to-1024"></a>
<a name="upgrading-to-1023"></a>
<a name="upgrading-to-1022"></a>
<a name="upgrading-to-1021"></a>
<a name="upgrading-to-1020"></a>
<a name="upgrading-to-1019"></a>
Quit Vardek, open the new DMG and drag **Vardek** into **Applications**, replacing the old
copy. Your pages, settings and API keys stay.

If you skipped some versions, check [what to do after an update](CHANGELOG.md#after-an-update).
The same page lists what changed in each version.

## Documentation

- [Setup](docs/setup.md) — install and first launch.
- [Mac display setup](https://vardek.app/mac-setup/) — recommended window sizes if you don't have a Xeneon Edge.
- [Touch setup](docs/touch-driver.md) — enable the touchscreen (community driver).
- [Troubleshooting](docs/troubleshooting.md) — common fixes.
- [Widget authoring guide](https://vardek.app/widgets/authoring/) — build your own widget.
- [Changelog](CHANGELOG.md) — what changed in each version, and what to do after an update.
- [Building Vardek](docs/BUILDING.md) — build, test and change the app.
- [Contributing](CONTRIBUTING.md) — pull requests are welcome.
- [Security](SECURITY.md) — report a problem privately.
- **In-app Help** (Vardek menu → Help, or ⌘?) — per-widget help pages, kept in sync with each widget's current behavior.

## Widgets

Six widgets ship bundled, curated and fixed at install. Drop your own into
`~/Library/Application Support/Vardek/widgets/`, press **Rescan** in Admin →
Widgets, and approve it once — no app update needed. Widget IDs starting with
`com.vardek.` are reserved for the bundled widgets; your own widgets need a
different ID.

**Add-on widgets:** install more after the fact — no app update — from
**[vardekapp/vardek-widgets](https://github.com/vardekapp/vardek-widgets)**.
That repo is open source; grab a widget, drop it in the folder above (or run its
`install-addon.sh`), press **Rescan**, and approve it in Admin. Official add-ons
use `app.vardek.*` IDs.
[Authoring guide](https://vardek.app/widgets/authoring/) and PRs welcome there too.

**Community add-ons:** [kevinelliott/vardek-widgets](https://github.com/kevinelliott/vardek-widgets)
by Kevin Elliott — a separate, community-maintained collection of 100+
add-on widgets (clocks, weather, space, finance, aviation, generative art).
Always review any public widget before installing; install same as any
add-on widget above.

### Mac access

Widgets run in a sandbox and can't read files on your Mac. A widget can
ask for more: **Mac access** lets it run a program that comes in its folder, outside the
sandbox. That makes widgets possible that show something from your own Mac, such as the
add-on
[Claude Usage](https://github.com/vardekapp/vardek-widgets/tree/main/app.vardek.claude-usage).

> [!WARNING]
> With Mac access a widget's program can read, change or delete any file you can, run
> other programs, send your data over the internet, and use any macOS permission you
> have given Vardek. **Vardek does not check or limit what it does.** Turn it on only for
> authors you trust. You accept the risk.

- **It is off until you turn it on.** Approving a widget does not turn it on. There is a
  second step in **Admin → Widgets**, with its own warning.
- **Any change to the widget turns it off again,** and so does removing it.
- **You can turn it off at any time.** That stops the program, but does not undo what it
  has already done.
- **None of the bundled widgets use it,** and updating Vardek never turns it on.

![Claude Usage, an add-on that uses Mac access, with made-up numbers](assets/screenshots/claude-usage.png)

| | |
|---|---|
| ![Weather](assets/screenshots/weather.png) | ![Calendar](assets/screenshots/calendar.png) |
| **Weather** — current conditions, hourly, and a five-day outlook | **Calendar** — hero date with a three-month grid, instant first paint |
| ![System Sensors](assets/screenshots/system-sensors.png) | |
| **System Sensors** — CPU, memory, and network instruments that go amber past real thresholds and dim when data stops | |

**Also bundled:** **Clock** (time, kept honest by local math with no network at
all), **Sensor Gauge** (one sensor, one dial — pick the reading that matters),
and **Macro Pad** (touch buttons that open an app or website, run a command or
AppleScript, or switch your saved layout) —
see them live in-app (⌘? → per-widget Help) or via the ⌘A Admin panel.

## Admin

Manage everything from the Admin panel — open it as an app window (**Vardek menu →
Open Admin**, ⌘A). Placement,
settings, sensors, brightness, profiles — no config files to hand-edit.

Arranging the panel is direct manipulation: **drag widgets onto a live page map**
(or between pages, or onto a "New page" target), resize with per-widget size
chips, and filter the library as you type. The whole editor also works from the
keyboard, removals ask first and offer a 10-second **Undo**, and every change
confirms with a "Saved ✓" pulse.

| | |
|---|---|
| ![Admin — Status](assets/screenshots/admin-status.png) | ![Admin — Widgets](assets/screenshots/admin-widgets.png) |
| **Status** — daemon, panel, and live sensors at a glance | **Widgets** — arrange pages, browse the library, set options |
| ![Admin — System](assets/screenshots/admin-system.png) | |
| **System** — display, day/night brightness, touch-driver status | |

## Questions

<details>
<summary><strong>Does the Corsair Xeneon Edge work on a Mac?</strong></summary>
<br>

The panel does. Over USB-C or HDMI, macOS sees the Xeneon Edge™ as an ordinary
2560×720 second display. The widget layer does not: Corsair delivers that
through iCUE on Windows. On macOS the panel is a blank strip of desktop until
you run something on it. Vardek is what runs on it — see the
[full iCUE vs Vardek comparison](https://vardek.app/vs-icue/).
</details>

<details>
<summary><strong>Does Vardek send my data anywhere?</strong></summary>
<br>

No. The daemon opens no network port at all; it runs as a signature-verified
child process of the app and talks to it over private pipes. No
cloud, no account, no telemetry. The only network traffic is the API calls a
data widget explicitly makes, and those go through an audited proxy limited to
hosts the widget declares in its manifest, plus an update check when you ask for
one. A widget you give [Mac access](#mac-access) is outside those limits: its
program could send data anywhere. That is off unless you turn it on. Full detail
on the [privacy page](https://vardek.app/privacy/).
</details>

<details>
<summary><strong>Can Vardek use iCUE widgets?</strong></summary>
<br>

Not directly. Building an iCUE widget today means installing Corsair's
WidgetBuilder CLI, scaffolding and validating the widget with it, then
packaging it into a `.icuewidget` file that gets imported through iCUE's own
**+** button — a manifest schema (`author`, `preview_icon`,
`supported_devices`, …) and config model (`<meta name="x-icue-property">`
tags, `onICUEInitialized`) built for iCUE only. Vardek widgets are a plain
folder — `manifest.json` plus `index.html`, no CLI, no packaging step, no
iCUE install required. Community add-ons built for Vardek install by dropping
the folder into the widgets folder, rescan, approve once in Admin — see the
[widget authoring guide](https://vardek.app/widgets/authoring/).
</details>

<details>
<summary><strong>How much does Vardek cost?</strong></summary>
<br>

Nothing. Vardek is free, and distributed as a signed and notarized DMG through
GitHub Releases. No paid tier, no subscription, no account.
</details>

<details>
<summary><strong>Is Vardek open source?</strong></summary>
<br>

The app is: its source is in this repository under the Apache License 2.0. The six
widgets that come with the app are not. You can build the app yourself, change it and
share your version, as long as you credit Vardek and give yours its own name. See
[License](#license) and [Building Vardek](docs/BUILDING.md).
</details>

<details>
<summary><strong>Do I need a Xeneon Edge to run Vardek?</strong></summary>
<br>

No. Vardek runs full-screen on any macOS display, so you can try it before the
Edge™ arrives. The layout is built for the panel's 2560×720 shape and reads
best there, but nothing requires that hardware.
</details>

## Privacy

Local-only by design. Nothing listens on any port, not even
loopback: the app launches its daemon as a child process and the two talk over
private pipes after verifying each other's code signature. The only traffic that leaves your Mac is the specific
API call a widget you enable makes (e.g. Weather fetching a forecast), limited
to the exact hosts that widget declares, and an update check when you ask for one.
**The exception is a widget you have given [Mac access](#mac-access):** its program
runs outside these limits, and could read your files and send data anywhere. It is
off unless you turn it on. Full details at
[vardek.app/privacy](https://vardek.app/privacy/).

## License

The Vardek app, created by Jorge Laurel, is open source under the
[Apache License 2.0](LICENSE). If you share a copy or your own version, keep
[`NOTICE`](NOTICE), which credits Jorge Laurel and the original app. The license gives
no right to use the Vardek name, logo or icon for another product, so give your version its
own. Third-party parts are listed in [`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md).

**Not included:** the widgets that come with the released app (Calendar, Clock, Sensor
Gauge, Macro Pad, System Sensors, Weather). They are Jorge Laurel's own work, all rights
reserved. You may use them for free as part of the released app. The add-ons in
[vardek-widgets](https://github.com/vardekapp/vardek-widgets) are under the MIT license.

"Corsair" and "Xeneon" are trademarks of their respective owner; Vardek
references them only for hardware compatibility and is not affiliated with or
endorsed by Corsair.
