"""Optional end-to-end cable test with the user's English LeafGreen Rev 1 ROM."""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import shutil
import subprocess

routes = Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("cli", type=Path)
parser.add_argument("rom", type=Path)
parser.add_argument("output", type=Path, help="new folder for saves and spectator logs")
args = parser.parse_args()
rom = args.rom.resolve()
root = args.output.resolve()
if hashlib.sha256(rom.read_bytes()).hexdigest() != "2f978f635b9593f6ca26ec42481c53a6b39f6cddd894ad5c062c1419fac58825":
    parser.error("expected LeafGreen USA/Europe Rev 1")
root.mkdir(parents=True)


def run(commands, *options):
    result = subprocess.run(
        [args.cli.resolve(), *options], cwd=root, input=commands, text=True,
        stdout=subprocess.PIPE, check=True,
    )
    lines = commands.splitlines()
    replies = result.stdout.splitlines()
    assert lines[-1] == "quit" and len(replies) == len(lines) - 1, replies[-3:]
    for line, reply in zip(lines, replies):
        assert reply.startswith("ok "), (line, reply)


print("Playing to the Viridian Cable Club", flush=True)
run((routes / "opening.txt").read_text(), "--save", "start.sav", "session", rom,
    "--record", "opening.replay", "--spectator-log", "opening.ndjson")
for player in (1, 2):
    shutil.copyfile(root / "start.sav", root / f"player{player}.sav")

print("Trading Bulbasaur for Pidgey over the emulated cable", flush=True)
run((routes / "exchange.txt").read_text(), "--save", "player1.sav", "link", rom, rom,
    "--save2", "player2.sav", "--spectator-log", "trade.ndjson")

# Check the linked feed against both independent CLI captures after the trade.
with (root / "trade.ndjson").open("rb") as events:
    sample = next(s for line in events if (s := json.loads(line).get("sample")) and s["frame"] == 7977)
    for player, screen in enumerate([sample, *sample["peers"]], 1):
        assert base64.b64decode(screen["image"]) == (root / f"traded-{player}.png").read_bytes()
    assert len(sample["peers"]) == 1

# Cold boot each cartridge separately, skip the recap and open the party menu.
# These PNGs show two Lv. 3 Pidgey and two Lv. 6 Bulbasaur respectively.
expected = [
    "9b39f5db4f0ccd512df697f30109aa13c60b132b9ee6cdfd409729e1887b0678",
    "d2d83f6c0b44381bb36fdbd4f695047857f841c7b7522b9addacb9b0e4fe4132",
]
for player, digest in enumerate(expected, 1):
    image = f"party-{player}.png"
    run(f"""define tap 2 A, 36 none
act 510 none, @tap*8, 2 A, 105 none, 2 A, 145 none, 2 B, 275 none
act 2 Start, 45 none, 2 Down, 22 none, 2 A, 90 none
screen {image}
quit
""", "--save", f"player{player}.sav", "session", rom)
    assert hashlib.sha256((root / image).read_bytes()).hexdigest() == digest, image
print(f"Both parties verified after restart. Spectator archives in {root}")
