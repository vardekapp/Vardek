# A widget may run its own program, if the user allows it

Widgets run in a sandbox and cannot read local files, which rules out widgets that show local
data. On 2026-12-28 the owner decided that a widget may have far more access to the Mac,
provided the user gets a clear explanation and chooses it. The user then assumes the risk.

A manifest may declare `permissions.helper`. Vardek runs it with `/usr/bin/osascript` on a timer
and gives its JSON output to that one widget. "Mac access" is a second grant after approval,
because approval given on a version that did not know about helpers must never start one. We
considered separate permissions for files, commands and local network, and chose one: a program
can do all three, so separate switches would promise limits that do not exist. We also
considered a fixed channel for one file written by an outside job. It needed a LaunchAgent, and
any approved widget could have read it.

The controls protect the user's choice, not the Mac from the helper: only approved bytes run,
any change or removal that Vardek sees at a rescan or launch turns access off for good (if the
same files come back, Vardek asks again, though approval still applies to them), a bundled widget
cannot have a helper because it would skip the warning, and turning access off stops a running
helper. A scan that cannot read the widget for a moment also ends access; the owner chose asking
again over keeping a grant for files Vardek did not see. The warning's title puts the widget's
name in quotes, so the name of a widget with a helper is restricted: a name must not change what
the title asks.

We accept that an allowed helper is ordinary code running as the user. It can read private
files, send them away, and change Vardek's own files. It can
leave its process group and outlive both the time limit and the switch. At shutdown the daemon
sends it SIGTERM and exits without waiting, so a helper that ignores SIGTERM keeps running, as
does one whose daemon crashes or is killed with SIGKILL during a run. macOS treats it as part of
Vardek, so a macOS permission given to Vardek covers every allowed helper. Script in the trusted
origin could turn the switch on, which ADR 0005 already accepts.
