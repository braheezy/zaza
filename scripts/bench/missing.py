"""Compare local cartridges against the licensed GBA catalog."""
import argparse
import hashlib
import re
import subprocess
import unicodedata
import zipfile
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def rows(path):
    for line in path.read_text(encoding="utf-8").splitlines():
        yield line.split("\t")


def normalize(title):
    text = unicodedata.normalize("NFKD", title.lower()).replace("&", " and ")
    text = re.sub("[^a-z0-9 ]", "", text)
    text = re.sub(
        r"\b(?:the|a|an|and|disneys?|pixar|presents|disneypixar|nickelodeon|nicktoons|"
        r"version|advance|gba|game boy advance|classic nes series|dreamworks|cartoon network|"
        r"walt|marvels?|konamis?|sabans?|tom clancys|ea sports|hotgen|namco presents|s|of|in)\b",
        "", text,
    )
    return text.replace(" ", "")


def cartridges(folder):
    for path in sorted(folder.rglob("*")):
        ext = path.suffix.lower()
        if not path.is_file():
            continue
        if ext == ".gba":
            yield path, path.read_bytes()
        elif ext == ".zip":
            if not zipfile.is_zipfile(path):
                print(f"Skipping invalid ZIP: {path}")
                continue
            with zipfile.ZipFile(path) as archive:
                for member in archive.infolist():
                    if member.filename.lower().endswith(".gba"):
                        yield None, archive.read(member)
        elif ext in (".7z", ".rar"):
            listing = subprocess.check_output(["7z", "l", "-slt", path], text=True)
            for line in listing.splitlines():
                if line.startswith("Path = ") and line.lower().endswith(".gba"):
                    yield None, subprocess.check_output(["7z", "x", "-so", "-spd", path, line[7:]])


def catalog():
    names = defaultdict(set)
    north_america = set()
    for title, regions, *alternates in rows(HERE / "regions.tsv"):
        if "NA" in regions.split(","):
            north_america.add(title)
        for name in [title, *alternates]:
            names[normalize(name)].add(title)
    # Only use a normalized name when it identifies a single game.
    unique = {key: next(iter(values)) for key, values in names.items() if key and len(values) == 1}
    aliases = dict(rows(HERE / "aliases.tsv"))
    titles = {}
    for digest, release in rows(ROOT / "src/library/gba_titles.tsv"):
        if release.startswith("Game Boy Advance Video"):
            continue
        base = re.split(r" \((?:USA|Europe|Japan|World)", release, maxsplit=1)[0]
        title = aliases.get(base) or unique.get(normalize(base))
        if title:
            titles[digest] = (title, release)
    return titles, north_america


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", nargs="?", default="~/Games/gba")
    folder = Path(parser.parse_args().folder).expanduser().resolve()
    if not folder.is_dir():
        parser.error(f"ROM directory does not exist: {folder}")

    titles = (HERE / "licensed-games.txt").read_text(encoding="utf-8").splitlines()
    database, north_america = catalog()
    owned = set()
    loose = defaultdict(list)
    for path, data in cartridges(folder):
        match = database.get(hashlib.sha1(data).hexdigest())
        if match:
            title, release = match
            owned.add(title)
            if path:
                loose[title].append(("USA" not in release, len(str(path)), path))

    output = ROOT / "zig-out/bench"
    output.mkdir(parents=True, exist_ok=True)

    def write(filename, lines):
        target = output / filename
        target.write_text("".join(f"{line}\n" for line in lines), encoding="utf-8")
        print(f"{len(lines):4}  {target.relative_to(ROOT)}")

    missing = [title for title in titles if title not in owned]
    write("missing.txt", missing)
    write("missing-na.txt", [title for title in missing if title in north_america])
    write("available-roms.txt", [min(loose[t])[2] for t in titles if t in loose])


if __name__ == "__main__":
    main()
