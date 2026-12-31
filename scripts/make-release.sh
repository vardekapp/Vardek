#!/bin/bash
# make-release.sh -- signed + notarized public release artifacts.
# Assembles the self-contained bundle (make-app.sh --no-install), signs with
# hardened runtime (inside-out, no --deep). The only entitlement is the daemon's
# apple-events automation capability (Macro Pad AppleScript actions via
# osascript) — an additive capability, not a security-weakening exception.
# Verifies designated requirements + entitlements before notarizing, then
# staples the app and builds/signs/notarizes/staples a DMG. Output in dist/.
#
# Prereqs: "Developer ID Application" identity in the login keychain and a
# notarytool keychain profile named "vardek-notary".
#
# --sign-only stops after signing and checking .build/Vardek.app: nothing is notarized or put in
# dist/. For trying a signed build before the version is raised. Never distribute the result.
set -euo pipefail

SIGN_ONLY=0
case "${1:-}" in
    "") ;;
    --sign-only) SIGN_ONLY=1 ;;
    *) echo "error: unknown argument: $1 (only --sign-only is accepted)" >&2; exit 2 ;;
esac

REPO="$(cd "$(dirname "$0")/.." && pwd)"
APP="$REPO/.build/Vardek.app"
IDENTITY="Developer ID Application"
PROFILE="vardek-notary"
DAEMON_ENTITLEMENTS="$(cd "$(dirname "$0")" && pwd)/vardek-daemon.entitlements"
DAEMON_PARENT="$(cd "$(dirname "$0")" && pwd)/vardek-daemon-parent.plist"
KEY_READER_PARENT="$(cd "$(dirname "$0")" && pwd)/vardek-key-reader-parent.plist"
DIST="$REPO/dist"
# Must match VardekCodeIdentity in Sources/VardekIPC/CodeIdentity.swift
# (ReleaseScriptTests fails the build if they drift).
REQ_APP='anchor apple generic and identifier "com.vardek.app" and certificate leaf[subject.OU] = "MK87JP6GTY" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and info[VardekShellGeneration] = "2"'
REQ_DAEMON='anchor apple generic and identifier "com.vardek.daemon" and certificate leaf[subject.OU] = "MK87JP6GTY" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
REQ_KEY_READER='anchor apple generic and identifier "EdgeDaemon" and certificate leaf[subject.OU] = "MK87JP6GTY" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
DMG_STAGE=""
DMG_MOUNT=""
# Spotlight or XProtect can hold a new volume for a moment ("Resource busy"), so retry, then
# force: the mount is read-only. Never `rm -rf` a mount point.
unmount_dmg() {
    [ -n "$DMG_MOUNT" ] || return 0
    local mounted=1
    for _ in 1 2 3 4 5; do
        if hdiutil detach "$DMG_MOUNT" >/dev/null 2>&1; then mounted=0; break; fi
        sleep 2
    done
    [ "$mounted" -eq 0 ] || hdiutil detach -force "$DMG_MOUNT" >/dev/null 2>&1 || true
    rmdir "$DMG_MOUNT" 2>/dev/null || true
    DMG_MOUNT=""
}
trap 'unmount_dmg; rm -rf "$DMG_STAGE"' EXIT

VERSION="$(sed -n 's/.*version = "\(.*\)"/\1/p' "$REPO/apps/edge-shell/Sources/EdgeShellKit/Vardek.swift")"
ZIP="$DIST/Vardek-$VERSION.zip"
DMG="$DIST/Vardek-$VERSION.dmg"

"$REPO/scripts/make-app.sh" --no-install
if [ "$SIGN_ONLY" -eq 0 ]; then
    mkdir -p "$DIST"
    rm -f "$ZIP" "$DMG"
fi

echo "==> Signing (hardened runtime)..."
# The parent launch constraint makes the kernel kill the daemon unless Vardek itself
# spawned it (ADR 0004). A malformed constraint must fail the build, not warn.
codesign --force --identifier com.vardek.daemon --options runtime --timestamp --entitlements "$DAEMON_ENTITLEMENTS" \
    --enforce-constraint-validity --launch-constraint-parent "$DAEMON_PARENT" \
    -s "$IDENTITY" "$APP/Contents/MacOS/EdgeDaemon"
# The one program that keeps the daemon's old identity, because the Keychain gives keys stored by
# 1.0.28 and earlier to nothing else. It must never ship without its constraint.
codesign --force --identifier EdgeDaemon --options runtime --timestamp \
    --enforce-constraint-validity --launch-constraint-parent "$KEY_READER_PARENT" \
    -s "$IDENTITY" "$APP/Contents/MacOS/LegacyKeyReader"
codesign --force --options runtime --timestamp -s "$IDENTITY" "$APP"
codesign --verify --strict --verbose=2 "$APP"

echo "==> Verifying identity, runtime, and entitlements..."
# The running app validates exactly these requirements; ship nothing that would
# only fail at launch on a user's Mac.
codesign --verify --strict -R "=$REQ_APP" "$APP"
codesign --verify --strict -R "=$REQ_DAEMON" "$APP/Contents/MacOS/EdgeDaemon"
codesign --verify --strict -R "=$REQ_KEY_READER" "$APP/Contents/MacOS/LegacyKeyReader"
for bin in "$APP" "$APP/Contents/MacOS/EdgeDaemon" "$APP/Contents/MacOS/LegacyKeyReader"; do
    # Capture first: grep -q exits early, and under pipefail codesign's SIGPIPE
    # would read as a failure.
    info="$(codesign -dv "$bin" 2>&1)"
    [[ "$info" == *"(runtime)"* ]] || { echo "error: hardened runtime missing on $bin" >&2; exit 1; }
done
entitlements() { codesign -d --entitlements - --xml "$1" 2>/dev/null | plutil -convert json -o - - 2>/dev/null || true; }
[ "$(entitlements "$APP/Contents/MacOS/EdgeDaemon")" = '{"com.apple.security.automation.apple-events":true}' ] \
    || { echo "error: unexpected daemon entitlements: $(entitlements "$APP/Contents/MacOS/EdgeDaemon")" >&2; exit 1; }
[ -z "$(entitlements "$APP")" ] || { echo "error: app must have no entitlements: $(entitlements "$APP")" >&2; exit 1; }
[ -z "$(entitlements "$APP/Contents/MacOS/LegacyKeyReader")" ] || { echo "error: the key reader must have no entitlements" >&2; exit 1; }
# Prove the constraints are enforced, not just present: this shell is not Vardek, so the
# kernel must SIGKILL both (137). Without the constraint each would run and exit 1 (no
# pipes), so any other status stops the release.
for helper in EdgeDaemon LegacyKeyReader; do
    status=0
    "$APP/Contents/MacOS/$helper" </dev/null >/dev/null 2>&1 || status=$?
    [ "$status" -eq 137 ] \
        || { echo "error: $helper ran under a parent that may not start it (exit $status); launch constraint missing or not enforced" >&2; exit 1; }
done

if [ "$SIGN_ONLY" -eq 1 ]; then
    echo "==> Signed, not notarized: $APP"
    exit 0
fi

echo "==> Notarizing app..."
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$APP"

echo "==> Building styled DMG..."
# create-dmg lays out the classic drag-to-Applications installer window (app icon
# + Applications shortcut + arrow background). Build-time dep. NB: it styles
# the window via Finder/AppleScript, so this must run in an interactive Terminal
# (same requirement as notarization).
command -v create-dmg >/dev/null 2>&1 || {
    echo "error: create-dmg not found — run 'brew install create-dmg'" >&2
    exit 1
}
# Installer-window background. create-dmg sizes the window to the background's
# PIXEL dimensions, so a plain 2× PNG would make a giant window. Combine a 1×
# (660×430) and 2× (1320×860) render into a HiDPI .tiff via tiffutil — the window
# is then 660×430 points with a crisp retina background. Height is 430 (not 400)
# so the content clears the title bar without a vertical scrollbar.
BG_BIN="$REPO/.build/gen-dmg-bg"
BG_1X="$REPO/.build/dmg-bg-1x.png"
BG_2X="$REPO/.build/dmg-bg-2x.png"
BG_TIFF="$REPO/.build/dmg-background.tiff"
swiftc -O -o "$BG_BIN" "$REPO/scripts/generate-dmg-background.swift"
"$BG_BIN" "$BG_1X" 660 430 "$VERSION"
"$BG_BIN" "$BG_2X" 1320 860 "$VERSION"
tiffutil -cathidpicheck "$BG_1X" "$BG_2X" -out "$BG_TIFF"
# Stage a clean folder containing only the (already stapled) app so nothing else
# lands in the DMG; create-dmg adds the Applications symlink via --app-drop-link.
DMG_STAGE="$(mktemp -d)"
cp -R "$APP" "$DMG_STAGE/"
create-dmg \
    --volname "Vardek $VERSION" \
    --volicon "$REPO/.build/Vardek.icns" \
    --background "$BG_TIFF" \
    --window-pos 200 120 --window-size 660 430 \
    --icon-size 128 \
    --icon "Vardek.app" 165 200 \
    --app-drop-link 495 200 \
    --no-internet-enable \
    "$DMG" "$DMG_STAGE"
codesign --timestamp -s "$IDENTITY" "$DMG"

# create-dmg is third-party code that ran between signing the app and signing the DMG, so check
# that what it packed is exactly the app that was signed and notarized above.
echo "==> Verifying the app inside the DMG..."
DMG_MOUNT="$(mktemp -d)"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$DMG_MOUNT" "$DMG" >/dev/null
same=0
# --deep: without it the pages of the nested daemon are not checked. $APP itself is no reference
# for that, because create-dmg could have changed it too.
codesign --verify --deep --strict -R "=$REQ_APP" "$DMG_MOUNT/Vardek.app" \
    && codesign --verify --strict -R "=$REQ_DAEMON" "$DMG_MOUNT/Vardek.app/Contents/MacOS/EdgeDaemon" \
    && diff -r "$APP" "$DMG_MOUNT/Vardek.app" || same=$?
unmount_dmg
[ "$same" -eq 0 ] || { echo "error: the app inside the DMG is not the signed app" >&2; exit 1; }

echo "==> Notarizing DMG..."
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$DMG"

echo "==> Verifying Gatekeeper assessment..."
spctl -a -t open --context context:primary-signature -vv "$DMG"
spctl -a -t exec -vv "$APP"

# Refresh the zip so it contains the stapled app.
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

echo "==> Release artifacts:"
ls -lh "$ZIP" "$DMG"
