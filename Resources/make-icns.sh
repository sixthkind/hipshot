#!/bin/bash
# Regenerates Resources/AppIcon.icns from a 1024x1024 PNG (default Resources/icon.png).
# Usage: Resources/make-icns.sh [source.png]
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="${1:-Resources/icon.png}"
SET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$SET"
for s in 16 32 128 256 512; do
  sips -z "$s" "$s" "$SRC" --out "$SET/icon_${s}x${s}.png" >/dev/null
  sips -z "$((s*2))" "$((s*2))" "$SRC" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o Resources/AppIcon.icns
rm -r "$(dirname "$SET")"
echo "Wrote Resources/AppIcon.icns from $SRC"
