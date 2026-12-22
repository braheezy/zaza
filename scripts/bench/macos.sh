#!/bin/bash
# Build the headless runners used by the site from unpacked upstream sources.
# Usage: bash scripts/bench/macos.sh path/to/mGBA-0.10.5 path/to/ares-148 path/to/NanoBoyAdvance-1.8.3
set -euo pipefail
if [[ $# != 3 ]]; then
    echo "Expected mGBA, ares and NanoBoyAdvance source directories" >&2
    exit 1
fi
mgba=$(cd "$1" && pwd)
ares=$(cd "$2" && pwd)
nba=$(cd "$3" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
out="$here/../../.zig-cache/bench"
mkdir -p "$out"
cd "$out"

cmake -S "$mgba" -B mgba-release -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DBUILD_PERF=ON -DBUILD_QT=OFF -DBUILD_SDL=OFF -DDISABLE_DEPS=ON -DM_CORE_GB=OFF
cmake --build mgba-release --target mgba-perf -j4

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

# The generated resource unit contains desktop artwork. Keep the core and GBA units.
sed '/resource.cpp/d' "$ares/ares/ares/ares.cpp.in" > core.cpp
clang -O3 -c "$ares/libco/libco.c" -o libco.o
clang++ -std=c++20 -O3 -DNDEBUG -I"$ares" -I"$ares/nall" -I"$ares/ares" -I"$ares/thirdparty" \
    "$here/ares.cpp" "$ares/nall/nall/nall.cpp" core.cpp "$ares/ares/gba/gba.cpp" \
    "$ares/ares/component/processor/arm7tdmi/arm7tdmi.cpp" "$ares/ares/component/rtc/s3511a/s3511a.cpp" \
    libco.o -framework CoreFoundation -o ares-run
