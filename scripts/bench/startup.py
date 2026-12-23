"""Export public cartridge names and startup results from the local benchmark."""
import hashlib
import json
from pathlib import Path
import sqlite3

from missing import ROOT, catalog


def main():
    folder = ROOT / "zig-out/bench"
    database, _ = catalog()
    # Only publish known releases from the licensed inventory. Never export
    # local filenames, paths, checksums, or timings.
    releases = {}
    for line in (folder / "available-roms.txt").read_text(encoding="utf-8").splitlines():
        data = Path(line).expanduser().read_bytes()
        title, _ = database[hashlib.sha1(data).hexdigest()]
        releases[hashlib.sha256(data).hexdigest()] = title

    checkpoint = folder / "results.csv.sqlite3"
    with sqlite3.connect(checkpoint.as_uri() + "?mode=ro", uri=True) as db:
        # Keep the report to one build, even if the checkpoint holds older runs.
        configs = db.execute("SELECT config FROM scores GROUP BY config ORDER BY max(rowid) DESC")
        for config, in configs:
            boot, frames, bios, runners = json.loads(config)
            if boot and frames == 3000 and "Zaza" in dict(runners):
                break
        else:
            raise SystemExit("No 3,000-frame Zaza cold boot run found")
        results = {}
        for digest, fps in db.execute("SELECT rom, fps FROM scores WHERE config=?", (config,)):
            if digest in releases:
                results[releases[digest]] = "Passed" if "Zaza" in json.loads(fps) else "Failed"
    if not results:
        raise SystemExit("No benchmark results match the licensed inventory")
    output = ROOT / "site/startup.tsv"
    output.write_text("".join(f"{title}\t{results[title]}\n" for title in sorted(results, key=str.casefold)),
                      encoding="utf-8")
    print(f"{len(results)} releases, {list(results.values()).count('Failed')} failed")


if __name__ == "__main__":
    main()
