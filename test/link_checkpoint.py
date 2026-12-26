"""Replay a multiplayer transfer that spans the first CLI frame boundary."""
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def cartridge(player, count):
    # Each station sends KEYINPUT, then adds its neighbor's word to the
    # backdrop color. At 9600 baud the first transfer lasts past VBlank.
    neighbor = (player + 1) % count
    words = [
        0xE59F004C,  # r0 = SIO base
        0xE3A01000, 0xE1C011B4,  # RCNT = 0
        0xE3A02A02, 0xE1C020B8,  # SIOCNT = multiplayer, 9600 baud
        0xE3A07405,  # palette
        0xE1D011B0, 0xE1C010BA,  # KEYINPUT -> SIOMLT_SEND
        0xE3A03080 if player == 0 else 0xE3A03001,
        0xE2533001, 0x1AFFFFFD,  # let the other stations arm
        0xE3824080, 0xE1C040B8,  # start (only the parent can initiate)
        0xE1D050B8, 0xE3150080, 0x1AFFFFFC,  # poll busy
        0xE1D060B0 | (neighbor * 2),
        0xE0888006, 0xE1C780B0,  # accumulate and display
        0xEAFFFFF1,  # repeat from KEYINPUT
        0xEAFFFFFE, 0x04000120,
    ]
    return struct.pack(f"<{len(words)}I", *words)


def check(cli, root, count):
    paths = []
    for i in range(count):
        path = root / f"player{i}.gba"
        path.write_bytes(cartridge(i, count))
        paths.append(path)
    idle = " | ".join(["none"] * count)
    keys = " | ".join(["A", "B", "Start", "Down"][:count])
    commands = ["restore", f"step 1 {keys}", "checkpoint"]
    for name, steps in [
        ("first", [f"step 4 {keys}"]),
        ("other", ["restore", f"step 4 {idle}"]),
        ("repeat", ["restore", f"step 1 {keys}", f"step 3 {keys}"]),
    ]:
        commands.extend(steps)
        commands.extend(f"screen {i} {name}{i}.bmp" for i in range(1, count + 1))
    commands.extend(["checkpoint", f"step 1 {idle}", "restore", "quit"])
    result = subprocess.run(
        [cli, "link", *paths], cwd=root, input="\n".join(commands) + "\n",
        text=True, capture_output=True, timeout=30, check=True,
    )
    replies = result.stdout.splitlines()
    assert replies[:3] == ["error NoCheckpoint", "ok 1", "ok 1"], replies
    assert replies[-3:] == ["ok 5", "ok 6", "ok 5"], replies
    assert len(replies) == len(commands) - 1 and all(r.startswith("ok ") for r in replies[1:]), replies
    for i in range(1, count + 1):
        first, other, repeat = [(root / f"{name}{i}.bmp").read_bytes()
                                for name in ("first", "other", "repeat")]
        assert first == repeat and first != other, (count, i)


for stations in range(2, 5):
    with tempfile.TemporaryDirectory() as folder:
        check(Path(sys.argv[1]).resolve(), Path(folder), stations)
