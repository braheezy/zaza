# Bundled catalog

Run `python3 scripts/build_catalog.py` from the checkout to regenerate
`src/library/catalog.zcat`. The generator uses the Python standard library and
local inputs. Commit the generated snapshot with the source changes.
Run `python3 scripts/build_catalog.py --install-local` to atomically publish the current sources beside your `zaza.ini`. Reopen the library to pick up the update. The desktop client opens a compatible snapshot read-only and falls back to its embedded copy if the update is missing, unreadable, incompatible or older.

The snapshot contains the ZCAT1 format identifier, a big-endian revision, a SHA-256 digest, and a UTF-8 JSON payload with a content revision. The generator uses SQLite in memory to validate the source relationships before writing the snapshot. Increment the revision in `cheats.json` when changing
published content, including titles. Keep each published cheat ID stable.
The optional `master` array precedes that entry's ordered `code` lines.
Each catalog entry has a separate CodeBreaker cipher context.

The title input is the existing [regional title index](../../src/library/gba_titles.tsv).
The two original Pokémon Emerald entries were encoded for SHA-1
`f3ae088181bf583e55daf962a92bb46f4f1d07b7` using the byte addresses of
`sWildEncountersDisabled` and `gNumSafariBalls`.
[Symbol map](https://raw.githubusercontent.com/pret/pokeemerald/symbols/pokeemerald.sym) ·
[Encounter flag](https://github.com/pret/pokeemerald/blob/master/src/wild_encounter.c) ·
[Safari Ball counter](https://github.com/pret/pokeemerald/blob/master/src/safari_zone.c)

The [ROM artwork index](../../src/library/gba_media.tsv) supplies front, back, cartridge,
and spine filenames by ROM SHA-1. An empty field means that view has no indexed
image. The [hack list](../../src/library/gba_hack_catalog.json) supplies the picker order,
base titles, gallery screenshot filenames, and the title-image paths shown under Hack Information. Preserve the published path and extension, including shared base-game images in the translations directory. Leave the title-image field empty when its path is unknown. [Release aliases](../../src/library/gba_hack_screens.tsv)
link normalized patch names to those same hack records. The generator also derives short titles by removing a base-game or series prefix at a title separator. It carries over indexed version spellings, preserves explicit aliases, and skips ambiguous short titles. Run `python3 -B scripts/test_build_catalog.py` to check the matching rules. The snapshot contains
image references. Downloaded images live in the launcher's existing file cache.

For releases with expiring image links, save the verified title screen under
`assets/catalog/titles/<hack ID>.png` and set the release's title-image field to
`titles/<hack ID>.png`. The generator stores those bytes in the snapshot and the
library reads them on demand. The Maeson PNG comes from the primary image on its
[release page](https://romhack.ing/database/content/entry/d8Ib3giERbGsujajFlSmYw/final-fantasy-tactics-advance-maeson).


The [base ROM index](../../src/library/gba_hack_bases.tsv) maps release IDs to the SHA-1 of the required unpatched cartridge. The archived rows come from the **ROM / ISO Information** field of the August 2024 RHDN backup where a single digest identifies a ROM in Zaza’s regional index. Maeson’s installation notes specify CRC32 `5645E56C`, verified against the indexed US release. For future updates, leave a digest unspecified when the source revision is ambiguous. The picker can still suggest a game by title.

For CRC32 or MD5 sources, record the author's **unpatched** checksums in
[`base_checksums.tsv`](base_checksums.tsv), using `-` for an unpublished value.
Run `python3 scripts/resolve_base_checksums.py "/path/to/Nintendo - Game Boy Advance.dat"`
with the [No-Intro GBA DAT used for this catalog](https://github.com/libretro/libretro-database/blob/c6f7d24ccfaa0c5b39014ba2bce9fb67ef3ae7e7/metadat/no-intro/Nintendo%20-%20Game%20Boy%20Advance.dat).
It prints base-index rows when the supplied checksums together identify one indexed revision.
Merge those rows by release ID into the base ROM index before rebuilding.

## Physical cartridge labels

The Game Boy hardware database publishes a [cartridge CSV](https://gbhwdb.gekkio.fi/static/export/cartridges.csv) with submission URLs, contributors, and dump checksums. The curation tool lists GBA submissions with an exact SHA-1 in Zaza’s regional index. A submission without a verified match stays out of the candidate list.

Keep the curation workspace outside the checkout. In the commands below, `$work/cache` holds source downloads and `$work/reviewed` holds approved crops and their manifest.

1. Run `python3 scripts/cartridge_labels.py list "$work/cache"` to cache the CSV and list candidates.
2. Use `fetch "$work/cache" SUBMISSION_URL` with the same script to inspect a front photo. In `$work/reviewed/sources.json`, key the record by ROM SHA-1 and supply `source`, `contributor`, `photo_sha256`, and `corners` (four pixel coordinates clockwise from the top left).
3. Run `python3 scripts/cartridge_labels.py extract "$work/cache" SUBMISSION_URL --labels "$work/reviewed"` with ImageMagick 7. Review the rectified sticker.
4. Run `python3 scripts/build_catalog.py --labels "$work/reviewed" --install-local` and reopen the library. To prepare a distributable catalog update, use `--output "$work/release/catalog.zcat"` in place of `--install-local`. Distribute the catalog and its sibling `labels/` directory together.

The publisher writes content-addressed JPEGs before replacing the catalog index. The client reads and verifies individual files when displaying a cartridge. Source URLs, contributor credits, and the [CC BY-SA 4.0 license](https://creativecommons.org/licenses/by-sa/4.0/) are available in the cartridge photo credit. The default catalog build uses only the bundled inputs.

The standard shell’s front width, height, grip overhang, label recess, and insertion arrow were estimated from the front photographs. Thickness, the rear face, and the connector are illustrative. Unusual cartridge housings require additional reference photos.
