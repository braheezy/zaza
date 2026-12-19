# zaza

`zaza` is a Game Boy Advance emulator. It hopes to be:

- **performant**: run many instances of `zaza` on the same machine, and as fast as possible
- **accurate**: all commercial and homebrew games play without issue
- **embeddable**: `libzaza` holds all emulation logic and thin clients can be created in hundreds of lines of code.

https://github.com/user-attachments/assets/ee416915-b9ce-4e69-a9cd-52ba708f8d24

## Play

[Open Zaza in your browser](https://braheezy.github.io/zaza/) and choose a local
`.gba` file, or try **Surprise me** for a homebrew game. Browser saves stay
in that browser profile.

On an Apple silicon Mac, install with [Homebrew](https://brew.sh/):

```sh
brew install braheezy/tap/zaza
zaza
```

[Desktop controls and save states](agents/input.md) · [Report a bug](https://github.com/braheezy/zaza/issues/new)

## Build from source

```
git clone https://github.com/braheezy/zaza
cd zaza
```

Only requirement is Zig and this project uses [Mach](https://machengine.org/) so you'll need the proper nominated Zig version. [`anyzig`](https://marler8997.github.io/anyzig/) will handle this for you.

```
zig build desktop
open zig-out/Zaza.app
```

## External tests

- [SingleStepTests ARM7TDMI](https://github.com/SingleStepTests/ARM7TDMI) — **100%**
- [FuzzARM](https://github.com/DenSinH/FuzzARM) — **100%**
- [Armwrestler GBA fixed](https://github.com/destoer/armwrestler-gba-fixed) — **100%**
- [gba-tests](https://github.com/jsmolka/gba-tests) — **92.3%**
- [mGBA test suite](https://github.com/mgba-emu/suite) — **99.9%**
