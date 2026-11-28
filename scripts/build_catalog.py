"""Build Zaza's offline catalog from checked-in sources using Python's SQLite."""
import json
from pathlib import Path
import re
import sqlite3
import tempfile

ROOT = Path(__file__).resolve().parents[1]
OUTPUT = ROOT / "src/catalog.sqlite"


def build(output):
    source = json.loads((ROOT / "assets/catalog/cheats.json").read_text())
    with sqlite3.connect(output) as db:
        db.executescript("""
            PRAGMA application_id = 1514232385;
            PRAGMA user_version = 1;
            PRAGMA foreign_keys = ON;
            CREATE TABLE release(revision INTEGER PRIMARY KEY CHECK(revision > 0));
            CREATE TABLE rom(sha1 TEXT PRIMARY KEY, title TEXT NOT NULL) WITHOUT ROWID;
            CREATE TABLE cheat(
                id TEXT PRIMARY KEY, rom_sha1 TEXT NOT NULL REFERENCES rom,
                name TEXT NOT NULL, format TEXT NOT NULL CHECK(format='codebreaker'),
                master TEXT NOT NULL, code TEXT NOT NULL
            ) WITHOUT ROWID;
            CREATE INDEX cheat_by_rom ON cheat(rom_sha1);
        """)
        db.execute("INSERT INTO release VALUES (?)", (source["revision"],))
        for line in (ROOT / "src/gba_titles.tsv").read_text().splitlines():
            sha1, title = line.split("\t", 1)
            if not re.fullmatch(r"[0-9a-f]{40}", sha1) or not title:
                raise ValueError(line)
            db.execute("INSERT INTO rom VALUES (?,?)", (sha1, title))
        for item in source["cheats"]:
            master = item.get("master", [])
            if not item["code"] or not all(re.fullmatch(r"[0-9A-Fa-f]{8} [0-9A-Fa-f]{4}", s)
                                           for s in master + item["code"]):
                raise ValueError(item["id"])
            db.execute("INSERT INTO cheat VALUES (?,?,?,?,?,?)",
                       (item["id"], item["sha1"], item["name"], "codebreaker",
                        "\n".join(master), "\n".join(item["code"])))
    db.close()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir=OUTPUT.parent) as tmp:
        generated = Path(tmp) / OUTPUT.name
        build(generated)
        generated.replace(OUTPUT)
