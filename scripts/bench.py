#!/usr/bin/env python3
"""Benchmark GBA ROMs against mGBA or a Zaza baseline."""
import argparse
import csv
import hashlib
import os
from pathlib import Path
from statistics import median
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / ".zig-cache" / "bench"


def build(baseline, zaza=None):
    if zaza is None:
        subprocess.run(["zig", "build", "cli", "-Doptimize=ReleaseFast", "-p", CACHE / "zaza"],
                       cwd=ROOT, check=True)
        zaza = CACHE / "zaza/bin/zaza-cli"
    else:
        zaza = zaza.expanduser().resolve(strict=True)
    if baseline:
        return {"Zaza": zaza, "baseline": baseline.resolve(strict=True)}
    mgba = CACHE / "mgba"
    subprocess.run(["cmake", "-S", ROOT.parent / "mgba", "-B", mgba,
                    "-DCMAKE_BUILD_TYPE=Release", "-DBUILD_PERF=ON", "-DBUILD_QT=OFF",
                    "-DBUILD_SDL=OFF", "-DDISABLE_DEPS=ON", "-DM_CORE_GB=OFF"],
                   check=True, stdout=subprocess.DEVNULL)
    subprocess.run(["cmake", "--build", mgba, "--target", "mgba-perf", "--parallel", "4"],
                   check=True, stdout=subprocess.DEVNULL)
    return {"Zaza": zaza, "mGBA": mgba / "mgba-perf"}


def measure(argv, cwd, commands=b"", *, env=None):
    # wait4 reports CPU and peak RSS for this child alone, including startup and exit.
    with tempfile.TemporaryFile() as inp, tempfile.TemporaryFile() as out:
        inp.write(commands)
        inp.seek(0)
        start = time.perf_counter()
        with subprocess.Popen(argv, stdin=inp, stdout=out, cwd=cwd, env=env) as child:
            _, status, usage = os.wait4(child.pid, 0)
            elapsed = time.perf_counter() - start
            child.returncode = os.waitstatus_to_exitcode(status)
            if child.returncode:
                raise subprocess.CalledProcessError(child.returncode, argv)
        out.seek(0)
        output = out.read().decode().splitlines()
    rss_mib = usage.ru_maxrss / (1024**2 if sys.platform == "darwin" else 1024)
    return output, (elapsed, usage.ru_utime + usage.ru_stime, rss_mib)


def benchmark(rom, frames, bios, binaries):
    print(f"{rom.name}  SHA-256 {hashlib.sha256(rom.read_bytes()).hexdigest()}", flush=True)
    results = {name: [] for name in binaries}
    with tempfile.TemporaryDirectory() as cwd:
        env = dict(os.environ, XDG_CONFIG_HOME=cwd)
        for pair in range(3):
            for name in (list(results) if pair % 2 == 0 else list(reversed(results))):
                if name != "mGBA":
                    output, metrics = measure([binaries[name], "--bios", bios, "session", rom], cwd,
                                              f"step {frames} none\nquit\n".encode(), env=env)
                    if output != [f"ok {frames}"]:
                        raise ValueError(f"Unexpected session reply: {output}")
                else:
                    output, metrics = measure([binaries[name], "-P", "-F", str(frames),
                                               "-s", "0", "-C", "skipBios=1", "-C", "audioSync=0",
                                               "-C", "videoSync=0", "-C", "idleOptimization=detect",
                                               "-b", bios, rom], cwd, env=env)
                    row, = csv.DictReader(output)
                    if int(row["frames"]) != frames or row["renderer"] != "software":
                        raise ValueError(f"Unexpected mGBA result: {row}")
                results[name].append(metrics)
                print(f"  {name:4} {metrics[0]:.3f} s", flush=True)
    print("Median   wall (s)    frames/s    CPU ms/frame    peak RSS (MiB)")
    medians = {name: tuple(map(median, zip(*runs))) for name, runs in results.items()}
    for name, (wall, cpu, rss) in medians.items():
        print(f"{name:6} {wall:10.3f} {frames / wall:11.1f} "
              f"{1000 * cpu / frames:15.3f} {rss:17.2f}")
    return medians


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("roms", nargs="*", metavar="ROM", type=Path,
                        help="paths to GBA ROMs")
    parser.add_argument("--rom-list", type=Path, metavar="FILE",
                        help="read one ROM path per line, relative to FILE")
    parser.add_argument("--frames", type=int, default=3000,
                        help="display frames per run (default: 3000)")
    parser.add_argument("--baseline", type=Path, help="compare against an existing zaza-cli build")
    parser.add_argument("--zaza", type=Path, help="measure this zaza-cli executable")
    parser.add_argument("--bios", type=Path, help="use the same BIOS image in both emulators")
    args = parser.parse_args()
    frames = args.frames
    if not 1 <= frames <= 2**31 - 1:
        parser.error("frames must be between 1 and 2147483647")
    if args.roms and args.rom_list is not None:
        parser.error("provide ROM paths or --rom-list, not both")

    roms = [path.expanduser() for path in args.roms]
    if args.rom_list is not None:
        rom_list = args.rom_list.expanduser().resolve()
        try:
            entries = rom_list.read_text(encoding="utf-8").splitlines()
        except (OSError, UnicodeError) as error:
            parser.error(f"cannot read ROM list {rom_list}: {error}")
        roms = [rom_list.parent / Path(line).expanduser() for line in entries if line.strip()]
    if not roms:
        parser.error("provide at least one ROM path")
    missing = [str(rom) for rom in roms if not rom.is_file()]
    if missing:
        parser.error("missing ROMs:\n  " + "\n  ".join(missing))
    bios = args.bios.expanduser().resolve(strict=True) if args.bios else None
    binaries = build(args.baseline, args.zaza)
    if bios is None:
        bundled = list((ROOT / "zig-pkg").glob("emibios_artifacts-*/gba_bios.bin"))
        if len(bundled) != 1:
            parser.error("pass --bios when the bundled emibios image is missing or ambiguous")
        bios, = bundled

    print(f"{frames} display frames, software video, 3 paired runs, whole-process timing")
    print(f"BIOS SHA-256 {hashlib.sha256(bios.read_bytes()).hexdigest()}")
    summary = [(rom, benchmark(rom.resolve(strict=True), frames, bios, binaries)) for rom in roms]
    if len(summary) > 1:
        names = [rom.name for rom in roms]
        reference = next(name for name in binaries if name != "Zaza")
        print(f"\n| ROM | Zaza FPS | {reference} FPS | Zaza / {reference} |")
        print("| --- | ---: | ---: | ---: |")
        for rom, medians in summary:
            label = str(rom) if names.count(rom.name) > 1 else rom.name
            label = label.replace("|", r"\|")
            zaza_wall = medians["Zaza"][0]
            reference_wall = medians[reference][0]
            print(f"| {label} | {frames / zaza_wall:,.0f} | {frames / reference_wall:,.0f} "
                  f"| {reference_wall / zaza_wall:.2f}× |")


if __name__ == "__main__":
    main()
