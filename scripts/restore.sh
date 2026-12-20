#!/bin/bash
# Puts a HipShot backup (from ./scripts/backup-and-uninstall.sh) back:
#   ./scripts/restore.sh                     the newest backup in ~/HipShot-backups
#   ./scripts/restore.sh <backup-folder>     a specific one
#   add --yes to skip the question
#
# Whatever HipShot data is on this Mac now (say, from testing a fresh install) is
# backed up first, so a restore never destroys anything. Restores chats, API keys
# and settings; it does not install the app (./scripts/install.sh or the DMG does that).
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root: every path below is relative to it

# Overridable for testing these scripts against a fake app (never needed otherwise).
BUNDLE_ID="${HIPSHOT_BUNDLE_ID:-com.sixthkind.hipshot}"
APP="${HIPSHOT_APP:-/Applications/HipShot.app}"
PROC="$(basename "$APP" .app)"
SUPPORT="$HOME/Library/Application Support/HipShot"
BACKUP_ROOT="${HIPSHOT_BACKUP_DIR:-$HOME/HipShot-backups}"

SOURCE="" YES=0
for arg in "$@"; do
    case "$arg" in
        --yes|-y) YES=1 ;;
        -h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "error: unknown option $arg (see --help)" >&2; exit 2 ;;
        *) SOURCE="${arg%/}" ;;
    esac
done

if [ -z "$SOURCE" ]; then
    # Timestamped names sort by date; take the newest real backup.
    SOURCE=$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort | while read -r d; do
        [ -f "$d/manifest.txt" ] && echo "$d"; done | tail -1)
    [ -n "$SOURCE" ] || { echo "error: no backups in $BACKUP_ROOT" >&2; exit 1; }
fi
[ -f "$SOURCE/manifest.txt" ] || { echo "error: $SOURCE is not a HipShot backup (no manifest.txt)" >&2; exit 1; }

echo "Restore from $SOURCE:"
tail -n +2 "$SOURCE/manifest.txt" | sed 's/^/  /'
echo "Current HipShot data (if any) is backed up first, then replaced."
if [ "$YES" != 1 ]; then
    read -r -p "Continue? [y/N] " answer </dev/tty
    [[ "$answer" =~ ^[Yy]$ ]] || { echo "Cancelled."; exit 1; }
fi

if pgrep -xq "$PROC"; then
    echo "==> Quitting HipShot"
    osascript -e "quit app id \"$BUNDLE_ID\"" >/dev/null 2>&1 || true
    for _ in $(seq 1 50); do pgrep -xq "$PROC" || break; sleep 0.1; done
    pgrep -xq "$PROC" && { echo "error: HipShot is still running — quit it and try again" >&2; exit 1; }
fi

# Save what's here now. Exits before anything is replaced if that backup fails.
./scripts/uninstall.sh --backup-only --yes | sed 's/^/    /'

COPY="$SOURCE/Application Support/HipShot"
if [ -d "$COPY" ]; then
    echo "==> Restoring chats and keys"
    rm -rf "$SUPPORT"
    mkdir -p "$(dirname "$SUPPORT")"
    ditto "$COPY" "$SUPPORT"
    chmod 600 "$SUPPORT"/secrets.json* 2>/dev/null || true
    if [ -f "$SOURCE/checksums.txt" ]; then
        ( cd "$SUPPORT" && shasum -a 256 -c --quiet "$SOURCE/checksums.txt" ) \
            || { echo "error: restored files don't match the backup" >&2; exit 1; }
    fi
fi

if [ -f "$SOURCE/preferences.plist" ]; then
    echo "==> Restoring settings"
    defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
    defaults import "$BUNDLE_ID" "$SOURCE/preferences.plist"
fi

echo
echo "Restored from $SOURCE."
echo "\"Launch at login\" is kept by macOS, not in the backup: switch it on again in Settings › General if you use it."
if [ -d "$APP" ]; then
    open "$APP" || echo "Could not open $APP — launch it yourself."
else
    echo "HipShot isn't installed: ./scripts/build.sh && ./scripts/install.sh, or the DMG."
fi
