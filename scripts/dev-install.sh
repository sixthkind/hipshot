#!/bin/bash
# Builds HipShot Dev and swaps it into /Applications:
#   ./scripts/dev-install.sh
# 1. ./scripts/build.sh debug --dev   (a failed build changes nothing)
# 2. quits the running HipShot Dev and waits for it to exit
# 3. replaces /Applications/HipShot Dev.app with dist/HipShot Dev.app
# 4. opens the installed copy
#
# The installed release HipShot keeps running: both executables are named
# "HipShot", so the dev app is matched by its bundle path, never by name.
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root

BUILT="dist/HipShot Dev.app"
INSTALLED="/Applications/HipShot Dev.app"
BUNDLE_ID="com.sixthkind.hipshot.dev"
PROCESS="HipShot Dev.app/Contents/MacOS/HipShot"

./scripts/build.sh debug --dev

if pgrep -f "$PROCESS" >/dev/null; then
    echo "Quitting HipShot Dev…"
    # A real quit, so the app closes its terminal tabs itself. The first time,
    # macOS may ask whether Terminal may control HipShot Dev.
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null
    while pgrep -f "$PROCESS" >/dev/null; do sleep 0.2; done
fi

# ditto, not cp -R: it keeps the code signature and extended attributes intact.
rm -rf "$INSTALLED"
ditto "$BUILT" "$INSTALLED"
open "$INSTALLED"
echo "Installed and opened $INSTALLED"
