"""Benchmark the suffix of a linear Zaza session at a recorded step boundary."""
import argparse
from pathlib import Path
import statistics
import subprocess
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rom", type=Path)
    parser.add_argument("replay", type=Path)
    parser.add_argument("--start-frame", type=int, required=True)
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--zaza", default="zig-out/bin/zaza-cli")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    lines = args.replay.read_text().splitlines()
    lead, window = [], []
    frame = 0
    for line in lines[2:-1]:
        fields = line.split()
        if len(fields) < 3 or fields[0] != "step":
            parser.error("the recording must contain only step commands")
        (lead if frame < args.start_frame else window).append(line)
        frame += int(fields[1])
        if lead and not window and frame > args.start_frame:
            parser.error("--start-frame must be a recorded step boundary")
    if not window or args.start_frame < 0:
        parser.error("select a start frame inside the recording")

    # The native verifier checks the boot inputs and expected final framebuffer.
    subprocess.run([args.zaza, "replay-session", args.rom, args.replay], check=True)
    with subprocess.Popen([args.zaza, "session", args.rom], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as proc:
        def run(commands, expected):
            proc.stdin.write("\n".join(commands) + "\n")
            proc.stdin.flush()
            for _ in commands:
                reply = proc.stdout.readline().strip()
                if not reply.startswith("ok "):
                    raise RuntimeError(f"session command failed: {reply!r}")
            if reply != f"ok {expected}":
                raise RuntimeError(f"expected frame {expected}, got {reply!r}")

        try:
            # Bound each request so long transcripts cannot fill both pipe buffers.
            def steps(commands, start):
                for i in range(0, len(commands), 64):
                    batch = commands[i:i + 64]
                    start += sum(int(cmd.split()[1]) for cmd in batch)
                    run(batch, start)

            steps(lead, 0)
            run(["checkpoint"], args.start_frame)
            times = []
            for _ in range(args.runs):
                run(["restore"], args.start_frame)
                start = time.perf_counter()
                steps(window, args.start_frame)
                times.append(time.perf_counter() - start)
        finally:
            proc.stdin.close()
    if proc.returncode:
        raise SystemExit(proc.returncode)
    count = frame - args.start_frame
    elapsed = statistics.median(times)
    print(f"{count} frames, {len(times)} runs, median {elapsed:.4f} s, "
          f"{count / elapsed:.0f} FPS")


if __name__ == "__main__":
    main()
