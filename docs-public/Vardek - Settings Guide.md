---
tags: [vardek, help]
---

# Settings Guide

Open Settings from the Vardek menu (⌘,) or the menu-bar icon → Open Admin. Everything is managed here, no config files to edit.

## Widgets

The **Widgets** tab shows a live, editable map of your dashboard pages and a library of every installed widget. The map *is* the editor: arrange the panel by touching the miniature.

- **Move**: drag a tile on the map to any spot, on any page. Green cells mean it fits, red means it doesn't. Drop on the dashed **New page** grid to start a new carousel page. Prefer keys? Select a tile and use the arrow keys (walking off an edge carries it to the next page), then **Enter** to place or **Esc** to cancel.
- **Add**: drag a widget from the library straight onto the map, or use **Place on map…** and click any highlighted cell. The on/off toggle still does a one-click add to the first free slot.
- **Resize**: select a tile and pick one of its size chips (widgets declare which sizes they support; chips that don't fit at the current spot are dimmed).
- **Filter**: the search field above the library narrows a long widget list as you type.
- **Configure**: each widget's settings form comes from its manifest (city for Weather, sensor for Gauge, etc.). Widgets that need an API key store it in the macOS **Keychain**, never in a file.
- **Show/hide**: the per-placement toggle hides a widget without losing its settings or position. It stays in your layout, tagged **Hidden**. Use this to temporarily take a widget off the panel.
- **Remove**: permanently deletes a placement from your layout (Vardek asks first, and an **Undo** button appears for 10 seconds). This is separate from hide: hiding keeps the widget, removing deletes it.

Every change confirms with a brief **Saved ✓** on the Live pill, top right.

**Macro Pad buttons** are set up the same way, right in this tab. Select the Macro Pad widget, and its Details panel has a **Buttons** picker: check the ones you want on that pad, click a button's name to edit it, or use **+ New button…** to create one (open an app or URL, run a shell command, run an AppleScript, or switch profile, all plain-language choices, no config file). Buttons are authored only here; widgets can never supply their own commands. See [[Vardek Widget - Macro Pad]] and [[Vardek - Privacy & Security]].

## Pages (carousel)

Widgets can live on multiple pages. When more than one page has widgets, the dashboard rotates between them on the interval you set, or you can tap the dot strip on the panel to advance manually.

## Profiles

Save the current layout as a named profile and switch between them (e.g. "Work" / "Race weekend"). Switching is one click, with a 10-second **Undo** if you change your mind. Saving over an existing name warns before replacing it. Profiles can also be switched from a [[Vardek Widget - Macro Pad]] button.

## Background

A solid color, an image, or both behind the widget grid. Images live in a dedicated folder; use **Reveal** to open it in Finder.

## Brightness

Automatic day/night dimming of the Edge panel on a schedule, plus a manual slider. Built in — no extra tools needed. If the Edge doesn't respond over DDC, the feature simply stays off.

## Installing more widgets

Drop a widget folder (`manifest.json` + `index.html`) into the user widgets folder (Settings → Widgets → Rescan reveals it). Vardek is compatible with the iCUE widget format, so many community widgets can be imported.

## Approving a user widget

After adding or changing a user widget, open its details in Settings. Review its
ID, source, requested destinations, and key names, then approve that installation.
Approve and Revoke both ask for confirmation, listing the ID, source, a short
installation fingerprint, destinations, and key names; Cancel is the default.
Changed files require approval again, even if the widget version is unchanged.
Until a widget is approved it does not load: its cell stays empty and shows
"needs approval in Settings". Revoking approval removes a running widget from the page.
Use your own widget ID; `com.vardek.*` (signed bundled widgets) and `installation.*`
are reserved. Official add-ons use `app.vardek.*`.
Scan errors explain rejected IDs, symbolic links, invalid files, and size limits.

Approving a new installation of a widget deletes the keys saved for its older
installations, so enter them again after an update. Keys saved before 1.0.18
(legacy keys) are preserved. After approval, choose the
legacy-key migration control only if those keys should be available to the reviewed
installation. Confirming copies them inside the daemon; values are never displayed.
Canceling makes no change. You may also enter new values after approval. Revocation
removes the widget from the page, blocks further privileged requests and deletes the
keys saved for that installation; your configuration is kept.

## Mac access

A few widgets include a program that runs on your Mac, outside the sandbox. After you
approve such a widget, its details show **Mac access: off**. The program does not run until
you click **Turn on Mac access…** and allow it in the warning.

With Mac access the program can read, change or delete any file you can, run other programs,
and send your data over the internet. Vardek does not check or limit it. Turn it on only for
authors you trust. See [[Vardek - Privacy & Security]].

- It runs on a timer while the widget is on your dashboard, even when its page is not showing.
- **Turn off Mac access** stops it. That does not undo anything it has already done, or stop
  other programs it started.
- It turns off by itself when the widget changes, is removed or can't be read. Turn it on
  again after you approve the update.
- Bundled widgets never use it.

## Upgrading to 1.0.19

Official add-ons were renamed from `com.vardek.*` to `app.vardek.*`, because
Vardek 1.0.18 and later won't load a user widget with a `com.vardek.*` ID.
Download the add-ons again from `vardekapp/vardek-widgets` and install each one
you use (its `install-addon.sh` removes the old copy). Then open Settings →
Widgets, press **Rescan**, and approve each add-on. Widgets already on your pages
switch to the renamed add-on automatically and keep their settings. Add-ons with
an API key (UniFi Network, Flight Tracker) need the key entered again.

## Upgrading from 1.0.17

Keep your existing configuration and Keychain entries. Bundled widgets come from
the signed app. User widgets must be approved before they load at all. An unapproved
or changed widget shows an empty cell and a "needs approval" note until you approve it.
Review their ID, source, destinations, and key names; changed content or
permissions requires approval again. The `com.vardek.*` prefix is reserved.

After approval, explicitly migrate legacy credentials when Settings offers it.
Canceling migration preserves the originals without making them available to the
new installation. Revoking approval deletes the keys saved for that installation (the
confirmation says so); you enter them again if you approve it later. Removing a widget
folder is not revocation: reinstalling identical bytes within 7 days keeps its approval
and scoped keys, and after 7 days the keys are deleted (the approval is kept). Revoke
first if you want that installation to lose access right away.

Use the native app for both the dashboard and Settings (⌘,). Browser Settings is disabled. Custom
widgets must use event listeners instead of inline `onclick`/`onerror` attributes.
Widget document navigation, including secondary local pages, is disabled.

Update checks show failure when the release service is unavailable or returns
invalid data. “Open release page” opens a validated release destination; native
Settings requests confirmation. Downloading and installing remain your decision.
