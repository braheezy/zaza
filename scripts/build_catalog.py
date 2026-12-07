"""Build Zaza's offline catalog from checked-in sources using Python's SQLite."""
import argparse
import base64
import hashlib
from collections import defaultdict
import os
import sys
import json
from pathlib import Path
import re
import sqlite3
import tempfile

ROOT = Path(__file__).resolve().parents[1]
OUTPUT = ROOT / "src/library/catalog.zcat"
TITLE_BREAK = re.compile(r":|\s+[-–—]\s+")
# These words alone describe a patch type or edition, regardless of game.
GENERIC_WORDS = set("a the main base optional patch hack mod mode edition version "
                    "easy normal hard difficulty deluxe redux special original "
                    "color palette sound music restoration fixes bug translation".split())


def alias_key(title):
    # Same ASCII normalization as the library's hackScreenshot lookup.
    return re.sub(r"[^A-Za-z0-9]", "", title).lower()


def short_title_aliases(hacks, published):
    by_image = defaultdict(list)
    for name, image in published.items():
        by_image[image].append(name)

    # Resolve the unversioned title before considering variants. Different
    # version numbers cannot disambiguate two hacks called "Sound Restoration".
    titles = defaultdict(set)
    candidates = defaultdict(set)
    base_titles = {alias_key(base) for _, _, base, _, _ in hacks}
    reserved = set(published)
    reserved.update(base_titles)
    for _, title, base, image, _ in hacks:
        canonical = alias_key(title)
        reserved.add(canonical)
        titles[canonical].add(image)
        prefixes = {alias_key(base), alias_key(TITLE_BREAK.split(base, maxsplit=1)[0])}
        for separator in TITLE_BREAK.finditer(title):
            if alias_key(title[:separator.start()]) not in prefixes:
                continue
            subtitle = title[separator.end():]
            words = re.findall(r"[A-Za-z]+", subtitle.lower())
            if not any(word not in GENERIC_WORDS for word in words):
                continue
            short = alias_key(subtitle)
            titles[short].add(image)
            candidates[short].add((canonical, image))

    expanded = defaultdict(set)
    for short, releases in candidates.items():
        if len(titles[short]) != 1 or short in base_titles:
            continue
        for canonical, image in releases:
            if short in published and published[short] != image:
                continue
            expanded[short].add(image)
            for name in by_image[image]:
                if name.startswith(canonical):
                    version = name[len(canonical):]
                    if re.fullmatch(r"(?:version|v)?[0-9][a-z0-9]*", version):
                        expanded[short + version].add(image)
    return {name: next(iter(images)) for name, images in expanded.items()
            if len(images) == 1 and name not in reserved}


def build(output, labels=None, art_dir=None):
    source = json.loads((ROOT / "assets/catalog/cheats.json").read_text())
    with sqlite3.connect(":memory:") as db:
        db.executescript("""
            PRAGMA application_id = 1514232385;
            PRAGMA user_version = 5;
            PRAGMA foreign_keys = ON;
            CREATE TABLE release(revision INTEGER PRIMARY KEY CHECK(revision > 0));
            CREATE TABLE rom(
                sha1 TEXT PRIMARY KEY, title TEXT NOT NULL,
                front TEXT NOT NULL DEFAULT '', back TEXT NOT NULL DEFAULT '',
                cart TEXT NOT NULL DEFAULT '', spine TEXT NOT NULL DEFAULT ''
            ) WITHOUT ROWID;
            CREATE TABLE hack(
                id INTEGER PRIMARY KEY, title TEXT NOT NULL, base_title TEXT NOT NULL,
                screenshot TEXT NOT NULL UNIQUE, title_image TEXT NOT NULL,
                display_order INTEGER NOT NULL UNIQUE, base_sha1 TEXT REFERENCES rom(sha1)
            );
            CREATE TABLE hack_alias(
                name TEXT PRIMARY KEY, hack_id INTEGER NOT NULL REFERENCES hack(id)
            ) WITHOUT ROWID;
            CREATE TABLE title_art(path TEXT PRIMARY KEY, png BLOB NOT NULL) WITHOUT ROWID;
            CREATE TABLE cheat(
                id TEXT PRIMARY KEY, rom_sha1 TEXT NOT NULL REFERENCES rom,
                name TEXT NOT NULL, format TEXT NOT NULL CHECK(format='codebreaker'),
                master TEXT NOT NULL, code TEXT NOT NULL
            ) WITHOUT ROWID;
            CREATE INDEX cheat_by_rom ON cheat(rom_sha1);
        """)
        db.execute("INSERT INTO release VALUES (?)", (source["revision"],))
        for line in (ROOT / "src/library/gba_titles.tsv").read_text().splitlines():
            sha1, title = line.split("\t", 1)
            if not re.fullmatch(r"[0-9a-f]{40}", sha1) or not title:
                raise ValueError(line)
            db.execute("INSERT INTO rom(sha1,title) VALUES (?,?)", (sha1, title))
        for line in (ROOT / "src/library/gba_media.tsv").read_text().splitlines():
            sha1, front, back, cart, spine = line.split("\t")
            updated = db.execute("UPDATE rom SET front=?,back=?,cart=?,spine=? WHERE sha1=?",
                                 (front, back, cart, spine, sha1))
            if updated.rowcount != 1:
                raise ValueError(f"Artwork has no matching ROM: {sha1}")
        hacks = json.loads((ROOT / "src/library/gba_hack_catalog.json").read_text())
        ids_by_image = {}
        for order, (hack_id, title, base, screenshot, title_image) in enumerate(hacks):
            if title_image == f"titles/{hack_id}.png":
                png = (ROOT / "assets/catalog" / title_image).read_bytes()
                if not png.startswith(b"\x89PNG\r\n\x1a\n"):
                    raise ValueError(f"Invalid catalog title PNG: {title_image}")
                db.execute("INSERT INTO title_art VALUES (?,?)", (title_image, png))
            elif title_image and not re.fullmatch(r"(?:hacks|translations)/gba/images/titles/[\w.-]+", title_image):
                raise ValueError(f"Invalid RHDN title image for {hack_id}: {title_image}")
            db.execute("INSERT INTO hack VALUES (?,?,?,?,?,?,NULL)",
                       (hack_id, title, base, screenshot, title_image, order))
            ids_by_image[screenshot] = hack_id
        for line in (ROOT / "src/library/gba_hack_bases.tsv").read_text().splitlines():
            hack_id, sha1 = line.split("\t")
            updated = db.execute("UPDATE hack SET base_sha1=? WHERE id=? AND base_sha1 IS NULL",
                                 (sha1, int(hack_id)))
            if updated.rowcount != 1:
                raise ValueError(f"Unknown or duplicate hack base: {hack_id}")
        published = {}
        for line in (ROOT / "src/library/gba_hack_screens.tsv").read_text().splitlines():
            name, screenshot = line.split("\t")
            if name in published:
                raise ValueError(f"Duplicate release alias: {name}")
            published[name] = screenshot
        aliases = published | short_title_aliases(hacks, published)
        db.executemany("INSERT INTO hack_alias VALUES (?,?)",
                       ((name, ids_by_image[image]) for name, image in sorted(aliases.items())))
        for item in source["cheats"]:
            master = item.get("master", [])
            if not item["code"] or not all(re.fullmatch(r"[0-9A-Fa-f]{8} [0-9A-Fa-f]{4}", s)
                                           for s in master + item["code"]):
                raise ValueError(item["id"])
            db.execute("INSERT INTO cheat VALUES (?,?,?,?,?,?)",
                       (item["id"], item["sha1"], item["name"], "codebreaker",
                        "\n".join(master), "\n".join(item["code"])))
        write_snapshot(db, output, labels, art_dir)


def write_snapshot(db, output, labels, art_dir):
    """Publish only the lookup data. The offline staging schema validates the inputs."""
    snapshot = {
        "revision": db.execute("SELECT revision FROM release").fetchone()[0],
        "roms": {key: fields for key, *fields in db.execute(
            "SELECT sha1,title,front,back,cart,spine FROM rom ORDER BY sha1")},
        "hacks": list(db.execute(
            "SELECT id,title,base_title,screenshot,title_image FROM hack ORDER BY display_order")),
        "aliases": dict(db.execute(
            "SELECT name,screenshot FROM hack_alias JOIN hack ON hack_id=id ORDER BY name")),
        "bases": dict(db.execute("SELECT id,base_sha1 FROM hack WHERE base_sha1 IS NOT NULL")),
        "images": {path: base64.b64encode(png).decode("ascii")
                   for path, png in db.execute("SELECT path,png FROM title_art ORDER BY path")},
        "cheats": {},
    }
    for sha, key, name, master, code in db.execute(
        "SELECT rom_sha1,id,name,master,code FROM cheat ORDER BY rom_sha1,name,id"
    ):
        snapshot["cheats"].setdefault(sha, []).append([key, name, (master + "\n" + code) if master else code])
    if labels is not None:
        publish_labels(snapshot, labels, art_dir)
    payload = json.dumps(snapshot, separators=(",", ":"), ensure_ascii=False).encode()
    output.write_bytes(b"ZCAT1" + snapshot["revision"].to_bytes(4, "big") + hashlib.sha256(payload).digest() + payload)


def publish_labels(snapshot, labels, art_dir):
    credits = {}
    art_dir.mkdir(parents=True, exist_ok=True)
    for sha, info in sorted(json.loads((labels / "sources.json").read_text()).items()):
        if sha not in snapshot["roms"] or not re.fullmatch(r"[0-9a-f]{40}", sha):
            raise ValueError(f"Unknown cartridge label ROM: {sha}")
        if not re.fullmatch(r"https://gbhwdb\.gekkio\.fi/cartridges/AGB-[\w-]+/[\w-]+\.html", info["source"]) or not info["contributor"]:
            raise ValueError(f"Missing cartridge label provenance: {sha}")
        jpeg = (labels / (sha + ".jpg")).read_bytes()
        if not jpeg.startswith(b"\xff\xd8") or not jpeg.endswith(b"\xff\xd9") or len(jpeg) > 8 << 20:
            raise ValueError(f"Invalid cartridge label JPEG: {sha}")
        digest = hashlib.sha256(jpeg).hexdigest()
        target = art_dir / (digest + ".jpg")
        if not target.exists() or hashlib.sha256(target.read_bytes()).hexdigest() != digest:
            with tempfile.TemporaryDirectory(dir=art_dir) as tmp:
                staged = Path(tmp) / target.name
                staged.write_bytes(jpeg)
                staged.replace(target)
        credits[sha] = [info["contributor"], info["source"], digest]
    snapshot["labels"] = credits


def local_output():
    if sys.platform == "win32":
        return Path(os.environ["APPDATA"]) / "Zaza/catalog.zcat"
    config = Path(os.environ.get("XDG_CONFIG_HOME", ""))
    if config.is_absolute():
        return config / "zaza/catalog.zcat"
    directory = "Library/Application Support/Zaza" if sys.platform == "darwin" else ".config/zaza"
    return Path.home() / directory / "catalog.zcat"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--install-local", action="store_true", help="publish the snapshot beside the current user's zaza.ini")
    parser.add_argument("--labels", type=Path, help="external directory of reviewed crops and sources.json")
    parser.add_argument("--output", type=Path, help="destination catalog for publishing an update")
    args = parser.parse_args()
    if args.labels and not (args.output or args.install_local):
        parser.error("--labels requires --output or --install-local")
    if args.output and args.install_local:
        parser.error("choose one output destination")
    output = local_output() if args.install_local else (args.output or OUTPUT)
    if args.labels and (output.resolve() == ROOT or ROOT in output.resolve().parents):
        parser.error("publish artwork updates outside the source tree")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        generated = Path(tmp) / output.name
        build(generated, args.labels, output.parent / "labels")
        generated.replace(output)
    print(output)
