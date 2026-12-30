# Profiling Zaza against mGBA

Use the headless runners to compare host throughput. Each runner advances GBA display frames with software video, no
frameskip, and no desktop presentation or audio playback. Both cores still
emulate the audio hardware. The stock benchmark starts at cartridge entry with
no saved progress or controller input. Each result is the median of three
alternating pairs, including process startup and shutdown. This is a
fresh-start comparison. Workloads that stay on a title screen need a separate
gameplay replay.

## Threaded video

Run the built-in ARM cartridge or supply a ROM, a warmup frame count and
a measured frame count. Add `--affine` to request the desktop player's
extra samples for transformed backgrounds.

```sh
zig build bench-video -Doptimize=ReleaseFast
zig build bench-video -Doptimize=ReleaseFast -- "game.gba" 600 1200 --affine
```

The [benchmark](../test/bench_video.zig) starts at cartridge entry with no
input. It compares every native frame, text fetch latch and enabled affine
sample in a separate verification pass. It then restores the same checkpoint
before each run and reports median wall-clock FPS for three alternating
pairs. Timings include CPU, devices, drawing and worker synchronization.
They exclude startup, snapshot copies for comparison, GPU presentation and
audio playback. The worker row count shows how much drawing was delegated
during verification.

The built-in cartridge keeps the ARM CPU busy scrolling one affine layer
over another with alpha blending and mosaic. It exercises sustained overlap.
A game that waits for VBlank during scanout has less work to overlap.
The [worker](../src/display/worker.zig) starts after four lines and takes
the next lines in groups of 16. A full frame requires 11 notifications,
down from 21. Each row uses registers, pixel masks, palette, latched OAM
and VRAM captured before HBlank DMA. Unchanged snapshots are shared within
a frame. If a fourth VRAM image is needed, the frame runner drains queued
lines and resumes inline drawing while VRAM keeps changing during scanout.

The [scheduler](../src/display/scanline_cache.zig) looks for both CPU work
and drawing during visible lines. It discounts HALT and long idle polls.
Each enhanced row contributes three additional samples per pixel. After two
light frames the worker sleeps until emulation and drawing are busy again.

### Apple Silicon results

The updated scheduler verified all 8,400 frames below on macOS. It reduced
worker rows from 48,480 to 960 for Mario Kart and from 159,360 to 128,800
for native Castlevania. The built-in scroll gained 48.5%, Castlevania at
2× gained 14.4%, and Advance Wars 2 gained 7.7% over inline drawing in
this run. Mario Kart lost 3.4%. Native Castlevania lost 13.1% in that
panel and 1.4% in a repeat alongside the previous build. These are
scene-specific measurements. Fewer handoffs do not guarantee higher FPS.

The following table records the first implementation at `a3b77d2` in
ReleaseFast on macOS, with other builds idle. All 8,400 measured frames
matched in the verification pass. The worker column counts scanlines
regardless of the number of samples per pixel. Only the second row requests 2× affine sampling.

| Scene | Warmup | Frames | Worker rows | Single FPS | Threaded FPS | Change |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Built-in ARM scroll | 4 | 600 | 96,000 | 1,034 | 1,569 | +51.7% |
| Castlevania – Aria of Sorrow (USA), 2× affine | 600 | 1,200 | 192,000 | 1,297 | 1,592 | +22.8% |
| Castlevania – Aria of Sorrow (USA) | 600 | 1,200 | 159,360 | 2,506 | 2,499 | −0.3% |
| Mario Kart – Super Circuit (USA) | 600 | 1,200 | 48,480 | 7,679 | 7,490 | −2.5% |
| Advance Wars 2 – Black Hole Rising (USA) | 0 | 3,000 | 323,514 | 6,026 | 5,947 | −1.3% |
| ziggba bgAffine | 600 | 1,200 | 0 | 33,780 | 33,664 | −0.3% |

For a separate stock comparison, three alternating 1,800-frame CLI sessions
on the same ARM scroll cartridge measured 1,026 FPS at `008208f`, 1,045 FPS
with the new default and 1,566 FPS with `--threaded-video`. The final BMP
and full WAV matched stock for 1,800-frame replays of the scroll, Castlevania
and Advance Wars 2. The simulated workload shows what sustained parallel
work can achieve. The game results support keeping the option off by default.

## Time a desktop bug report

Build the headless runner with `zig build cli -Doptimize=ReleaseFast`, then run `zig-out/bin/zaza-cli replay-bundle report.zip --runs 5`. The runner resolves the game once, restores the captured checkpoint for each sample, and verifies every run. Compare `run_ns` or `median_ns` from equivalent builds against the same bundle. The JSON identifies the runner revision, optimization mode, architecture, block JIT setting, and verified endpoint. See [diagnostic bundle playback](input.md#run-a-diagnostic-bundle-headlessly) for library selection, patch stacks and BIOS matching.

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

Run `zig build bench-audio -- --low` for Low (800 samples) or substitute
`--high` for High (1,800 samples). The earlier `--two-frame` trial uses
1,097 samples and starts on the same batch as Low in this simulation.

| Buffer | Output | First audio | Steady median queue delay | Gap after 20 ms stall | Gap after 80 ms stall |
| --- | --- | ---: | ---: | ---: | ---: |
| Low | 44.1 kHz | 34.83 ms | 23.55 ms | 21.97 ms | 80.02 ms |
| Low | 48 kHz | 37.33 ms | 26.31 ms | 18.31 ms | 76.98 ms |
| High | 44.1 kHz | 69.66 ms | 58.38 ms | 0 ms | 80.02 ms |
| High | 48 kHz | 69.33 ms | 58.26 ms | 0 ms | 82.31 ms |

All three settings ran without gaps under steady delivery. Balanced absorbed
the 20 ms stall at both output rates. Low started 16–17 ms sooner but ran
out of audio once in each short-stall run.

The tone check measures one second of output at full volume. It projects each
tone onto sine and cosine at the input frequency to recover amplitude independent
of phase. The benchmark fails if any measured gain differs from unity by more
than 0.1 dB. The 24-tap Blackman-windowed sinc adds 12 source samples of delay
(0.37 ms at normal speed) beyond the queue measurement.

| Conversion | 1 kHz | 8 kHz | 12 kHz |
| --- | ---: | ---: | ---: |
| Native 32,768 Hz | 0.000 dB | 0.000 dB | 0.000 dB |
| Previous linear, 44.1 and 48 kHz | −0.027 dB | −1.738 dB | −4.017 dB |
| Windowed sinc, 44.1 and 48 kHz | −0.004 dB | −0.003 dB | −0.004 dB |

## Linux playback during gameplay

Run `zig build run -Doptimize=ReleaseFast -- --audio-stats path/to/game.gba` and exit normally for a summary of the [player audio queue](input.md#linux-player). The silent benchmark above uses a fixed resampling rate. The Linux player adjusts the rate to compensate for clock drift.

A Zeleste prologue trial compared revision `0429f91` with Linux audio pacing enabled in a second build. Both ReleaseFast builds used an i5-13600KF, a Radeon RX 6800, a private 60 Hz Gamescope session and PulseAudio at 48 kHz. Each run replayed the same inputs. After 90 desktop frames of warmup, the instrumented player recorded 3,600 frame intervals and the queue depth after each audio request. All four final images matched the headless replay.

| Display | Pacing | Mean queue in first 10 s | Mean queue in last 10 s | 99th percentile frame interval |
| --- | --- | ---: | ---: | ---: |
| Wayland | Fixed | 74.64 ms | 76.50 ms | 17.87 ms |
| Wayland | Adaptive | 41.46 ms | 33.67 ms | 18.01 ms |
| Xwayland | Fixed | 31.24 ms | 33.02 ms | 18.40 ms |
| Xwayland | Adaptive | 33.01 ms | 33.73 ms | 18.70 ms |

All four runs sustained 59.73 FPS with zero queue underruns and zero dropped source frames during gameplay. The initial queue depth varied with startup timing. These single runs measure queue stability, not a consistent latency difference between display servers. Frame intervals use the time between returns from Mach's presentation call. The measurements exclude physical display and audio output latency.

### Linux startup

The Linux player opens the audio device while it prepares the cartridge and save file. If the first presentation runs more than one frame late, the player can run one extra frame before it sleeps. The audio buffer still needs the same number of samples before playback starts.

On the same hardware and Gamescope setup, we alternated the previous player (`e3751d3`) and the updated player. Each cell shows the median time across four Zeleste launches per build and display. The timer stopped when the audio callback first took samples from the game. Zeleste starts with silence, so these times exclude the wait for audible sound.

| Display | Timer start | Previous | Updated |
| --- | --- | ---: | ---: |
| Wayland | Process launch | 247 ms | 196 ms |
| Wayland | First presentation returned | 24 ms | 9 ms |
| Xwayland | Process launch | 196 ms | 171 ms |
| Xwayland | First presentation returned | 22 ms | 12 ms |

All 16 runs matched the headless image at frame 120. No callback ran short of samples between the start of playback and the last frame. The Direct Sound test ROM produces sound immediately. In two trials per build and display, its median delay after presentation also fell on both displays. Total launch time varied more, especially on Xwayland.

### First Vulkan frame on Linux

We timed the first Mach tick in a ReleaseFast build with the PulseAudio shutdown fix. We ran the Direct Sound ROM for 12 frames per launch in the same Gamescope setup. All 40 launches exited normally and produced the same final image. Each column gives the median of 20 launches. Stage medians need not add up to the median for the whole tick.

| Stage | Wayland | Xwayland |
| --- | ---: | ---: |
| Start of tick to GPU instance request | 49.16 ms | 8.75 ms |
| Create the Vulkan instance | 63.87 ms | 63.90 ms |
| Select the adapter | 4.06 ms | 4.11 ms |
| Create the device and get the queue | 5.07 ms | 5.03 ms |
| Create the surface | 0.39 ms | 0.70 ms |
| Create the swap chain | 1.98 ms | 2.49 ms |
| Finish window setup and render | 2.12 ms | 2.13 ms |
| Present the frame | 0.33 ms | 0.63 ms |
| Whole first tick | 127.74 ms | 90.29 ms |

These measurements include the Gamescope Vulkan layer. They stop when the tick returns. Gamescope also warned about a second swap chain on the same surface. The trace shows that Mach replaced the swap chain after the first presentation.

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

## Licensed game catalog

[licensed-games.txt](../scripts/bench/licensed-games.txt) lists one title per
licensed release entry, excluding GBA Video. Regional names share a line under
the first listed title. The source is Wikipedia contributors’ [List of Game Boy
Advance games](https://en.wikipedia.org/w/index.php?title=List_of_Game_Boy_Advance_games&oldid=1392226376)
([CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/)), reduced to
the 1,538 primary titles with formatting removed. The same source provides
the region codes and alternate titles in `scripts/bench/regions.tsv`.

Run `task missing` to scan `~/Games/gba` or `task missing -- /path/to/roms`
for another directory. The scan matches SHA-1 hashes against the library
database, then matches release names to catalog titles using regional names
and `aliases.tsv`. Unknown dumps and unmatched names can leave games listed
as missing. ZIP, RAR and 7z contents count toward ownership (RAR and 7z
require `7z` on PATH).

The task refreshes `zig-out/bench/missing.txt`, its North American subset
`missing-na.txt`, and `available-roms.txt` for `--rom-list`. The benchmark list
uses one loose cartridge per title, preferring USA releases.

## Peak resident memory

Run `python3 scripts/bench-memory.py ~/Games/gba > zig-out/bench/memory.csv`
with the same headless runners as the site speed test. The script builds Zaza
in ReleaseFast and uses the installed mgba-perf. Add `--nba` for NanoBoyAdvance.
CSV goes to stdout and the summary goes to stderr. A failed trial stops the
run so every reported mean covers the same games.

The defaults are `--count 30 --seed 42 --frames 3000`. The script shuffles
the sorted library and skips duplicate ROM contents. Keep the library and seed
fixed across revisions. Check the sampled names before comparing runs.
Each runner cold boots once per game without input in a fresh process.
On macOS and Linux, wait4 returns the process high-water mark for resident
memory. The CSV normalizes it to bytes. The summary averages those peaks
with equal weight per ROM. This includes startup, resident ROM pages and
shared mappings. ROM size and loading strategy can dominate the result.
Compare on one host and OS. Use a longer replay for sustained gameplay
or suspected memory growth.

## Saving and resuming benchmarks

Use `python3 scripts/bench.py --all --jobs 2 ~/Games/gba` to run two ROMs
at once. The default is one. Each worker runs its emulators sequentially.
Rows are written as results become available. Changing the worker count
reuses saved scores. For comparable timing conditions, keep the worker
count fixed or use `--fresh` when changing it.

Every mode saves each completed ROM, including losses. Rerun the same command
after an interruption. Saved scores appear in the report without repeating
trials. The interrupted game restarts.
If a runner exits unsuccessfully or returns invalid output, its CSV cell
reads `FAILED`. The other runners continue. Rerunning retries failed cells
and reuses successful scores. Only complete pairs enter the summary. Reuse requires identical ROM, BIOS and
runner contents, runner order, boot mode and frame count. Use `--fresh` to
replace timings for the selection.

Reports live in `zig-out/bench/`. The default filenames are `results.csv`
for `--all`, `comparison.csv` for named runners, `baseline.csv` for a baseline
and `mgba.csv` for the default comparison. Each run regenerates the CSV for
its selection. Keep the adjacent `.csv.sqlite3` checkpoint to resume. Use
`--results PATH` for a separate report and checkpoint. No redirection needed.

## Refresh the Pages benchmark table

Run `task benchmarks` for the 20 largest relative losses to mGBA in the current
site data. Arguments after `--` replace the default `--slowest 20`.

```bash
task benchmarks -- --slowest 50 -j 2
task benchmarks -- --all -j 2
```

The first command compares Zaza and mGBA. The second runs all three emulators
over the whole library. Both use `scripts/bench.py --update-site` and the usual
checkpoints. Add `--fresh` to remeasure cached scores. The site uses 3,000-frame
cold boots with bundled emibios. Only existing public ROM names are updated.
A missing Zaza or mGBA score leaves the row unchanged. A two-runner comparison
keeps the existing NanoBoyAdvance score.

Refresh `/benchmarks.html` in `task site` to see completed rows. Review and
commit `site/benchmarks.csv` to publish through CI on main. Periodically refresh
the full library so regressions in previous wins also show up.

## Refresh the homepage speed chart

Run `task benchmarks:home` for fresh timings of the five games in
[games.txt](../scripts/bench/games.txt). The task runs Zaza, mGBA,
and NanoBoyAdvance sequentially for three trials per game. Keep the
machine idle during the run. Use `task benchmarks:home RESUME=1` to reuse
completed results after an interruption.

The task writes `zig-out/bench/home.csv` and updates `site/speed.json` once
all 15 scores are available. It also refreshes those five rows in
`site/benchmarks.csv` as each game completes. Preview with `task site` and
commit both site files together to publish through CI on main.

## Benchmark multiple emulators

Use the upstream source releases for mGBA 0.11.0 and NanoBoyAdvance
1.8.3. The Mac helper expects Apple Clang, CMake, Homebrew fmt 12.1 or later
and SDL2. It builds mgba-perf and a headless NanoBoyAdvance host.
Pass paths to unpacked sources in this order.

```bash
bash scripts/bench/macos.sh ../mgba-0.11.0 ../NanoBoyAdvance-1.8.3
python3 scripts/bench.py --all --rom-list scripts/bench/games.txt
python3 scripts/bench.py --emulators zaza,mgba ~/Games/gba
```

`--all` selects Zaza, mGBA and NanoBoyAdvance. `--emulators` runs only
the listed names in order, ignoring case. `nba` is short for NanoBoyAdvance.
Zaza builds automatically when selected. Use repeated `--emulator NAME=PATH`
arguments to compare custom runners against Zaza.

In these CSV modes, all selected runners boot through the same BIOS
(emibios 0.2.2 by default). Each process starts with an isolated copy of
the ROM. Timing excludes the copy and includes startup and shutdown.
The middle trial reverses the runner order. CSV columns contain frames
per second for the median elapsed time over three trials.
The site uses the arithmetic mean of those scores across games.
The comparison covers startup and unattended title sequences only.

The Mac helper builds each release under `.zig-cache/bench/mgba-VERSION-build/`.
The site and memory tasks default to 0.11.0. Set `MGBA_PERF` to a different
mgba-perf executable to override that choice or the sibling checkout used
for cartridge-entry runs. The scripts read the version from the runner.

Each retest replaces the previous score and mGBA version for that ROM.
The FPS chart shows the newest release represented in the data. Its average
includes games awaiting a retest. The homepage and memory charts show the
versions used for their respective samples. Earlier site scores and unversioned recorded wins
use 0.10.5. Recorded wins only skip games for the matching version.

Use the name `mGBA` for mgba-perf. Other runners take positional BIOS path,
ROM path and frame count arguments, then print `ok FRAME_COUNT` on the last
line after running the requested number of frames. Named comparisons ignore
recorded wins. Omit all selection flags for the usual cartridge-entry comparison.

## Repeat the fresh-start comparison

Pass any number of ROM paths. The script builds each emulator once and
reports each ROM and each completed run’s elapsed time on stderr, then
prints one table on stdout with the ROM title, Zaza FPS, reference FPS and their ratio.
FPS is the frame count divided by median elapsed time across three runs.

```bash
python3 scripts/bench.py "$HOME/Games/gba/zeleste.gba" ../mgba-emu-suite/deploy/suite.gba
python3 scripts/bench.py --rom-list roms.txt
python3 scripts/bench.py ~/Games/gba --count 10 --random
```

Directory inputs include nested files with a case-insensitive `.gba` extension, sorted by path. `--count N` caps the total across inputs. Add `--random` to sample distinct paths without replacement. Omitting the count runs the full selection.

```bash
python3 scripts/bench.py ~/Games/gba --slowest 10 --record
python3 scripts/bench.py ~/Games/gba --fastest 10 --record
```

`--slowest N` and `--fastest N` match ROM filenames without the `.gba` extension
against [the site results](../site/benchmarks.csv). Both run up to N
available ROMs where Zaza lost to mGBA. `--fastest` starts with the Zaza/mGBA
FPS ratio closest to 1 from below. `--slowest` starts with the lowest ratio.
For mGBA comparisons, both skip recorded wins before applying the limit.
Add `--record` to log new wins so subsequent runs advance through the list.
Only `--update-site` changes the site CSV. Choose one ranking option and omit `--count` and `--random`.

```bash
python3 scripts/bench.py ~/Games/gba --count 10 --random --record
```

`--record` skips recorded winners by SHA-256 before applying `--count` or
random sampling, and benchmarks each remaining ROM image once. It appends a
win to the checkout's local `.bench-wins.jsonl` when Zaza's median-based FPS
strictly exceeds mGBA's. SHA-256 also recognizes renamed copies. Random mGBA
comparisons skip recorded winners even without `--record`. Use explicit ROM
paths without `--record`, `--random`, `--slowest` or `--fastest` to include recorded
winners. Use `--fresh` to remeasure them. The record accumulates
wins across builds and benchmark settings. Move it aside to start a fresh
pass under a single configuration. Comparisons using `--baseline` do not use
the record.

Interactive terminal runs invoke Glow once after all measurements, with paging disabled, to render the comparison table. Redirected output and recognized agent or CI sessions use plain text. Pass `--plain` to force it.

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
`.zig-cache/bench/`. The benchmark Zaza binary embeds the fixed revision label
`benchmark` so unrelated Git changes preserve Zig's compile cache. Each ROM
runs with a fresh temporary configuration directory. mGBA uses idle-loop
detection. Use `--baseline /path/to/zaza-cli` to compare against an earlier
Zaza build.

Pass `--zaza /path/to/zaza-cli` to benchmark an existing candidate executable against mGBA or the selected baseline.

### Compare instruction families across memory regions

Six small cartridges exercise signed ARM polling, mixed-width and immediate word transfers, an IWRAM ARM mixing loop with two RAM spans, and a Thumb cartridge-read loop running in each work RAM bank. The word loop and the IWRAM Thumb loop provide controls for established paths. Build them from the repository root with Clang's ARM assembler and Zig. [Workloads](../test/bench_cpu_paths.S)

```bash
(
set -e
out=.zig-cache/bench/cpu-paths
mkdir -p "$out"
for workload in ARM_SIGNED_POLL ARM_MIXED_TRANSFERS ARM_WORD_CONTROL ARM_IWRAM_MIXED_SPANS THUMB_EWRAM THUMB_IWRAM; do
    clang -target armv4t-none-eabi -D"$workload" -c test/bench_cpu_paths.S -o "$out/$workload.o"
    zig objcopy -j .text -O binary "$out/$workload.o" "$out/$workload.gba"
done
python3 scripts/bench.py --frames 1500 "$out"/*.gba
)
```

Add `--baseline /path/to/previous/zaza-cli` for a before-and-after comparison. Use the same commercial replay or opening panel on both builds to measure how often games benefit.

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
[Host implementation](../src/core/jit/platform.zig)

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

## Profile a group of slow openings on macOS

Start with a fresh comparison on the current build. Site scores can span builds.
Keep exploratory reports separate from the published table.

```bash
python3 scripts/bench.py --emulators zaza,mgba --slowest 40 ~/Games/gba --results zig-out/bench/probe.csv
python3 scripts/bench-profile.py --report zig-out/bench/probe.csv --count 16
```

The profiler selects local losses by extra time for the same frame count,
using `1 / Zaza FPS - 1 / mGBA FPS`. This favors openings where removing a
bottleneck could save the most time. Without `--report` it uses the site CSV.
Pass `--rom-list FILE` to repeat a fixed group. Use the same `--frames` and
`--zaza` as the comparison. Each profile runs a separate cold boot under
macOS `sample` for up to 30 seconds. Keep profiles out of timed comparisons.

The default output directory is `.zig-cache/bench/profiles`. Keep `panel.txt`
for before-and-after runs. In `shares.csv`, each column after the first three
is one ROM. Each value is the percentage of main-thread samples in that
function at the top of the stack. The mean weights each ROM equally. The
next column counts openings where that function reached 5%. macOS omits
symbols with fewer than five samples, so small shares can appear as zero.
Inspect the numbered raw profiles to distinguish callers and specializations.

Before changing a shared runner, check which guest instructions account for
the samples in multiple ROMs. The same function can handle unrelated loops.
Keep a few unprofiled titles that use the same operation for validation, plus
unrelated controls. Compare alternating uninstrumented runs, final images,
and complete audio. Check the smallest instruction and cycle budgets against
timed steps, including cases that must fall back.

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

### BizHawk movie synchronization

The June 2016 *The Land Before Time Game Complete WIP* BK2 declares BizHawk
1.11.6 with VBA-Next, 29,129 frames and `SkipBios=true`. The exact USA ROM
has SHA-1 `e546d90befc9fefc0dce4b72890791263ed40284`. The imported replay
reproduces its endpoint in Zaza. The source firmware SHA-1 differs from
bundled emibios, so this verifies the conversion and Zaza determinism.

A local mGBA 0.11.0 comparison used identical input masks, cartridge-entry
boot and emibios on both cores. Selected displayed frames at 800, 2,000,
10,000 and 10,200 match pixel-for-pixel. By displayed frame 10,772 in World
1-2, Zaza lands on a platform and mGBA remains airborne just short of its
edge. Subsequent inputs reach different gameplay states.

Comparing work RAM, background scroll and keypad polls narrowed this to
input frame 10,388 (one-based). At the end of that frame both cores report
BG0 scroll (104, 337), but Zaza reads KEYINPUT during the frame and mGBA
reports zero reads through its `keysRead` callback. On frame 10,389 Zaza's
BG0 moves to (106, 337) while mGBA's stays at (104, 337). The two- to
three-pixel horizontal lead persists through the landing.

For diagnosis, remove only input row 10,388 from a temporary copy of the
input mask stream. The adjacent rows also hold Right+R. Compare Zaza frame
N−1 with mGBA frame N. BG0 scroll matches at frames 10,389, 10,400, 10,690,
10,769, 10,772 and 10,784, and the displayed pixels match exactly at the
last three checkpoints. The original movie's input rows are preserved.

Instruction traces at frames 10,384–10,391 established the immediate
cause. Both cores execute the same emibios IntrWait routine. In mGBA,
Timer 1's IRQ handler is returning when VBlank arrives at the end of
frame 10,387. The BIOS tests its software interrupt flags at
`0x000017B8` before the VBlank handler sets the flag at `0x03007FF8`.
It then writes HALTCNT at `0x000017A8`. The trace advances 249,297
clocks from that store to the next Timer 1 IRQ vector. The missed input
poll follows. Zaza normally receives the timer IRQ earlier and wakes
for VBlank. Timed single stepping reproduces both cores' respective
lag behavior.

At the end of input frame 10,383, Timer 1 has reload `F000` and control
`00C1` on both cores. Its period is 262,144 clocks, with a 64-clock
prescaler. Zaza's counter is `FD3C`, mGBA's `FC32`. In a temporary
checkpoint, adding 265 ticks to mGBA's counter advances its next IRQ by
16,960 clocks and eliminates the missed poll. In Zaza, subtracting 266
ticks delays the IRQ by 17,024 clocks and recreates the missed poll at
10,388, including the following BG0 scroll positions. A sweep of delays
240–290 ticks reproduces that lag only at 266. Both cores can therefore
exhibit the race. The experiment does not establish either behavior
as a match for the original GBA BIOS or VBA-Next.

The phase difference starts during game initialization. The original Zaza baseline begins
cartridge entry at absolute clock 156,122 (line 126), but the first
`runFrame` returns at 615,155 (line 43). A DMA3 fixed-source word fill
(`SAD=03007EA8`, `DAD=02000000`, `CNT_L=0000`, `CNT_H=8500`)
transfers 65,536 words to EWRAM. The timed CPU step at ROM address
`0800C8C2` progresses from clock 156,399 to 615,155 as the DMA owns
the bus. The first `runFrame` therefore crosses two VBlanks, at
197,120 and 478,016, in both batched and timed execution.
The second call ends at 758,912. mGBA returns separately at its first
two VBlanks and reaches the corresponding third VBlank after three
inputs. Zaza is consequently one LCD frame ahead by input row two.
At the same physical third VBlank, Timer 1 already has a smaller
approximately 1,765-clock phase discrepancy. One additional 280,896-clock
LCD frame advances Timer 1 by 293 ticks modulo its 4,096-tick reload
period, accounting for most of the later 266-tick difference.

The frame delivery problem also reproduces without the commercial ROM.
Initialize an emulator in cartridge-entry mode with the following
48-byte ROM (little-endian ARM words). It programs DMA3 for a fixed
IWRAM-source fill of EWRAM and then branches to itself.

```text
E59F0018 E59F1018 E5801000 E59F1014
E5801004 E59F1010 E5801008 EAFFFFFE
040000D4 03000000 02000000 85000000
```

In the original baseline, one `runFrame(0)` returned at clock 614,991
on line 43, spanning both VBlank boundaries. Timed stepping gave the same
endpoint.

The corrected frame runner pauses a long DMA grant between read-write
units at the first VBlank, then resumes its partially completed fill at
the next call. Higher-priority requests can preempt it while suspended.
If an instruction has already performed bus accesses, their recorded
results allow it to finish after DMA without issuing the same accesses
again. Portable states preserve suspended grants and instructions in v25.
The synthetic regression checks partial RAM contents, IRQ delivery,
keypad sampling after the next input, and a save-state round trip.
The frame-sliced transfer also matches the uninterrupted timed path's
elapsed clocks, CPU registers, DMA registers and completed RAM contents.

With the original BK2 inputs and bundled emibios, the first four Zaza
input polls now read `0, 0, 1, 0`, matching mGBA. The difference at
input frame 10,388 still occurs. A fresh conversion verifies all 29,129
input rows through the native replay endpoint, and the preceding converted
ZIP still verifies.

The startup instruction traces agree on PC and opcode for the first
31,860 instructions. Times below are clocks relative to cartridge entry
with bundled emibios and no keys pressed. Timer 1 starts with the same
reload and control on both cores, but the instruction reaching that write
at 08015626 retires 1,726 clocks later in Zaza. The first differing branch
at 0800F144 depends on a timer reading.

| Timer 1 write | Zaza | mGBA 0.11.0 | Difference |
| --- | ---: | ---: | ---: |
| F267 / 00C1 | 578805 | 577079 | 1726 |
| F000 / 00C1 (restart) | 801777 | 800012 | 1765 |

The difference accumulates before the timer is enabled. At 080152FE
the startup code contains a 109-iteration Thumb ROM-to-IWRAM copy loop
with WAITCNT 4014. Zaza takes 9, 5, 1 and 8 clocks for LDMIA, STMIA,
CMP and BLO respectively. mGBA takes 7, 2, 2 and 8. The four-clock
loop difference accounts for 436 clocks. In mGBA 0.11.0,
`GBALoadMultiple` adjusts the sequential wait by subtracting the
nonsequential wait, while a first nonsequential access requires the
opposite adjustment. With the game's wait setting this undercounts a
ROM load by four clocks. A temporary mGBA comparison harness adding
that correction to ROM LDMs delays the first Timer 1 enable to 577831
and the restart to 800778, closing 752 and 766 clocks of the respective
differences. The first differing branch still occurs. The remaining
differences include prefetch accounting around internal memory transfers.

The isolated [Thumb block transfer probe](hardware-verification.md#thumb-block-transfer-probe)
produces identical results between Zaza, NanoBoyAdvance v1.8.3 and the
December 29 original GBA capture in all 14 cells. This confirms the
isolated timing differences in mGBA. The existing Zaza timings remain
the default.

The movie declares firmware SHA-1 `300c20df6731a33952ded8c436f7f186d25d3492`,
while bundled emibios has SHA-1 `02b9cddc48d0f0def8fdcc56b4d74ea0594ec0c3`.
The firmware still handles SWIs and interrupts when startup is skipped.
The [BIOS IntrWait lost-wake probe](hardware-verification.md#bios-intrwait-lost-wake-probe)
reproduces the race independently of the game. With emibios, Zaza and
NanoBoyAdvance require a second target IRQ at programmed phases 79–92,
and mGBA at phases 76–91. Zaza and NanoBoyAdvance agree on all 192 return
intervals and IRQ counts. The December 29 original GBA capture matches
all 192 retry classifications and both elapsed-time controls with Zaza
and emibios, confirming the lost-wake behavior for the isolated case.
The timing phase at which the game's VBlank arrives is still dependent
on the preceding emulation and firmware execution. The next comparison
should use the movie's recorded BIOS and VBA-Next reference checkpoints.
Keep any source-specific compatibility explicit and isolated from
ordinary emulation.

Matching the original VBA-Next movie still requires its starting firmware
and reference checkpoints. The movie and converted replay stay local.

### Gameplay inputs

Pairs below give a duration in display frames and the buttons held during that
interval. Apply the same pairs to each core.

- **Jurassic Park III jungle.** Start with a fresh save and follow the [original input schedule](performance-experiments-archive.md#jurassic-park-iii-jungle-gameplay). For cross-emulator comparisons, move the five-frame A press at input frame 4,600 to 4,603. Release at 4,608 and resume the original schedule at 4,630. Both cores then enter gameplay on display frame 4,789. Frames 4,801–6,000 cover the same 1,200 jungle updates. [Mission-entry controls](performance-experiments-archive.md#jurassic-park-iii-briefing-input-and-mission-entry)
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

[Three-way historical ziggba benchmark](ziggba-historical-benchmark.md) · [November 2026 baseline, scene timings and host profiles](profiling-baseline.md) · [Performance findings](performance-experiments.md)
