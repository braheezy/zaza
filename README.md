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

On 64-bit Linux, download the archive for your architecture (`x86_64` or
`aarch64`) from the [latest release](https://github.com/braheezy/zaza/releases/latest).
Extract it and run `./zaza/bin/zaza`. The archive also includes the headless CLI,
libretro core, desktop launcher, icon, and license notices.

Use a Vulkan driver and a Wayland or X11 session, with the GTK 4 and
WebKitGTK 6.0 runtime libraries installed. On Wayland, install the Cairo plugin
for libdecor.

[Desktop controls and save states](agents/input.md) · [Report a bug](https://github.com/braheezy/zaza/issues/new)

## Build from source

```
git clone https://github.com/braheezy/zaza
cd zaza
```

Use the Zig version that [Mach](https://machengine.org/) nominates for this project. [`anyzig`](https://marler8997.github.io/anyzig/) selects it for you. The build also uses `patch`.

On Linux, use a Vulkan driver and a Wayland or X11 session. The game library and dialogs use the GTK 4 and WebKitGTK 6.0 runtime libraries. On Wayland, install the Cairo plugin for libdecor for window borders. Its GTK 3 plugin conflicts with GTK 4 dialogs. Start Zaza and choose a folder of games.

```sh
zig build desktop -Doptimize=ReleaseFast
./zig-out/bin/zaza
```

To start a game directly, run `./zig-out/bin/zaza path/to/game.gba`. This path loads GTK and WebKit only when you open a dialog. The desktop build also places a launcher and icon under `zig-out/share`. To install them for your account, use `zig build desktop -Doptimize=ReleaseFast --prefix "$HOME/.local"`. The launcher needs `zaza` on your desktop session’s `PATH`.

To open replay ZIPs with Zaza from your file manager, refresh the file type and application databases after the local install.

```sh
update-mime-database "$HOME/.local/share/mime"
update-desktop-database "$HOME/.local/share/applications"
```

You can also run `./zig-out/bin/zaza recording.zip` or choose Open Replay in the library.

See [Linux controls and saves](agents/input.md#linux-player). The separate `zaza-cli` executable runs headless commands.

On macOS, open the app bundle.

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
