#!/bin/sh
set -eu
# Use a dedicated output directory so local stock-player ROMs stay private.
zig build web -Doptimize=ReleaseFast --prefix zig-out/pages
out=zig-out/pages/web
cp site/index.html site/favicon.svg site/player.mjs site/hub.mjs site/zeleste.gba site/sunset.gba \
    site/site.css src/desktop/appearance.css "$out/"
