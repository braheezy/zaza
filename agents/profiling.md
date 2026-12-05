# Profiling Zaza against mGBA

Use the headless runners for host throughput, CPU time and peak resident
memory. Each runner advances GBA display frames with software video, no
frameskip, and no desktop presentation or audio playback. Both cores still
emulate the audio hardware. The stock benchmark starts at cartridge entry with
no saved progress or controller input. Each result is the median of three
alternating pairs, including process startup and shutdown. This is a
fresh-start comparison. Workloads that stay on a title screen need a separate
gameplay replay.

## Local cartridges

Paths beginning with `../` assume the command runs from the Zaza checkout.
Use the built ROMs at these paths and record their hashes, since builds can
change independently of Zaza. Keep ROMs, BIOS images, saves and generated
profiles out of Git.

| Workload | Local path |
| --- | --- |
| Harvest Moon, USA | `~/Games/gba/Harvest Moon - Friends of Mineral Town (USA).gba` |
| Pokémon LeafGreen, USA/Europe Rev 1 | `~/Games/gba/Pokemon - LeafGreen Version (USA, Europe) (Rev 1).gba` |
| Zeleste | `~/Games/gba/zeleste.gba`, also built in `../celeste-demake/zeleste/zig-out/` |
| SM64 adaptive-quality tour | `../sm64-gba/build/demo/sm64bench.gba` |
| Bad Apple video and audio | `../gbadapp/zig-out/gbadapp.gba` |
| All Ten | `../all-ten-demake/zig-out/allten.gba` |
| Maxmod tracker and effects demos | `../maxmod-zig/zig-out/{xm,sfx}.gba` |
| ziggba affine, bitmap and audio examples | `../ziggba/zig-out/{bgAffine,mode4fliplz,audio}.gba` |
| mGBA suite menu | `../mgba-emu-suite/deploy/suite.gba` |

The suite menu is a throughput workload. Use the suite's individual tests for
conformance. The SM64 ROM runs a finite tour then displays its results. Use
the first 3,000 display frames to cover the tour with a short results-screen
tail. Compare the ROM's frame-hit and quality results alongside emulator
throughput.

## Repeat the fresh-start comparison

Pass any number of ROM paths. The script builds each emulator once and
prints a combined FPS table after the per-ROM timings, memory measurements,
and SHA-256 hashes.

```bash
python3 scripts/bench.py "$HOME/Games/gba/zeleste.gba" ../mgba-emu-suite/deploy/suite.gba
python3 scripts/bench.py --rom-list roms.txt
```

Use one unquoted path per line in a ROM list. Blank lines are ignored.
Relative paths resolve from the list file's directory, and `~` expands
to the home directory. Add the paths from the table above to run the
same local comparison.

The default is 3,000 frames per ROM. Use `--frames 10000` to repeat the longer
baseline. Both emulators use the bundled emibios image by default. Pass
`--bios /path/to/gba_bios.bin` to select another shared BIOS.

The runner needs Python 3, the Zig version pinned in `build.zig.zon`, CMake,
a native C toolchain, and a sibling `../mgba` checkout. It builds Zaza
`ReleaseFast` and mGBA `Release` with `BUILD_PERF=ON` under
`.zig-cache/bench/`. Each ROM runs with a fresh temporary configuration
directory. mGBA uses idle-loop detection. Use `--baseline /path/to/zaza-cli`
to compare against an earlier Zaza build.

Pass `--zaza /path/to/zaza-cli` to benchmark an existing candidate executable against mGBA or the selected baseline.

### Linked native block experiment

On ARM64 macOS or Linux, build the BIOS and cartridge JIT separately from the
default executable and pass it to the comparison script.

```bash
zig build cli -Doptimize=ReleaseFast -Dblock-jit=true -p .zig-cache/bench/linked
python3 scripts/bench.py --zaza .zig-cache/bench/linked/bin/zaza-cli ../ziggba/zig-out/interrupts.gba
```

The default build still enables the IWRAM JIT on supported hosts. The optional
backend discovers blocks by instruction bytes and links their successors on
the executing thread. In cartridge Thumb code, the idle detector runs first
and the stream can enter a block at a taken backward branch. A failed memory
or deadline guard returns control to the scheduler. [Implementation](../src/core/jit/blocks.zig) ·
[Measurements](./performance-experiments-archive.md#linked-native-blocks-in-bios-and-cartridge-rom)

### macOS JIT signing

The local ARM64 benchmark CLI is ad-hoc signed. Check the executable you are
actually timing with `codesign -dvv --entitlements - /path/to/zaza-cli`.
The benchmark binary's code-directory flags were `adhoc,linker-signed`,
with Hardened Runtime disabled and no entitlements. Zaza allocates executable
memory with `MAP_JIT`, switches the current thread to write mode to publish
instructions, restores execute mode and invalidates the instruction cache.
[Host implementation](../src/core/jit/platform.c)

A macOS app signed with Hardened Runtime needs the
`com.apple.security.cs.allow-jit` entitlement for JIT execution. Apple documents support for
one `MAP_JIT` region in that configuration. Zaza currently requests an IWRAM
arena per executing thread and a second arena for optional linked blocks.
Allocation failure falls back to ordinary execution. On macOS 27.2.1 a hardened test executable could allocate two regions with
the entitlement. Both allocations failed without it. On the same interrupt ROM,
the entitled CLI executed 953,404 guest instructions through linked native
blocks and the unentitled hardened CLI executed zero. Use a shared arena to
stay within Apple's documented limit when shipping both backends. [Apple's JIT porting guide](https://developer.apple.com/documentation/apple-silicon/porting-just-in-time-compilers-to-apple-silicon)

## Cartridge execution profiles

The shared core identifies the cartridge at initialization and dispatches to its runner once per frame. Each entry identifies a measured ROM revision by size, header code and full SHA-256. Unrecognized images use the standard runners. A save state uses the profile selected for its loaded cartridge.

To add a profile, start with a reproducible replay and a guest-PC profile. Identify a block from the guest instructions, implement its register and cycle effects, and compare it with timed single steps across device deadlines. Measure an uninstrumented release build against the preceding build on the target scene and an unrelated control. Use the same input for framebuffer, audio and state comparisons. [Advance Wars 2 replay](replays/aw2-cleanup.input)

## Profile a scene

Use the same starting battery save, BIOS, input schedule and frame range on
both cores. Copy each save to a temporary directory before every run. Use Zaza
`session` with `step <frames> <buttons>` and a local copy of mGBA's
`src/platform/test/perf-main.c` that calls `core->setKeys` before the
corresponding `core->runFrame` and `mCoreAutoloadSave` before reset for cases
with a battery save. Stock `mgba-perf` has no frame-indexed input option.
Generate screenshots separately and check that both replays reach the intended
scene. The [input guide](input.md) describes the Zaza commands.

Collect host stacks in separate runs to keep profiling overhead out of the
timings. On macOS, use Instruments Time Profiler or
`sample <pid> 5 1 -mayDie -file profile.txt` on a sufficiently long run.
For gameplay routes, restrict the samples to the measured frames. Keep
the sampled binary and its symbols alongside the trace for reproducible
symbolization. See [prior experiments](performance-experiments.md)
for scene-specific findings.

The local scene runs reused the earlier `zeleste-1-4/host.dylib` sampler
and the host symbols and category rules from `guest-profile/analyze.py`
under `.zig-cache/bench/`. The earlier guest-PC studies also mapped samples
to the ROM's ELF. The runs below attribute time to host code. For an
optimization A/B, use the earlier paired workflow with six alternating
pairs and separate framebuffer checks. Where a route has a long setup,
checkpoint it before timing Zaza and use the corresponding frame window
in mGBA.

### Gameplay inputs

Pairs below give a duration in display frames and the buttons held during that
interval. Apply the same pairs to each core.

- **Pallet Town.** Start with the local `zig-out/agent/leafgreen/pallet-town.sav`
  described in [Embedding libzaza](embedding.md). Step 700 with no input,
  repeat `4 A, 32 none` thirty times, then step 180 with no input. Measure
  from frame 1,960.
- **Harvest Moon farmhouse.** Use a copy of the `.sav` alongside the library
  ROM. Start with
  `450 none, 3 Start, 100 none, 3 A, 100 none, 3 A, 100 none`. Then for each
  button in the sequence below, hold it for 3 frames and release for 80.
  Follow it with another 120 presses of A using the same cadence. Measure
  from frame 12,628.
- **Pallet Town and farmhouse movement.** Repeat
  `32 Down, 48 Right, 48 Left, 32 Up, 40 none` fifteen times to measure
  3,000 frames.
- **Zeleste room (1, 4).** Use the local start-in-room build identified by
  the hash in the results below. The previously built copy lives at
  `.zig-cache/bench/zeleste-1-4/zeleste.gba`. Zeleste's build accepts the
  development start override `-- 1 4`. Step 120 with no input, then
  repeat `12 Right, 11 Right+A, 9 Right+B, 20 Right, 48 none, 12 Left, 14 Left+A, 54 none`
  sixteen times, for 3,000 frames including the initial pause. In Zaza
  session commands, hold multiple buttons by passing them as separate words.

```text
A Start A A A A A A Start A A A Start A A A Start A A Start Start Start Start
```

[November 2026 baseline, scene timings and host profiles](profiling-baseline.md) · [Performance findings](performance-experiments.md)
