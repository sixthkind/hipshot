#!/bin/bash
# Sets HipShot's version everywhere it lives, in one step:
#   ./scripts/bump-version.sh 0.2.2         → version 0.2.2, build number +1
#   ./scripts/bump-version.sh 0.2.2 --dry-run
#
# Edits Resources/Info.plist as TEXT, touching only the two version strings.
# Do not use `PlistBuddy -c Set` or `plutil -replace` for this: both re-serialize the
# whole plist, which sorts the keys and silently deletes every XML comment (including
# the App Transport Security note on why only NSAllowsArbitraryLoads is set).
#
# Also updates the "Version x.y.z —" line in README.md, then reads everything back
# and restores the original files if any check fails.
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root: every path below is relative to it

PLIST="Resources/Info.plist"
README="README.md"

usage() { echo "usage: $0 <major.minor.patch> [--dry-run]" >&2; exit 2; }
[ $# -ge 1 ] || usage
NEW="$1"
DRY_RUN=0
[ "${2-}" = "--dry-run" ] && DRY_RUN=1
[ $# -le 2 ] || usage

if ! [[ "$NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: '$NEW' is not major.minor.patch (e.g. 0.2.2). No leading 'v': the tag adds that." >&2
    exit 1
fi

read_key() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST"; }
OLD=$(read_key CFBundleShortVersionString)
OLD_BUILD=$(read_key CFBundleVersion)
if ! [[ "$OLD_BUILD" =~ ^[0-9]+$ ]]; then
    echo "error: CFBundleVersion is '$OLD_BUILD', expected a whole number" >&2
    exit 1
fi
NEW_BUILD=$((OLD_BUILD + 1))

# The new version must sort after the old one, or the in-app update checker
# (which compares versions numerically) would never offer it.
version_gt() {
    local IFS=.
    local -a a=($1) b=($2)
    for i in 0 1 2; do
        (( 10#${a[i]} > 10#${b[i]} )) && return 0
        (( 10#${a[i]} < 10#${b[i]} )) && return 1
    done
    return 1
}
if ! version_gt "$NEW" "$OLD"; then
    echo "error: $NEW is not newer than the current version $OLD" >&2
    exit 1
fi

if git rev-parse -q --verify "refs/tags/v$NEW" >/dev/null; then
    echo "error: tag v$NEW already exists — that version has been released" >&2
    exit 1
fi

echo "version: $OLD → $NEW"
echo "build:   $OLD_BUILD → $NEW_BUILD"
if [ "$DRY_RUN" = 1 ]; then
    echo "(dry run — nothing changed)"
    exit 0
fi

BACKUP=$(mktemp -d)
cp "$PLIST" "$BACKUP/Info.plist"
cp "$README" "$BACKUP/README.md"
fail() {
    echo "error: $1 — restoring the original files" >&2
    cp "$BACKUP/Info.plist" "$PLIST"
    cp "$BACKUP/README.md" "$README"
    rm -rf "$BACKUP"
    exit 1
}

COMMENTS_BEFORE=$(grep -c '<!--' "$PLIST" || true)
KEYS_BEFORE=$(grep -c '<key>' "$PLIST" || true)

# Replace only the <string> right after each key; -0 reads the file whole so the
# pattern can span the line break. Each key must match exactly once.
replace_value() { # key old new
    KEY="$1" OLDV="$2" NEWV="$3" perl -0pi -e '
        my $n = s{(<key>\Q$ENV{KEY}\E</key>\s*<string>)\Q$ENV{OLDV}\E(</string>)}{$1$ENV{NEWV}$2}g;
        die "expected 1 match for $ENV{KEY}, got $n\n" unless $n == 1;
    ' "$PLIST" || fail "could not update $1 in $PLIST"
}
replace_value CFBundleShortVersionString "$OLD" "$NEW"
replace_value CFBundleVersion "$OLD_BUILD" "$NEW_BUILD"

OLD="$OLD" NEW="$NEW" perl -pi -e '
    $n += s{^Version \Q$ENV{OLD}\E(?= —)}{Version $ENV{NEW}};
    END { die "expected 1 \"Version $ENV{OLD} —\" line in README.md, got " . ($n // 0) . "\n" unless $n == 1 }
' "$README" || fail "could not update the Version line in $README"

# Read everything back.
plutil -lint -s "$PLIST" || fail "$PLIST no longer parses"
[ "$(read_key CFBundleShortVersionString)" = "$NEW" ] || fail "CFBundleShortVersionString did not read back as $NEW"
[ "$(read_key CFBundleVersion)" = "$NEW_BUILD" ] || fail "CFBundleVersion did not read back as $NEW_BUILD"
[ "$(grep -c '<!--' "$PLIST" || true)" = "$COMMENTS_BEFORE" ] || fail "the plist's comments changed"
[ "$(grep -c '<key>' "$PLIST" || true)" = "$KEYS_BEFORE" ] || fail "the plist's keys changed"
grep -q "^Version $NEW —" "$README" || fail "README does not say Version $NEW"
rm -rf "$BACKUP"

echo "Updated $PLIST and $README."
echo "Next: ./scripts/release-adhoc.sh, then commit, tag v$NEW and publish (RELEASES.md)."
