#!/bin/bash
# Produces dist/HipShot-<version>.dmg (+ a .sha256) from a build signed with the
# self-signed "HipShot Self-Signed" certificate (ad-hoc if this Mac lacks it) — the
# artifact to attach to a GitHub Release when there is no Apple Developer account.
# The certificate keeps the app's code identity the same from release to release,
# so folder permissions users granted survive updates. It is NOT notarized, so macOS blocks the first launch on someone else's
# Mac until they click "Open Anyway" (README › Install explains it). For the
# notarized path, see release.sh.
#
# Apple Silicon only: build.sh produces whatever architecture this Mac is.
set -euo pipefail
cd "$(dirname "$0")/.."   # repo root: every path below is relative to it

APP="dist/HipShot.app"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
DMG="dist/HipShot-$VERSION.dmg"

echo "==> Building $VERSION"
# Neutral scratch path, as in release.sh: Bundle.module accessors embed the products
# dir into the binary, and the default .build/ would put this checkout's
# /Users/<name> path in every shipped DMG.
# No HIPSHOT_SIGN_IDENTITY here: build.sh picks the self-signed certificate.
HIPSHOT_SCRATCH="${HIPSHOT_SCRATCH:-/tmp/hipshot-scratch}" ./scripts/build.sh release

echo "==> Checking the app"
codesign --verify --deep --strict "$APP"
ARCHS=$(lipo -archs "$APP/Contents/MacOS/HipShot")
echo "    architectures: $ARCHS"
REQUIREMENT=$(codesign -d -r- "$APP" 2>&1 | sed -n 's/^designated => //p')
echo "    designated requirement: $REQUIREMENT"
if [[ "$REQUIREMENT" == cdhash* ]]; then
    SIGNED_AS="ad-hoc signed"
    echo "warning: this build is AD-HOC signed. Its identity is its hash, so every user" >&2
    echo "         who updates to it is asked again for folder access. Create the" >&2
    echo "         \"HipShot Self-Signed\" certificate (RELEASES.md) and rebuild." >&2
else
    SIGNED_AS="self-signed"
fi

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

echo "==> Staging disk image"
cp -R "$APP" "$STAGE/"
# SwiftPM resource files are mode 0444. Left that way, a copy dragged out of the image
# is read-only too and the documented `xattr -dr com.apple.quarantine` fix prints a
# permission error for each of them. Owner-writable changes nothing for the signature.
chmod -R u+w "$STAGE/HipShot.app"
ln -s /Applications "$STAGE/Applications"   # drag-to-install target
rm -f "$DMG" "$DMG.sha256"
hdiutil create -volname "HipShot" -srcfolder "$STAGE" -fs HFS+ -format UDZO -quiet "$DMG"
hdiutil verify -quiet "$DMG"

# Checksum file holds the bare file name, so `shasum -a 256 -c` works from the
# folder the user downloaded into.
( cd dist && shasum -a 256 "HipShot-$VERSION.dmg" > "HipShot-$VERSION.dmg.sha256" )

echo
echo "Built: $DMG ($ARCHS, $SIGNED_AS, not notarized)"
cat "$DMG.sha256"
echo
echo "Publish it (the tag must be v$VERSION — the in-app update checker compares against it):"
echo "  gh release create v$VERSION \"$DMG\" \"$DMG.sha256\" --title \"HipShot $VERSION\" --notes-file <notes.md>"
echo "or create the release in the GitHub web UI and upload both files."
