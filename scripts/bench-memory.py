#!/usr/bin/env python3
"""Compare peak resident memory of headless emulators on a seeded sample."""
import argparse
import csv
import os
from pathlib import Path
import random
from statistics import mean
import subprocess
import sys
import tempfile

import bench


def peak_rss(argv, cwd, commands=b"", *, env=None):
    # wait4 reports this child alone, even if an earlier runner had a larger peak.
    with tempfile.TemporaryFile() as inp, tempfile.TemporaryFile() as out:
        inp.write(commands)
        inp.seek(0)
        with subprocess.Popen(argv, stdin=inp, stdout=out, cwd=cwd, env=env) as child:
            _, status, usage = os.wait4(child.pid, 0)
            child.returncode = os.waitstatus_to_exitcode(status)
            if child.returncode:
                raise subprocess.CalledProcessError(child.returncode, argv)
        out.seek(0)
        scale = 1 if sys.platform == "darwin" else 1024
        return out.read().decode().splitlines(), usage.ru_maxrss * scale


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("library", type=Path)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--count", type=int, default=30)
    parser.add_argument("--frames", type=int, default=3000)
    parser.add_argument("--nba", action="store_true", help="also run NanoBoyAdvance")
    parser.add_argument("--zaza", type=Path)
    parser.add_argument("--bios", type=Path)
    args = parser.parse_args()
    if sys.platform not in ("darwin", "linux"):
        parser.error("peak RSS units are supported on macOS and Linux")
    games = sorted(p for p in args.library.rglob("*") if p.suffix.lower() == ".gba" and p.is_file())
    if not 1 <= args.count <= len(games) or not 1 <= args.frames <= 2**31 - 1:
        parser.error(f"choose 1 to {len(games)} games and a positive 32-bit frame count")
    random.Random(args.seed).shuffle(games)
    sample = {}
    for game in games:
        sample.setdefault(bench.rom_digest(game), game)
        if len(sample) == args.count:
            break
    if len(sample) != args.count:
        parser.error(f"only {len(sample)} distinct ROMs available")
    runners = bench.RUNNERS.copy()
    if not args.nba:
        del runners["NanoBoyAdvance"]
    for name, path in runners.items():
        if path and not os.access(path, os.X_OK):
            parser.error(f"missing {name} runner at {path} (see scripts/bench/macos.sh)")
    runners["Zaza"] = bench.build_zaza(args.zaza)
    bios = args.bios
    if bios is None:
        bundled = list((bench.ROOT / "zig-pkg").glob("emibios_artifacts-*/gba_bios.bin"))
        if len(bundled) != 1:
            parser.error("pass --bios when the bundled emibios image is missing or ambiguous")
        bios, = bundled
    bios = bios.resolve(strict=True)
    writer = csv.writer(sys.stdout, lineterminator="\n")
    version = bench.mgba_version(runners["mGBA"])
    labels = [f"mGBA {version}" if name == "mGBA" else name for name in runners]
    writer.writerow(["rom", *(f"{name} peak RSS bytes" for name in labels)])
    rows = []
    for index, game in enumerate(sample.values(), 1):
        print(f"[{index}/{len(sample)}] {game.name}", file=sys.stderr)
        peaks = [bench.run_trial(game, args.frames, bios, name, binary, True, measure=peak_rss)
                 for name, binary in runners.items()]
        writer.writerow([game.relative_to(args.library), *peaks])
        rows.append(peaks)
    print(f"Mean peak RSS · {len(rows)} distinct ROMs · seed {args.seed} · {args.frames} frames",
          file=sys.stderr)
    for name, peaks in zip(labels, zip(*rows)):
        print(f"{name}  {mean(peaks) / 2**20:.2f} MiB", file=sys.stderr)


if __name__ == "__main__":
    main()
