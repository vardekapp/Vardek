# Changelog

## After an update

Find the version you had before. Do what its row says, and every row below it. Rows about
"widgets of your own" matter only if you wrote or changed a widget yourself.

| You had | What to do |
|---|---|
| 1.0.18 or earlier | Install your add-on widgets again, because they were renamed: see [below](#add-ons-from-1018-or-earlier). Widgets of your own can't use an ID that starts with `com.vardek.` or `installation.`. |
| 1.0.22 or earlier | Widgets of your own: an ID may use only letters, digits, `_`, `.` and `-`; a key name only letters, digits and `_`. |
| 1.0.23 or earlier | Widgets of your own: `permissions.proxy` must name hosts, not IP addresses, `localhost` or `.local` names. |
| 1.0.25 or earlier | Approve your add-ons and your own widgets in **Admin → Widgets**. Until then their place stays empty. If your `config.json` is a symbolic link, replace it with the file. |
| 1.0.27 or earlier | Widgets of your own: use `xemd.proxy.fetch` instead of `fetch` or `WebSocket` to reach the internet. |
| 1.0.28 or earlier | Saved API keys move by themselves. If you go back to an older version, enter them again there. |
| 1.0.29 or earlier | Update macOS first: you need 14.7.7 or later, or 15.6 or later on macOS 15. If your Mac can't, keep [1.0.28](https://github.com/vardekapp/Vardek/releases/tag/v1.0.28), which runs on macOS 13.3 or later. |

If a widget doesn't load, **Admin → Widgets** says why. The official add-ons and the
bundled widgets already follow all of these rules.

### Add-ons from 1.0.18 or earlier

1. Get the current add-ons: `git clone https://github.com/vardekapp/vardek-widgets`
2. In that folder, run `./install-addon.sh app.vardek.<name>` for each add-on you use. This
   also removes the old copy.
3. In Vardek, open **Admin** (⌘A) → **Widgets**, click **Rescan**, then **Approve** each one.
4. UniFi Network and Flight Tracker: enter your API key again.

Add-ons already on your pages keep their place and settings.

## 1.0.31

A reliability release. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.31).

- **Widgets keep loading while macOS waits for you to unlock the Keychain.** Before, saving
  a key at that moment could stop every widget and Settings.
- **Revoking a widget or turning Mac access off counts at once,** even while another change
  is waiting.
- **Settings shows the real state** after a change that failed or took too long.

## 1.0.30

A security release. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.30).

- **macOS 14.7.7 is the new minimum, and 15.6 on macOS 15.** These versions have security
  fixes from Apple that Vardek relies on.
- **The widget proxy refuses more kinds of internal network addresses.**
- **Help can only read its own pages.** It had the same access as Settings but never used it.
- **A timed-out Macro Pad action** is stopped more carefully.

## 1.0.29

A security release. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.29).

- **API keys are better protected from other programs on your Mac.** They move to their
  new place at the first start, without a password prompt.
- **macOS 14.4 is the new minimum.** Vardek now has macOS check its background process
  before it runs, which older versions can't do.
- **Revoking a widget** deletes its keys more reliably, also after you move the app.
- **Camera and microphone** are refused for every page and widget. Nothing used them.

## 1.0.28

Mac access for widgets, and security hardening. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.28).

- **Mac access** ([#7](https://github.com/vardekapp/Vardek/issues/7)). A widget can
  include a program that runs on your Mac, outside the sandbox, if you turn it on in a
  second step after approval. See [Mac access](README.md#mac-access) for what that allows.
- **New add-on: Claude Usage.** Claude Code and Cowork use at API prices against your
  plan's price, with your plan limits.
- **macOS 13.3 is the new minimum.** macOS itself now refuses to start Vardek's
  background process for any program other than Vardek, which needs 13.3.
- **Revoking is safer.** If a revoke can't be saved, the old approval is removed instead
  of coming back at the next start.
- **Settings stays responsive.** Widgets can no longer use up all of the app's request
  slots.
- **Widget scripts reach declared hosts only through the proxy,** and the proxy reports
  responses that are cut short or not text instead of passing them on as complete.

## 1.0.27

Widget sound. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.27).

- **Widgets can play sound**
  ([#8](https://github.com/vardekapp/Vardek/issues/8)). A widget can play `.mp3`
  files that ship in its own folder, with an ordinary `<audio>` element. Up to 32
  sounds per widget; file names may use letters, digits, `_`, `.`, `-` and `/`.
- **Sound needs a tap.** Nothing plays until you touch the widget itself.
  Swiping between pages or tapping the page dots does not start it. This also
  applies to widgets that use Web Audio, which could start on their own before.
- **Not supported:** video, streams, and audio loaded from the internet,
  including hosts a widget lists in `permissions.proxy`. Playback cannot be sent
  to AirPlay.

## 1.0.26

Security and reliability release. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.26).

- **Add-ons and your own widgets load only after approval.** A widget that is new,
  changed on disk or revoked is not loaded until you approve it in **Admin →
  Widgets**; its cell stays empty with a "needs approval in Settings" note.
  Approval used to gate only the network proxy and stored keys. Revoking removes
  the widget from the page straight away.
- **Stricter widget manifests.** `subscriptions` may list only `sensors` and
  `config`, each once; `refreshInterval` is 1–86400 seconds, `canvas` 1–16384,
  and `sizes` at most 64 entries. A widget that doesn't qualify is listed with the
  reason in Admin. All official add-ons and bundled widgets qualify.
- **Settings files are read more carefully.** Vardek reads `config.json` and its
  approval and state files only if they are ordinary files of reasonable size. A
  symbolic-link `config.json` stops Vardek at launch with a message asking you to
  replace it with the file itself. A file that is briefly missing or replaced no
  longer stops Vardek noticing later edits.
- **Limits on installed widgets:** at most 256 widget folders and 512 MB across
  all widgets.
- **Timed-out shell actions are stopped more thoroughly.** A background job that
  ignores the stop request is now force-killed together with the action.
- **The helper process is guaranteed to exit.** If it ignores the request to
  quit, Vardek force-quits it, including when you quit Vardek.
- **Clearer message when no display matches.** If the saved display is gone and no
  Xeneon Edge is connected, the reason now appears in an alert, and the Edge
  fallback from 1.0.25 is logged.
- **Stricter checks on monitor-control replies** and on system text that isn't
  valid UTF-8, and monitor-control work is queued per subsystem.

## 1.0.25

Bug-fix release. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.25).

- **Memory no longer grows while Vardek runs.** The app's main process grew by
  roughly 0.5–0.9 GB an hour (one report reached 69 GB after three days) because
  a macOS file-reading call leaked 8 KB with every message from the helper.
  Vardek now reads with the system call directly
  ([#4](https://github.com/vardekapp/Vardek/issues/4)).
- **Vardek starts after a restart even when macOS renumbers your displays.** A
  saved display number that no longer matched made the app quit at launch with no
  message. It now falls back to the Xeneon Edge
  ([#5](https://github.com/vardekapp/Vardek/issues/5)).

## 1.0.24

Security and reliability release. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.24).

- **Hosts with IPv6 addresses work through the widget proxy.** A widget that
  fetched from a host with an AAAA record (many CDN-fronted sites) failed with
  "url must be an https:// string". Fixed ([#3](https://github.com/vardekapp/Vardek/issues/3)).
- **Widget network permissions name hosts only.** A manifest can no longer ask
  for an IP address, `localhost`, a `.local` name, a single-word name or a
  whole-domain wildcard, which would have let a widget reach your network
  without the proxy's checks. The add-on validator applies the same rule.
- **Request paths can't climb out of an allowed path:** `..` in any encoding no
  longer matches a widget's permitted URLs, and absurdly long patterns and URLs
  are refused.
- **Macro Pad command text stays in Settings.** The commands behind your buttons
  are no longer sent to the dashboard or to widgets, only to Admin.
- **Safer startup:** the app starts its helper with the environment of a normal
  launch, not your shell's.
- **Saves can't overwrite each other:** switching profile while Settings saves no
  longer loses the Settings change.
- **Keys:** a Keychain that can't be read for a moment no longer lets migrating
  old keys overwrite one you entered.
- **Lighter:** the touch-driver status check no longer starts a helper process.

## 1.0.23

Security hardening release. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.23).

- **Macro Pad actions are bound to their pad:** a Macro Pad can show and run
  only the actions listed for it. The separate, unused route that ran actions
  was removed.
- **One Admin check:** every request only Settings makes (brightness, power,
  update check, sensors, system info, rescan, profiles, background) must carry
  the Admin marker, through a single gate.
- **Paths are decoded exactly once**, so a crafted name like `a%2541` can't
  select a different image, profile or action than the one requested.
- **One rule for widget IDs and key names**, shared by the app and its helper,
  including case-insensitive protection of the reserved `com.vardek.` prefix.
- **Approvals and keys are decided in one place:** approving an add-on can no
  longer delete the keys of a newer version that appeared at the same moment.
- **Keys don't outlive their widget:** Revoke deletes an installation's keys,
  and keys of a widget folder gone for 7 days are removed.
- **No blank credentials:** a widget whose API key you haven't entered gets an
  error instead of sending an empty key to the provider.
- **Background images** are read through a single no-follow file handle; links,
  hard links, pipes and files over 50 MB are refused.

## 1.0.22

Security hardening release. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.22).

- **Strict Content Security Policy** for the dashboard, Settings and Help: only
  Vardek's own script files can run where the app's private helper connection is
  available. Those pages are loaded into memory from the signed app at launch.
- **Private settings files:** `config.json` and the approval list are readable
  only by your account, with crash-safe saves.
- **Approve and Revoke ask first**, listing the widget, its fingerprint, the
  sites it can contact and its key names. Approving a new add-on version deletes
  keys saved for older versions.
- **Auto-brightness no longer needs `m1ddc`.**
- Leftover pre-1.0.18 loopback code removed; release builds are checked against
  the exact signing identity and permissions before notarization.

## 1.0.21

Fix release. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.21).

- **Help works again.** Since 1.0.18 every Help page showed "Failed to load …
  Error: 404" because page names contain spaces. Background images and widget
  files with spaces in their names are fixed too.
- **Stricter file paths** on the app's private connection to its background
  helper: `.` and `..` segments, plain or encoded, are refused.

## 1.0.20

Reliability release; no security boundary changed. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.20).

- **Recovers on its own.** If Vardek's background helper stops or stops
  responding, the app restarts it automatically (with the same signature checks
  as at launch) and shows "Reconnecting…"; after repeated failures it shows a
  **Restart** button instead of a dead screen. One slow request no longer takes
  the panel down, and the dashboard reloads itself after a web-content crash.
- **No lost settings.** A save based on settings that changed elsewhere is
  refused with a clear message instead of overwriting them, and Undo only undoes
  the one thing you removed.
- **Swipes don't press buttons.** Swiping or scrolling across the Macro Pad (or
  any tappable item) no longer also taps it.
- **Weather never sticks on "Loading…"**; errors show a tap-to-retry message.
- **Finder's `.DS_Store` files are ignored** in the widgets folder instead of
  causing a scan error or cancelling a widget's approval.

## 1.0.19

Security release; every user should update. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.19).

- **Tighter widget network rules.** A widget's allowed destinations are checked
  by exact host and port, private and reserved network addresses are blocked in
  every form (including IPv6 transition addresses), request headers must be
  well-formed, and upstream cookies never reach a widget.
- **Sturdier daemon.** Malformed widget requests are rejected with an error
  instead of stopping the app's background process.
- **Limits on widgets.** Each widget has a message budget; only visible widgets
  can change pages or ask to open a link, and after you cancel a link the same
  widget has to wait before asking again.
- **Official add-ons renamed to `app.vardek.*`** so they load again (1.0.18
  reserved the old `com.vardek.*` names for built-in widgets).

## 1.0.18

Security release. Full notes on the
[release page](https://github.com/vardekapp/Vardek/releases/tag/v1.0.18).

- **No network port.** The daemon no longer listens on `127.0.0.1:8137`. The app
  launches it over private pipes and both sides verify the other's Developer ID
  signature before any settings or Keychain data are opened.
- **Admin is in-app only.** ⌘A or Vardek menu → Open Admin. Browser Admin is gone.
- **Widget approval.** User-installed widgets must be approved once in Admin
  before they can use the network proxy or a stored key. Changed files or
  permissions ask again. Keys are scoped to the approved widget; on upgrade,
  Vardek offers to migrate existing keys and leaves them untouched if you decline.
- **Hardened widget runtime.** Response-level sandbox/CSP on every widget
  document, hash-pinned scripts (no inline `onclick`/`onerror`), no navigation
  inside widget documents, external links need a native confirmation.
- **Bounded work.** Proxy requests and Macro Pad actions are rate-limited per
  widget and globally; a failed update check now says so instead of "up to date".
