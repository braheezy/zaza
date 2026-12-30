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

## Features

### libzaza

[Embed the GBA core in Zig](https://braheezy.github.io/zaza/libzaza.html) or browse the [SDL3 example](examples/sdl3/). Your app controls timing, input, rendering, audio playback, and storage.

<details>
<summary>features</summary>

- Independent emulator instances with no window or audio device required
- ARM and Thumb interpreter, plus native JIT on Apple silicon, Linux ARM64, and Linux x86-64
- ROM loading from memory, including 64 MiB Matrix cartridges
- Bundled replacement BIOS, optional external BIOS, and skippable startup screen
- Frame-by-frame execution with a GBA button mask and timing constants
- 240 × 160 RGB frames and optional 32,768 Hz stereo PCM audio
- Automatic detection of SRAM, Flash, and EEPROM saves, with battery save file helpers
- In-memory checkpoints, save state serialization, and file I/O
- Cartridge clock, rumble, tilt, gyroscope, and sunlight sensors with manual overrides
- Battle Chip Gate, Progress Chip Gate, and Beast Link Gate
- Link cable emulation for two to four players and multiboot guests
- Instruction stepping, address hooks, work RAM inspection, and audio capture
- [WebAssembly build and JavaScript API](https://braheezy.github.io/zaza/webassembly.html)

</details>

### Desktop player

The [Mach engine](https://machengine.org/) is used for window, rendering, and input handling. The settings and library views are native webviews from the OS.

<details>
<summary>features</summary>

- Drag and drop, background library scans, search, favorites, play history, and playtime tracking
- Load games directly from ZIP, RAR, and 7z archives
- Offline ROM hack matching and stackable IPS, UPS, BPS, and xdelta patches
- Multiple player windows and local link cable multiplayer
- Pause, restart, frame advance, half speed, fast-forward, and rewind
- One-frame run-ahead to reduce input lag
- Automatic battery saves, quick saves, named states, and session resume
- Portable backups and experimental import of mGBA 0.10.x save states
- Remappable keyboard and controller input, turbo buttons, and a controller quick menu
- Controller motion and rumble, on-screen tilt and gyro controls, sunlight slider, and chip picker
- Cheat editor for CodeBreaker, GameShark, and Action Replay codes
- Global and per-game settings, including BIOS, save hardware, and cartridge accessories
- Raw, original GBA, and backlit SP colors, LCD grid, sharpening, and 2× affine backgrounds
- Integer or fractional scaling, nearest neighbor, bicubic, and MMPX filters, and VSync
- Volume, mute, output device selection, low-pass filter, and channel meters
- Fullscreen, always on top, pause on focus loss, FPS counter, and custom themes
- Original and processed PNG screenshots, plus QuickTime video recording
- Input recording, shareable replays, and a rolling 30-second capture for bug reports
- LiveSplit-compatible speedrun timer with split editing and per-ROM attempt history

</details>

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

The [desktop speedrun timer](agents/speedrunning.md) is included in the
desktop build. Zig downloads the pinned LiveSplit core release for your
platform.

To start a game directly, run `./zig-out/bin/zaza path/to/game.gba`. The desktop build also places a launcher and icon under `zig-out/share`. To install them for your account, use `zig build desktop -Doptimize=ReleaseFast --prefix "$HOME/.local"`. The launcher needs `zaza` on your desktop session’s `PATH`.

## Screenshots

- Configure controller and keyboard bindings
  ![controller-bindings](./site/screenshots/controller-bindings.png)
- General settings
  ![display-settings](./site/screenshots/display-settings.png)
- Library management
  ![library](./site/screenshots/library.png)
