---
tags: [vardek, help]
---

# Touch Setup

The Xeneon Edge™ touchscreen needs a small community driver on macOS; the panel is otherwise display-only. This is a one-time setup.

## Install

Touch input uses the open-source **MacXeneonEdgeTouchDriver**, unmodified, at a pinned and reviewed commit. From a copy of the [Vardek repository](https://github.com/vardekapp/Vardek):

```sh
./touch/install-touch-driver.sh
```

The script clones the driver at the pinned commit, builds it, installs it as a background service for your user, and prints the final steps. It needs the Swift toolchain (Xcode or Command Line Tools).

## Permissions

macOS requires two explicit grants before the driver can read the panel and synthesize clicks. Enable the driver in both places:

- **System Settings → Privacy & Security → Accessibility** (called **Device Control and Data Access** on macOS 26) lets the driver click and prepare windows for touch.
- **System Settings → Privacy & Security → Input Monitoring** lets the driver read the touch panel.

Until both are granted the driver stays running and waits; touch starts as soon as you approve. The install output prints the driver's full path. In the file picker press ⌘⇧G and paste it, because `~/Library` is hidden.

Settings → System in Vardek shows whether the driver is detected and running.

## Notes

- Touch works everywhere on the panel, not just in Vardek, but Vardek's widgets (Macro Pad buttons, page dots) are designed for it.
- Re-running the install (e.g. after an update) rebuilds the driver, which can invalidate the grants. Re-enable them in System Settings afterwards. To keep them, install with a code-signing identity: `CODESIGN_IDENTITY="Your Identity" ./touch/install-touch-driver.sh`.
- To check the grants without touching anything, run `~/Library/Application Support/MacXeneonEdgeTouchDriver/bin/MacXeneonEdgeTouchDriver --check-permissions`. It exits with status 0 only when both are granted.
- Driver behaviour: the first tap on an inactive window activates it before clicking (if the window cannot be confirmed, the touch is dropped), two quick nearby taps act as a double-click, and typing focus returns to where it was after a touch. These come from the upstream driver; its README lists the options.
- Since 1.0.3: swipe left/right anywhere to change carousel pages, drag up/down to scroll a widget's content that overflows the panel (e.g. a full Calendar month grid).
