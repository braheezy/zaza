#!/bin/bash
# Build the headless runners used by the site from unpacked upstream sources.
# Usage: bash scripts/bench/macos.sh path/to/mGBA-0.11.0 path/to/NanoBoyAdvance-1.8.3
set -euo pipefail
if [[ $# != 2 ]]; then
    echo "Expected mGBA and NanoBoyAdvance source directories" >&2
    exit 1
fi
mgba=$(cd "$1" && pwd)
nba=$(cd "$2" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
out="$here/../../.zig-cache/bench"
mkdir -p "$out"
cd "$out"

# Keep unpacked archives from inheriting a parent repository's Git revision.
export GIT_CEILING_DIRECTORIES="$(dirname "$mgba"):$out"
release=$(awk '/^set\(LIB_VERSION_(MAJOR|MINOR|PATCH) / {gsub(/\)/,"",$2); print $2}' "$mgba/version.cmake" | paste -sd . -)
build="mgba-$release-build"
cmake -S "$mgba" -B "$build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DBUILD_PERF=ON -DBUILD_QT=OFF -DBUILD_SDL=OFF -DDISABLE_DEPS=ON -DM_CORE_GB=OFF
cmake --build "$build" --target mgba-perf -j4

# Use the stock cartridge/BIOS loaders, without creating a Qt application.
cmake -S "$nba" -B nba -DCMAKE_BUILD_TYPE=Release -DPLATFORM_QT=OFF -DCMAKE_DISABLE_FIND_PACKAGE_unarr=ON
cmake --build nba --target nba unarr -j4
platform="$nba/src/platform/core"
brew_prefix=$(brew --prefix)
clang++ -std=c++20 -O3 -DNDEBUG -I"$brew_prefix/include" -I"$nba/src/nba/include" \
    -I"$platform/include" -I"$nba/thirdparty/unarr-1.1.1-patch" "$here/nba.cpp" \
    "$platform"/src/loader/{bios,rom}.cpp "$platform/src/game_db.cpp" \
    nba/src/nba/libnba.a nba/thirdparty/unarr-*/libunarr.a -L"$brew_prefix/lib" \
    -lfmt -lz -lbz2 -llzma -o nba-run
