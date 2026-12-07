"""Offline GB Hardware Database label curation. See assets/catalog/README.md."""
import argparse
import csv
import hashlib
from html.parser import HTMLParser
import json
from pathlib import Path
import re
import subprocess
import tempfile
from urllib.parse import urljoin, urlparse
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[1]
ORIGIN = "https://gbhwdb.gekkio.fi"
EXPORT = ORIGIN + "/static/export/cartridges.csv"


class FrontPhoto(HTMLParser):
    def __init__(self):
        super().__init__()
        self.urls = []

    def handle_starttag(self, tag, attrs):
        src = dict(attrs).get("src", "")
        if tag == "img" and re.fullmatch(r"/static/[\w-]+/[\w-]+_01_front\.jpg", urlparse(src).path):
            self.urls.append(urljoin(ORIGIN, src))


def download(url, path, limit):
    if path.exists():
        return
    with urlopen(url, timeout=30) as response:
        data = response.read(limit + 1)
    if len(data) > limit:
        raise ValueError("Download exceeds size limit")
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        f.write(data)
    Path(f.name).replace(path)


def candidates(cache):
    export = cache / "cartridges.csv"
    download(EXPORT, export, 8 << 20)
    hashes = {line.split("\t")[0] for line in (ROOT / "src/library/gba_titles.tsv").read_text().splitlines()}
    with export.open(encoding="utf-8-sig", newline="") as src:
        return [r for r in csv.DictReader(src) if r["code"].startswith("AGB-") and r["dump_sha1"] in hashes]


def fetch(cache, row):
    page = row["url"]
    if not re.fullmatch(re.escape(ORIGIN) + r"/cartridges/AGB-[\w-]+/[\w-]+\.html", page):
        raise ValueError("Unexpected submission URL")
    base = cache / Path(urlparse(page).path).relative_to("/cartridges")
    download(page, base, 2 << 20)
    parser = FrontPhoto()
    parser.feed(base.read_text())
    if len(parser.urls) != 1:
        raise ValueError("Expected one cartridge front image")
    photo = base.with_suffix(".jpg")
    download(parser.urls[0], photo, 32 << 20)
    return photo


def extract(photo, quad, out):
    # Four sticker corners in source pixels, clockwise from top left.
    dest = [(0, 0), (639, 0), (639, 327), (0, 327)]
    if len(quad) != 4:
        raise ValueError("Expected four sticker corners")
    coords = " ".join(f"{x},{y} {u},{v}" for (x, y), (u, v) in zip(quad, dest))
    subprocess.run(["magick", str(photo), "-define", "distort:viewport=640x328+0+0",
                    "-distort", "Perspective", coords, "+repage", "-colorspace", "sRGB",
                    "-strip", "-sampling-factor", "4:4:4", "-quality", "88", "JPEG:" + str(out)], check=True)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("action", choices=["list", "fetch", "extract"])
    p.add_argument("cache", type=Path)
    p.add_argument("submission", nargs="?", help="exact URL from the CSV")
    p.add_argument("--labels", type=Path, help="external directory of approved crops and sources.json")
    args = p.parse_args()
    if args.action == "extract" and (not args.labels or ROOT in args.labels.resolve().parents or args.labels.resolve() == ROOT):
        p.error("extract requires --labels pointing outside the source tree")
    rows = candidates(args.cache)
    if args.action == "list":
        for r in rows:
            print(r["dump_sha1"], r["url"], r["game_name"], sep="\t")
        return
    row, = [r for r in rows if r["url"] == args.submission]
    photo = fetch(args.cache, row)
    if args.action == "fetch":
        print(photo)
        return
    sha = row["dump_sha1"]
    info = json.loads((args.labels / "sources.json").read_text())[sha]
    if (info["source"], info["contributor"], info["photo_sha256"]) != (
            row["url"], row["contributor"], hashlib.sha256(photo.read_bytes()).hexdigest()):
        raise ValueError("Source changed. Review the photo and crop before publishing.")
    extract(photo, info["corners"], args.labels / (sha + ".jpg"))


if __name__ == "__main__":
    main()
