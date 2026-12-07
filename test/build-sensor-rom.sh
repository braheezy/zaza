#!/bin/sh
# Build against a ZigGBA checkout without modifying the SDK or its examples.
set -eu
name=$1
source_file=$2
shift 2
sdk=$(cd "${1:?usage: build-rom.sh /path/to/ZigGBA [output-directory]}" && pwd)
dest=${2:-zig-out/roms}
mkdir -p "$dest"
dest=$(cd "$dest" && pwd)
demo=$(cd "$(dirname "$0")" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cp "$demo/sensor-build.zig" "$scratch/build.zig"
cp "$demo/sensor-build.zig.zon" "$scratch/build.zig.zon"
cp "$demo/$name/$source_file" "$scratch/main.zig"
for entry in gba_build.zig build src assets tools; do
    ln -s "$sdk/$entry" "$scratch/$entry"
done
cd "$scratch"
"${ZIG:-zig}" build -Drom="$name"
cp "zig-out/$name.gba" "$dest/"
