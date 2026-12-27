"""Replay linked guest programs with different step boundaries in each SIO mode."""
import base64
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def cartridge(player, count, mode):
    # Each station sends KEYINPUT, then adds its neighbor's word to the
    # backdrop color. At 9600 baud the first transfer lasts past VBlank.
    control = {"normal8": 0, "normal32": 0x1000, "multi": 0x2000}[mode]
    send = 0xE1C010BA  # STRH r1, [r0, #10]
    if mode == "multi":
        receive = 0xE1D060B0 | (((player + 1) % count) * 2)
    else:
        if player == 0:
            control |= 1  # internal clock
        if mode == "normal32":
            send = 0xE5801000  # STR r1, [r0]
            receive = 0xE5906000  # LDR r6, [r0]
        else:
            receive = 0xE5D0600A  # LDRB r6, [r0, #10]
        # With more than two stations, the first SI is grounded. Show
        # local input there while the other stations show incoming data.
        if count > 2 and player == 0:
            receive = 0xE1A06001  # MOV r6, r1
    words = [
        0xE59F004C,  # r0 = SIO base
        0xE3A01000, 0xE1C011B4,  # RCNT = 0
        0xE59F203C, 0xE1C020B8,  # load SIOCNT from literal pool
        0xE3A07405,  # palette
        0xE1D011B0, send,  # KEYINPUT -> serial data
        0xE3A03080 if player == 0 else 0xE3A03001,
        0xE2533001, 0x1AFFFFFD,  # let the other stations arm
        0xE3824080, 0xE1C040B8,  # start (only the parent can initiate)
        0xE1D050B8, 0xE3150080, 0x1AFFFFFC,  # poll busy
        receive,
        0xE0888006, 0xE1C780B0,  # accumulate and display
        0xEAFFFFF1,  # repeat from KEYINPUT
        control, 0x04000120,
    ]
    return struct.pack(f"<{len(words)}I", *words)


def check(cli, root, count, mode):
    paths = []
    for i in range(count):
        path = root / f"player{i}.gba"
        path.write_bytes(cartridge(i, count, mode))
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
    commands.extend(["checkpoint", f"step 1 {idle}", "restore"])
    flags = []
    if mode == "multi":
        flags = ["--spectator-log", "link.ndjson"]
        commands.append("say Back at frame five")
        commands.extend(f"screen {i} final{i}.png" for i in range(1, count + 1))
    commands.append("quit")
    result = subprocess.run(
        [cli, "link", *paths, *flags], cwd=root, input="\n".join(commands) + "\n",
        text=True, capture_output=True, timeout=30, check=True,
    )
    replies = result.stdout.splitlines()
    assert replies[:3] == ["error NoCheckpoint", "ok 1", "ok 1"], replies
    end = commands.index(f"step 1 {idle}")
    assert replies[end-1:end+2] == ["ok 5", "ok 6", "ok 5"], replies
    assert len(replies) == len(commands) - 1 and all(r.startswith("ok ") for r in replies[1:]), replies
    for i in range(1, count + 1):
        first, other, repeat = [(root / f"{name}{i}.bmp").read_bytes()
                                for name in ("first", "other", "repeat")]
        assert first == repeat and first != other, (mode, count, i)
    if flags:
        events = [json.loads(line) for line in (root / "link.ndjson").read_bytes().splitlines()]
        first = events[3]["sample"]
        assert [s["buttons"] for s in [first, *first["peers"]]] == [1, 2, 8, 128][:count]
        final = events[-2]["session"]
        assert final["frame"] == 5 and final["events"][0]["commentary"]
        assert len(final["peers"]) == count - 1
        for i, screen in enumerate([final, *final["peers"]], 1):
            assert base64.b64decode(screen["image"]) == (root / f"final{i}.png").read_bytes()


if __name__ == "__main__":
    for stations in range(2, 5):
        for mode in ("normal8", "normal32", "multi"):
            with tempfile.TemporaryDirectory() as folder:
                check(Path(sys.argv[1]).resolve(), Path(folder), stations, mode)
