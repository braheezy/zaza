"""Measure the pinned external suites staged by .github/scripts/accuracy.sh."""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def vectors():
    run = subprocess.run(["zig", "build", "cputest", "-Doptimize=ReleaseFast"],
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    log = re.sub(r"\x1b\[[0-9;]*m", "", run.stdout)
    summary = re.search(r"(\d+) passed .*? (\d+) failed .*? (\d+) skipped", log)
    # The runner deliberately exits nonzero on vector mismatches.
    if not summary or (run.returncode and "error: VectorMismatch" not in log):
        raise RuntimeError(log[-3000:])
    passed, failed, skipped = map(int, summary.groups())
    if passed + failed + skipped != 2250000:
        raise ValueError("Incomplete SingleStepTests run")
    return passed, passed + failed + skipped


def session(rom, commands):
    cli = Path("zig-out/accuracy/bin/zaza-cli").resolve()
    with tempfile.TemporaryDirectory() as cwd:
        run = subprocess.run([cli, "session", rom], input=commands + "quit\n",
                             cwd=cwd, capture_output=True, text=True, timeout=120)
        if run.returncode:
            raise RuntimeError(f"{rom}: {run.stderr[-1000:]}")
        # Hash the 240x160 BGR pixels, excluding the BMP header.
        screens = []
        for name in re.findall(r"^screen (.+)$", commands, re.M):
            pixels = (Path(cwd) / name).read_bytes()[54:]
            if len(pixels) != 240 * 160 * 3:
                raise ValueError(f"Incomplete screen from {rom}")
            screens.append(hashlib.sha256(pixels).hexdigest()[:24])
        return screens, run.stderr


def mgba(rom):
    # Run the 13 scored menu entries. The last entry needs visual judgment.
    item = "step 4 a\nstep 900 none\nstep 4 b\nstep 20 none\nstep 4 down\nstep 20 none\n"
    _, log = session(rom, "step 40 none\n" + item * 13)
    results = re.findall(r"END: (\d+)/(\d+)", log)
    if len(results) != 13 or len(set(re.findall(r"BEGIN: (.+)", log))) != 13:
        raise ValueError(f"Incomplete mGBA suite run: {results}")
    return sum(int(p) for p, _ in results), sum(int(n) for _, n in results)


def roms(folder, expected, frames):
    passed = 0
    for name, reference in expected.items():
        screens, _ = session(folder / (name + ".gba"), f"step {frames} none\nscreen result.bmp\n")
        if screens == [reference]:
            passed += 1
        else:
            print(f"{name}: unexpected result screen {screens}", file=sys.stderr)
    return passed, len(expected)


def gba(folder):
    # "All tests passed" for the self-checking ROMs, plus the three PPU patterns.
    expected = {f"{name}/{name}": "b28635df6a4b7f7852f94a0e" for name in
                ("arm", "bios", "memory", "nes", "thumb", "unsafe")}
    for name in ("flash128", "flash64", "none", "sram"):
        expected["save/" + name] = "b28635df6a4b7f7852f94a0e"
    expected.update({"ppu/hello": "7abe96461d27289c82c2812b",
                     "ppu/shades": "5babbcbd837ad84b8df6eda9",
                     "ppu/stripes": "9c0d2349c9f5b2802cb2e90a"})
    return roms(folder, expected, 180)


def fuzz(folder):
    # Each supplied ROM stops on failure or displays "End of testing".
    names = ("ARM_Any", "ARM_DataProcessing", "FuzzARM", "THUMB_Any", "THUMB_DataProcessing")
    return roms(folder, dict.fromkeys(names, "035bcf75a60d1187b413d672"), 1600)


def armwrestler(rom):
    # Five successive ARM pages, then three separate Thumb menu entries.
    # Each reference screen was inspected for OK on every line.
    expected = ["02aae17eddf9d419fb79e130", "73c28012dded1df9b1d1a8b1",
                "795cec9c3f170d2c50e713f8", "13c40d088d7b697e07a14785",
                "93d9c254aa744047556fd285", "2f6015524449a40e08449245",
                "cf79d0972448d059ec2f79dc", "44d3dd59acaadcbbe1b5acf6"]
    actual = []
    for down in (0, 3, 4, 5):
        commands = "step 30 none\n" + "step 5 down\nstep 30 none\n" * down
        for page in range(1 if down else 5):
            commands += f"step 5 start\nstep 90 none\nscreen {page}.bmp\n"
        screens, _ = session(rom, commands)
        actual.extend(screens)
    return sum(a == b for a, b in zip(actual, expected)), len(expected)


if __name__ == "__main__":
    root = Path(sys.argv[1]).resolve()
    scores = {
        "SingleStepTests": vectors(),
        "mGBA": mgba(root / "mgba/suite.gba"),
        "gba-tests": gba(root / "gba"),
        "FuzzARM": fuzz(root / "fuzz"),
        "Armwrestler": armwrestler(root / "arm/armwrestler-gba-fixed.gba"),
    }
    print(json.dumps(scores, indent=2))
