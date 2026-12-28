#!/usr/bin/env bash
# Produce the Pages accuracy figure without shipping any test ROMs.
set -euo pipefail
mkdir -p zig-out
work=$(mktemp -d "$PWD/zig-out/accuracy.XXXXXXXX")
trap 'rm -rf "$work"' EXIT

fetch() {
    mkdir "$work/$1"
    curl -fsSL --retry 3 --retry-all-errors "https://codeload.github.com/$2/tar.gz/$3" |
        tar -xz --strip-components=1 -C "$work/$1"
}
fetch gba jsmolka/gba-tests a7113b67e63f83a9b321696ddd7042ccfad6c881
fetch fuzz DenSinH/FuzzARM a675329cd57da48e3e406216ba2d79dd7e09ee20
fetch arm destoer/armwrestler-gba-fixed 802e55ad61b421f4bbbc6f74f96aa4e5df4d630f
fetch mgba mgba-emu/suite e6942030d25ffe3ba76c72b73a86da073ec857cc
# Stream the source and ROM so local Linux VMs need no host bind mount.
COPYFILE_DISABLE=1 tar --no-xattrs -cf - -C "$work/mgba" . |
    docker run --rm -i --network none --user "$(id -u):$(id -g)" \
        devkitpro/devkitarm@sha256:116afba8df8453961de2936ffab20dd441edf4d682856c1ec8b0e53d7ed0bbf5 \
        sh -ec 'cd "$(mktemp -d)"; tar -xf -; make >&2; cat suite.gba' > "$work/mgba-suite.gba"
mv "$work/mgba-suite.gba" "$work/mgba/suite.gba"

zig build cli -Doptimize=ReleaseFast --prefix zig-out/accuracy
python3 test/accuracy.py "$work" > "$work/scores.json"
cp "$work/scores.json" site/scores.json
