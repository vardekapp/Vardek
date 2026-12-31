---
tags: [vardek, help]
---

# Privacy & Security

Vardek was built local-first, with the security model reviewed at every stage.

## Local-only by design

- The daemon communicates with its native parent over private inherited pipes. It opens no TCP service.
- No accounts, no telemetry, no analytics.
- Checking for a new version is manual. Vardek never checks or downloads anything on its own; ask it to (Admin panel or the Vardek menu) and it makes one request to GitHub for the latest release. Explicitly confirmed external links open in your browser.

## Widgets are sandboxed

Production startup verifies the signed application, the running daemon's vendor
identity and code hash, and its signed parent in the same bundle. A process merely
answering on a local port is never trusted. Settings and Help load through a native
resource scheme; their API/event bridge accepts only the actual trusted main frame.
If the child exits or the channel fails, the app clears trusted views and requires
a new session. No shared credential is exposed to widget code or browser storage.

A widget's page is sandboxed. A program that it runs with Mac access is not (see below).
Widgets render only in the native Vardek app, inside opaque-origin sandboxed
frames. Settings and widgets require the native app; ordinary-browser Admin is disabled.
The retained HTTP test interface serves widget files as downloads. Widgets cannot navigate to another document or
open popups. External links require a fresh native confirmation identifying the
requesting widget and destination.

Widget scripts cannot directly read Settings, other widgets' data, or Keychain
values. The proxy checks declared URL permissions, resolved network addresses,
and TLS. Resource policies also permit declared external origins for supported
assets such as images and styles. These resource loads are not all routed through
the proxy. Invalid paths and permission declarations appear as scan errors.

## Widget updates require approval

Vardek serves each widget from a fixed snapshot. User widgets need approval in
Settings before they load at all, and before they can use the network proxy or
stored-key status. Changing widget content or permissions means the widget does not
load until you approve it again. Review the widget ID, source,
network destinations, and requested key names before approving it. User widgets
cannot replace bundled widgets or use the reserved `com.vardek.*` or
`installation.*` IDs. Official add-ons use `app.vardek.*`.

Bundled privileges require the signed Vardek application. Development mode uses
separate settings and Keychain storage. Only the current bundled Macro Pad can
receive the action catalog and request configured actions through the widget relay.

## Mac access is outside the sandbox

A widget can include a program that runs on your Mac. It never runs by itself: after you
approve the widget, you must also turn on **Mac access** for it in Settings. No widget that
comes with Vardek has one.

Approval still applies to a widget with Mac access, but this page's promises about what widgets
can read, send or reach do not hold for its program. It can read, change or delete any file you
can, run other programs, send your data over the internet, and use any macOS permission you have
given Vardek. Vardek does not check or limit what it does.

Turn it on only for authors you trust. Any change or removal that Vardek sees at a rescan or
launch turns Mac access off for good. If the same files come back, Vardek asks again. You can
turn it off yourself at any time, but that does not undo anything the program has already done,
and a program can start others that keep running after you turn it off.

## API keys live in the Keychain

Widget keys, for widgets that need one, like the add-on UniFi Network widget, are stored in the macOS Keychain. Widgets never see the stored value; Vardek substitutes it server-side only after checking the approved installation and its declared destination permissions.

Keys saved before 1.0.18 are preserved but are not automatically assigned to a
new installation. Approving a new installation deletes the keys of that widget's
older installations, which can never be used again. Settings offers an explicit migration after approval; canceling
leaves the original keys untouched. Revoking approval blocks privileged requests
and deletes the keys saved for that installation; keys saved before 1.0.18 are left
for migration. If a key cannot be deleted (for example the Keychain is locked),
Settings reports an error, access is still blocked, and Vardek retries the deletion
the next time it starts or rescans widgets. If revocation reports a storage error,
access is blocked for the running session, but the saved approval may remain after
restart; resolve the error, then press Rescan or restart Vardek and check that the widget
still needs approval. If your disk is full, revoking may also make other widgets need
approval again after a restart.
Keys belonging to an installation whose folder has been gone for 7 days are deleted
too; reinstalling within that time keeps them.

## Macro Pad actions are owner-authored

Buttons on the panel can only trigger actions **you** created in Settings. A widget names an action by id; the command text itself never passes through or comes from a widget.

## Free, without conditions

No telemetry, no DRM, no account. The license and third-party notices ship with every release and are on [GitHub](https://github.com/vardekapp/Vardek).

## Launch limits and update checks

Macro commands allow one running process per action and eight overall. Repeated
requests are rejected rather than queued. Command text and stderr are not logged;
only a generic nonzero exit status is reported. A launched action is not proof
that its command completed successfully.

An update check reports failure separately from “up to date.” It never installs
an update automatically. Proxy work is limited to four active requests per installation and sixteen per
daemon. DNS and network fetch share a ten-second deadline. A blocking DNS lookup
retains its slot after cancellation until the operating system returns. These limits
do not relax destination allowlists, private-address rejection, or TLS validation.
