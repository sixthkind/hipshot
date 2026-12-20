#!/bin/bash
# Removes every trace of HipShot from this Mac, for testing a fresh install:
#   ./scripts/uninstall.sh                 list what goes, ask, then remove it all
#   ./scripts/uninstall.sh --backup        back up chats, keys and settings first
#                                  (./scripts/backup-and-uninstall.sh does the same)
#   ./scripts/uninstall.sh --dry-run       list only, change nothing
#   ./scripts/uninstall.sh --yes           don't ask
#   ./scripts/uninstall.sh --backup-only   just write a backup (restore.sh uses this)
#
# ./scripts/restore.sh puts a backup back. Backups go to ~/HipShot-backups/<timestamp>/
# (HIPSHOT_BACKUP_DIR overrides) and contain your API keys in plain text.
#
# Leaves alone: the signing certificate (a development tool, not part of the
# install), this repo and dist/, and the data of programs you ran in HipShot's
# terminal (opencode, claude, …).
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root: every path below is relative to it

# Overridable for testing these scripts against a fake app (never needed otherwise).
BUNDLE_ID="${HIPSHOT_BUNDLE_ID:-com.sixthkind.hipshot}"
APP="${HIPSHOT_APP:-/Applications/HipShot.app}"
PROC="$(basename "$APP" .app)"
SUPPORT="$HOME/Library/Application Support/HipShot"      # chats, secrets.json, codex sandbox
PREFS="$HOME/Library/Preferences/$BUNDLE_ID.plist"       # every setting (UserDefaults)
DATA_PATHS=(
    "$SUPPORT"
    "$PREFS"
    "$HOME/Library/Caches/$BUNDLE_ID"
    "$HOME/Library/HTTPStorages/$BUNDLE_ID"
    "$HOME/Library/HTTPStorages/$BUNDLE_ID.binarycookies"
    "$HOME/Library/Saved Application State/$BUNDLE_ID.savedState"
    "$HOME/Library/WebKit/$BUNDLE_ID"
    "${TMPDIR%/}/HipShot-drops"
)
BACKUP_ROOT="${HIPSHOT_BACKUP_DIR:-$HOME/HipShot-backups}"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

BACKUP=0 DRY_RUN=0 YES=0 BACKUP_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --backup) BACKUP=1 ;;
        --dry-run) DRY_RUN=1 ;;
        --yes|-y) YES=1 ;;
        --backup-only) BACKUP_ONLY=1; BACKUP=1 ;;
        -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "error: unknown option $arg (see --help)" >&2; exit 2 ;;
    esac
done

has_prefs() { defaults read "$BUNDLE_ID" >/dev/null 2>&1; }
chat_count() { find "$1" -maxdepth 1 -name '*.json' 2>/dev/null | wc -l | tr -d ' '; }

quit_hipshot() {
    pgrep -xq "$PROC" || return 0
    echo "==> Quitting HipShot"
    osascript -e "quit app id \"$BUNDLE_ID\"" >/dev/null 2>&1 || true
    for _ in $(seq 1 50); do pgrep -xq "$PROC" || return 0; sleep 0.1; done
    echo "error: HipShot is still running — quit it from the menu bar icon and try again" >&2
    exit 1
}

# Writes $BACKUP_ROOT/<timestamp>/ and sets BACKUP_PATH. Exits non-zero (before
# anything is deleted) if the copy doesn't check out.
backup() {
    if [ ! -d "$SUPPORT" ] && ! has_prefs; then
        echo "==> Nothing to back up (no HipShot data on this Mac)"
        BACKUP_PATH=""
        return 0
    fi
    BACKUP_PATH="$BACKUP_ROOT/$(date +%Y-%m-%d_%H%M%S)"
    while [ -e "$BACKUP_PATH" ]; do sleep 1; BACKUP_PATH="$BACKUP_ROOT/$(date +%Y-%m-%d_%H%M%S)"; done
    echo "==> Backing up to $BACKUP_PATH"
    mkdir -p "$BACKUP_PATH"
    chmod 700 "$BACKUP_ROOT" "$BACKUP_PATH"   # secrets.json is in here

    local copy="$BACKUP_PATH/Application Support/HipShot"
    if [ -d "$SUPPORT" ]; then
        ditto "$SUPPORT" "$copy"
        ( cd "$copy" && find . -type f -print0 | sort -z | xargs -0 shasum -a 256 ) > "$BACKUP_PATH/checksums.txt"
        # Check the copy against the original, file by file.
        ( cd "$SUPPORT" && shasum -a 256 -c --quiet "$BACKUP_PATH/checksums.txt" ) \
            || { echo "error: the backup does not match the original — nothing was removed" >&2; exit 1; }
    fi
    if has_prefs; then
        defaults export "$BUNDLE_ID" "$BACKUP_PATH/preferences.plist"
        plutil -lint -s "$BACKUP_PATH/preferences.plist" \
            || { echo "error: the exported settings don't parse — nothing was removed" >&2; exit 1; }
    fi

    local version="(not installed)"
    [ -f "$APP/Contents/Info.plist" ] && version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
    {
        echo "HipShot backup"
        echo "date:      $(date)"
        echo "app:       $version"
        echo "chats:     $(chat_count "$copy/conversations")"
        echo "secrets:   $([ -f "$copy/secrets.json" ] && echo yes || echo no)"
        echo "settings:  $([ -f "$BACKUP_PATH/preferences.plist" ] && echo yes || echo no)"
    } > "$BACKUP_PATH/manifest.txt"
    sed 's/^/    /' "$BACKUP_PATH/manifest.txt" | tail -n +3
}

if [ "$BACKUP_ONLY" = 1 ]; then
    pgrep -xq "$PROC" && echo "note: HipShot is running; a chat being written right now may be left out" >&2
    backup
    [ -n "$BACKUP_PATH" ] && echo "Backup: $BACKUP_PATH (contains API keys — keep it private)"
    exit 0
fi

# What will go.
echo "This removes HipShot completely:"
[ -e "$APP" ] && echo "  app        $APP"
for p in "${DATA_PATHS[@]}"; do
    [ -e "$p" ] && echo "  data       $p ($(du -sh "$p" 2>/dev/null | cut -f1))"
done
has_prefs && [ ! -e "$PREFS" ] && echo "  settings   (cached by macOS, domain $BUNDLE_ID)"
[ -d "$SUPPORT/conversations" ] && echo "             includes $(chat_count "$SUPPORT/conversations") chats and your API keys"
echo "  also       launch-at-login entry, folder permissions, LaunchServices registration"
if [ "$BACKUP" = 1 ]; then
    echo "Backed up first to $BACKUP_ROOT/<timestamp>/ (chats, keys, settings)."
else
    echo "NO BACKUP: chats and keys will be gone for good (use --backup to keep a copy)."
fi

if [ "$DRY_RUN" = 1 ]; then echo "(dry run — nothing changed)"; exit 0; fi
if [ "$YES" != 1 ]; then
    read -r -p "Continue? [y/N] " answer </dev/tty
    [[ "$answer" =~ ^[Yy]$ ]] || { echo "Cancelled."; exit 1; }
fi

quit_hipshot
BACKUP_PATH=""
[ "$BACKUP" = 1 ] && backup

if [ -x "$APP/Contents/MacOS/$PROC" ]; then
    echo "==> Removing the launch-at-login entry"
    # A build older than this flag doesn't know it and would start the whole app
    # instead, so give it 5 seconds; after that, the login item goes with the app.
    LOG=$(mktemp)
    "$APP/Contents/MacOS/$PROC" --unregister-login-item >"$LOG" 2>&1 &
    FLAG_PID=$!
    for _ in $(seq 1 50); do kill -0 "$FLAG_PID" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "$FLAG_PID" 2>/dev/null; then
        kill "$FLAG_PID" 2>/dev/null || true
        echo "    this build predates --unregister-login-item; turn off Launch at login in System Settings › General › Login Items if it's listed"
    else
        grep "login item" "$LOG" | sed 's/^/    /' || true
    fi
    rm -f "$LOG"
fi

if [ -e "$APP" ]; then
    echo "==> Removing $APP"
    "$LSREGISTER" -u "$APP" 2>/dev/null || true   # needs the app still there
    rm -rf "$APP"                                  # in place: the Trash leaves stale records
fi

echo "==> Removing data and settings"
# Through cfprefsd first, so it doesn't write its cached copy back after the rm.
defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
for p in "${DATA_PATHS[@]}"; do rm -rf "$p"; done

echo "==> Resetting folder permissions"
tccutil reset All "$BUNDLE_ID" >/dev/null 2>&1 || true

LEFT=()
[ -e "$APP" ] && LEFT+=("$APP")
for p in "${DATA_PATHS[@]}"; do [ -e "$p" ] && LEFT+=("$p"); done
has_prefs && LEFT+=("settings domain $BUNDLE_ID")
if [ ${#LEFT[@]} -gt 0 ]; then
    echo "warning: still present:" >&2
    printf '    %s\n' "${LEFT[@]}" >&2
    exit 1
fi

echo
echo "HipShot is uninstalled."
[ -n "$BACKUP_PATH" ] && echo "Backup: $BACKUP_PATH (contains API keys — keep it private). Restore with ./scripts/restore.sh"
echo "Fresh install: ./scripts/build.sh && ./scripts/install.sh, or the DMG."
