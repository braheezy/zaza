# Profiling Zaza against mGBA

Use the headless runners for host throughput, CPU time and peak resident
memory. Each runner advances GBA display frames with software video, no
frameskip, and no desktop presentation or audio playback. Both cores still
emulate the audio hardware. The stock benchmark starts at cartridge entry with
no saved progress or controller input. Each result is the median of three
alternating pairs, including process startup and shutdown. This is a
fresh-start comparison. Workloads that stay on a title screen need a separate
gameplay replay.

## Silent desktop audio benchmark

Run `zig build bench-audio` from the checkout. It calls the same PCM queue and
render callback as the desktop player, writing stereo samples into memory. It
requires no ROM or audio device.

Each run schedules four seconds of normal-speed playback on a virtual clock.
The producer publishes one batch at the end of each GBA frame. The consumer
requests 256 stereo frames per callback at 44.1 or 48 kHz. In the stall cases,
the producer pauses for an extra 20 or 80 ms before publishing frame 120 and resumes
at its usual cadence. Callbacks continue throughout.

Queue delay measures the time from publication of a source sample to the start
of the callback that consumes it. The percentiles weight each consumed source
frame equally. First audio measures time from the start of the run. A gap is a
continuous stretch of silent output after playback starts, detected using a
constant nonzero stereo signal. The last column of the command output counts
source frames discarded on publication because the queue was full.

| Output | Schedule | First audio | Median queue delay | 95th percentile | Maximum | Gaps | Total gap time |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 44.1 kHz | Steady | 52.24 ms | 40.96 ms | 49.13 ms | 52.20 ms | 0 | 0 ms |
| 44.1 kHz | 20 ms stall | 52.24 ms | 31.30 ms | 47.85 ms | 52.19 ms | 0 | 0 ms |
| 44.1 kHz | 80 ms stall | 52.24 ms | 41.01 ms | 49.14 ms | 132.24 ms | 1 | 80.02 ms |
| 48 kHz | Steady | 53.33 ms | 42.26 ms | 50.36 ms | 53.26 ms | 0 | 0 ms |
| 48 kHz | 20 ms stall | 53.33 ms | 32.71 ms | 49.14 ms | 53.26 ms | 0 | 0 ms |
| 48 kHz | 80 ms stall | 53.33 ms | 40.83 ms | 49.28 ms | 130.28 ms | 1 | 76.98 ms |

The queue accepted every source frame in these runs. The initial 1,100-sample
threshold takes three producer batches to reach because two GBA frames supply
1,097 samples. Physical output latency and host scheduling jitter are outside
this measurement.

To repeat the lower-latency trial, run `zig build bench-audio -- --two-frame`.
It primes the queue at 1,097 samples on startup and after each underrun.

| Output | First audio | Steady median queue delay | Steady gaps | Gap after 20 ms stall | Gap after 80 ms stall |
| --- | ---: | ---: | ---: | ---: | ---: |
| 44.1 kHz | 34.83 ms | 23.55 ms | 0 | 21.97 ms | 80.02 ms |
| 48 kHz | 37.33 ms | 26.31 ms | 0 | 18.31 ms | 76.98 ms |

The player keeps the 1,100-sample default. It absorbed the 20 ms stall at both
output rates. The two-frame trial started 16–17 ms sooner but ran out of audio
once in each short-stall run. These results apply to the callback size and
stall timing above.

The tone check keeps the queue fed and measures one second of output at full
volume. It projects each tone onto sine and cosine at the input frequency to
recover its amplitude independent of phase. With the current linear resampler,
both output rates give −0.027 dB at 1 kHz, −1.738 dB at 8 kHz, and −4.017 dB
at 12 kHz. The 32,768 Hz native-rate control gives 0.000 dB to three decimal
places for all three tones.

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

## Instruction fetch and device deadlines

At batch entry the machine checks pending interrupts and DMA, computes the next device deadline, and asks the bus which memory backs the guest PC. ARM and Thumb each have a dispatch loop shared by EWRAM, IWRAM and VRAM. The selected mapping supplies the live bytes, address mirroring and fetch cost. The CPU fetches the lookahead before performing a store, so a write can change future instructions while the two prefetched opcodes keep their original values. The machine selects a new runner when execution changes memory region or instruction set. [Batch scheduler](../src/core/machine.zig) · [Instruction mappings](../src/core/bus.zig) · [CPU dispatch](../src/core/cpu.zig)

BIOS and cartridge code use the same mapping interface with fetch logic for BIOS protection and Game Pak wait states and prefetch. Device register accesses and switchable cartridge mappings use the timed bus. At a deadline the scheduler services the device before dispatching the next instruction. A guest-PC hotspot in a new region is a reason to check its mapping, fetch timing and handoffs before introducing another dispatch loop.

## Cartridge execution profiles

The shared core identifies the cartridge at initialization and dispatches to its runner once per frame. Each entry identifies a measured ROM revision by size, header code and full SHA-256. Unrecognized images use the standard runners. A save state uses the profile selected for its loaded cartridge.

The US Advance Wars 2 profile accelerates the same keypad polling loop in the intro and on the Mission 1 map. After checking the keys, callback, flag, registers, stack and cartridge fetch state, the runner records one uninterrupted pass with the ordinary Thumb interpreter. It can then reconstruct the state of any instruction in that pass. When a device event falls inside the loop, it advances the CPU to the exact instruction boundary, services the event and respects the caller's instruction budget.

DMA can change both the loop's inputs and the cost of the next instruction fetch. After a stall, the runner checks the live inputs and stack, then executes ordinary instructions until the fetch state matches. IRQ entry, the reset chord and a callback that takes its work branch all go through ordinary execution. The trace lasts one frame run. [Profile implementation](../src/hardware/cartridge_profile.zig) · [Benchmark and correctness checks](performance-experiments.md#advance-wars-2-idle-loop-at-device-boundaries)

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

## November 26, 2026 baseline

Apple M3 Pro, macOS 27.2.1, native arm64. Zaza used core sources from
`ae113c7` and a worktree with local build targets for the embedding examples.
Zig was
`0.16.0-dev.3142+5ccfeb926` and mGBA was `feeea8f5c`. Both runners used
emibios SHA-256 `95e6c8a6c236ed8e2629bdb60bc75791434c4f08ca69ad2305e30ca3f3c29d1b`.

### Fresh start, 10,000 display frames

Higher frames/s and lower CPU ms/frame indicate less time spent emulating
the workload. Each metric has its own median. ROM hashes are SHA-256
prefixes.

| ROM | SHA-256 prefix | Zaza frames/s | mGBA frames/s | Zaza CPU ms/frame | mGBA CPU ms/frame | Zaza RSS MiB | mGBA RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Harvest Moon | `ca6cebe7211b` | 3,163 | 4,618 | 0.315 | 0.216 | 11.00 | 15.78 |
| Pokémon LeafGreen | `2f978f635b95` | 2,230 | 3,407 | 0.448 | 0.292 | 19.00 | 55.91 |
| Zeleste | `0a307df32f7b` | 2,245 | 3,124 | 0.444 | 0.320 | 11.69 | 25.19 |
| SM64 tour plus results screen | `e4430508f8a2` | 4,499 | 2,810 | 0.222 | 0.355 | 3.97 | 9.75 |
| Bad Apple | `d0700df61998` | 2,827 | 2,666 | 0.353 | 0.374 | 31.11 | 64.03 |
| All Ten | `a89d07b3932f` | 7,492 | 5,360 | 0.133 | 0.186 | 3.02 | 7.89 |
| Maxmod XM | `90a784e0a228` | 3,990 | 9,159 | 0.250 | 0.109 | 3.11 | 8.11 |
| Maxmod SFX | `637359ddc9fd` | 8,235 | 24,581 | 0.121 | 0.040 | 3.03 | 7.92 |
| ziggba bgAffine | `4c5b44fce425` | 7,839 | 13,179 | 0.127 | 0.076 | 2.98 | 7.84 |
| ziggba mode4fliplz | `083213a059d9` | 18,793 | 84,550 | 0.053 | 0.012 | 2.98 | 7.80 |
| ziggba audio | `0c273d724415` | 3,652 | 3,979 | 0.274 | 0.251 | 3.25 | 8.30 |
| mGBA suite menu | `8cf68cd31c54` | 4,867 | 8,365 | 0.205 | 0.119 | 3.53 | 8.28 |

### Scene timings and host profiles

Each timing is the median of three alternating pairs over 3,000 display
frames. The farmhouse and Pallet Town timings begin after their setup inputs.
Three separate profiling runs per emulator and scene recorded host program
counters and stacks using `SIGPROF` at nominal intervals of 701, 1,021 and
1,381 µs. The hotspot columns list prominent CPU or renderer symbols from
those runs.

| Scene | Zaza CPU s | mGBA CPU s | Zaza hotspot | mGBA hotspot |
| --- | ---: | ---: | --- | --- |
| Harvest Moon farmhouse | 0.950 | 0.762 | Cartridge Thumb and IWRAM ARM execution | Mode 0 background rendering, ARM run loop |
| LeafGreen Pallet Town | 1.255 | 0.948 | Cartridge Thumb and IWRAM ARM execution | ARM run loop, Mode 0 background rendering |
| Zeleste room (1, 4) | 1.009 | 0.759 | Cartridge Thumb execution | ARM run loop |
| SM64 tour through frame 3,000 | 1.450 | 1.471 | IWRAM ARM execution | ARM run loop, Mode 4 rendering |
| Bad Apple through frame 3,000 | 0.983 | 1.175 | Bus reads and writes | ARM run loop, Thumb conditional branches |
| Maxmod XM through frame 3,000 | 0.614 | 0.250 | Affine row composition and sampling | ARM run loop, device events |
| ziggba bgAffine through frame 3,000 | 0.386 | 0.226 | Affine row composition and sampling | Mode 2 background rendering |

Pallet Town matched at frames 1,960 and 4,960 with a 117-pixel difference at
frame 1,992. The farmhouse captures showed the same room with differences
in dialogue, camera position and the player position. Zeleste started with
35 differing pixels and matched at frame 3,000. The SM64 runners showed
the same final results at frame 3,000, with 1,228 game frames and a 99.7%
frame-hit rate at 30 fps. Bad Apple matched at frame 3,000 after smaller
differences at frames 500 and 1,500. Maxmod XM and bgAffine matched at
frames 500, 1,500 and 3,000. The Maxmod XM snapshots were single-color frames.
Audio output was outside the capture comparison.

The farmhouse save hash starts with `ba170d765d84` and the Pallet Town save
hash starts with `e8576216306f`. The Zeleste room ROM SHA-256 is
`8a651febf0129a8ccbdbd319a8275209056ba88d859ec60f2d3b0f0ca5678f04`.
Local raw timings, captures, drivers and samples are in
`.zig-cache/bench/2026-11-26/`.

### bgAffine follow-up

Use ziggba's bgAffine demo as the primary affine renderer workload. It uses
Mode 1 with tiled affine BG2 under a regular BG0 text overlay. With no input,
it stays at angle zero. For a second workload, step
`120 none, 600 Right, 480 none, 1200 Left, 600 Right` to exercise rotation in
both directions and hold a nonzero angle.

Each workload used six alternating 3,000-frame timing pairs and six
separate sample runs per core at the intervals from the earlier Zeleste room
profile.

| bgAffine workload | Zaza median CPU s | mGBA median CPU s | Zaza samples in `composeAffineRow` and `AffineLine.pixel` |
| --- | ---: | ---: | ---: |
| Angle zero | 0.402 | 0.231 | 832/1,291 (64%) |
| Rotation | 0.524 | 0.345 | 799/1,342 (60%) |

Both emulators matched at all three angle-zero checkpoints and at rotation
frames 120, 720, 1,200, 2,400 and 3,000. Local timings and captures are in
`.zig-cache/bench/bgAffine-followup/`.

### Tiled affine scanline optimization

The tiled affine path computes the map layout and, for non-wrapping maps,
the visible span once per scanline. It advances source coordinates across the
span and retains palette indices until the final color conversion. It
shares clipping with affine sprites and uses the per-pixel path for bitmap
backgrounds, horizontal mosaic, and composition that needs effects.

The table compares the original Zaza build against the optimized build using
six alternating 3,000-frame pairs. Time is median process CPU. The change
column uses the median of the paired differences in percentage terms. Frame
captures were taken in separate runs and matched byte for byte.

| Workload | Original CPU s | Optimized CPU s | Paired change | Matching captures |
| --- | ---: | ---: | ---: | ---: |
| bgAffine at angle zero | 0.380 | 0.255 | −32.9% | 22 |
| bgAffine with rotation | 0.507 | 0.362 | −28.5% | 24 |
| Maxmod XM | 0.601 | 0.600 | −0.2% | 22 |
| Zeleste fresh start | 1.332 | 1.332 | −0.2% | 22 |

Raw data and the replay driver are in `.zig-cache/bench/bgAffine-optimization/`.
Profile the optimized rotation route before changing the remaining tile
lookups or palette conversion.

### Mode 4 page-flip deep dive

The ziggba `mode4fliplz` ROM decompresses two images at startup,
copies them into the Mode 4 pages, and flips every 120 VBlanks.
Holding Start pauses the flip counter. The pause replay steps 121 frames
with no input, holds Start for 119 frames, then releases for 2,760.
Zaza and mGBA matched at all nine captured frames across the pause and
flip sequence.

On Zaza `4ab65c3`, 1,435 of 1,780 host samples were in LCD rendering
over frames 501–30,000. The mGBA `feeea8f5c` scanline diagnostic from the
earlier SM64 experiment skipped 475,404 of 479,874 callbacks (99.1%).
Forcing the same mGBA diagnostic build to redraw each row raised its median
CPU time from 0.037 s to 0.185 s over 3,000 frames in six alternating pairs.

Zaza now reuses a completed RGB row for plain Mode 4 when its live source
indices and background palette match. Each scanline still samples the
current page and affine registers at HBlank. The cache adds about 38 KiB
per machine and is rebuilt after loading a desktop save state.

| 3,000-frame replay | Original Zaza CPU s | Cached Zaza CPU s | Median paired CPU change | Matching captures |
| --- | ---: | ---: | ---: | ---: |
| mode4fliplz automatic flips | 0.161 | 0.044 | −72.8% | 22 |
| mode4fliplz Start pause | 0.162 | 0.044 | −72.8% | 23 |
| Bad Apple | 0.957 | 0.861 | −10.0% | 22 |
| SM64 tour | 1.424 | 1.420 | −0.5% | 22 |
| bgAffine rotation | 0.365 | 0.363 | −0.6% | 24 |

In direct timing pairs with the optimized build, the Start-pause replay
took 0.0436 s on Zaza and 0.0342 s on mGBA. Over frames 501–30,000,
Zaza took 0.353 s and mGBA took 0.319 s. On the longer run, byte comparisons
for reuse accounted for 54 of 357 Zaza samples and device timing and service
accounted for 110. Measure the palette and row comparisons separately
before expanding the cache or adding write-side invalidation.
Raw timings, samples, and captures are in `.zig-cache/bench/mode4fliplz-study/`.

### Maxmod XM and SFX

The local Maxmod demos use Mode 3 for a static screen. XM starts its track
automatically. The SFX bank has two samples on A and B. The triggered replay
starts with 120 frames of no input and alternates one-frame A and B presses
every 30 frames through frame 3,000. Separate 600-frame captures confirmed
audio on both cores for XM and triggered SFX. Idle SFX produced silence.
The mGBA capture explicitly sets volume to 256 and mute to zero.

With Zaza `4d0bd53`, the LCD renderer accounted for 794 of 2,092 host
samples on XM and 573 of 897 on idle SFX. The mGBA redraw diagnostic
skipped 479,520 of 479,874 draw callbacks for both ROMs. In six paired
3,000-frame runs, forcing redraw added 0.192 CPU seconds on XM and 0.190
seconds on idle SFX.

The bitmap cache now also reuses plain Mode 3 scanlines by comparing their
direct-color source bytes. The Mode 3 and Mode 4 paths share a buffer sized
for Mode 3, adding 37.5 KiB per machine over the Mode 4-only implementation.
Six alternating Zaza pairs measured the change. The final columns come from
separate pairs against mGBA with volume set to 256 and mute set to zero.
The triggered head-to-head comparison excludes the initial 120 frames.

| Workload | Zaza CPU reduction | Current Zaza CPU s | mGBA CPU s |
| --- | ---: | ---: | ---: |
| XM playback | 35.3% | 0.392 | 0.248 |
| SFX idle | 61.4% | 0.146 | 0.130 |
| SFX triggered | 54.3% | 0.194 | 0.147 |

The three Zaza replays produced 237 matching framebuffer captures and
byte-identical WAV files before and after the change. Nine framebuffer samples
also matched mGBA at GBA color depth. Mode 4 page flips and Bad Apple served as
additional regressions, with 44 matching captures and CPU changes under 1%.

After caching, 929 of 1,118 XM samples were in CPU and bus work.
`cpu.runArmIwram` was the highest identified host symbol. Map its samples to
the guest mixer routines before choosing another optimization. Raw timings,
audio, and profiles are in `.zig-cache/bench/maxmod-study/`.

### mGBA suite menu

The suite rewrites 640 tile-map entries every display frame and waits for
VBlank. On Zaza `28b8de6`, CPU and bus work accounted for 535 of 675
idle-menu samples. The cartridge Thumb runner was the hottest host symbol.
The mGBA scanline diagnostic skipped 479,355 of 479,874 draw callbacks,
but forcing redraw raised median CPU time by only 0.061 s over 3,000 frames.
That accounts for about a quarter of the original 0.259 s gap.

Zaza now uses its existing mapped VRAM access path for halfword and word
transfers in cartridge Thumb batches. Byte accesses and unmapped VRAM
still use the ordinary bus. Six alternating ReleaseFast pairs measured
both an idle start and navigation. The navigation replay starts with
120 idle frames, then alternates groups of eight Down and eight Up presses.
Each press lasts one frame and is followed by 59 released frames.

| 3,000-frame replay | Original Zaza CPU s | Optimized Zaza CPU s | Median paired CPU reduction | Matching captures |
| --- | ---: | ---: | ---: | ---: |
| Suite menu idle | 0.619 | 0.465 | 24.8% | 22 |
| Suite menu navigation | 0.620 | 0.465 | 24.8% | 97 |
| Zeleste fresh start | 1.326 | 1.313 | 1.0% | 22 |
| Bad Apple | 0.877 | 0.874 | 0.3% | 22 |

Direct retiming against mGBA put the optimized idle menu at 0.464 s versus
0.349 s and navigation at 0.466 s versus 0.351 s. All nine sampled frames
matched mGBA at GBA color depth. The optimized build also passed the suite's
1,552 Memory checks and matched the original build's results screen.
A regression test compares batched and single-step VRAM access through
HBlank with prefetch on and off.

The cartridge Thumb runner remains the largest identified CPU cost. An
idle-menu profile of guest PCs can locate the next common instruction
sequence before changing dispatch further. Raw timings, captures, and
samples are in `.zig-cache/bench/suite-menu-study/`.
