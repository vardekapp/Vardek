# Authenticate the daemon through an owned native session

A startup HTTP check cannot establish who answers on a port, or protect later requests after a
listener is replaced. The shell therefore launches its own daemon and talks to it only through
inherited pipes. Pages and API messages use this one session, with no network fallback and no
credential in JavaScript.

## Who may talk to whom

The daemon holds the user's API keys, so each side must be sure of the other before any data is
opened. Several layers do that, and each stays even where another seems to cover it:

- **Before the daemon runs:** it is signed with a parent launch constraint
  (`scripts/vardek-daemon-parent.plist`). The kernel kills it unless Vardek started it.
- **Before a child of the shell runs:** the shell sets `Process.launchRequirement`, so the kernel
  kills any program that is not this team's `com.vardek.daemon`. This API needs macOS 14.4.
  Releases need 14.7.7, or 15.6 on macOS 15, for fixes from Apple in these launch checks.
- **After the start:** the shell compares the running daemon's code hash with the one it checked in
  the bundle. The daemon checks its bundle and its running parent, including
  `VardekShellGeneration`, which the signature seals in Info.plist.

Debug builds skip these checks, because nobody else could build them otherwise. They use separate
settings and Keychain items.

`make-release.sh` starts both helpers from a shell and fails unless the kernel kills them.

## Stored keys

The Keychain gives a value to the code identity that saved it. Since 1.0.29 the daemon is signed as
`com.vardek.daemon` and saves keys under a new prefix. `LegacyKeyReader` has the identity that
earlier versions used, reads the keys they saved, and can only be started by the daemon.
`LegacyKeyMigration` copies each key, reads the copy back, and only then deletes the original.
Both can go once updates from 1.0.28 no longer matter.

## Cost

Settings works only in the app, there is no standalone daemon service, and old port settings are
ignored. Going back to 1.0.28 or earlier means entering API keys again.

If the session fails, trusted pages are cleared and a new session with fresh pipes is needed.

## Proxy work

Proxy requests are limited per widget and in total, including DNS lookups that macOS cannot cancel.
A lookup that hangs keeps its slot until it returns. Requests over the limit are refused, not
queued.
