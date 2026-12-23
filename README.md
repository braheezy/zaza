# zaza

`zaza` is a Game Boy Advance emulator. It hopes to be:

- **performant**: run many instances of `zaza` on the same machine, and as fast as possible
- **accurate**: all commercial and homebrew games play without issue
- **embeddable**: `libzaza` holds all emulation logic and thin clients can be created in hundreds of lines of code

https://github.com/user-attachments/assets/ee416915-b9ce-4e69-a9cd-52ba708f8d24

## Play

[Open Zaza in your browser](https://braheezy.github.io/zaza/) and choose a local
`.gba` file, or try **Surprise me** for a homebrew game.

To [publish a game on a static site](https://braheezy.github.io/zaza/publish.html),
run `zaza-cli web mygame.gba --serve` or download the player and add your ROM.

On an Apple silicon Mac, install with [Homebrew](https://brew.sh/):

```sh
brew install braheezy/tap/zaza
zaza
```

On 64-bit Linux, download the [latest release](https://github.com/braheezy/zaza/releases/latest)
for your architecture. You'll need a Vulkan
driver and a Wayland or X11 session.

[Report a bug](https://github.com/braheezy/zaza/issues/new)

## Build from source

```
git clone https://github.com/braheezy/zaza
cd zaza
```

Use the Zig version that [Mach](https://machengine.org/) nominates for this project. [`anyzig`](https://marler8997.github.io/anyzig/) selects it for you. The build also uses `patch`.

On Linux, use a Vulkan driver and a Wayland or X11 session. The game library and dialogs use the GTK 4 and WebKitGTK 6.0 runtime libraries. On Wayland, install the Cairo plugin for libdecor for window borders.

```sh
zig build desktop -Doptimize=ReleaseFast
./zig-out/bin/zaza
```

To start a game directly, run `./zig-out/bin/zaza path/to/game.gba`. The desktop build also places a launcher and icon under `zig-out/share`. To install them for your account, use `zig build desktop -Doptimize=ReleaseFast --prefix "$HOME/.local"`. The launcher needs `zaza` on your desktop session’s `PATH`.

## External tests

- [SingleStepTests ARM7TDMI](https://github.com/SingleStepTests/ARM7TDMI) — **97.78%** (2,200,000/2,250,000). All discrepancies are in [reserved Thumb branches](test/CPU-TEST-RESOURCES.md#arm7tdmi-instruction-vectors-singlesteptestsarm7tdmi).
- [FuzzARM](https://github.com/DenSinH/FuzzARM) — **100%**
- [Armwrestler GBA fixed](https://github.com/destoer/armwrestler-gba-fixed) — **100%**
- [gba-tests](https://github.com/jsmolka/gba-tests) — **92.3%**
- [mGBA test suite](https://github.com/mgba-emu/suite) — **99.9%**

## Screenshots

- Configure controller and keyboard bindings
  ![controller-bindings](./site/screenshots/controller-bindings.png)
- General settings
  ![display-settings](./site/screenshots/display-settings.png)
- Library management
  ![library](./site/screenshots/library.png)
