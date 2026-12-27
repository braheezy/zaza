# November 26, 2026 baseline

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

## Headless branch scaling

December 26, 2026, Apple M3 Pro, macOS 27.2.1, Zig 0.16.0-dev.3142+5ccfeb926,
core at `437d031`. From the repository root, run the first command before
a change and the second after it on the same machine.

```sh
zig build bench-regression -Doptimize=ReleaseFast -- --output before.json
zig build bench-regression -Doptimize=ReleaseFast -- --baseline before.json --output after.json
```

The [runner](../test/branch_regression.py) alternates ascending and descending
worker counts over five passes, using a fresh process per sample. JSON reports
include raw samples and medians. Add `--instances 1 4 --runs 3` for a shorter
check. Without a baseline the runner still checks the pinned audio and video
digests. With a baseline it also fails if median throughput falls or median peak
RSS or phase time rises by more than 15% at any count. Adjust with
`--threshold PERCENT`. Repeat noisy failures on an idle host. The host check
compares OS family, architecture, logical CPU count and available CPU model.
Keep compiler and build settings consistent between runs.

The [generated ARM cartridge](../test/branch_rom.zig) uses VBlank interrupts
to pace updates. After two warmup frames, each branch runs three phases.

- Frames 1–40 mix keypad history into pixel pairs in EWRAM and use DMA3 to fill Mode 3 rows.
- Frames 41–80 scroll a tiled Mode 0 background, animate palettes and move 128 sprites.
- Frames 81–120 add varying alpha blending between sprites and BG0.

Keypad history controls the pitch of PSG square channel 2 throughout.
The benchmark checks for a keypad read and nonzero PCM each frame and
120 VBlank callbacks per path. Workers share a starting checkpoint and split
32 paths of 120 frames each. Each phase digest covers all PCM and the last
frame of that phase across the 32 paths. Serial replay checks each path after
measurement. Review intentional output changes before updating the pinned
digests. Inspect a single sample with
`zig build bench-branches -Doptimize=ReleaseFast -- --scale 1`.

Aggregate speed includes checkpoint creation, thread startup and teardown,
restores, emulation and hashing. Peak RSS includes the warmup emulator.
Phase times are mean wall milliseconds per branch for 40 frames including
PCM hashing and excluding the final snapshot. Concurrent phases overlap.
Each column reports the median of five samples.

| Workers | Aggregate speed | Peak RSS (MiB) | Bitmap (ms) | Sprites (ms) | Blend (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 70.50× | 6.02 | 9.28 | 8.70 | 10.27 |
| 2 | 142.13× | 7.28 | 9.01 | 8.58 | 10.16 |
| 4 | 247.81× | 9.86 | 9.87 | 9.38 | 11.13 |
| 8 | 376.54× | 14.94 | 12.97 | 12.55 | 14.44 |
| 16 | 412.80× | 25.09 | 21.49 | 21.75 | 21.72 |
| 32 | 426.79× | 45.31 | 36.15 | 47.35 | 39.22 |
