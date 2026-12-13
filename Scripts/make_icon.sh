#!/bin/bash
# Builds Resources/AppIcon.icns from the 1024 px master Scripts/AppIcon-1024.png
# (drawn by Scripts/make_icon_art.py: a friendly face whose mouth is a voice waveform, curving into a smile).
set -euo pipefail
cd "$(dirname "$0")/.."
TMP="$(mktemp -d)"
cp Scripts/AppIcon-1024.png "$TMP/icon.png"
ICONSET="$TMP/AppIcon.iconset"
mkdir -p "$ICONSET" Resources
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z $d $d "$TMP/icon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o Resources/AppIcon.icns
cp "$TMP/icon.png" Resources/AppIcon.png
echo "Wrote Resources/AppIcon.icns"
