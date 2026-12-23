#!/bin/sh
set -eu
# Use a dedicated output directory so local stock-player ROMs stay private.
zig build web -Doptimize=ReleaseFast --prefix zig-out/pages
out=zig-out/pages/web
cp site/memory.csv site/benchmarks.csv site/benchmarks.css site/benchmarks.mjs \
    site/guide.css site/highlight.js site/favicon.svg site/player.mjs site/hub.mjs site/zeleste.gba site/sunset.gba \
    site/site.css src/desktop/appearance.css "$out/"
python3 site/guide.py "$out"
mkdir -p "$out/screenshots"
cp site/screenshots/library.png site/screenshots/controller-bindings.png site/screenshots/display-settings.png "$out/screenshots/"
