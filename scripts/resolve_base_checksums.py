"""Resolve reviewed release checksums against a local Libretro No-Intro GBA DAT."""
import argparse
from collections import defaultdict
import csv
from pathlib import Path
import re
import shlex

ROOT = Path(__file__).resolve().parents[1]


def resolve(dat, releases, known_sha1s):
    by_crc = defaultdict(set)
    by_md5 = defaultdict(set)
    for line in dat:
        if not line.lstrip().startswith("rom ("):
            continue
        fields = shlex.split(line)[2:-1]
        if len(fields) % 2:
            raise ValueError("Incomplete ROM entry in No-Intro DAT")
        rom = dict(zip(fields[::2], fields[1::2]))
        sha1 = rom["sha1"].lower()
        by_crc[rom["crc"].lower()].add(sha1)
        by_md5[rom["md5"].lower()].add(sha1)

    matches = {}
    for row in csv.DictReader(releases, delimiter="\t"):
        hack_id = int(row["hack_id"])
        crc, md5 = row["crc32"].lower(), row["md5"].lower()
        candidates = []
        if crc != "-":
            if not re.fullmatch("[0-9a-f]{8}", crc):
                raise ValueError(f"{hack_id}: invalid CRC32")
            candidates.append(by_crc[crc])
        if md5 != "-":
            if not re.fullmatch("[0-9a-f]{32}", md5):
                raise ValueError(f"{hack_id}: invalid MD5")
            candidates.append(by_md5[md5])
        # Check uniqueness in the full DAT before restricting to Zaza's title index.
        compatible = set.intersection(*candidates) if candidates else set()
        if len(compatible) != 1 or not compatible <= known_sha1s:
            raise ValueError(f"{hack_id}: checksums do not identify one indexed base ROM")
        if hack_id in matches:
            raise ValueError(f"{hack_id}: multiple base records")
        matches[hack_id] = compatible.pop()
    return matches


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dat", type=Path, help="Nintendo - Game Boy Advance.dat")
    parser.add_argument("releases", nargs="?", type=Path, default=ROOT / "assets/catalog/base_checksums.tsv")
    args = parser.parse_args()
    titles = (ROOT / "src/library/gba_titles.tsv").read_text().splitlines()
    with args.dat.open() as dat, args.releases.open() as releases:
        for hack_id, sha1 in sorted(resolve(dat, releases, {line.split("\t")[0] for line in titles}).items()):
            print(f"{hack_id}\t{sha1}")
