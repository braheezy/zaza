#!/usr/bin/env python3
"""Benchmark GBA ROMs against mGBA, a Zaza baseline or named headless runners."""
import argparse
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from contextlib import ExitStack, closing
import csv
import fcntl
import hashlib
import json
import os
from pathlib import Path
import random
import re
import shutil
import sqlite3
from statistics import geometric_mean, median
import subprocess
import sys
import tempfile
from threading import Event
import time

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / ".zig-cache" / "bench"
# Paths installed by scripts/bench/macos.sh. Zaza is built on demand.
MGBA_PERF = Path(os.environ["MGBA_PERF"]).expanduser().resolve() if "MGBA_PERF" in os.environ else None
RUNNERS = {
    "Zaza": None,
    "mGBA": MGBA_PERF or CACHE / "mgba-0.11.0-build/mgba-perf",
    "NanoBoyAdvance": CACHE / "nba-run",
}
WIN_RECORD = ROOT / ".bench-wins.jsonl"
SITE_SCORES = ROOT / "site" / "benchmarks.csv"


def rom_digest(rom):
    digest = hashlib.sha256()
    with rom.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def mgba_version(binary):
    # perf-main checks for a positional ROM before processing --version.
    output = subprocess.check_output([binary, "--version", "unused.gba"], text=True)
    prefix = f"{binary} "
    if not output.startswith(prefix) or not output[len(prefix):].split():
        raise ValueError(f"Cannot identify mGBA runner {binary}")
    return output[len(prefix):].split()[0]


def win_digests(record, version):
    return {entry["sha256"] for entry in map(json.loads, record)
            if entry.get("mGBA version", "0.10.5") == version}


def recorded_wins(version):
    try:
        record = WIN_RECORD.open(encoding="utf-8")
    except FileNotFoundError:
        return set()
    with record:
        fcntl.flock(record, fcntl.LOCK_SH)
        return win_digests(record, version)


def record_win(rom, digest, frames, fps, version):
    entry = {"rom": rom.name, "sha256": digest, "frames": frames, "fps": fps, "mGBA version": version}
    with WIN_RECORD.open("a+", encoding="utf-8") as record:
        fcntl.flock(record, fcntl.LOCK_EX)
        record.seek(0)
        if digest not in win_digests(record, version):
            record.write(json.dumps(entry) + "\n")


def ranked_slow_roms(roms, *, fastest=False):
    by_title = {}
    for rom in roms:
        if rom.suffix.lower() == ".gba":
            by_title.setdefault(rom.stem, rom)

    ranked = []
    with SITE_SCORES.open(encoding="utf-8", newline="") as snapshot:
        for entry in csv.DictReader(snapshot):
            rom = by_title.get(entry["rom"])
            if rom is None or "FAILED" in (entry["Zaza"], entry["mGBA"]):
                continue
            ratio = float(entry["Zaza"]) / float(entry["mGBA"])
            if ratio < 1:
                ranked.append((ratio, rom))
    return [rom for _, rom in sorted(ranked, key=lambda entry: entry[0], reverse=fastest)]


def update_site(rom, fps, version):
    # Only refresh public titles. A local library may also contain private builds.
    if not {"Zaza", "mGBA"} <= fps.keys():
        return False
    with SITE_SCORES.open(encoding="utf-8", newline="") as stream:
        reader = csv.DictReader(stream)
        rows = list(reader)
    for row in rows:
        if row["rom"] == rom.stem:
            values = {name: f"{score:.2f}" for name, score in fps.items()}
            values["mGBA version"] = version
            if all(row[name] == value for name, value in values.items()):
                return False
            row.update(values)
            break
    else:
        print(f"Skipping unlisted ROM: {rom.name}", file=sys.stderr)
        return False
    # Local previews can read the file while the next ROM is running.
    with tempfile.NamedTemporaryFile("w", dir=SITE_SCORES.parent, encoding="utf-8",
                                     newline="", delete=False) as tmp:
        writer = csv.DictWriter(tmp, reader.fieldnames, lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
    staged = Path(tmp.name)
    staged.chmod(SITE_SCORES.stat().st_mode)
    staged.replace(SITE_SCORES)
    return True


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


def build_zaza(zaza):
    if zaza is None:
        subprocess.run(["zig", "build", "cli", "-Doptimize=ReleaseFast",
                        "-Dbuild-revision=benchmark", "-p", CACHE / "zaza"],
                       cwd=ROOT, check=True)
        zaza = CACHE / "zaza/bin/zaza-cli"
    else:
        zaza = zaza.expanduser().resolve(strict=True)
    return zaza


def build(baseline, zaza=None):
    zaza = build_zaza(zaza)
    if baseline:
        return {"Zaza": zaza, "baseline": baseline.resolve(strict=True)}
    if MGBA_PERF:
        return {"Zaza": zaza, "mGBA": MGBA_PERF}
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


def run_trial(rom, frames, bios, name, binary, cold_boot, *, measure=measure):
    with tempfile.TemporaryDirectory() as cwd:
        env = dict(os.environ, XDG_CONFIG_HOME=cwd)
        # Avoid picking up a player's saves or the previous runner's files.
        game = Path(cwd) / "game.gba"
        shutil.copyfile(rom, game)
        if name in ("Zaza", "baseline"):
            boot = ["--boot"] if cold_boot else []
            output, measurement = measure([binary, "--bios", bios, *boot, "session", game], cwd,
                                      f"step {frames} none\nquit\n".encode(), env=env)
            if output != [f"ok {frames}"]:
                raise ValueError(f"Unexpected session reply: {output}")
        elif name == "mGBA":
            output, measurement = measure([binary, "-P", "-F", str(frames),
                                       "-s", "0", "-C", f"skipBios={int(not cold_boot)}", "-C", "audioSync=0",
                                       "-C", "videoSync=0", "-C", "idleOptimization=detect",
                                       "-C", "useBios=1", "-b", bios, game], cwd, env=env)
            row, = csv.DictReader(output)
            if int(row.get("frames") or 0) != frames or row["renderer"] != "software":
                raise ValueError(f"Unexpected mGBA result: {row}")
        else:
            output, measurement = measure([binary, bios, game, str(frames)], cwd, env=env)
            if not output or output[-1] != f"ok {frames}":
                raise ValueError(f"Unexpected {name} reply: {output}")
        return measurement


def benchmark(rom, frames, bios, binaries, *, cold_boot, stop, prefix):
    results = {name: [] for name in binaries}
    for trial in range(3):
        order = list(results)
        if trial % 2:
            order.reverse()
        for name in order:
            if stop.is_set():
                return {}
            try:
                elapsed = run_trial(rom, frames, bios, name, binaries[name], cold_boot)
            except (subprocess.CalledProcessError, ValueError, KeyError, csv.Error) as error:
                reason = f"exit status {error.returncode}" if isinstance(error, subprocess.CalledProcessError) else error
                print(f"  FAILED · {name} · {rom.name} · {reason}", file=sys.stderr, flush=True)
                # Discard incomplete samples and skip this runner for the remaining trials.
                del results[name]
                continue
            results[name].append(elapsed)
            print(f"  {prefix}Run {trial + 1}/3 · {name} {elapsed:.3f} s", file=sys.stderr, flush=True)
    return {name: frames / median(times) for name, times in results.items()}


def comparison_results(stack, path, roms, frames, bios, binaries, cold_boot, fresh, jobs, *, version=None, refresh_site=False):
    # The CSV reports this selection. A separate checkpoint survives redirection,
    # interruptions and changes to the selection or its order.
    path = path.expanduser().resolve()
    path.parent.mkdir(parents=True, exist_ok=True)
    checkpoint = path.with_suffix(path.suffix + ".sqlite3")
    identity = [(name, rom_digest(binary)) for name, binary in binaries.items()]
    config = json.dumps([cold_boot, frames, *([version] if version else []), rom_digest(bios), identity])
    report = stack.enter_context(path.open("a+", encoding="utf-8", newline=""))
    try:
        fcntl.flock(report, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise ValueError(f"another benchmark is using {path}") from None
    if path.stat().st_size and (not checkpoint.exists() or not checkpoint.stat().st_size):
        raise ValueError(f"{path} already exists without a checkpoint; choose another --results path")
    db = stack.enter_context(closing(sqlite3.connect(checkpoint)))
    db.execute("CREATE TABLE IF NOT EXISTS scores (config TEXT, rom TEXT, fps TEXT, "
               "PRIMARY KEY(config, rom))")
    report.seek(0)
    report.truncate()
    print(f"Saving results to {path}", file=sys.stderr)
    streams = [report]
    if cold_boot and not os.path.samestat(os.fstat(report.fileno()), os.fstat(sys.stdout.fileno())):
        streams.append(sys.stdout)
    writers = [(csv.writer(stream), stream) for stream in streams]

    def emit(row):
        for writer, stream in writers:
            writer.writerow(row)
            stream.flush()

    emit(["rom", *binaries] + (["mGBA version"] if version else []))
    pool = stack.enter_context(ThreadPoolExecutor(max_workers=jobs))
    stop = Event()
    stack.callback(stop.set)  # Stop before the executor waits for workers on Ctrl-C.
    active = {}

    def finish_one():
        done, _ = wait(active, return_when=FIRST_COMPLETED)
        for future in done:
            rom, key, fps = active.pop(future)
            fps.update(future.result())
            with db:
                db.execute("INSERT OR REPLACE INTO scores VALUES (?, ?, ?)", (*key, json.dumps(fps)))
            yield rom, fps

    def scores():
        for index, rom in enumerate(roms, 1):
            key = (config, rom_digest(rom))
            # A duplicate image must see the first copy's committed scores.
            while any(k == key for _, k, _ in active.values()):
                yield from finish_one()
            saved = None if fresh else db.execute(
                "SELECT fps FROM scores WHERE config=? AND rom=?", key).fetchone()
            fps = json.loads(saved[0]) if saved else {}
            pending = {name: binary for name, binary in binaries.items() if name not in fps}
            label = " (saved)" if not pending else ""
            progress = f"[{index}/{len(roms)}]"
            print(f"{progress} {rom.name} · {frames:,} frames{label}", file=sys.stderr, flush=True)
            if not pending:
                yield rom, fps
                continue
            future = pool.submit(benchmark, rom, frames, bios, pending, cold_boot=cold_boot,
                                 stop=stop, prefix=progress + " " if jobs > 1 else "")
            active[future] = (rom, key, fps)
            if len(active) == jobs:
                yield from finish_one()
        while active:
            yield from finish_one()

    updated = 0
    for rom, fps in scores():
        if refresh_site:
            updated += update_site(rom, fps, version)
        emit([rom.stem, *(f"{fps[name]:.2f}" if name in fps else "FAILED" for name in binaries)]
             + ([version] if version else []))
        if len(fps) == len(binaries):
            yield rom, fps
    if refresh_site:
        print(f"Updated {updated} games in {SITE_SCORES}", file=sys.stderr)


def main(stack):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("roms", nargs="*", metavar="PATH", type=Path,
                        help="ROM paths or directories to search recursively for .gba files")
    parser.add_argument("-j", "--jobs", type=int, default=1, metavar="N",
                        help="benchmark up to N ROMs concurrently (default: 1)")
    parser.add_argument("--count", type=int, metavar="N", help="benchmark at most N ROMs")
    parser.add_argument("--random", action="store_true", help="sample ROMs in random order without replacement")
    ranking = parser.add_mutually_exclusive_group()
    ranking.add_argument("--slowest", type=int, metavar="N",
                         help="benchmark up to N site losses with the lowest Zaza/mGBA ratios")
    ranking.add_argument("--fastest", type=int, metavar="N",
                         help="benchmark up to N site losses with the highest Zaza/mGBA ratios")
    parser.add_argument("--record", action="store_true", help="also track historical winners in the default mGBA comparison")
    parser.add_argument("--rom-list", type=Path, metavar="FILE",
                        help="read one ROM path per line, relative to FILE")
    parser.add_argument("--frames", type=int, default=3000,
                        help="display frames per run (default: 3000)")
    parser.add_argument("--baseline", type=Path, help="compare against an existing zaza-cli build")
    parser.add_argument("--zaza", type=Path, help="measure this zaza-cli executable")
    parser.add_argument("--bios", type=Path, help="use the same BIOS image in every emulator")
    parser.add_argument("--results", type=Path, metavar="CSV",
                        help="save and resume CSV comparisons (--all defaults to zig-out/bench/results.csv)")
    parser.add_argument("--fresh", action="store_true", help="remeasure and replace saved timings")
    parser.add_argument("--update-site", action="store_true",
                        help="merge 3,000-frame cold boots into site/benchmarks.csv (defaults to Zaza and mGBA)")
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument("--all", action="store_true", help="cold-boot all built-in emulators and print CSV")
    selection.add_argument("--emulators", metavar="LIST",
                           help="comma-separated selection of zaza,mgba,nanoboyadvance (CSV)")
    selection.add_argument("--emulator", action="append", metavar="NAME=PATH",
                           help="cold-boot comparison with Zaza, repeat for each runner (mGBA uses mgba-perf)")
    parser.add_argument("--plain", action="store_true", help="print plain output even in an interactive terminal")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    if args.update_site:
        if args.frames != 3000 or args.bios or args.baseline or args.emulator or args.zaza:
            parser.error("--update-site requires 3,000 frames, bundled BIOS, and built-in runners")
        if not args.all and args.emulators is None:
            args.emulators = "zaza,mgba"
    runners = {}
    if args.all:
        runners = RUNNERS.copy()
    elif args.emulators is not None:
        names = {name.lower(): name for name in RUNNERS}
        names["nba"] = "NanoBoyAdvance"
        for item in args.emulators.split(","):
            name = names.get(item.strip().lower())
            if not name or name in runners:
                parser.error(f"unknown or repeated emulator {item!r}; choose from {', '.join(RUNNERS)}")
            runners[name] = RUNNERS[name]
    elif args.emulator:
        runners["Zaza"] = None
        for item in args.emulator:
            name, sep, path = item.partition("=")
            if not sep or not name or not path or name == "baseline" or name in runners:
                parser.error("expected a unique --emulator NAME=PATH")
            runners[name] = Path(path).expanduser().resolve()
    if args.update_site and not {"Zaza", "mGBA"} <= runners.keys():
        parser.error("--update-site requires both Zaza and mGBA")
    if runners:
        if args.baseline:
            parser.error("emulator selection cannot be combined with --baseline")
        if args.zaza and "Zaza" not in runners:
            parser.error("--zaza requires Zaza in --emulators")
        for name, runner in runners.items():
            if runner is not None and (not runner.is_file() or not os.access(runner, os.X_OK)):
                hint = "" if args.emulator else " (build with scripts/bench/macos.sh)"
                parser.error(f"missing or non-executable {name} runner: {runner}{hint}")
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
    if args.record and (args.baseline or args.fresh):
        parser.error("--record cannot be combined with --baseline or --fresh")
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
            parser.error(f"cannot read benchmark snapshot {SITE_SCORES}: {error}")
        if not roms:
            parser.error(f"no selected ROMs match slower results in {SITE_SCORES}")
    if args.random:
        roms = list(dict.fromkeys(rom.resolve() for rom in roms))
    binaries = runners or build(args.baseline, args.zaza)
    version = mgba_version(binaries["mGBA"]) if "mGBA" in binaries else None
    if version:
        print(f"Using mGBA {version}", file=sys.stderr)
    digests = {}
    if not args.baseline and not runners and not args.fresh and (args.record or args.random or ranked_limit is not None):
        try:
            wins = recorded_wins(version)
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
    if runners and "Zaza" in binaries:
        binaries["Zaza"] = build_zaza(args.zaza)
    if bios is None:
        bundled = list((ROOT / "zig-pkg").glob("emibios_artifacts-*/gba_bios.bin"))
        if len(bundled) != 1:
            parser.error("pass --bios when the bundled emibios image is missing or ambiguous")
        bios, = bundled

    if runners:
        filename = "results.csv" if args.all else "comparison.csv"
    else:
        filename = "baseline.csv" if args.baseline else "mgba.csv"
    path = args.results or ROOT / "zig-out/bench" / filename
    results = comparison_results(stack, path, roms, frames, bios, binaries, bool(runners), args.fresh, args.jobs,
                                 version=version, refresh_site=args.update_site)
    if runners:
        for _ in results:
            pass
        return

    glow = None if args.plain else interactive_glow()
    reference = next(name for name in binaries if name != "Zaza")
    label = f"mGBA {version}" if version else reference
    table = [f"| ROM title | Zaza FPS | {label} FPS | Zaza / {label} |",
             "| --- | ---: | ---: | ---: |"]
    rows = []
    for rom, fps in results:
        if args.record and fps["Zaza"] > fps["mGBA"]:
            record_win(rom, digests[rom], frames, fps, version)
        title = markdown_label(rom.stem) if glow else " ".join(rom.stem.splitlines()).replace("|", r"\|")
        ratio = fps["Zaza"] / fps[reference]
        row = f"| {title} | {fps['Zaza']:,.1f} | {fps[reference]:,.1f} | {ratio:.2f}× |"
        rows.append((ratio, row))
    if not rows:
        print("No complete comparisons. See the CSV for runner failures.", file=sys.stderr)
        return
    table.extend(row for _, row in sorted(rows, key=lambda result: result[0]))
    markdown = "\n".join(table) + "\n"
    rendered_table = markdown
    wins = sum(ratio > 1 for ratio, _ in rows)
    mean_ratio = geometric_mean(ratio for ratio, _ in rows)
    summary = (f"Zaza faster on {wins}/{len(rows)} ROMs ({wins / len(rows):.1%}) · "
               f"Geometric mean Zaza / {label}: {mean_ratio:.2f}×")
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
    try:
        with ExitStack() as stack:
            main(stack)
    except KeyboardInterrupt:
        sys.exit("Interrupted. Run the same command again to reuse completed games.")
    except (ValueError, OSError, sqlite3.Error) as error:
        sys.exit(str(error))
