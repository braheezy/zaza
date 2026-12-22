#!/bin/sh
set -eu
cd "$(dirname "$0")"
zig build
# Keep the original instruction layout of the standalone IRQ timing probe.
clang --target=armv4t-none-eabi -DHEADER_ROM='"../roms/first.gba"' -c ../vblank-poll/probe.S -o .zig-cache/vblank.o
zig objcopy -O binary -j .text .zig-cache/vblank.o zig-out/vblank.gba
cd zig-out
shasum -a 256 branch.gba dma.gba fifo.gba keys.gba stopWake.gba tileDemo.gba tiles.gba vblank.gba > SHA256SUMS
if [ -f ../../../../sm64-gba/build/demo/sm64bench.gba ]; then
    cp ../../../../sm64-gba/build/demo/sm64bench.gba .
    shasum -a 256 sm64bench.gba >> SHA256SUMS
fi
