# Embedding libzaza

For static sites, see [Embedding Zaza on a static site](./web.md).

## C and other languages

Look for `libzaza-<tag>-<platform>.tar.gz` on the
[GitHub releases page](https://github.com/braheezy/zaza/releases). Choose
`macos-aarch64`, `linux-x86_64` or `linux-aarch64`. Each archive includes both
libraries, the C header, license notices and two examples. From the extracted
directory, run the C test without installing Zig or supplying a game.

```sh
cc -std=c11 -Iinclude examples/c_api.c lib/libzaza.a -o c-test
./c-test
```

To build from source, use the Zig version in the project manifest.
The installed [header](../include/zaza.h)
defines ABI v1, including button masks, buffer lifetimes and return values. The library
includes the bundled BIOS and needs no desktop frontend. Each handle represents one console.

Compile and run the [C integration test](../test/c_api.c) against the static library
using a synthetic ROM. Run the [Python example](../examples/embed.py) against the
shared library with a ROM of your choice. On Linux, substitute `libzaza.so` for
`libzaza.dylib`.

```sh
zig build c-lib -Doptimize=ReleaseFast
cc -std=c11 -Izig-out/include test/c_api.c zig-out/lib/libzaza.a -o zig-out/c-test
./zig-out/c-test
python3 examples/embed.py zig-out/lib/libzaza.dylib game.gba first-frame.ppm
```

The first frame may be blank during startup. For playback, call `zaza_run_frame`
at about 59.73 Hz. Consume the 240 × 160 RGBA image and 32,768 Hz stereo audio
before the next call. Pass zero buttons to release all keys. The host handles pacing,
display, audio playback and file storage.

Persist cartridge memory separately from save states. Copy the bytes returned by
`zaza_save_data` to disk, then restore them after loading the same ROM and checking
the buffer length. For a complete checkpoint, save exactly the byte count returned
by `zaza_save_state`. The C API uses the [portable state format](input.md#save-states).
Libretro adds a length prefix and padding to meet its fixed-size requirement.

## Zig

For a complete native event loop, see the [standalone SDL3 player](../examples/sdl3/README.md).
It uses only the public module for emulation, audio and persistent states.

Add Zaza as a Zig package dependency named `zaza` using the Zig version in its
manifest. In your build, import the public module into your host executable.

```zig
const zaza = b.dependency("zaza", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("libzaza", zaza.module("libzaza"));
```

A terminal renderer, native app or agent can all use the same frame loop.
Allocate one emulator per console. ROM and optional custom BIOS bytes are
borrowed and must remain alive and immutable, including while checkpoints exist.

```zig
const gba = @import("libzaza");

const emu = try allocator.create(gba.Emulator);
defer allocator.destroy(emu);
try emu.init(rom, .{}); // Cartridge entry point, bundled emibios.

var pixels: gba.video.Frame = undefined;
const buttons = gba.input.Button.a.mask() | gba.input.Button.right.mask();
try emu.runFrame(buttons);
try emu.snapshotFrame(&pixels);
// pixels[y][x] has red, green and blue fields. The host owns the copy.
```

After each frame, `emu.inputPolled()` reports whether the guest read KEYINPUT
during that input sample. See [input polling and lag frames](./input.md#input-polling-and-lag-frames).

Pass the complete held-button mask each frame, or zero to release all buttons.
One call advances to the next VBlank or returns when the ROM enters STOP.
Keep supplying input at the usual cadence during STOP. The CPU, display and
audio clocks stay frozen until an enabled wake interrupt arrives. The host controls pacing
(`gba.frame_period_ns`) and serializes calls for each instance. A terminal host
can combine two rows of the 240 × 160 frame per row of half-block characters.
To boot a supplied BIOS from reset, pass `.{ .bios = bios, .boot = .bios }`.

To opt into [threaded video](profiling.md#threaded-video) on a native host,
start one worker and bind it on the thread that calls `runFrame`. Use a
thread-safe `std.Io` implementation such as the one supplied by `std.process.Init`.

```zig
const worker = try gba.VideoWorker.start(io, allocator);
defer worker.stop();
worker.bind();
defer worker.unbind();
// Run the frame loop here.
```

The binding applies to all ordinary frame calls on this thread. Use a separate
worker per concurrent emulation thread. Bind and unbind between calls. All
drawing finishes before a frame call returns, including errors and STOP.
Checkpoints and save states exclude the worker. Instruction stepping, cheat
hooks that step each instruction and link cable stepping stay synchronous.

On ARM64 macOS and on ARM64 and x86-64 Linux, the library translates hot ARM
sequences in internal work RAM. Each thread shares one code cache across
emulators. The library compares entries with the guest pipeline and live code
before execution, so a thread can run different consoles or restore checkpoints.
If the host disallows executable mappings or the target lacks a native backend,
the library uses the interpreter. WebAssembly uses the interpreter.

On Linux, put `defer gba.releaseThreadCache();` in each emulation thread's
entry function so that the thread frees its cache before it exits. Call it
only between emulator calls. The next run can allocate a fresh cache.
On macOS, the library frees the cache automatically at thread exit.

## Frame audio

For playback, use this in place of `runFrame`. The slice borrows the supplied
buffer and contains interleaved left and right signed 16-bit little-endian
samples at `gba.sample_rate`. Its length varies, including zero during STOP.

```zig
var audio: gba.AudioBuffer = undefined;
const pcm = try emu.runFrameWithAudio(buttons, if (muted) null else &audio);
if (pcm.len != 0) try device.queue(pcm);
```

The helper temporarily replaces any streaming capture and restores it on
return, including on error. Passing null discards audio for this frame.
The host handles buffering, resampling and playback.

For continuous recording, attach a `gba.AudioCapture{ .writer = writer }` with
`setAudioCapture(&capture)`. The writer receives interleaved left and right
signed 16-bit little-endian samples at `gba.sample_rate` during emulation.
Keep the capture and writer at stable addresses until detached with
`setAudioCapture(null)`. A streaming host can reset the capture byte counter
after consuming each batch. The desktop player handles device buffering and
resampling. The CLI uses the same output for WAV files.

## Battery saves

For file-backed saves, open a `BatteryFile` after initializing the emulator
and any `StateCodec`, before running the first frame. The host chooses an
existing directory, a filename and when to flush.

```zig
var battery = try gba.BatteryFile.open(allocator, io, dir, "battery.sav", emu.saveMemory());
defer battery.close(io);
// Run the game. Flush periodically and before closing.
try battery.flush(io);
```

Keep the directory, path and emulator alive until close. Opening validates
existing bytes or starts with cartridge memory if the file is absent.
Cartridges without save hardware skip file access. A sibling `.lock` file
keeps a second writer from opening the same save (`error.WouldBlock`).
Closing releases the lock without flushing. Flush writes changed bytes
atomically and leaves them dirty on failure so the host can retry.

For a read-only import, `BatteryFile.loadIfPresent` takes the same arguments
as `open` and returns false when the file is missing. It takes no lock.

For other storage backends, use `emu.saveMemory().load(bytes)` to import data
and copy `emu.saveMemory().bytes()` to persist it. Skip empty slices while
EEPROM capacity is unknown. Clear `dirty` after storage succeeds.

## Save states

For branching a session, allocate an `Emulator.Checkpoint`, call
`checkpoint(out)` and later `restore(out)`. Restoring keeps the destination's
audio sink. Checkpoints are in-process values and borrow the original images.

For persistent states, bind a codec immediately after `emu.init`, before
battery import or gameplay can resolve the EEPROM size. It borrows the
emulator and hashes the ROM, BIOS and save kind once. Recreate it whenever
you reinitialize the emulator.

```zig
const states = gba.StateCodec.init(emu);
const bytes = try states.saveAlloc(allocator);
defer allocator.free(bytes);
// Store the bytes in host storage or pass them to another matching emulator.
try states.load(allocator, bytes);
```

Loading checks the cartridge identity, format version and payload digest
before committing changes. The audio sink survives a load. Restoring different
battery bytes marks them dirty. Use trusted states, since the digest only
detects accidental corruption.

File-based clients can use `try states.writeFile(allocator, io, dir, name, .replace)`
and `try states.readFile(allocator, io, dir, name)`. Use `.exclusive` to avoid
overwriting an existing file. The host chooses directories, slots and names.
The SDL3 example uses `states.identity` as a per-cartridge directory key.

## Distribution

The public distribution is a Zig module. Its build fetches the pinned emibios
image on cache miss. Ship the emibios license and notice with binaries that
embed it. Mach, OS audio devices, configuration files and window creation all
belong to the desktop host.

## Observing guest memory and execution

Use `emu.workRam(.ewram)` for the 256 KiB starting at guest address `0x02000000` and `emu.workRam(.iwram)` for the 32 KiB starting at `0x03000000`. Each returns a read-only slice of physical RAM in guest byte order. For example, `std.mem.readInt(u16, emu.workRam(.ewram)[0x100..0x102], .little)` reads the halfword at `0x02000100`. The slice reflects subsequent execution and checkpoint restores. Copy the bytes to retain a sample, and serialize access with emulation.

To observe a specific instruction, use `runFrameWithHook` for that frame. Supply its aligned guest instruction address (also for Thumb), a context, and a callback. The emulator calls the callback synchronously before each matching instruction with the frame's held buttons. For example, this counts visits to the cartridge entry point during a frame:

```zig
const Counter = struct {
    hits: u32 = 0,

    fn visit(self: *@This(), _: *gba.Emulator, _: gba.input.Buttons) void {
        self.hits += 1;
    }
};
var counter: Counter = .{};
try emu.runFrameWithHook(buttons, 0x08000000, &counter, Counter.visit);
```

Use `runFrame` for frames where you do not need instruction observation. For manual stepping, `instructionAddress()` gives the current instruction address and `try stepTimed()` advances one timed machine step.

## Libretro

Run `zig build libretro -Doptimize=ReleaseFast`. On macOS, select
`zig-out/lib/libzaza_libretro.dylib` in RetroArch under **Load Core**,
then open a `.gba` file with **Load Content**. The core uses bundled emibios.
The frontend handles controller bindings, pacing, audio playback, cartridge
save files and state slots. EEPROM save buffers occupy 8 KiB even for games
with 512-byte EEPROM so the frontend can restore them before the first access.

Match the Android core to the RetroArch process architecture. Both commands
write the same filename and use the interpreter.

- Retroid Pocket 2+ with 64-bit RetroArch — `zig build libretro -Dtarget=aarch64-linux-android -Doptimize=ReleaseFast`
- Original Retroid Pocket 2 with 32-bit RetroArch — `zig build libretro -Dtarget=arm-linux-androideabi -Dcpu=cortex_a7 -Doptimize=ReleaseFast`

Transfer `zig-out/lib/libzaza_libretro.so` to Android's Download folder and
use **Load Core → Install or Restore a Core**. Copy `libzaza_libretro.info`
from the same build directory into the folder shown under **Settings →
Directory → Core Info**. Restart RetroArch
and look for **Nintendo - Game Boy Advance (Zaza)** when opening a `.gba` file.

Android resolves the page allocator's `getauxval` through the core's
`DT_NEEDED` entry for `libc.so`. The build uses a link-only stub to declare
this dependency. Android supplies the real library at runtime. Deploy only
the Zaza core and its metadata.

### ARM32 libretro smoke test

From the project root, run `python3 test/libretro/run.py roms/homebrew/zeleste.gba`.
This builds the Cortex-A7 Android core in `zig-out/lib` and runs 120 frames
in headless `qemu-system-arm`. Use `--core path/to/libzaza_libretro.so` to
test an existing build. Choose a raw ROM that shows something within 120
frames. The test requires 120 valid 240×160 XRGB8888 frames, at least one
nonblack frame and audio samples (silence is valid).

The bare-metal guest uses QEMU semihosting, so run trusted builds only.
The runner maps the core's ELF segments and supplies page size and a
single-run anonymous allocator. This exercises ARM32 execution and libretro
callbacks. Android loader compatibility, RetroArch rendering and device
speed still require device testing.

## Benchmarking agent branches

From the repository root, supply a ROM and the frame where exploration should start.

```sh
zig build bench-branches -Doptimize=ReleaseFast -- game.gba 120
zig build bench-branches -Doptimize=ReleaseFast -- game.gba 120 --shared
```

Use `--save game.sav` to load a battery save read-only and `--input-file setup.txt`
to drive menus during warmup using the [replay input format](input.md).
Choose a starting frame where the game responds to movement.

Each run evaluates 32 two-second paths serially. By default, the first 60 frames hold one
of four directions. The next 60 hold one of four directions with A pressed or
released. Direct mode restores the starting checkpoint for each path. Shared
mode runs each common prefix once and reuses a second checkpoint for its eight
continuations. This executes 2,160 guest frames across the same paths that
require 3,840 guest frames in direct mode.

Add `--deep` to either command for a three-stage search with less shared input.
The first 10 frames hold a direction with A pressed or released. The next 20
hold Up or Down, and the last 90 hold Left or Right. Shared mode keeps a
checkpoint at each branch depth and reuses the slots as it visits successive
paths. It executes 3,280 frames using three live checkpoints. Direct mode
executes 3,840 using one checkpoint. The `guest_frames` field reports the
actual number executed during the timed search.

Elapsed time includes checkpoint copies, frame execution, and capturing and
hashing the 32 final screens. Warmup and an independent replay of each complete
path are outside the timer. The aggregate digest should match across modes for
the same starting data. Distinct frame count shows how many different final
screens the inputs produced. Peak RSS on Linux and macOS covers the process
through the measured search, including the ROM and warmup.

## Navigating Pallet Town from the framebuffer

The [LeafGreen example](../examples/pallet_town.zig) loads a battery save outside the player's house, explores
movement inputs, and reads the town sign. It expects the English US/Europe
Rev 1 cartridge and the Pallet Town save used for the overworld benchmark.
Give it a new screenshot path.

```sh
zig build example-pallet-town -Doptimize=ReleaseFast -- \
  "Pokemon - LeafGreen Version (USA, Europe) (Rev 1).gba" \
  zig-out/agent/leafgreen/pallet-town.sav sign.png
```

The controller tracks a small patch of the sign as the camera moves. From
each position it restores the same checkpoint to try all four directions,
then keeps the candidate that brings the sign closest to the interaction
tile. It checks the pixels of the resulting dialogue before writing the PNG.
This greedy search works while at least one move reduces the distance. A map
that requires a detour can return `NoImprovingMove`. The save is read-only.

### Cartridge time

`Options.rtc_enabled` defaults to cartridge detection and accepts an explicit boolean override. `Options.rtc_start` sets the initial Unix timestamp (UTC), defaulting to 946684800. The core advances the clock once per 16,777,216 emulated cycles. Its checkpoints include clock adjustments, subsecond phase, and partially transferred GPIO commands. Independent emulator instances can use different seeds.

## Local link cable

Initialize two independent emulators, then connect them with
`var cable = try gba.LinkCable.connect(first, second);` and
`defer cable.disconnect();`. Advance both through
`try cable.runFrame(.{ first_buttons, second_buttons });`. Read each screen
and attach audio capture through the corresponding emulator. Keep both
emulators alive and at stable addresses for the session. For two to four stations, pass the player pointers in cable order to `gba.LinkCable.connectPlayers(players)` and advance with `try cable.runPlayersFrame(buttons)`, supplying one button mask per station. The cable owns their
stepping while connected. A single-machine checkpoint omits the paired
timeline and in-flight transmission.

For Single-Pak play, initialize only the host with a cartridge. Call `guest.initMultibootGuest(bios)` on each other instance before connecting the players. The guest starts at the BIOS reset vector and receives its program over the cable. Pass `gba.bundled_bios` to use emibios.

### Wireless Adapter

For local wireless multiplayer, initialize two to four emulators with cartridges and call `var session = try gba.LinkCable.connectWireless(players);`. Any player can host. Use `try session.runPlayersFrame(buttons);` and `defer session.disconnect();` as for cable sessions. Keep the session together with its emulators. It stores the adapters, room membership and pending packets. Wireless Single-Pak downloads are unsupported.
