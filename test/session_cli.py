"""Compare session step boundaries, including a STOP partway through scanout."""
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def stop_rom():
    # Start on line 126. Paint several red lines, sleep until A, then paint blue.
    words = [
        0xE59F003C, 0xE59F103C, 0xE1C010B0,  # KEYCNT = IRQ on A
        0xE59F0038, 0xE3A01A01, 0xE1C010B0,  # IE = keypad
        0xE3A00405, 0xE3A0101F, 0xE1C010B0,  # backdrop = red
        0xE3A02C04, 0xE2522001, 0x1AFFFFFD,  # delay 1024 iterations
        0xEF030000,                          # BIOS Stop
        0xE3A00405, 0xE3A01B1F, 0xE1C010B0,  # backdrop = blue
        0xEAFFFFFE,                          # B .
        0x04000132, 0x4001, 0x04000200,
    ]
    return struct.pack(f"<{len(words)}I", *words)


def session(cli, root, extra):
    commands = """checkpoint
step 3 none
polls
screen sleep.bmp
step 1 A
screen wake.bmp
restore
step 3 none
step 1 A
screen restored.bmp
step 60 none
screen final.bmp
quit
"""
    result = subprocess.run(
        [cli, "session", "stop.gba", "--record", "run.txt", *extra],
        cwd=root, input=commands, text=True, capture_output=True, timeout=15, check=True,
    )
    assert "error" not in result.stdout, result.stdout
    assert "ok 3 lag=3 polls=000" in result.stdout, result.stdout
    images = [(root / f"{name}.bmp").read_bytes() for name in ("sleep", "wake", "restored", "final")]
    assert images[1] == images[2] and images[0] != images[1] != images[3]
    assert b"\x00\x00\xff" * 240 in images[1] and b"\xff\x00\x00" * 240 in images[1]
    return result.stdout, images, (root / "run.txt").read_bytes()


def check_polls(cli, root, extra):
    # Poll once, then repeatedly read only KEYCNT. Holding A cannot create polls.
    words = [
        0xE59F0008,  # LDR r0, KEYINPUT address
        0xE1D010B0,  # LDRH r1, [r0]
        0xE1D020B2,  # LDRH r2, [r0, #2]
        0xEAFFFFFD,  # B back to KEYCNT
        0x04000130,
    ]
    (root / "poll.gba").write_bytes(struct.pack("<5I", *words))
    commands = """polls
step 3 none
polls
checkpoint
step 2 A
polls
restore
polls
step 1 none
polls
quit
"""
    run = subprocess.run(
        [cli, "session", "poll.gba", "--record", "poll.txt", *extra],
        cwd=root, input=commands, text=True, capture_output=True, timeout=15, check=True,
    )
    assert run.stdout.splitlines() == [
        "ok 0 lag=0 polls=-",
        "ok 3", "ok 3 lag=2 polls=100",
        "ok 3", "ok 5", "ok 5 lag=4 polls=00",
        "ok 3", "ok 3 lag=2 polls=-",
        "ok 4", "ok 4 lag=3 polls=0",
    ], run.stdout
    assert "polls" not in (root / "poll.txt").read_text()
    replay = subprocess.run(
        [cli, "replay-session", "poll.gba", "poll.txt"],
        cwd=root, text=True, capture_output=True, timeout=15, check=True,
    )
    assert replay.stdout == "ok 4\n", replay.stdout


cli = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as tmp:
    results = []
    for mode in ("full", "last"):
        root = Path(tmp) / mode
        root.mkdir()
        (root / "stop.gba").write_bytes(stop_rom())
        extra = [] if mode == "full" else ["--render=last"]
        check_polls(cli, root, extra)
        results.append(session(cli, root, extra))
    assert results[0] == results[1]
