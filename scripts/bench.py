#!/usr/bin/env python3
"""Benchmark GBA ROMs against mGBA or a Zaza baseline."""
import argparse
import csv
import fcntl
import hashlib
import json
import os
from pathlib import Path
import random
import re
import shutil
from statistics import geometric_mean, median
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / ".zig-cache" / "bench"
WIN_RECORD = ROOT / ".bench-wins.jsonl"
SLOW_ROM_SNAPSHOT = ROOT / "scripts" / "bench-slow-roms.csv"


def rom_digest(rom):
    digest = hashlib.sha256()
    with rom.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def win_digests(record):
    return {json.loads(line)["sha256"] for line in record}


def recorded_wins():
    try:
        record = WIN_RECORD.open(encoding="utf-8")
    except FileNotFoundError:
        return set()
    with record:
        fcntl.flock(record, fcntl.LOCK_SH)
        return win_digests(record)


def record_win(rom, digest, frames, fps):
    entry = {"rom": rom.name, "sha256": digest, "frames": frames, "fps": fps}
    with WIN_RECORD.open("a+", encoding="utf-8") as record:
        fcntl.flock(record, fcntl.LOCK_EX)
        record.seek(0)
        if digest not in win_digests(record):
            record.write(json.dumps(entry) + "\n")


def ranked_slow_roms(roms, *, fastest=False):
    by_title = {}
    for rom in roms:
        if rom.suffix.lower() == ".gba":
            by_title.setdefault(rom.stem, rom)

    ranked = []
    with SLOW_ROM_SNAPSHOT.open(encoding="utf-8", newline="") as snapshot:
        for entry in csv.DictReader(snapshot):
            rom = by_title.get(entry["rom"])
            if rom is None:
                continue
            ratio = float(entry["zaza_fps"]) / float(entry["mgba_fps"])
            if ratio < 1:
                ranked.append((ratio, rom))
    return [rom for _, rom in sorted(ranked, key=lambda entry: entry[0], reverse=fastest)]


def interactive_glow():
    markers = ("CI", "CODEX_THREAD_ID", "CODEX_SESSION_ID", "CLAUDECODE", "AGENT")
    if not (sys.stdin.isatty() and sys.stdout.isatty()) or any(os.environ.get(k) for k in markers):
        return None
    return shutil.which("glow")


def markdown_label(value):
    return re.sub(r"([\\`*_{}\[\]()<>#!|~])", r"\\\1", " ".join(str(value).splitlines()))


def run_cmake(*args):
    with tempfile.TemporaryFile() as log:
        try:
            subprocess.run(["cmake", *args], stdout=log, stderr=subprocess.STDOUT, check=True)
        except subprocess.CalledProcessError:
            log.seek(0)
            shutil.copyfileobj(log, sys.stderr.buffer)
            raise


def build(baseline, zaza=None):
    if zaza is None:
        subprocess.run(["zig", "build", "cli", "-Doptimize=ReleaseFast",
                        "-Dbuild-revision=benchmark", "-p", CACHE / "zaza"],
                       cwd=ROOT, check=True)
        zaza = CACHE / "zaza/bin/zaza-cli"
    else:
        zaza = zaza.expanduser().resolve(strict=True)
    if baseline:
        return {"Zaza": zaza, "baseline": baseline.resolve(strict=True)}
    mgba = CACHE / "mgba"
    source = ROOT.parent / "mgba"
    if not source.is_dir() and (ROOT / ".git").is_file():
        # A linked worktree can live far from the main checkout's sibling mGBA.
        common = subprocess.check_output(["git", "rev-parse", "--git-common-dir"], cwd=ROOT, text=True).strip()
        source = (ROOT / common).resolve().parent.parent / "mgba"
    run_cmake("-S", source, "-B", mgba,
              "-DCMAKE_BUILD_TYPE=Release", "-DBUILD_PERF=ON", "-DBUILD_QT=OFF",
              "-DBUILD_SDL=OFF", "-DDISABLE_DEPS=ON", "-DM_CORE_GB=OFF")
    run_cmake("--build", mgba, "--target", "mgba-perf", "--parallel", "4")
    return {"Zaza": zaza, "mGBA": mgba / "mgba-perf"}


def measure(argv, cwd, commands=b"", *, env=None):
    with tempfile.TemporaryFile() as inp, tempfile.TemporaryFile() as out:
        inp.write(commands)
        inp.seek(0)
        start = time.perf_counter()
        subprocess.run(argv, stdin=inp, stdout=out, cwd=cwd, env=env, check=True)
        elapsed = time.perf_counter() - start
        out.seek(0)
        return out.read().decode().splitlines(), elapsed


def benchmark(rom, frames, bios, binaries):
    results = {name: [] for name in binaries}
    with tempfile.TemporaryDirectory() as cwd:
        env = dict(os.environ, XDG_CONFIG_HOME=cwd)
        for pair in range(3):
            for name in (list(results) if pair % 2 == 0 else list(reversed(results))):
                if name != "mGBA":
                    output, elapsed = measure([binaries[name], "--bios", bios, "session", rom], cwd,
                                              f"step {frames} none\nquit\n".encode(), env=env)
                    if output != [f"ok {frames}"]:
                        raise ValueError(f"Unexpected session reply: {output}")
                else:
                    output, elapsed = measure([binaries[name], "-P", "-F", str(frames),
                                               "-s", "0", "-C", "skipBios=1", "-C", "audioSync=0",
                                               "-C", "videoSync=0", "-C", "idleOptimization=detect",
                                               "-b", bios, rom], cwd, env=env)
                    row, = csv.DictReader(output)
                    if int(row["frames"]) != frames or row["renderer"] != "software":
                        raise ValueError(f"Unexpected mGBA result: {row}")
                results[name].append(elapsed)
                print(f"  Pair {pair + 1}/3 · {name} {elapsed:.3f} s", file=sys.stderr, flush=True)
    return {name: frames / median(times) for name, times in results.items()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("roms", nargs="*", metavar="PATH", type=Path,
                        help="ROM paths or directories to search recursively for .gba files")
    parser.add_argument("--count", type=int, metavar="N", help="benchmark at most N ROMs")
    parser.add_argument("--random", action="store_true", help="sample ROMs in random order without replacement")
    ranking = parser.add_mutually_exclusive_group()
    ranking.add_argument("--slowest", type=int, metavar="N",
                         help="benchmark up to N snapshot losses with the lowest Zaza/mGBA ratios")
    ranking.add_argument("--fastest", type=int, metavar="N",
                         help="benchmark up to N snapshot losses with the highest Zaza/mGBA ratios")
    parser.add_argument("--record", action="store_true", help="skip recorded wins and record new wins against mGBA")
    parser.add_argument("--rom-list", type=Path, metavar="FILE",
                        help="read one ROM path per line, relative to FILE")
    parser.add_argument("--frames", type=int, default=3000,
                        help="display frames per run (default: 3000)")
    parser.add_argument("--baseline", type=Path, help="compare against an existing zaza-cli build")
    parser.add_argument("--zaza", type=Path, help="measure this zaza-cli executable")
    parser.add_argument("--bios", type=Path, help="use the same BIOS image in both emulators")
    parser.add_argument("--plain", action="store_true", help="print plain output even in an interactive terminal")
    args = parser.parse_args()
    frames = args.frames
    if not 1 <= frames <= 2**31 - 1:
        parser.error("frames must be between 1 and 2147483647")
    if args.roms and args.rom_list is not None:
        parser.error("provide ROM paths or --rom-list, not both")

    if args.count is not None and args.count < 1:
        parser.error("--count must be positive")
    fastest = args.fastest is not None
    ranked_limit = args.fastest if fastest else args.slowest
    if ranked_limit is not None:
        option = "--fastest" if fastest else "--slowest"
        if ranked_limit < 1:
            parser.error(f"{option} must be positive")
        if args.count is not None or args.random:
            parser.error(f"{option} cannot be combined with --count or --random")
    if args.record and args.baseline:
        parser.error("--record requires an mGBA comparison")
    roms = []
    if args.rom_list is not None:
        rom_list = args.rom_list.expanduser().resolve()
        try:
            entries = rom_list.read_text(encoding="utf-8").splitlines()
        except (OSError, UnicodeError) as error:
            parser.error(f"cannot read ROM list {rom_list}: {error}")
        roms = [rom_list.parent / Path(line).expanduser() for line in entries if line.strip()]
    else:
        for path in args.roms:
            path = path.expanduser()
            if path.is_dir():
                roms.extend(sorted(p for p in path.rglob("*") if p.suffix.lower() == ".gba" and p.is_file()))
            else:
                roms.append(path)
    if not roms:
        parser.error("no ROMs selected; provide ROM files, a directory containing .gba files, or --rom-list")
    missing = [str(rom) for rom in roms if not rom.is_file()]
    if missing:
        parser.error("missing ROMs:\n  " + "\n  ".join(missing))
    if ranked_limit is not None:
        try:
            roms = ranked_slow_roms(roms, fastest=fastest)
        except (OSError, ValueError, TypeError, KeyError, ZeroDivisionError, csv.Error) as error:
            parser.error(f"cannot read benchmark snapshot {SLOW_ROM_SNAPSHOT}: {error}")
        if not roms:
            parser.error(f"no selected ROMs match slower results in {SLOW_ROM_SNAPSHOT}")
    if args.random:
        roms = list(dict.fromkeys(rom.resolve() for rom in roms))
    digests = {}
    if not args.baseline and (args.record or args.random or ranked_limit is not None):
        try:
            wins = recorded_wins()
            if wins or args.record:
                seen = wins.copy()
                for rom in dict.fromkeys(roms):
                    digest = rom_digest(rom)
                    if digest not in seen:
                        seen.add(digest)
                        digests[rom] = digest
                        if len(digests) == ranked_limit:
                            break
                roms = list(digests)
        except (OSError, ValueError, KeyError, TypeError) as error:
            parser.error(f"cannot filter recorded wins from {WIN_RECORD}: {error}")
        if not roms:
            print("All selected ROMs already have a recorded win against mGBA.")
            return
    if args.random:
        roms = random.sample(roms, min(args.count or len(roms), len(roms)))
    elif ranked_limit is not None:
        roms = roms[:ranked_limit]
    elif args.count is not None:
        roms = roms[:args.count]
    bios = args.bios.expanduser().resolve(strict=True) if args.bios else None
    binaries = build(args.baseline, args.zaza)
    if bios is None:
        bundled = list((ROOT / "zig-pkg").glob("emibios_artifacts-*/gba_bios.bin"))
        if len(bundled) != 1:
            parser.error("pass --bios when the bundled emibios image is missing or ambiguous")
        bios, = bundled

    glow = None if args.plain else interactive_glow()
    reference = next(name for name in binaries if name != "Zaza")
    table = [f"| ROM title | Zaza FPS | {reference} FPS | Zaza / {reference} |",
             "| --- | ---: | ---: | ---: |"]
    rows = []
    for index, rom in enumerate(roms, 1):
        print(f"[{index}/{len(roms)}] {rom.name} · {frames:,} frames per run", file=sys.stderr, flush=True)
        resolved_rom = rom.resolve(strict=True)
        fps = benchmark(resolved_rom, frames, bios, binaries)
        if args.record and fps["Zaza"] > fps["mGBA"]:
            try:
                record_win(rom, digests[rom], frames, fps)
            except (OSError, ValueError, KeyError, TypeError) as error:
                parser.error(f"cannot write benchmark win to {WIN_RECORD}: {error}")
        title = markdown_label(rom.stem) if glow else " ".join(rom.stem.splitlines()).replace("|", r"\|")
        ratio = fps["Zaza"] / fps[reference]
        row = f"| {title} | {fps['Zaza']:,.1f} | {fps[reference]:,.1f} | {ratio:.2f}× |"
        rows.append((ratio, row))
    table.extend(row for _, row in sorted(rows, key=lambda result: result[0]))
    markdown = "\n".join(table) + "\n"
    rendered_table = markdown
    wins = sum(ratio > 1 for ratio, _ in rows)
    mean_ratio = geometric_mean(ratio for ratio, _ in rows)
    summary = (f"Zaza faster on {wins}/{len(rows)} ROMs ({wins / len(rows):.1%}) · "
               f"Geometric mean Zaza / {reference}: {mean_ratio:.2f}×")
    if glow:
        try:
            # Give Glow only pipes so it cannot take over the terminal.
            width = shutil.get_terminal_size().columns
            result = subprocess.run(
                [glow, "--pager=false", "--tui=false", "--width", str(width), "-"],
                input=markdown, capture_output=True, text=True, check=True, timeout=10,
                start_new_session=True, env=dict(os.environ, PAGER="cat"),
            )
            if result.stdout.strip():
                rendered_table = result.stdout
        except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            print(f"Glow failed ({error}). Printing Markdown.", file=sys.stderr)
    print(f"{rendered_table.rstrip()}\n\n{summary}", flush=True)


if __name__ == "__main__":
    main()
