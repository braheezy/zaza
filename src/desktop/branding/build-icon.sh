#!/bin/sh
# macOS iconutil expects paired standard and Retina representations.
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
icons="$tmp/Zaza.iconset"
mkdir "$icons"
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        px=$((size * scale))
        suffix=""
        if [ "$scale" = 2 ]; then suffix="@2x"; fi
        rsvg-convert -w "$px" -h "$px" sunset.svg -o "$icons/icon_${size}x${size}${suffix}.png"
    done
done
iconutil -c icns "$icons" -o Zaza.icns
