#!/bin/bash
# Installs dist/HipShot.app (from ./scripts/build.sh) into /Applications, the one way that
# keeps macOS's view of HipShot clean:
#   ./scripts/build.sh && ./scripts/install.sh
#
# Why not drag it in with Finder: replacing an app that way moves the old copy to
# the Trash as "HipShot 9.59.48 PM.app" (a timestamped name), and LaunchServices
# keeps a record of every copy it has seen under com.sixthkind.hipshot, even after
# the Trash is emptied, and it cannot unregister anything inside the Trash. Folder
# privacy (Desktop, Documents, …) resolves "which app is HipShot" through those
# records; landing on a stale one makes the terminal prompt for access again and
# again. So: delete in place (no Trash), copy, register only the installed copy.
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root: every path below is relative to it

SRC="dist/HipShot.app"
DEST="/Applications/HipShot.app"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

[ -d "$SRC" ] || { echo "error: $SRC not found — run ./scripts/build.sh first" >&2; exit 1; }
codesign --verify --strict "$SRC" || { echo "error: $SRC has a broken signature — rebuild it" >&2; exit 1; }
REQUIREMENT=$(codesign -d -r- "$SRC" 2>&1 | sed -n 's/^designated => //p')
if [[ "$REQUIREMENT" == cdhash* ]]; then
    echo "warning: $SRC is ad-hoc signed, so macOS will ask for folder access again (RELEASES.md › One-time setup)" >&2
fi

if pgrep -xq HipShot; then
    echo "==> Quitting HipShot"
    osascript -e 'quit app id "com.sixthkind.hipshot"' >/dev/null 2>&1 || true
    for _ in $(seq 1 50); do pgrep -xq HipShot || break; sleep 0.1; done
    if pgrep -xq HipShot; then
        echo "error: HipShot is still running — quit it from the menu bar icon and try again" >&2
        exit 1
    fi
fi

echo "==> Installing $DEST"
rm -rf "$DEST"
cp -R "$SRC" "$DEST"
codesign --verify --strict "$DEST"

# Only the installed copy should be registered: the build output carries the same
# bundle id and would otherwise be a second candidate.
"$LSREGISTER" -f "$DEST"
"$LSREGISTER" -u "$(pwd)/$SRC" 2>/dev/null || true

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$DEST/Contents/Info.plist")
echo "Installed HipShot $VERSION"
open "$DEST"
