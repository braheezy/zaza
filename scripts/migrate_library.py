"""One-time conversion for an existing macOS or Linux Zaza profile. Quit Zaza first."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import sqlite3
import tempfile

from build_catalog import local_output, write_snapshot


def migrate(root):
    with (root / "profile.lock").open("a+b") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit("Quit Zaza before migrating the profile.")
        for source, target in [("catalog.sqlite", "catalog.zcat"),
                               ("Game Files.sqlite", "Game Files.json")]:
            old = root / source
            if not old.is_file():
                continue
            with sqlite3.connect(old.resolve().as_uri() + "?mode=ro", uri=True) as db:
                db.execute("BEGIN")
                with tempfile.TemporaryDirectory(dir=root) as tmp:
                    new = Path(tmp) / target
                    if source == "catalog.sqlite":
                        if (db.execute("PRAGMA application_id").fetchone()[0] != 1514232385
                                or db.execute("PRAGMA user_version").fetchone()[0] != 5):
                            raise ValueError("Unrecognized catalog schema")
                        write_snapshot(db, new)
                    else:
                        db.row_factory = sqlite3.Row
                        games = [dict(row) for row in db.execute(
                            "SELECT source,image,state,save,base FROM configuration ORDER BY rowid DESC")]
                        media = [dict(row) for row in db.execute(
                            "SELECT image,kind,path FROM capture ORDER BY rowid DESC")]
                        data = {"version": 1, "games": games, "media": media}
                        new.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
                    with new.open("rb") as file:
                        os.fsync(file.fileno())
                    destination = root / target
                    if destination.exists() and destination.read_bytes() == new.read_bytes():
                        print(f"Already migrated {target}")
                        continue
                    # Atomic publication refuses to overwrite data from a newer player.
                    os.link(new, destination)
                    print(f"Migrated {target}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", type=Path, default=local_output().parent)
    migrate(parser.parse_args().profile)
