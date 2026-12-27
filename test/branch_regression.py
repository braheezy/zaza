"""Run through zig build bench-regression -Doptimize=ReleaseFast."""
import argparse
import json
import math
import os
from pathlib import Path
import platform
from statistics import median
import subprocess
import sys

# Phase digests cover all PCM and the final framebuffer, in branch order.
EXPECTED = {
    "bitmap_digest": "d450866432a8b1d248b227a4ab3017ba08694f22b24ea2bf297c140acac2b4b5",
    "sprites_digest": "516da0d1da4ce471c43b0a40a1c0ea865a074cd39e15fdcf901c1b3d173b1078",
    "blend_digest": "18df9883b6a6cbdc5098dd15b030e6c209493cdfd4ac388fbc4c581a805a6cfa",
    "digest": "2b113b619dc212151fe2a77114400f14b96308a41c0885ea3d568ab8af9f7c8b"
}
METRICS = ("emulated_s_per_s", "peak_rss_bytes", "bitmap_ms", "sprites_ms", "blend_ms")


def sample(binary, count):
    run = subprocess.run([binary, "--scale", str(count)], stderr=subprocess.PIPE, text=True)
    if run.returncode:
        sys.exit(f"{count} instances failed: {run.stderr}")
    fields = dict(item.split("=", 1) for item in run.stderr.split() if "=" in item)
    for key, expected in dict(EXPECTED, instances=str(count), verified="32",
                              distinct_frames="32", guest_frames="3840", optimize="ReleaseFast").items():
        if fields.get(key) != expected:
            sys.exit(f"{count} instances: expected {key}={expected}, got {fields.get(key)}")
    row = {key: float(fields[key]) for key in METRICS}
    if not all(math.isfinite(v) and v > 0 for v in row.values()):
        sys.exit(f"Invalid metrics: {row}")
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--instances", nargs="+", type=int, choices=range(1, 33),
                        default=[1, 2, 4, 8, 16, 32])
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--baseline", type=Path, help="compare against a previous JSON report")
    parser.add_argument("--output", type=Path, help="write samples and medians as JSON")
    parser.add_argument("--threshold", type=float, default=15, help="allowed regression in percent")
    args = parser.parse_args()
    counts = args.instances
    if args.runs < 1 or len(set(counts)) != len(counts) or not 0 <= args.threshold < 100:
        parser.error("Use positive runs, unique instance counts and a threshold in [0, 100)")
    host = [platform.system(), platform.machine(), os.cpu_count()]
    if sys.platform == "darwin":
        host.append(subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip())
    elif sys.platform.startswith("linux"):
        host.append(next((line.split(":")[-1].strip() for line in Path("/proc/cpuinfo").read_text().splitlines()
                          if line.startswith("model name")), platform.processor()))
    reference = None
    if args.baseline:
        if args.output and args.output.resolve() == args.baseline.resolve():
            parser.error("Choose a separate output file to preserve the baseline")
        baseline = json.loads(args.baseline.read_text())
        if baseline["host"] != host or baseline["digests"] != EXPECTED:
            parser.error("Baseline host or workload differs")
        reference = baseline["medians"]
        if any(str(n) not in reference for n in counts):
            parser.error("Baseline lacks a requested instance count")

    samples = {str(n): [] for n in counts}
    for i in range(args.runs):
        print(f"Pass {i + 1}/{args.runs}", flush=True)
        for n in (counts if i % 2 == 0 else reversed(counts)):
            samples[str(n)].append(sample(args.binary, n))

    medians = {}
    failures = []
    print("Workers   Speed(x)   RSS(MiB)  Bitmap(ms) Sprites(ms) Blend(ms)  Speed range(x)")
    for count, rows in samples.items():
        result = {k: median(row[k] for row in rows) for k in METRICS}
        medians[count] = result
        speeds = [row["emulated_s_per_s"] for row in rows]
        print(f"{count:>7} {result['emulated_s_per_s']:10.2f} {result['peak_rss_bytes']/2**20:10.2f}"
              f" {result['bitmap_ms']:11.2f} {result['sprites_ms']:11.2f} {result['blend_ms']:9.2f}"
              f"  {min(speeds):.2f}–{max(speeds):.2f}")
        if reference:
            for key, value in result.items():
                old = reference[count][key]
                delta = 100 * (value / old - 1)
                if (-delta if key == "emulated_s_per_s" else delta) > args.threshold:
                    failures.append(f"{count} workers {key}: {old:g} -> {value:g} ({delta:+.1f}%)")
    if args.output:
        report = dict(host=host, digests=EXPECTED, medians=medians, samples=samples)
        args.output.write_text(json.dumps(report, indent=2) + "\n")
    if failures:
        sys.exit("Regression threshold exceeded:\n" + "\n".join(failures))
    print("All output and replay checks passed.")


if __name__ == "__main__":
    main()
