"""Coverage for offline RHDN title matching and base-ROM identification."""
from io import StringIO
import json
import hashlib
import base64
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


class CartridgeLabelTest(unittest.TestCase):
    def test_external_update_keeps_images_out_of_the_bundled_catalog(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            catalog = root / "catalog.zcat"
            build(catalog)
            bundled = json.loads(catalog.read_bytes()[41:])
            self.assertNotIn("labels", bundled)
            sha = next(iter(bundled["roms"]))
            reviewed = root / "reviewed"
            reviewed.mkdir()
            (reviewed / "sources.json").write_text(json.dumps({sha: {
                "source": "https://gbhwdb.gekkio.fi/cartridges/AGB-TEST-0/test-1.html",
                "contributor": "Test",
            }}))
            blob = b"\xff\xd8fixture\xff\xd9"
            (reviewed / (sha + ".jpg")).write_bytes(blob)
            build(catalog, reviewed, root / "labels")
            published = json.loads(catalog.read_bytes()[41:])
            digest = hashlib.sha256(blob).hexdigest()
            self.assertEqual(published["labels"][sha][2], digest)
            self.assertEqual((root / "labels" / (digest + ".jpg")).read_bytes(), blob)
            self.assertEqual(published["images"], bundled["images"])


class HackAliasesTest(unittest.TestCase):
    def test_published_catalog_matches_archive_and_patch_stems(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "catalog.zcat"
            build(path)
            data = json.loads(path.read_bytes()[41:])
            def match(filename):
                return data["aliases"].get(alias_key(Path(filename).stem))
            self.assertEqual(match("Spooky Mission.7z"), "3900screenshot1.png")
            self.assertEqual(match("Spooky Mission 1.2.ips"), "3900screenshot1.png")
            self.assertEqual(match("Metroid - Spooky Mission v1.2.ips"), "3900screenshot1.png")
            self.assertEqual(match("Spooky Mission 2 - The Nightmare Before Christmas.ips"), "6320screenshot1.png")
            self.assertIsNone(match("Spooky Mission 2.ips"))
            self.assertIsNone(match("Sound Restoration.ips"))
            for key, title in [("2905", "Legend of Zelda, The - The Minish Cap (USA)"),
                               ("7832", "Pokemon - Emerald Version (USA, Europe)")]:
                self.assertEqual(data["roms"][data["bases"][key]][0], title)
            expected = Path(__file__).resolve().parents[1] / "assets/catalog/titles/9373.png"
            self.assertEqual(base64.b64decode(data["images"]["titles/9373.png"]), expected.read_bytes())
            self.assertIsNotNone(match("FFTA Maeson 1.2.1.7z"))
            self.assertEqual(match("FFTA Maeson 1.2.1.7z"),
                             match("Final Fantasy Tactics Advance Maeson - Main Patch 1.2.1.bps"))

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
