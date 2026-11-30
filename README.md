# zaza

`zaza` is a Game Boy Advance emulator. It hopes to be:

- **performant**: Run many instances of `zqza` on the same machine, and fast
- **accurate**: Strict timing adherence and cycle tracking
- **embeddable**: `libzaza` holds all emulation logic and thin clients can be created in hundreds of lines of code.

https://github.com/user-attachments/assets/ee416915-b9ce-4e69-a9cd-52ba708f8d24

## running

If you wanna run it, you have to build it yourself. Start by getting the project:

```
git clone https://github.com/braheezy/zaza
cd zaza
```

Only requirement is Zig and this project uses [Mach](https://machengine.org/) so you'll need the proper nominated Zig version. [`anyzig`](https://marler8997.github.io/anyzig/) will handle this for you.

```
zig build desktop
open zig-out/Zaza.app
```

The build also installs the command-line launcher at `zig-out/bin/zaza`. The app uses the Cobalt clamshell logo in Finder. Choose **Zaza → Dock Icon** for Cobalt, Onyx, or Platinum during playback. Zaza remembers the choice across launches.

In Finder, Control-click a `.gba` file and choose **Open With → Zaza**. To launch all GBA ROMs by double-clicking, open **Zaza → Set as Default for GBA ROMs…** in the app bundle and confirm if macOS prompts. You can also drag one `.gba` file from Finder onto the player window to start or switch games.

Choose **File → Open ROM…** (⌘O), or pass a ROM path when launching the player.

For servers and agents, build with `zig build cli` and run
`./zig-out/bin/zaza-cli session <rom>`. See [headless commands](agents/input.md).

## External tests

- [SingleStepTests ARM7TDMI](https://github.com/SingleStepTests/ARM7TDMI) — passing
- [FuzzARM](https://github.com/DenSinH/FuzzARM) - passing
- [Armwrestler GBA fixed](https://github.com/destoer/armwrestler-gba-fixed) - mostly passing
- [gba-tests](https://github.com/jsmolka/gba-tests) - passing
- [mGBA test suite](https://github.com/mgba-emu/suite) - mostlyy passing

See the [hardware verification checklist](agents/hardware-verification.md) for behaviors that still need a physical GBA result.
