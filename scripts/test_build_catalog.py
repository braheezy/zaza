"""Coverage for offline RHDN title matching and base-ROM identification."""
from io import StringIO
import sqlite3
import tempfile
import unittest
from pathlib import Path

from build_catalog import alias_key, build, short_title_aliases
from resolve_base_checksums import resolve


class BaseChecksumsTest(unittest.TestCase):
    def test_crc_collisions_and_conflicting_checksums(self):
        sha1_a, sha1_b = "a" * 40, "b" * 40
        md5_a, md5_b = "1" * 32, "2" * 32
        dat = [
            f'rom ( name "Game.gba" crc 12345678 md5 {md5_a} sha1 {sha1_a} )',
            f'rom ( name "Other.gba" crc 12345678 md5 {md5_b} sha1 {sha1_b} )',
        ]

        def resolve_one(crc, md5):
            releases = StringIO(f"hack_id\tcrc32\tmd5\n1\t{crc}\t{md5}\n")
            return resolve(dat, releases, {sha1_a})

        self.assertEqual(resolve_one("12345678", md5_a), {1: sha1_a})
        self.assertEqual(resolve_one("-", md5_a), {1: sha1_a})
        for crc, md5 in [("12345678", "-"), ("87654321", md5_a), ("-", md5_b)]:
            with self.assertRaises(ValueError):
                resolve_one(crc, md5)


class HackAliasesTest(unittest.TestCase):
    def test_published_catalog_matches_archive_and_patch_stems(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "catalog.sqlite"
            build(path)
            with sqlite3.connect(path) as db:
                def match(filename):
                    return db.execute(
                        "SELECT hack_id FROM hack_alias WHERE name=?",
                        (alias_key(Path(filename).stem),),
                    ).fetchone()

                for name in ("Spooky Mission.7z", "Spooky Mission 1.2.ips",
                             "Metroid - Spooky Mission v1.2.ips"):
                    self.assertEqual(match(name), (3900,))
                self.assertEqual(db.execute(
                    "SELECT title_image,screenshot FROM hack WHERE id=?", match("Spooky Mission.7z")
                ).fetchone(), ("hacks/gba/images/titles/3900titlescreen.png", "3900screenshot1.png"))
                self.assertEqual(match("Spooky Mission 2 - The Nightmare Before Christmas.ips"), (6320,))
                self.assertIsNone(match("Spooky Mission 2.ips"))
                self.assertIsNone(match("Sound Restoration.ips"))
                for hack_id, base in [(2905, "Legend of Zelda, The - The Minish Cap (USA)"),
                                      (7832, "Pokemon - Emerald Version (USA, Europe)")]:
                    revision = db.execute(
                        "SELECT rom.title FROM hack JOIN rom ON sha1=base_sha1 WHERE hack.id=?",
                        (hack_id,),
                    ).fetchone()
                    self.assertEqual(revision, (base,))
                for filename in ("FFTA Maeson 1.2.1.7z", "Final Fantasy Tactics Advance Maeson - Main Patch 1.2.1.bps"):
                    row = db.execute(
                        "SELECT png FROM hack JOIN title_art ON path=title_image WHERE id=?",
                        match(filename),
                    ).fetchone()
                    expected = Path(__file__).resolve().parents[1] / "assets/catalog/titles/9373.png"
                    self.assertEqual(row, (expected.read_bytes(),))

    def test_collisions_and_unrelated_prefixes(self):
        releases = [
            (1, "Series: Night Shift", "Series: Dawn", "a.png", ""),
            (2, "Other - Night Shift", "Other", "b.png", ""),
            (3, "Bonus: Lost World", "Series: Dawn", "c.png", ""),
            (4, "Series: Main Patch", "Series: Dawn", "d.png", ""),
            (5, "Series: New Moon", "Series: Dawn", "e.png", ""),
        ]
        published = {"seriesnightshift10": "a.png", "othernightshift20": "b.png",
                     "seriesnewmoonv2": "e.png", "newmoonv2": "b.png"}
        self.assertEqual(short_title_aliases(releases, published), {"newmoon": "e.png"})


if __name__ == "__main__":
    unittest.main()
