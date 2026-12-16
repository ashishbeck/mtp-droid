#!/bin/bash
# Rebuilds assets/AppIcon.icns from assets/AppIcon.svg. Run it after editing the SVG.
# Uses Google Chrome to draw the SVG: librsvg and macOS's own SVG support drop its shadows.
set -euo pipefail
cd "$(dirname "$0")/.."
chrome="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cp assets/AppIcon.svg "$work/"
echo '<!doctype html><body style="margin:0"><img src="AppIcon.svg" width="1024" height="1024" style="display:block">' > "$work/render.html"
# Keep the GPU on: Chrome's software renderer draws the shadow's blur with visible ridges.
"$chrome" --headless=new --hide-scrollbars --force-device-scale-factor=1 \
    --default-background-color=00000000 --window-size=1024,1024 --user-data-dir="$work/profile" \
    --screenshot="$work/1024.png" "file://$work/render.html" >/dev/null 2>&1 || true
[ -s "$work/1024.png" ] || { echo "Chrome didn't draw the icon" >&2; exit 1; }

mkdir "$work/AppIcon.iconset"
for size in 16 32 128 256 512; do
    sips -z $size $size "$work/1024.png" --out "$work/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
    sips -z $((size * 2)) $((size * 2)) "$work/1024.png" --out "$work/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$work/AppIcon.iconset" -o assets/AppIcon.icns
echo "Wrote assets/AppIcon.icns"
