#!/usr/bin/env python3
"""Compare macOS sample profiles across the same cold boots as bench.py."""
import argparse
from collections import Counter
import csv
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

import bench


def profile(binary, bios, rom, frames, output):
    with tempfile.TemporaryDirectory() as cwd:
        game = Path(cwd) / "game.gba"
        shutil.copyfile(rom, game)
        with subprocess.Popen([binary, "--bios", bios, "--boot", "session", game],
                              cwd=cwd, env=dict(os.environ, XDG_CONFIG_HOME=cwd),
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as runner:
            runner.stdin.write(f"step {frames} none\nquit\n")
            runner.stdin.close()
            subprocess.run(["sample", str(runner.pid), "30", "1", "-mayDie", "-file", output],
                           check=True, stdout=subprocess.DEVNULL)
            if runner.stdout.read().strip() != f"ok {frames}" or runner.wait():
                raise ValueError(f"Failed to run {rom}")


def shares(path):
    report = path.read_text()
    total = int(re.search(r"Call graph:\s+(\d+) Thread_", report)[1])
    leaves = report.split("Sort by top of stack", 1)[1].split("Binary Images:", 1)[0]
    counts = Counter()
    for symbol, count in re.findall(r"^ +(.+?) +\(in zaza-cli\) +(\d+)$", leaves, re.M):
        counts[re.sub(r"__(?:anon|struct)_\d+", "", symbol)] += int(count)
    if not counts:
        raise ValueError(f"No Zaza symbols in {path}")
    return Counter({k: 100 * v / total for k, v in counts.items()})


def panel(args):
    if args.rom_list:
        for line in args.rom_list.read_text().splitlines():
            if line.strip():
                yield args.rom_list.parent / Path(line).expanduser()
        return

    # A large percentage loss on a short opening may save very little host time.
    # Rank by seconds recoverable at mGBA speed over the same frame count.
    library = {rom.stem: rom for rom in args.library.expanduser().rglob("*.gba")}
    gaps = {}
    with args.report.open(encoding="utf-8", newline="") as stream:
        for row in csv.DictReader(stream):
            name = row["rom"]
            if name not in library or "FAILED" in (row["Zaza"], row["mGBA"]):
                continue
            zaza, mgba = float(row["Zaza"]), float(row["mGBA"])
            if 0 < zaza < mgba:
                gaps[name] = 1 / zaza - 1 / mgba
    for name in sorted(gaps, key=gaps.get, reverse=True)[:args.count]:
        yield library[name]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument("--rom-list", type=Path, help="profile an explicit list instead of ranking losses")
    selection.add_argument("--report", type=Path, default=bench.SITE_SCORES,
                           help="cold-boot CSV to rank by extra time vs mGBA (default: site results)")
    parser.add_argument("--library", type=Path, default=Path.home() / "Games/gba")
    parser.add_argument("--count", type=int, default=16, help="largest time gaps to profile in a report")
    parser.add_argument("--zaza", type=Path)
    parser.add_argument("--frames", type=int, default=3000)
    parser.add_argument("--out", type=Path, default=bench.CACHE / "profiles")
    args = parser.parse_args()
    if args.frames < 1 or args.count < 1:
        parser.error("frames and count must be positive")
    roms = list(panel(args))
    if not roms:
        parser.error("no matching ROMs to profile")
    binary = bench.build_zaza(args.zaza)
    bios, = (bench.ROOT / "zig-pkg").glob("emibios_artifacts-*/gba_bios.bin")
    args.out.mkdir(parents=True, exist_ok=True)
    rows = []
    (args.out / "panel.txt").write_text("".join(f"{rom.resolve()}\n" for rom in roms))
    for rom in roms:
        path = args.out / f"{len(rows):03}.sample"
        profile(binary, bios, rom, args.frames, path)
        row = shares(path)
        rows.append((rom.stem, row))
        print(rom.stem, *(f"{k} {v:.1f}%" for k, v in row.most_common(3)), flush=True)
    # Give every opening equal weight, even if one takes much longer to run.
    totals = sum((row for _, row in rows), Counter())
    with (args.out / "shares.csv").open("w", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(["symbol", "mean %", "ROMs >= 5%", *(name for name, _ in rows)])
        for symbol, total in totals.most_common():
            values = [row[symbol] for _, row in rows]
            writer.writerow([symbol, round(total / len(rows), 2), sum(v >= 5 for v in values),
                             *(round(v, 2) for v in values)])


if __name__ == "__main__":
    main()
