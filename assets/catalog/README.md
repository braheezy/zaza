# Bundled catalog

Run `python3 scripts/build_catalog.py` from the checkout to regenerate
`src/library/catalog.sqlite`. The generator uses the Python standard library and
local inputs. Commit the generated snapshot with the source changes.
Run `python3 scripts/build_catalog.py --install-local` to atomically publish the current sources beside your `zaza.ini`. Reopen the library to pick up the update. The desktop client opens a compatible snapshot read-only and falls back to its embedded copy if the update is missing, unreadable, incompatible or older.

`PRAGMA user_version` identifies the schema. The `release` table identifies
the content revision. Increment the revision in `cheats.json` when changing
published content, including titles. Keep each published cheat ID stable.
The optional `master` array precedes that entry's ordered `code` lines.
Each catalog entry has its own CodeBreaker cipher context.

The title input is the existing [regional title index](../../src/gba_titles.tsv).
The two original Pokémon Emerald entries were encoded for SHA-1
`f3ae088181bf583e55daf962a92bb46f4f1d07b7` using the byte addresses of
`sWildEncountersDisabled` and `gNumSafariBalls`.
[Symbol map](https://raw.githubusercontent.com/pret/pokeemerald/symbols/pokeemerald.sym) ·
[Encounter flag](https://github.com/pret/pokeemerald/blob/master/src/wild_encounter.c) ·
[Safari Ball counter](https://github.com/pret/pokeemerald/blob/master/src/safari_zone.c)

The [ROM artwork index](../../src/gba_media.tsv) supplies front, back, cartridge,
and spine filenames by ROM SHA-1. An empty field means that view has no indexed
image. The [hack list](../../src/gba_hack_catalog.json) supplies the picker order,
base titles, and screenshot filenames. [Release aliases](../../src/gba_hack_screens.tsv)
link normalized patch names to those same hack records. The snapshot contains
image references. Downloaded images live in the launcher's existing file cache.
