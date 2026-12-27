"""Compare session step boundaries, including a STOP partway through scanout."""
import json
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import zlib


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


def wait_rom():
    # Cartridge entry starts on line 126. Wait until line zero of the next
    # frame, read KEYINPUT once, and use the result as the backdrop color.
    words = [
        0xE3A00404,  # MOV r0, #0x04000000
        0xE1D010B6,  # LDRH r1, [r0, #6] (VCOUNT)
        0xE3510000,  # CMP r1, #0
        0x1AFFFFFC,  # BNE back to VCOUNT
        0xE2800E13,  # ADD r0, r0, #0x130
        0xE1D010B0,  # LDRH r1, [r0]
        0xE3A00405, 0xE1C010B0,  # backdrop = r1
        0xE3A00402, 0xE1C010B2,  # EWRAM[2:4] = r1
        0xE3A00403, 0xE1C010B0,  # IWRAM[0:2] = r1
        0xEAFFFFFE,
    ]
    return struct.pack(f"<{len(words)}I", *words)


def check_movie(cli, root, extra):
    def run(*args, commands=None, fail=False):
        result = subprocess.run([cli, *args], cwd=root, input=commands, text=True,
                                capture_output=True, timeout=30)
        assert bool(result.returncode) == fail, (args, result.stdout, result.stderr)
        return result.stderr if fail else result.stdout

    # Restore a sibling with the same length, overwrite a slot, then drop it.
    commands = """checkpoint
step 2 Right A
checkpoint chosen
restore
step 2 Left
checkpoint other
restore chosen
step 58 none
checkpoint chosen
restore other
drop other
step 60 B
restore chosen
drop chosen
step 1 Start
quit
"""
    assert "error" not in run("session", "wait.gba", "--record", "history.txt", *extra, commands=commands)
    export = ("export-movie", "wait.gba", "history.txt", "route.movie")
    assert run(*export) == "ok 61\n"
    run(*export, fail=True)
    movie = (root / "route.movie").read_bytes()
    rows = movie.splitlines()
    assert rows[2] == b"frames 61"
    assert rows[4:64] == [b"011"] * 2 + [b"000"] * 58
    assert rows[65] == b"008"
    assert run("verify-movie", "wait.gba", "route.movie") == "ok 61\n"
    assert run("--threaded-video", "verify-movie", "wait.gba", "route.movie") == "ok 61\n"
    for data, message in [
        (movie.replace(b"011\n", b"020\n"), "mismatch at frame 60"),
        (movie.replace(b"check 61 ", b"check 61 f"), "mismatch at frame 61"),
        (movie.replace(b"011\n", b"fff\n"), "Overflow"),
        (movie[:movie.index(b"check 60")], "IncompleteMovie"),
        (movie + b"000\n", "TrailingMovieData"),
    ]:
        (root / "bad.movie").write_bytes(data)
        error = run("verify-movie", "wait.gba", "bad.movie", fail=True)
        assert message in error, error
    assert "TranscriptStartMismatch" in run("verify-movie", "stop.gba", "route.movie", fail=True)
    assert movie == Path(__file__).with_name("wait.movie").read_bytes()
    assert "error" not in run("--boot", "session", "wait.gba", "--record", "boot.txt",
                              commands="step 1 none\nquit\n")
    assert run("--boot", "export-movie", "wait.gba", "boot.txt", "boot.movie") == "ok 1\n"
    assert run("--boot", "verify-movie", "wait.gba", "boot.movie") == "ok 1\n"
    assert "TranscriptStartMismatch" in run("verify-movie", "wait.gba", "boot.movie", fail=True)


def check_until_poll(cli, root, extra):
    commands = """run-until unknown 1
run-until input-polled 0
run-until input-polled 3 A A
checkpoint
run-until input-polled 10 Right A
polls
screen early.bmp
run-until input-polled 3
polls
restore
run-until input-polled 1
run-until input-polled 1 Right A
polls
screen boundary.bmp
quit
"""
    run = subprocess.run(
        [cli, "session", "wait.gba", "--record", "wait.txt", *extra],
        cwd=root, input=commands, text=True, capture_output=True, timeout=15, check=True,
    )
    assert run.stdout.splitlines() == [
        "error UnknownEvent", "error InvalidFrameCount", "error DuplicateButton",
        "ok 0", "ok 2 elapsed=2 reason=input-polled", "ok 2 lag=1 polls=01",
        "ok 2", "ok 5 elapsed=3 reason=limit", "ok 5 lag=4 polls=000",
        "ok 0", "ok 1 elapsed=1 reason=limit", "ok 2 elapsed=1 reason=input-polled",
        "ok 2 lag=1 polls=1", "ok 2",
    ], run.stdout
    assert (root / "wait.txt").read_text().splitlines()[2:-1] == [
        "checkpoint", "step 2 Right A", "step 3 none", "restore", "step 1 none", "step 1 Right A",
    ]
    subprocess.run(
        [cli, "replay-session", "wait.gba", "wait.txt", "replay.bmp"],
        cwd=root, capture_output=True, timeout=15, check=True,
    )
    assert (root / "early.bmp").read_bytes() == (root / "boundary.bmp").read_bytes() == (root / "replay.bmp").read_bytes()


def check_screen_waits(cli, root, extra):
    # The first unchanged frame must not count toward stability after the
    # backdrop changes on frame two. Retry from the original screen as well.
    commands = """run-until screen-stable 5 stable=0
run-until screen-stable 5 stable=oops
checkpoint
run-until screen-stable 10 Right A
polls
screen settled.bmp
run-until screen-changed 2
run-until screen-stable 1 stable=2
restore
run-until screen-changed 2 Right A
screen changed.bmp
run-until screen-stable 9 stable=2
quit
"""
    run = subprocess.run(
        [cli, "session", "wait.gba", "--record", "screens.txt", *extra],
        cwd=root, input=commands, text=True, capture_output=True, timeout=15, check=True,
    )
    assert run.stdout.splitlines() == [
        "error InvalidStableCount", "error InvalidStableCount", "ok 0",
        "ok 5 elapsed=5 reason=screen-stable", "ok 5 lag=4 polls=01000", "ok 5",
        "ok 7 elapsed=2 reason=limit", "ok 8 elapsed=1 reason=limit", "ok 0",
        "ok 2 elapsed=2 reason=screen-changed", "ok 2",
        "ok 4 elapsed=2 reason=screen-stable",
    ], run.stdout
    assert (root / "screens.txt").read_text().splitlines()[2:-1] == [
        "checkpoint", "step 5 Right A", "step 2 none", "step 1 none",
        "restore", "step 2 Right A", "step 2 none",
    ]
    subprocess.run(
        [cli, "replay-session", "wait.gba", "screens.txt", "settled-replay.bmp"],
        cwd=root, capture_output=True, timeout=15, check=True,
    )
    settled = (root / "settled.bmp").read_bytes()
    assert settled == (root / "changed.bmp").read_bytes() == (root / "settled-replay.bmp").read_bytes()


def check_memory(cli, root, extra):
    commands = """memory 0x04000130
memory 0x0203ffff bytes=2
memory 03000000 bytes=0
memory 03008000
run-until memory-changed 02040000 3
memory 02000000 bytes=4
checkpoint
run-until memory-changed 0x02000000 bytes=4 10 Right A
memory 02000000 bytes=4
memory 03000000
polls
run-until memory-changed 03000000 2
restore
memory 03000000 bytes=2
run-until memory-changed 03000001 2
memory 03000000 bytes=2
polls
quit
"""
    run = subprocess.run(
        [cli, "session", "wait.gba", "--record", "memory.txt", *extra],
        cwd=root, input=commands, text=True, capture_output=True, timeout=15, check=True,
    )
    # KEYINPUT is active low. Right+A gives 0x03ee, released gives 0x03ff.
    assert run.stdout.splitlines() == [
        *["error InvalidMemoryRange"] * 5,
        "ok 0 data=00000000", "ok 0",
        "ok 2 elapsed=2 reason=memory-changed",
        "ok 2 data=0000ee03", "ok 2 data=ee", "ok 2 lag=1 polls=01",
        "ok 4 elapsed=2 reason=limit", "ok 0", "ok 0 data=0000",
        "ok 2 elapsed=2 reason=memory-changed", "ok 2 data=ff03", "ok 2 lag=1 polls=01",
    ], run.stdout
    assert (root / "memory.txt").read_text().splitlines()[2:-1] == [
        "checkpoint", "step 2 Right A", "step 2 none", "restore", "step 2 none",
    ]
    replay = subprocess.run(
        [cli, "replay-session", "wait.gba", "memory.txt"],
        cwd=root, text=True, capture_output=True, timeout=15, check=True,
    )
    assert replay.stdout == "ok 2\n", replay.stdout


def check_memory_search(cli, root, extra):
    commands = """memory-search changed
memory-search start
memory-search list 294910
checkpoint
step 2 Right A
memory-search changed
memory-search start u64
memory-search equal 256
restore
step 2 none
memory-search increased
memory-search equal 0xff
polls
restore
memory-search decreased
memory-search unchanged
memory-search start u16
step 2 Right A
memory-search changed
memory-search start u32
memory-search equal 0x03ee0000
memory-search changed
memory-search list
quit
"""
    run = subprocess.run(
        [cli, "session", "wait.gba", "--record", "search.txt", *extra],
        cwd=root, input=commands, text=True, capture_output=True, timeout=15, check=True,
    )
    lines = run.stdout.splitlines()
    assert lines[:2] == ["error NoMemorySearch", "ok 0 count=294912"], lines
    assert lines[2].startswith("ok 0 count=294912 0x03007ffe=") and " 0x03007fff=" in lines[2]
    assert lines[3:] == [
        "ok 0", "ok 2",
        "ok 2 count=4 0x02000002=0->238 0x02000003=0->3 0x03000000=0->238 0x03000001=0->3",
        "error InvalidSearchWidth", "error ValueOutOfRange", "ok 0", "ok 2",
        "ok 2 count=2 0x02000002=238->255 0x03000000=238->255",
        "ok 2 count=2 0x02000002=255->255 0x03000000=255->255",
        "ok 2 lag=1 polls=01", "ok 0",
        "ok 0 count=2 0x02000002=255->0 0x03000000=255->0",
        "ok 0 count=2 0x02000002=0->0 0x03000000=0->0",
        "ok 0 count=147456", "ok 2",
        "ok 2 count=2 0x02000002=0->1006 0x03000000=0->1006",
        "ok 2 count=73728", "ok 2 count=1 0x02000000=65929216->65929216",
        "ok 2 count=0", "ok 2 count=0",
    ], lines
    assert (root / "search.txt").read_text().splitlines()[2:-1] == [
        "checkpoint", "step 2 Right A", "restore", "step 2 none", "restore", "step 2 Right A",
    ]


def check_branches(cli, root, extra):
    def session(commands, *args):
        return subprocess.run(
            [cli, "session", "wait.gba", *extra, *args], cwd=root, input=commands,
            text=True, capture_output=True, timeout=15, check=True,
        ).stdout.splitlines()

    first = session("""checkpoints
checkpoint
checkpoint start
step 2 Right A
checkpoint right
restore start
step 2 none
checkpoint idle
step 1 none
checkpoints
quit
""", "--record", "branches.txt")
    assert first == [
        "ok 0 count=0", "ok 0", "ok 0", "ok 2", "ok 2", "ok 0", "ok 2", "ok 2",
        "ok 3", "ok 3 count=4 -=0 start=0 right=2 idle=2",
    ], first
    original = (root / "branches.txt").read_bytes()
    second = session("""polls
checkpoints
restore right
memory 03000000
polls
memory-search start
restore idle
memory-search increased
checkpoint bad name
restore missing
drop start
restore start
checkpoint idle
restore
checkpoint idle
checkpoints
restore right
step 2 none
quit
""", "--resume", "branches.txt", "--record", "continued.txt")
    assert second == [
        "ok 3 lag=2 polls=-", "ok 3 count=4 -=0 start=0 right=2 idle=2",
        "ok 2", "ok 2 data=ee", "ok 2 lag=1 polls=-", "ok 2 count=294912", "ok 2",
        "ok 2 count=2 0x02000002=238->255 0x03000000=238->255",
        "error InvalidCheckpointName", "error NoCheckpoint", "ok 2", "error NoCheckpoint",
        "ok 2", "ok 0", "ok 0", "ok 0 count=3 -=0 right=2 idle=0", "ok 2", "ok 4",
    ], second
    assert (root / "branches.txt").read_bytes() == original
    assert session("checkpoints\nrestore idle\nrestore right\n", "--resume", "continued.txt") == [
        "ok 4 count=3 -=0 right=2 idle=0", "ok 0", "ok 2",
    ]
    replay = subprocess.run(
        [cli, "replay-session", "wait.gba", "continued.txt"], cwd=root,
        text=True, capture_output=True, timeout=15, check=True,
    )
    assert replay.stdout == "ok 4\n", replay.stdout
    (root / "broken.txt").write_bytes(original.replace(b"end 3 ", b"end 9 "))
    failed = subprocess.run(
        [cli, "session", "wait.gba", "--resume", "broken.txt", "--record", "invalid.txt"],
        cwd=root, input="step 1 none\n", text=True, capture_output=True, timeout=15,
    )
    assert failed.returncode and "TranscriptResultMismatch" in failed.stderr, failed
    assert not failed.stdout and not (root / "invalid.txt").exists()


def check_explore(cli, root, extra):
    commands = """checkpoint start
step 1 none
memory-search start
screen before.bmp
explore 2 none | 1 Right A, 2 none | 1 Right A, 2 none
candidate 1 memory 03000000 bytes=2
candidate 2 memory 03000000 bytes=2
candidate 2 screen preview.bmp
candidate 2 step 1 none
explore 1 A | 0 B
commit 0
commit 4
screen after.bmp
polls
memory-search changed
checkpoints
checkpoint base
commit 2
polls
memory 03000000 bytes=2
screen chosen.bmp
commit 1
restore base
explore 1 A | 1 B
step 1 none
commit 1
restore start
explore 2 none | 2 Right A
commit 2
quit
"""
    run = subprocess.run(
        [cli, "session", "wait.gba", "--record", "explore.txt", *extra],
        cwd=root, input=commands, text=True, capture_output=True, timeout=15, check=True,
    )
    lines = run.stdout.splitlines()
    assert lines[:4] == ["ok 0", "ok 1", "ok 1 count=294912", "ok 1"], lines
    summary = re.fullmatch(
        r"ok 1 count=3 id=1 elapsed=2 lag=1 ram=4 screen=([0-9a-f]{16})"
        r" id=2 elapsed=3 lag=2 ram=4 screen=([0-9a-f]{16})"
        r" id=3 elapsed=3 lag=2 ram=4 screen=([0-9a-f]{16})", lines[4],
    )
    assert summary and summary[1] != summary[2] == summary[3], lines
    assert lines[5:21] == [
        "ok 3 data=ff03", "ok 4 data=ee03", "ok 4", "error InvalidCandidateQuery",
        "error InvalidFrameCount", "error InvalidCandidate", "error InvalidCandidate",
        "ok 1", "ok 1 lag=1 polls=0", "ok 1 count=0", "ok 1 count=1 start=0",
        "ok 1", "ok 4", "ok 4 lag=3 polls=00", "ok 4 data=ee03", "ok 4",
    ], lines
    assert lines[21:23] == ["error InvalidCandidate", "ok 1"], lines
    assert lines[23].startswith("ok 1 count=2 ") and lines[27].startswith("ok 0 count=2 "), lines
    assert lines[24:27] == ["ok 2", "error InvalidCandidate", "ok 0"] and lines[28:] == ["ok 2"], lines
    assert (root / "before.bmp").read_bytes() == (root / "after.bmp").read_bytes()
    assert (root / "preview.bmp").read_bytes() == (root / "chosen.bmp").read_bytes()
    assert (root / "explore.txt").read_text().splitlines()[2:-1] == [
        "checkpoint start", "step 1 none", "checkpoint base", "step 1 Right A", "step 2 none",
        "restore base", "step 1 none", "restore start", "step 2 Right A",
    ]
    subprocess.run(
        [cli, "replay-session", "wait.gba", "explore.txt", "explore-replay.bmp"],
        cwd=root, capture_output=True, timeout=15, check=True,
    )
    assert (root / "chosen.bmp").read_bytes() == (root / "explore-replay.bmp").read_bytes()


def png_rows(path):
    # Zaza's RGB encoder writes unfiltered scanlines in one IDAT chunk.
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n" and data[37:41] == b"IDAT"
    width, height = struct.unpack_from(">II", data, 16)
    stride = 1 + width * 3
    raw = zlib.decompress(data[41:])
    assert len(raw) == height * stride and not any(raw[::stride])
    return [raw[i + 1:i + stride] for i in range(0, len(raw), stride)]


def check_sheet(cli, root, extra):
    commands = """sheet empty.png
screen base.png
explore 1 none | 2 Right A
candidate 1 screen still.png
candidate 2 screen moved.png
sheet
sheet bad.bmp
sheet comparison.png
sheet --diff comparison.png
sheet --diff changes.png
screen unchanged.png
polls
commit 2
sheet expired.png
screen adopted.png
quit
"""
    run = subprocess.run(
        [cli, "session", "wait.gba", "--record", "sheet.txt", *extra],
        cwd=root, input=commands, text=True, capture_output=True, timeout=15, check=True,
    )
    lines = run.stdout.splitlines()
    assert lines[:2] == ["error NoCandidates", "ok 0"] and lines[2].startswith("ok 0 count=2 "), lines
    assert lines[3:] == [
        "ok 1", "ok 2", "error MissingOutputPath", "error ExpectedPng", "ok 0",
        "error PathAlreadyExists", "ok 0", "ok 0", "ok 0 lag=0 polls=-",
        "ok 2", "error NoCandidates", "ok 2",
    ], lines
    assert (root / "sheet.txt").read_text().splitlines()[2:-1] == ["step 2 Right A"]
    assert png_rows(root / "unchanged.png") == png_rows(root / "base.png")
    assert png_rows(root / "adopted.png") == png_rows(root / "moved.png")
    plain = png_rows(root / "comparison.png")
    diff = png_rows(root / "changes.png")
    assert len(plain) == len(diff) == 392 and len(plain[0]) == len(diff[0]) == 504 * 3

    def panel(rows, x, y):
        return b"".join(row[x * 3:(x + 240) * 3] for row in rows[y:y + 160])

    for x, y, name in [(8, 32, "base"), (256, 32, "still"), (8, 224, "moved")]:
        assert panel(plain, x, y) == b"".join(png_rows(root / f"{name}.png"))
    assert panel(diff, 8, 32) == panel(plain, 8, 32)
    assert panel(diff, 256, 32) == bytes(c // 3 for c in panel(plain, 256, 32))
    assert panel(diff, 8, 224) != panel(plain, 8, 224)
    assert len(set(panel(plain, 256, 224)[::3])) == 1  # Empty fourth cell.


def check_keyframes(cli, root, extra):
    # Switch the backdrop at VCOUNT 161 and wait for line zero after each
    # switch. Frames 2-4 are red, green, blue. Frame 5 returns to black.
    words = [0xE3A00404, 0xE3A02405]
    for color in (0xE3A0101F, 0xE3A01E3E, 0xE3A01B1F, 0xE3A01000):
        words.extend([
            0xE1D030B6, 0xE35300A1, 0x1AFFFFFC,
            color, 0xE1C210B0,
            0xE1D030B6, 0xE3530000, 0x1AFFFFFC,
        ])
    words.append(0xEAFFFFFE)
    (root / "flash.gba").write_bytes(struct.pack(f"<{len(words)}I", *words))
    commands = """checkpoint
keyframes missing.png
step 7 keyframes=0 none
step 7 keyframes=8 A
keyframes history.png
keyframes --diff history.png
keyframes --diff flash-diff.png
polls
restore
keyframes stale.png
step 7 keyframes=3 A
keyframes short.png
restore
run-until screen-stable 10 stable=2 keyframes=6
keyframes wait-frames.png
step 1 none
keyframes stale.png
quit
"""
    run = subprocess.run(
        [cli, "session", "flash.gba", "--record", "flash.txt", *extra],
        cwd=root, input=commands, text=True, capture_output=True, timeout=15, check=True,
    )
    lines = run.stdout.splitlines()
    assert lines[:10] == [
        "ok 0", "error NoKeyframes", "error InvalidKeyframeCount",
        "ok 7 elapsed=7 reason=step", "ok 7 frames=0,2,3,4,7", "error PathAlreadyExists",
        "ok 7 frames=0,2,3,4,7", "ok 7 lag=7 polls=0000000", "ok 0", "error NoKeyframes",
    ], lines
    assert lines[10] == "ok 7 elapsed=7 reason=step" and re.fullmatch(r"ok 7 frames=0,[234],7", lines[11]), lines
    assert lines[12:] == [
        "ok 0", "ok 7 elapsed=7 reason=screen-stable", "ok 7 frames=0,2,3,4,7",
        "ok 8", "error NoKeyframes",
    ], lines
    assert (root / "flash.txt").read_text().splitlines()[2:-1] == [
        "checkpoint", "step 7 A", "restore", "step 7 A", "restore", "step 7 none", "step 1 none",
    ]
    reference = "screen ref0.png\n" + "".join(f"step 1 A\nscreen ref{i}.png\n" for i in range(1, 8))
    subprocess.run(
        [cli, "session", "flash.gba"], cwd=root, input=reference, text=True,
        capture_output=True, timeout=15, check=True,
    )
    rows = png_rows(root / "history.png")
    assert rows == png_rows(root / "wait-frames.png") != png_rows(root / "flash-diff.png")
    for i, frame in enumerate((0, 2, 3, 4, 7)):
        x, y = 8 + (i % 3) * 248, 32 + (i // 3) * 192
        assert [row[x * 3:(x + 240) * 3] for row in rows[y:y + 160]] == png_rows(root / f"ref{frame}.png")
    assert png_rows(root / "ref0.png") == png_rows(root / "ref7.png")


def check_actions(cli, root, extra):
    commands = """actions
define tap 1 none, 3 Right A
define route @tap:2*2, 1 none
actions
checkpoint fork
act 2 B, @missing
act @tap*0
act @tap:5
act @route*4097
define tap @unknown
polls
explore @tap | @tap:2 | @route
define tap 1 B
undefine tap
candidate 2 memory 03000000 bytes=2
commit 2
polls
restore fork
act @route
memory 03000000 bytes=2
polls
define route @route:3
actions
act @route, 1 none*2
undefine route
act @route
actions
quit
"""
    run = subprocess.run(
        [cli, "session", "wait.gba", "--record", "actions.txt", *extra],
        cwd=root, input=commands, text=True, capture_output=True, timeout=15, check=True,
    )
    lines = run.stdout.splitlines()
    assert lines[:11] == [
        "ok 0 count=0", "ok 0", "ok 0", "ok 0 count=2 tap=4 route=5", "ok 0",
        "error UnknownAction", "error InvalidRepeat", "error InvalidActionLength",
        "error ActionTooLong", "error UnknownAction", "ok 0 lag=0 polls=-",
    ], lines
    assert re.findall(r"id=(\d+) elapsed=(\d+)", lines[11]) == [("1", "4"), ("2", "2"), ("3", "5")], lines
    assert len(set(re.findall(r"screen=(\w+)", lines[11]))) == 1, lines
    assert lines[12:] == [
        "ok 0", "ok 0", "ok 2 data=ee03", "ok 2", "ok 2 lag=1 polls=1",
        "ok 0", "ok 5", "ok 5 data=ee03", "ok 5 lag=4 polls=0",
        "ok 5", "ok 5 count=1 route=3", "ok 10", "ok 10", "error UnknownAction", "ok 10 count=0",
    ], lines
    tap = ["step 1 none", "step 1 Right A"]
    assert (root / "actions.txt").read_text().splitlines()[2:-1] == [
        "checkpoint fork", *tap, "restore fork", *tap, *tap, "step 1 none",
        *tap, "step 1 none", "step 1 none", "step 1 none",
    ]
    replay = subprocess.run(
        [cli, "replay-session", "wait.gba", "actions.txt"],
        cwd=root, text=True, capture_output=True, timeout=15, check=True,
    )
    assert replay.stdout == "ok 10\n", replay.stdout


def check_graphics(cli, root, extra):
    # A wide BG0 map and one 8x8 object wrapping across the top left.
    # On frame two, move the sprite and change the first tile in block 1.
    words = [
        0xE3A00404, 0xE3A01C11, 0xE1C010B0,  # DISPCNT = BG0 + OBJ
        0xE3A01901, 0xE1C010B8,              # BG0CNT = 64x32
        0xE3A02407, 0xE3A01C02, 0xE3A0307F,
        0xE1E210B8, 0xE2533001, 0x1AFFFFFC,  # disable OBJ 1..127
        0xE3A02407, 0xE3A010FC, 0xE1C210B0,  # y = -4
        0xE3A01C02, 0xE2411001, 0xE1C210B2,  # x = -1
        0xE3A01007, 0xE1C210B4,              # tile 7
        0xE1D030B6, 0xE3530000, 0x1AFFFFFC,  # wait for line zero
        0xE2803E13, 0xE1D310B0, 0xE2011001,  # KEYINPUT & 1
        0xE2811008, 0xE1C011B0, 0xE1C210B2,  # scroll and sprite x
        0xE3A03406, 0xE2833B02, 0xE1C310B0,  # VRAM + 0x800
        0xEAFFFFFE,
    ]
    (root / "graphics.gba").write_bytes(struct.pack(f"<{len(words)}I", *words))
    commands = """graphics tiles 0
graphics tiles 4
step 1 none
checkpoint base
graphics
graphics tiles 0 offset=32
explore 1 A | 1 none
candidate 1 graphics
candidate 2 graphics diff 0
graphics diff 0 from=base
graphics diff 0
polls
commit 1
graphics diff 0 from=base
graphics tiles 0 offset=32
polls
restore base
graphics
quit
"""
    run = subprocess.run(
        [cli, "session", "graphics.gba", "--record", "graphics.txt", *extra],
        cwd=root, input=commands, text=True, capture_output=True, timeout=15, check=True,
    )
    lines = run.stdout.splitlines()
    assert lines[:4] == ["error NoTilemap", "error InvalidLayer", "ok 1", "ok 1"], lines

    def observation(index, frame):
        prefix = f"ok {frame} "
        assert lines[index].startswith(prefix), lines[index]
        return json.loads(lines[index][len(prefix):])

    base = observation(4, 1)
    bg = base["backgrounds"][0]
    assert base["mode"] == 0 and not base["forced_blank"]
    assert (bg["width_tiles"], bg["height_tiles"], bg["scroll_x"], bg["scroll_y"]) == (64, 32, 0, 0)
    assert len(base["sprites"]) == 1, base
    obj = base["sprites"][0]
    assert (obj["id"], obj["x"], obj["y"], obj["tile"], obj["width"], obj["height"]) == (0, -1, -4, 7, 8, 8)
    page = observation(5, 1)
    assert page["count"] == 2048 and page["next"] == 64 and len(page["cells"]) == 32
    assert page["cells"][0] == {"x": 32, "y": 0, "entry": 0, "tile": 0}
    future = observation(7, 2)
    assert future["sprites"][0]["x"] == future["backgrounds"][0]["scroll_x"] == 8
    assert observation(8, 2)["cells"] == [{"x": 32, "y": 0, "entry": 9, "before": 0, "tile": 9}]
    assert observation(9, 1)["cells"] == []
    assert lines[10:13] == ["error NoCheckpoint", "ok 1 lag=1 polls=0", "ok 2"]
    assert observation(13, 2)["cells"] == [{"x": 32, "y": 0, "entry": 8, "before": 0, "tile": 8}]
    assert observation(14, 2)["cells"][0]["tile"] == 8
    assert lines[15:17] == ["ok 2 lag=1 polls=1", "ok 1"] and observation(17, 1) == base
    assert (root / "graphics.txt").read_text().splitlines()[2:-1] == [
        "step 1 none", "checkpoint base", "step 1 A", "restore base",
    ]


def check_graphics_modes(cli, root, extra):
    # BG2, negative affine X reference and an 8-bit tile index.
    for mode in (2, 3):
        words = [
            0xE3A00404, 0xE3A01B01, 0xE2811000 + mode, 0xE1C010B0,
            0xE3E010FF, 0xE5801028,  # BG2X = -256
            0xE3A02406, 0xE3A010AB, 0xE1C210B0,
            0xEAFFFFFE,
        ]
        (root / "mode.gba").write_bytes(struct.pack(f"<{len(words)}I", *words))
        run = subprocess.run(
            [cli, "session", "mode.gba", *extra], cwd=root, text=True,
            input="step 1 none\ngraphics\ngraphics tiles 2\nquit\n",
            capture_output=True, timeout=15, check=True,
        )
        lines = run.stdout.splitlines()
        data = json.loads(lines[1].removeprefix("ok 1 "))
        bg, = data["backgrounds"]
        assert bg["id"] == 2 and bg["ref_x_256"] == -256 and data["mode"] == mode
        if mode == 2:
            page = json.loads(lines[2].removeprefix("ok 1 "))
            assert bg["kind"] == "affine" and page["count"] == 256
            assert [cell["tile"] for cell in page["cells"][:2]] == [171, 0]
        else:
            assert bg["kind"] == "bitmap" and lines[2] == "error NoTilemap"


def check_map(cli, root, extra):
    def session(commands, *options, rom="wait.gba"):
        run = subprocess.run(
            [cli, "session", rom, *extra, *options], cwd=root, input=commands,
            text=True, capture_output=True, timeout=15, check=True,
        )
        return run.stdout.splitlines()

    lines = session("""checkpoint fork
map mark town -1 0 West gate
map note town -1 0 Hold Right for 2 frames
explore 2 Right A | 2 none
candidate 1 map path town -1 0 east open
candidate 2 map path town -1 0 north blocked
candidate 1 map save denied.json
commit 1
map mark town 0 0 Station
map path town 0 0 south open
map path town 0 0 west open
map mark cave 0 0 Entrance
restore fork
map show town -1 0
map route town -1 0 0 1
map route town 0 1 -1 0
map route town -1 0 -1 -1
map show town -1 0 1
polls
map save routes.json
map save routes.json
quit
""", "--record", "map.txt")
    assert lines[4:8] == ['ok 2 {"count":3}', 'ok 2 {"count":4}', "error InvalidCandidateQuery", "ok 2"], lines
    assert not (root / "denied.json").exists()
    entries = json.loads(lines[13].removeprefix("ok 0 "))["entries"]
    assert [e["value"] for e in entries] == ["West gate", "Hold Right for 2 frames", "open", "blocked"]
    assert "candidate" not in entries[0]["origin"]
    for i, fingerprint in enumerate(re.findall(r"screen=(\w+)", lines[3]), 1):
        assert entries[i + 1]["origin"] == {"frame": 2, "candidate": i, "screen": fingerprint}
    assert lines[14:17] == ['ok 0 {"steps":["east","south"]}', "error NoKnownRoute", "error NoKnownRoute"]
    assert len(json.loads(lines[17].removeprefix("ok 0 "))["entries"]) == 7
    assert lines[18:] == ["ok 0 lag=0 polls=-", 'ok 0 {"count":8}', "error PathAlreadyExists"]
    assert (root / "map.txt").read_text().splitlines()[2:-1] == [
        "checkpoint fork", "step 2 Right A", "restore fork",
    ]
    data = json.loads((root / "routes.json").read_text())
    data["entries"].append(data["entries"][0])
    (root / "duplicate.json").write_text(json.dumps(data))
    lines = session("""map load routes.json
map route town -1 0 0 1
map path town -1 0 east blocked
map path town -1 0 north maybe
map forget town -1 0 note
map load duplicate.json
map route town -1 0 0 1
map show town -1 0
map show cave
map route town -1 0 -1 0
quit
""")
    assert lines[:7] == [
        'ok 0 {"count":8}', 'ok 0 {"steps":["east","south"]}', 'ok 0 {"count":8}',
        "error InvalidPathStatus", 'ok 0 {"count":7}', "error DuplicateMapEntry", "error NoKnownRoute",
    ], lines
    assert [e["kind"] for e in json.loads(lines[7][5:])["entries"]] == ["mark", "east", "north"]
    assert json.loads(lines[8][5:])["entries"][0]["value"] == "Entrance"
    assert lines[9] == 'ok 0 {"steps":[]}'
    assert session("map load routes.json\n", rom="stop.gba") == ["error MapRomMismatch"]


def check_movement(cli, root, extra):
    # The player starts at (10,12). Up is blocked. A common scroll offset
    # of 80 pixels should cancel out against the idle trial.
    words = [
        0xE3A00404, 0xE3A01C01, 0xE1C010B0,  # enable BG0
        0xE1D030B6, 0xE3530000, 0x1AFFFFFC,  # wait for frame 2
        0xE2803E13, 0xE1D310B0,              # read KEYINPUT
        0xE3A0200A, 0xE3A0300C,              # x and y
        0xE3110010, 0x02822001,              # Right
        0xE3110020, 0x02422001,              # Left
        0xE3110080, 0x02833001,              # Down
        0xE3A04402, 0xE1C420B0, 0xE1C430B2,  # EWRAM x,y
        0xE1A02182, 0xE1A03183,              # convert to pixels
        0xE1C021B0, 0xE1C031B2,              # BG0 scroll
        0xE3A04405, 0xE1C420B0,              # backdrop from x
        0xEAFFFFFE,
    ]
    (root / "movement.gba").write_bytes(struct.pack(f"<{len(words)}I", *words))
    commands = """step 1 none
checkpoint fork
probe movement 0
probe movement 1 release=2
polls
candidate 5 memory 02000000 bytes=4
sheet directions.png
commit 5
polls
screen east.png
restore fork
define east 1 Right, 2 none
act @east
memory 02000000 bytes=4
quit
"""
    run = subprocess.run(
        [cli, "session", "movement.gba", "--record", "moves.txt", "--watch", "live.png", *extra],
        cwd=root, input=commands, text=True, capture_output=True, timeout=20, check=True,
    )
    lines = run.stdout.splitlines()
    assert lines[:3] == ["ok 1", "ok 1", "error InvalidFrameCount"], lines
    probe = json.loads(lines[3].removeprefix("ok 1 "))
    assert probe["idle"] == 1 and probe["elapsed"] == 3
    assert probe["directions"][0] == {"id": 2, "direction": "Up", "signals": [], "possible_block": True}
    for i, direction in enumerate(("Down", "Left", "Right"), 3):
        report = probe["directions"][i - 2]
        assert report["id"] == i and report["direction"] == direction and not report["possible_block"]
        assert report["signals"] == [{"source": "scroll", "id": 0, "motion": {
            "first": 1, "last_change": 1, "pixels": 8, "peak": 8,
        }}], report
    assert {"axis": "x", "address": "02000000", "bytes": 2, "idle": 10, "minus": 9, "plus": 11} in probe["coordinates"]
    assert lines[4:] == [
        "ok 1 lag=1 polls=0", "ok 4 data=0b000c00", "ok 1", "ok 4", "ok 4 lag=3 polls=00",
        "ok 4", "ok 1", "ok 1", "ok 4", "ok 4 data=0b000c00",
    ], lines
    assert (root / "moves.txt").read_text().splitlines()[2:-1] == [
        "step 1 none", "checkpoint fork", "step 1 Right", "step 2 none", "restore fork",
        "step 1 Right", "step 2 none",
    ]
    assert png_rows(root / "live.png") == png_rows(root / "east.png")
    subprocess.run(
        [cli, "session", "movement.gba", "--watch", "preview.png", *extra],
        cwd=root, input="step 1 none\nscreen start.png\nprobe movement 1\nquit\n",
        text=True, capture_output=True, timeout=15, check=True,
    )
    assert png_rows(root / "preview.png") == png_rows(root / "start.png") != png_rows(root / "east.png")
    refused = subprocess.run(
        [cli, "session", "movement.gba", "--watch", "live.png", *extra],
        cwd=root, input="quit\n", text=True, capture_output=True, timeout=15,
    )
    assert refused.returncode and png_rows(root / "live.png") == png_rows(root / "east.png")


cli = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as tmp:
    results = []
    for mode in ("full", "last"):
        root = Path(tmp) / mode
        root.mkdir()
        (root / "stop.gba").write_bytes(stop_rom())
        extra = [] if mode == "full" else ["--render=last"]
        check_polls(cli, root, extra)
        (root / "wait.gba").write_bytes(wait_rom())
        check_movie(cli, root, extra)
        check_until_poll(cli, root, extra)
        check_screen_waits(cli, root, extra)
        check_memory(cli, root, extra)
        check_map(cli, root, extra)
        check_graphics(cli, root, extra)
        check_movement(cli, root, extra)
        check_graphics_modes(cli, root, extra)
        check_memory_search(cli, root, extra)
        check_branches(cli, root, extra)
        check_explore(cli, root, extra)
        check_actions(cli, root, extra)
        check_sheet(cli, root, extra)
        check_keyframes(cli, root, extra)
        results.append(session(cli, root, extra))
    assert results[0] == results[1]
