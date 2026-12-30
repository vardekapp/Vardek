#!/bin/bash
# Install MacXeneonEdgeTouchDriver from upstream, pinned commit.
# Clones fresh on every run and replaces the previous copy.
set -euo pipefail

DRIVER_REPO="https://github.com/ajvwhite/MacXeneonEdgeTouchDriver.git"
DRIVER_COMMIT="52dac0e2227802597ea422a384204a246312bbb6"
DRIVER_ROOT="$HOME/Library/Application Support/Vardek/touch-driver"
DRIVER_BIN="$HOME/Library/Application Support/MacXeneonEdgeTouchDriver/bin/MacXeneonEdgeTouchDriver"
PATCH_DIR="$(cd "$(dirname "$0")" && pwd)/patches"

# Always a fresh clone. Reusing a folder would run the hooks and config of whatever repository
# is in it, before the commit check below. The old copy is replaced only once the new one is good.
mkdir -p "$(dirname "$DRIVER_ROOT")"
FRESH="$(mktemp -d "$DRIVER_ROOT.XXXXXX")"
trap 'rm -rf "$FRESH"' EXIT
echo "Cloning MacXeneonEdgeTouchDriver..."
git clone --no-checkout "$DRIVER_REPO" "$FRESH"

(
  cd "$FRESH"
  git checkout --detach "$DRIVER_COMMIT"
  # Vardek patches, if any, live in the Vardek repo (scripts/patches/). None are
  # carried at this pin: upstream now re-resolves the display on touch-down and
  # HID match, which covered the old retry patch.
  # Refuse to build anything but the audited commit.
  [[ "$(git rev-parse HEAD)" == "$DRIVER_COMMIT" ]] || { echo "error: touch driver is not at the pinned commit" >&2; exit 1; }
  for patch in "$PATCH_DIR"/*.patch; do
    [[ -e "$patch" ]] || continue
    echo "Applying $(basename "$patch")..."
    git apply "$patch"
  done
)
rm -rf "$DRIVER_ROOT"
mv "$FRESH" "$DRIVER_ROOT"

# Run upstream installer.
echo "Running upstream installer..."
(cd "$DRIVER_ROOT" && ./Scripts/install.sh)

# TCC + calibration checklist.
cat <<CHECKLIST

===================================================================
  Touch Driver Installation Complete
===================================================================

Next: System Settings - Privacy & Security, enable the driver under BOTH:
  - Accessibility (called "Device Control and Data Access" on macOS 26)
  - Input Monitoring
  Grant access to: MacXeneonEdgeTouchDriver
  (Full path: $DRIVER_BIN)
  Tip: the file picker hides ~/Library - press Cmd+Shift+G and
  paste the path above, or Cmd+Shift+. to show hidden folders.
  The driver keeps running and waits; touch starts once both are granted.
  Check without side effects (exit 0 = both granted):
    "$DRIVER_BIN" --check-permissions
  If it does not pick up the grants, restart it:
    launchctl kickstart -k "gui/\$(id -u)/com.ajvwhite.MacXeneonEdgeTouchDriver"

Keep grants across re-installs: CODESIGN_IDENTITY="<identity>" make install-touch

Calibration (optional; only if touches are off-target):
  cd "$DRIVER_ROOT"
  swift run DisplayInfo    # shows vendor/model info

  Edit: "$HOME/Library/Application Support/MacXeneonEdgeTouchDriver/config.json"
  Adjust vendor and model fields per DisplayInfo output.

Status: Vardek -> Settings -> System
  "installed - running" once the Accessibility grant is complete.

===================================================================
CHECKLIST
