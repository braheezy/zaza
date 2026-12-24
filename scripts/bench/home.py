"""Export a complete five-game comparison for the homepage."""
import csv
import json
from math import isfinite
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[2]
TITLES = {
    "Pokemon - Ruby Version (USA, Europe) (Rev 2)": "Pokémon Ruby",
    "Pokemon - FireRed Version (USA, Europe) (Rev 1)": "Pokémon FireRed",
    "Pokemon - Emerald Version (USA, Europe)": "Pokémon Emerald",
    "Mario Kart - Super Circuit (USA)": "Mario Kart: Super Circuit",
    "Super Mario Advance 2 - Super Mario World (USA, Australia)": "Super Mario Advance 2",
}


def snapshot(report, revision):
    with report.open(encoding="utf-8", newline="") as stream:
        rows = list(csv.DictReader(stream))
    results = {row["rom"]: row for row in rows}
    if len(rows) != len(TITLES) or results.keys() != TITLES.keys():
        raise ValueError("Expected one result per homepage game")
    releases = {row["mGBA version"] for row in rows}
    if len(releases) != 1 or not all(releases):
        raise ValueError("Expected a single mGBA version")
    versions = {"Zaza": revision, "mGBA": releases.pop(), "NanoBoyAdvance": "1.8.3"}
    games = {}
    for rom, title in TITLES.items():
        games[title] = {}
        for runner in versions:
            score = float(results[rom][runner])
            if not isfinite(score) or score <= 0:
                raise ValueError(f"Invalid score for {runner} on {title}")
            games[title][runner] = score
    return json.dumps({"versions": versions, "games": games}, ensure_ascii=False, indent=2) + "\n"


if __name__ == "__main__":
    revision = subprocess.check_output(["git", "rev-parse", "--short", "HEAD"], cwd=ROOT, text=True).strip()
    try:
        data = snapshot(ROOT / "zig-out/bench/home.csv", revision)
    except (KeyError, ValueError, TypeError) as error:
        raise SystemExit(f"Homepage unchanged. Incomplete benchmark ({error}). Retry with task benchmarks:home RESUME=1.")
    (ROOT / "site/speed.json").write_text(data, encoding="utf-8")
    print(f"Updated site/speed.json for Zaza {revision}")
