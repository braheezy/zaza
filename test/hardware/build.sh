#!/bin/sh
set -eu
cd "$(dirname "$0")"
case "${1:-}" in
    "")
        zig build --prefix zig-out/pending
        cd zig-out/pending
        shasum -a 256 fifoedge.gba fiforoute.gba fifostate.gba haltphase.gba intrwaitrace.gba irqdma.gba prefetchblock.gba prefetchmix.gba ppubus.gba savebus.gba sweep.gba wakefifo.gba > SHA256SUMS
        exit 0
        ;;
    --archive) zig build -Darchive=true ;;
    *) echo "Usage: sh build.sh [--archive]" >&2; exit 2 ;;
esac
# Keep the original instruction layout of the standalone IRQ timing probe.
clang --target=armv4t-none-eabi -DHEADER_ROM='"../roms/first.gba"' -c ../vblank-poll/probe.S -o .zig-cache/vblank.o
zig objcopy -O binary -j .text .zig-cache/vblank.o zig-out/vblank.gba
cd zig-out
# Keep the branch probe layout identical, including the ARM/Thumb transitions.
python3 - <<'PYCONTROL'
from pathlib import Path
rom = Path("branch.gba").read_bytes()
sample = bytes.fromhex("01de 01e0 c046 1146 7847")
if rom.count(sample) != 1 or rom.count(b"DE01  NZCV") != 1:
    raise SystemExit("Unexpected branch probe layout")
control = rom.replace(sample, bytes.fromhex("01e0") + sample[2:])
Path("control.gba").write_bytes(control.replace(b"DE01  NZCV", b"E001  NZCV"))
PYCONTROL
shasum -a 256 branch.gba control.gba fifoedge.gba fiforoute.gba fifostate.gba haltphase.gba intrwaitrace.gba irqdma.gba prefetchblock.gba prefetchmix.gba ppubus.gba savebus.gba sweep.gba wakefifo.gba trace.gba dma.gba fifo.gba keys.gba stopWake.gba tileDemo.gba tiles.gba vblank.gba > SHA256SUMS
if [ -f ../../../../sm64-gba/build/demo/sm64bench.gba ]; then
    cp ../../../../sm64-gba/build/demo/sm64bench.gba .
    shasum -a 256 sm64bench.gba >> SHA256SUMS
fi
