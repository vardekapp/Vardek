#!/bin/bash
# make-app.sh -- builds release binaries, generates the icon, assembles a
# fully self-contained .build/Vardek.app (binaries + web assets + curated
# widgets + public help inside the bundle) for vendor signing.
# The shell binary IS the app executable; it spawns the bundled EdgeDaemon
# over an owned private session (DaemonLauncher.swift).
#
# --no-install remains accepted for the release script; assembly never installs
# an ad-hoc build over the signed application.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Vardek"
BUILD_DIR="$REPO/.build"
APP_STAGE="$BUILD_DIR/$APP_NAME.app"

# Widgets excluded from the public bundle (they stay in the repo).
PUBLIC_EXCLUDE="com.vardek.lincoin-miner com.vardek.custom-html com.vardek.crypto"

# Single source of truth for the app version: Vardek.swift
VERSION="$(sed -n 's/.*version = "\(.*\)"/\1/p' "$REPO/apps/edge-shell/Sources/EdgeShellKit/Vardek.swift")"

# -- 1. Release build ---------------------------------------------------------
echo "==> Building release..."
# Build the revisions recorded in Package.resolved, never newer ones. That file is what decides the
# revision, so a change to it needs review like code.
(cd "$REPO" && swift build -c release --force-resolved-versions)

# -- 2. Icon ------------------------------------------------------------------
ICNS="$BUILD_DIR/$APP_NAME.icns"
if [[ "$ICNS" -nt "$REPO/scripts/generate-icon.swift" ]]; then
    echo "==> Icon up to date, skipping."
else
    echo "==> Generating icon..."
    ICONSET="$BUILD_DIR/$APP_NAME.iconset"
    mkdir -p "$ICONSET"
    # Compile the generator ONCE (was `swift <script>` per size — 10× JIT
    # compiles of the whole script, tens of seconds), then invoke the binary.
    GENICON="$BUILD_DIR/gen-icon"
    swiftc -O -o "$GENICON" "$REPO/scripts/generate-icon.swift"
    for size in 16 32 128 256 512; do
        "$GENICON" "$ICONSET/icon_${size}x${size}.png" $size
    done
    "$GENICON" "$ICONSET/icon_16x16@2x.png"   32
    "$GENICON" "$ICONSET/icon_32x32@2x.png"   64
    "$GENICON" "$ICONSET/icon_128x128@2x.png" 256
    "$GENICON" "$ICONSET/icon_256x256@2x.png" 512
    "$GENICON" "$ICONSET/icon_512x512@2x.png" 1024
    iconutil -c icns -o "$ICNS" "$ICONSET"
fi

# -- 3. Assemble bundle -------------------------------------------------------
echo "==> Assembling bundle..."
rm -rf "$APP_STAGE"
mkdir -p "$APP_STAGE/Contents/MacOS" "$APP_STAGE/Contents/Resources"

cat > "$APP_STAGE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>Vardek</string>
  <key>CFBundleIdentifier</key><string>com.vardek.app</string>
  <key>CFBundleName</key><string>Vardek</string>
  <key>CFBundleIconFile</key><string>Vardek</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.7.7</string>
  <key>VardekShellGeneration</key><string>2</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>Vardek runs the AppleScript actions you create for Macro Pad buttons, which can control other apps.</string>
</dict>
</plist>
PLIST

# Binaries: shell IS the app executable; daemon is a sibling helper.
cp "$BUILD_DIR/release/EdgeShell"  "$APP_STAGE/Contents/MacOS/$APP_NAME"
cp "$BUILD_DIR/release/EdgeDaemon" "$APP_STAGE/Contents/MacOS/EdgeDaemon"
cp "$BUILD_DIR/release/LegacyKeyReader" "$APP_STAGE/Contents/MacOS/LegacyKeyReader"

# Strip symbols before signing, which makes the binaries smaller. Safe for standalone
# executables (Swift reflection uses its own metadata sections, not nlist).
# ponytail: trade-off is unsymbolicated crash logs; keep the .build dSYMs if you
# ever need to symbolicate a report by hand. MUST run before codesign (stripping
# a signed binary invalidates the signature).
strip -x "$APP_STAGE/Contents/MacOS/$APP_NAME" "$APP_STAGE/Contents/MacOS/EdgeDaemon" "$APP_STAGE/Contents/MacOS/LegacyKeyReader"

# Web assets — directory names must match the daemon's --root routes verbatim.
# Ship runtime files only: no tests, design notes, or Finder metadata.
copy_assets() { rsync -a --exclude '*.test.js' --exclude '*.md' --exclude '.DS_Store' "$1/" "$2/"; }
copy_assets "$REPO/dashboard" "$APP_STAGE/Contents/Resources/dashboard"
copy_assets "$REPO/admin"     "$APP_STAGE/Contents/Resources/admin"
copy_assets "$REPO/docs-site" "$APP_STAGE/Contents/Resources/docs-site"

# Public help set ships as "MD files" (the daemon's docs dir name).
rsync -a --exclude '.DS_Store' "$REPO/docs-public/" "$APP_STAGE/Contents/Resources/MD files/"

# Curated widgets.
mkdir -p "$APP_STAGE/Contents/Resources/widgets"
for dir in "$REPO"/widgets/*/; do
    id="$(basename "$dir")"
    skip=0
    for excluded in $PUBLIC_EXCLUDE; do
        [[ "$id" == "$excluded" ]] && skip=1
    done
    [[ $skip -eq 1 ]] && continue
    copy_assets "${dir%/}" "$APP_STAGE/Contents/Resources/widgets/$id"
done

cp "$BUILD_DIR/$APP_NAME.icns" "$APP_STAGE/Contents/Resources/$APP_NAME.icns"
# The licenses require these in every copy.
cp "$REPO/THIRD-PARTY-NOTICES.md" "$APP_STAGE/Contents/Resources/"
# Vardek's own widgets have their own license. Neither goes out before the source is public: remove the
# condition with that release.
if [ ! -d "$REPO/widgets/com.vardek.clock" ]; then cp "$REPO/LICENSE" "$REPO/NOTICE" "$APP_STAGE/Contents/Resources/"; fi

echo "==> Assembled ${APP_STAGE}; vendor signing is required before production use."
echo "==> Use make run-daemon and make run-dev for isolated development."
