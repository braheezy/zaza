# Performance experiments

Use this log when choosing a hotspot to revisit. Record the workload, what changed, and what evidence would justify another pass. A faster instruction probe alone tells us little about a whole replay.

| Experiment | Workload and outcome | Reason to revisit |
| --- | --- | --- |
| Bypass Thumb dispatch for stack words or simplify FIFO misses | Catwoman spent 714 of 2,477 host samples in the Thumb interval runner. Over 3,000 frames from boot, direct stack dispatch lost 9.8% against ac1f813 and skipping a redundant sequential check on FIFO misses lost 3.3%. Both trials included the Advance Wars mixer change. The mixer alone measured +1.0% on Catwoman. | Count complete iterations at `0x0802D6F4–0x0802D70E` before attempting to batch the character and width scan. The OAM copy at `0x080038FC` often had only one or two words left in sampled registers. |
| Investigate Zeleste dust drawing at idle spawn | The library cartridge (SHA-256 `0a307df32f7bce2e611e86c14bd96be5216f7a9e9a5792554a498a38915196e8`) passes byte lengths to BIOS CpuSet as halfword counts at startup. Its EWRAM copy reads beyond the ROM image into the particle array. On Zaza the last-drawn slot count stayed nonzero for 2,994 of 3,000 frames. Correcting the two section copies in a diagnostic ROM kept the particle arrays zero on both cores. Zaza rose from 2,250 to 2,731 FPS and mGBA stayed near 2,980 FPS over six runs per case. | Profile the remaining gap with correctly initialized guest state. Keep the original cartridge for testing beyond-ROM behavior. |
| Specialize the Thumb to ARM switch at `BX PC` | On the parent of `9071671`, a four-million-transition probe saved about 4.8 ns per transition. The shortcut gave no whole-game improvement. | A replay spends a substantial share of host CPU time switching instruction sets. |
| Fuse the two instructions in an ARM linker veneer | The isolated probe ran 17% faster. SM64 was flat and Zeleste room (1, 4) ran about 3% slower. We dropped the fusion. | A profile shows substantial time in these exact veneers across more than one workload. |
| Extend paired ARM refill reads to IWRAM | The cartridge-only version reduced SM64 host CPU time by 2.4% over 3,000 frames. Including IWRAM gave no clear additional benefit. The cartridge version shipped in `9071671`. | An IWRAM branch-heavy workload shows refill cost separately from instruction execution. |
| Cache decoded Thumb blocks or fuse common instruction pairs | An 11 KiB block cache, two-ALU pairs, and ROM-specific fused blocks failed to earn their cost in the Thumb runner experiments. | Measure the fraction of execution each proposal covers and the time available to save before building another cache. |
| Fast path for ordinary sequential ARM ROM fetches | On `9071671`, tried letting a continuing cartridge prefetch supply the word and its wait cost directly, as the Thumb fetcher does. Across six paired 3,000-frame ReleaseFast replays, median paired host CPU time increased 1.77% on SM64 and 0.50% on Zeleste (1, 4). All ten sampled frames per ROM matched. Dropped the change. | Count eligible fetches outside the existing ROM batch runner on a different workload before adding another branch to the shared fetch path. |
| Skip hidden layers and ineffective brightness in scanline composition | Harvest Moon farmhouse, starting at frame 12,628 after new-game setup. Across six alternating pairs of 3,000-frame replays, ReleaseFast host CPU fell from 2.24 s to 1.92 s. Seven sampled frames matched the baseline. mGBA took 0.75 s on the same input route and showed the same room with some pixel differences. | Profile the remaining text background open-bus fetch cost separately from composition. |
| Resolve open-bus tile graphics from the last driven VRAM slot | In the Harvest Moon farmhouse, 406,920 of 479,840 measured scanlines took the ordered fallback. One in six fallback reads hit open bus, all from tile graphics. Recording the driven slots only on mixed lines reduced median ReleaseFast CPU time from 1.93 s to 1.11 s across six paired 3,000-frame replays against `22be9a0`. Seven sampled frames matched. | Profile the remaining farmhouse cost before extending the optimization to unmapped tile maps, which this replay never exercised. |
| Mark VRAM drive cycles once per tile | Against `6a36bea`, Harvest Moon farmhouse host CPU fell from 1.114 s to 1.046 s over 3,000 frames (6.1% median paired reduction, six alternating pairs). Seven sampled frames matched. | Measure how often a mixed line decodes the same tile twice before trying to skip the initial mapped-only pass. |
| Count repeated tile-row decodes on scanline restart | On the 3,000-frame Harvest Moon farmhouse route at `dd9afc4`, 407,056 of 480,000 text scanlines restarted. Every restart occurred on BG0 before its first tile row decoded. Across both passes, 59,510,080 tile rows decoded and zero decoded twice due to restart. | Reconsider prefix reuse if another workload first hits open bus later in the scanline. For this scene, investigate the cost of the mixed pass itself. |
| Measure BG0 window visibility on mixed scanlines | On the same 3,000-frame farmhouse route at `8798c65`, all 407,056 mixed scanlines had BG0 masked across the full width. All 12,618,736 open-bus tile rows belonged to BG0 on those lines. The existing uniform front-layer mask identified every one. | Try omitting hidden BG0 pixel decoding while preserving its mapped bus drives and the final scanline latch. |
| Skip decoding fully masked text backgrounds | Against `25c0195`, median Harvest Moon farmhouse CPU time fell from 1.050 s to 0.939 s for 3,000 frames (10.4% median paired reduction across six alternating pairs). Seven sampled frames matched. | Reprofile before expanding this path to partial windows. |
| Locate hot cartridge Thumb code in the farmhouse | At `84ab43e`, the ROM Thumb runner completed 41.17 M instructions in 3,000 frames. Two pointer-scanning loops at `0x080197FC` and `0x0801801E` accounted for 27.9% of those instructions and 178 of 767 host samples attributed to the Thumb runner and its handlers. The most frequent single PC was a shared `BX r2` stub (0.88%). | Across 757 sites, 5.09 M completed compares had a conditional branch next in ROM. Measure how often both instructions execute in the same batch before testing shared dispatch for this pair. |
| Share Thumb compare-and-branch dispatch | Against `4cab55d`, 5,075,226 of 5,093,755 adjacent candidates completed together in the farmhouse ROM runner. Tagging the compare result and directly executing the branch increased paired median CPU cost by 2.2%. Looking ahead and directly executing both was flat (+0.1%). Six alternating 3,000-frame pairs per variant, seven matching screen captures each. Both variants were dropped. | Revisit if an existing decoded representation can identify pairs without adding a check to every ordinary dispatch. |
| Locate hot IWRAM ARM code in the farmhouse | At `ae113c7`, the loop at `0x030002F4–0x0300035C` accounted for 34.82 M of 39.26 M instructions completed by the runner. Across 12 sampled replays it accounted for 327 of 359 host samples associated with ARM execution at IWRAM addresses. Two signed-byte loads at `0x0300033C` and `0x03000340` accounted for 1,909,840 of 2,244,789 unsuccessful instruction attempts. Every executed load at those sites addressed cartridge region `0x08`. | Benchmark a general backed-ROM signed-byte load path for ARM code executing in IWRAM, with differential checks on wait states, bus state, register writeback and device deadlines. |
| Specialize the Thumb runner by cartridge prefetch setting | Against `2973a40`, median paired host CPU time on the 3,000-frame `interrupts` replay rose 1.0%. The keypad route fell 0.4%. Six alternating pairs per route and 48 matching captures. On Zeleste room (0, 1) at spawn (`b43b203`), prefetch was enabled for 180,028,166 of 180,028,224 streamed instructions. Selecting separate prefetch-on/off loops at entry increased median paired CPU time by 11.6% across eight 3,000-frame pairs. Dropped both trials. | Look for instruction handler or memory access costs within the Thumb runner before specializing its loop again. |
| Bypass generic ARM fetch routing for BIOS words and check the CPU IRQ mask first | On the same `interrupts` routes, median paired CPU time fell 0.6% without input and 0.4% with keypad input. Six alternating pairs per route and 48 matching captures. Dropped the trial. | Revisit if a BIOS-heavy replay spends more time routing fetches. |
| Reuse the contiguous RAM block-transfer path in ordinary ARM execution | Tried this for IRQ stack traffic when no immediate DMA was scheduled. On the same `interrupts` routes, median paired CPU time rose 0.2% and 0.4%. Six alternating pairs per route and 48 matching captures. Dropped the trial. | Profile an ARM workload with a larger share of block transfers before expanding the fast path. |
| Resume ARM batches after synchronizing each IRQ register access | Against `2973a40`, finishing each access on the device clock and then resuming the batch increased paired CPU time 1.2% on `interrupts`, 2.4% with keypad input, and 0.7% with redraws disabled. Six alternating 3,000-frame pairs per route and 70 matching captures. Dropped the trial. | Measure whether synchronization itself can be deferred within a known event window. |
| Defer IRQ register synchronization before the next event | The broad ARM trial reduced paired CPU time 6.3% on `interrupts` and 9.3% with redraws disabled. It increased `gbadapp` CPU time 4.7%. Limiting eligibility to cartridge ARM or just IRQ mode and reusing the existing bus field still cost `gbadapp` 4.6–5.6%. Captures matched, and the last trial passed timer, HBlank, and IRQ entry differential checks. Dropped all variants. | Isolate the host cost in the shared bus path before retrying. Use `gbadapp` as a timing control. |
| Route VRAM stores before generic bus writes | An early path for CPU and DMA stores saved 14.8% in `gbadapp` but increased `interrupts` CPU time 2.2%. Restricting the path to DMA kept the 14.8% gain with `interrupts` within 0.2% of baseline. Retained the DMA path. | Count stores taking the ordinary CPU path before moving its VRAM check. |
| Defer ARM IRQ register synchronization after the DMA VRAM change | Against `63fe196`, median paired CPU time fell 7.4% on `interrupts`, 7.0% with keypad input, and 8.6% with redraws disabled. `gbadapp` was within 0.2%. Six alternating 3,000-frame pairs per route and 92 matching frames. Retained the change. | Reprofile IRQ service with redraws disabled to find the new bottleneck. |

The retained IRQ deferral compares the register bus beat with the next device
event and ends the batch when a store exposes an IRQ. The differential test
checks timer overflow and HBlank in both orders, including a pending request
exposed by writing IME. The derived deadline is omitted from the version 1
desktop save-state format. The current and previous builds both resumed the
other build's frame-300 state for `interrupts` and `gbadapp` and wrote identical
state files at frame 600. [Local timing data](../.zig-cache/bench/irq-integration/compare.log)

### IRQ service after batching

With recurring redraws disabled, `e795bd2` took 0.810 CPU seconds versus
0.332 for phase-aligned mGBA over frames 301–3,300, a 2.44× CPU time ratio.
These are medians of six alternating pairs. Frame captures at 300 and
3,300 matched both mGBA and the preceding Zaza build, `63fe196`.

In separate samples, device timing and service fell from 142 of 1,460
Zaza samples (9.7%) before IRQ batching to 29 of 1,023 (2.8%) after it.
CPU and bus work accounted for 931 of 1,023 after the change. The largest
individual counts were `Bus.fetch` (78), `Machine.runBatch` (72), and
`Cpu.runRomThumb` (60).

An instrumented replay counted 7.59 million IRQ register accesses. Only
36 ended a batch for synchronization and another 6,194 ended a batch
with an asserted IRQ line. All 684,014 other I/O-induced batch exits were
writes to `HALTCNT`. In a separate 30-frame guest trace, the ARM cartridge
IRQ wrapper accounted for 39% of executed instructions, its Thumb handler
for 41%, and BIOS code for 20%. HALT intervals and IRQ entry are excluded
from those instruction shares.

Measure runner handoffs between the BIOS, ARM wrapper, and Thumb handler
next. Use the redraw-disabled replay to isolate fetch and dispatch work
around those transitions. [Local profile and counters](../.zig-cache/bench/irq-reprofile/)

### IRQ runner handoffs

Across frames 301–3,300, Zaza reached 2.76 million runner handoffs before
the next device event with redraws disabled and 3.98 million with redraws
enabled. The redraw-disabled run had 687,182 ARM-to-Thumb and 690,181
Thumb-to-ARM cartridge handoffs. The ARM-to-Thumb handoff often followed
just one ARM instruction in its batch and left 982 emulated cycles on
average before the deadline.

Keeping the current batch across cartridge ARM/Thumb exchanges raised
paired CPU time 4.4% on `interrupts`, 2.0% with redraws disabled, and 2.1%
on `gbadapp`. Skipping the Thumb polling snapshot when the first opcode
is a stack instruction raised CPU time 3.1%, 0.4%, and 1.3% on those
routes. Both trials used six alternating 3,000-frame pairs per route
and matched all 92 sampled frames, including the keypad replay. Both
were dropped. [Handoff counts and trials](../.zig-cache/bench/irq-handoffs/)

Inlining the mapped ROM read and moving unbacked ROM handling out of line
saved 1.8% with redraws disabled (0.822 to 0.808 CPU seconds) and 1.5%
with keypad input. The full no-input replay and `gbadapp` were within
0.7% of baseline. Zeleste and SM64 were within 0.4%. All 136 frame captures
matched across the six routes. Retained the ROM read change.

The next experiment should measure BIOS wait, wake, and IRQ entry costs
separately. The redraw-disabled replay executes BIOS code for 20% of
its guest instructions and writes `HALTCNT` about 684,000 times.

### BIOS wait, wake, and IRQ entry

On `d931ed6`, a single-step trace covered frames 301–3,300 of the
redraw-disabled IRQ replay. At frame 3,300, the frame image, machine clock,
program counter, and EWRAM matched the ordinary batched replay.

| Operation | Guest steps | Guest cycles | Tagged host samples |
| --- | ---: | ---: | ---: |
| BIOS `IntrWait` instructions | 7,584,154 | 15,141,308 | 263 / 2,604 (10.10%) |
| HALT idle advancement | 684,124 | 456,606,024 | 121 / 2,604 (4.65%) |
| HALT wake and synchronization | 684,124 | 684,124 | 7 / 2,604 (0.27%) |
| CPU IRQ entry | 690,192 | 2,070,576 | 15 / 2,604 (0.58%) |
| BIOS IRQ vector, trampoline, and return | 4,831,344 | 27,607,680 | 240 / 2,604 (9.22%) |

There were 684,014 one-cycle wakeups plus 110 one-cycle synchronization
steps. Every CPU IRQ entry took three guest cycles. The BIOS trampoline
used another 40 cycles per IRQ, including its return. HALT idle accounted
for 54.2% of the emulated window.

Host shares come from twelve sampled replays with separate stack markers
around each operation. The markers added 3.1% median paired CPU time in
six calibration pairs. The table counts samples within the marked work.
Shared dispatch and clock handling outside those scopes are included in
the remaining samples. The measurement build matched the unmodified
build at both frame checkpoints.

The BIOS wait loop and IRQ trampoline together accounted for 19.3% of
host samples. Measure their interpreter dispatch and memory access costs
before changing wake or exception-entry scheduling.
[Local trace and samples](../.zig-cache/bench/irq-bios/)

### BIOS ARM dispatch and refill

Against `d931ed6`, direct ARM dispatch for BIOS batches with no asserted
IRQ saved 1.4% with redraws disabled. The full `interrupts` replay was
within 0.2% of baseline. All 92 captures matched. Dropped the dispatcher
trial. [Direct dispatch timings](../.zig-cache/bench/bios-arm-dispatch/compare.log)

A paired BIOS refill reads two consecutive ARM words together when no
immediate DMA is pending, charges two BIOS bus cycles, and latches the second word.
Pending immediate DMA uses separate fetches so it can take the bus
between beats. A differential test compares the complete bus state after
both paths, including DMA becoming ready during the refill.

| Workload | Before CPU s | After CPU s | Median paired change |
| --- | ---: | ---: | ---: |
| `interrupts` | 1.049 | 1.025 | −2.4% |
| `interrupts` with keypad | 1.030 | 1.029 | <0.1% |
| `interrupts` without recurring redraw | 0.797 | 0.787 | −1.2% |
| `gbadapp` | 0.674 | 0.673 | −0.4% |

Six alternating 3,000-frame pairs per route. Zeleste and SM64 stayed
within 0.6% of baseline. All 136 captures across the six replays matched.
Retained the paired BIOS refill.
[BIOS refill timings](../.zig-cache/bench/bios-arm-refill/compare.log)

### `swiVsync` and sprite-free scanlines

On `ad79a2e`, `swiVsync` took 0.716 CPU seconds in Zaza versus 0.530 in
phase-aligned mGBA over frames 301–12,300. Rendering accounted for 1,129
of 1,348 Zaza samples. CPU and bus work accounted for 46. A diagnostic
ROM with OBJ disabled kept the BIOS wait and matrix updates and took
0.218 seconds on Zaza versus 0.283 on mGBA. `objAffine` spent a larger
share in CPU work due to its VCOUNT polling loop.

The plain-row cache now accepts a line with OBJ enabled when the
compositor's conservative candidate filter finds zero sprites in the
latched OAM for that line. It still fetches live text data for the VRAM
latch. A row test checks that a wrapped affine sprite can
invalidate a cached line only once its attributes have latched.

| Workload | Baseline CPU s | With row reuse CPU s | Median paired change |
| --- | ---: | ---: | ---: |
| `swiVsync` | 0.739 | 0.539 | −26.4% |
| `objAffine` | 1.385 | 1.202 | −13.0% |
| `swiVsync` with BG0 disabled | 0.628 | 0.451 | −28.4% |
| `swiVsync` with OBJ disabled | 0.223 | 0.224 | +0.8% |

Six alternating pairs per route, 12,000 frames each. Zeleste and SM64
controls ran for 3,000 frames and stayed within 0.7% of baseline. All 140
sampled frames matched across the six routes.
In the stock 3,000-frame sweep procedure, `swiVsync` reached 21,719 FPS
in Zaza versus 21,205 in mGBA.
[Local profiles and benchmark data](../.zig-cache/bench/swi-vsync/)

### `memory` results-screen follow-up

At `33f0e3a`, the first 300 frames took 11.3 ms of Zaza CPU time versus
5.7 ms in mGBA. Over the next 12,000 frames, Zaza took 221.2 ms and mGBA
took 123.2 ms. The earlier 13-pixel difference in the timing column was
still present. Text fetching led the Zaza profile. `fetchTileRows`
accounted for 59 of 253 samples, while CPU and bus work accounted for 26.

An experiment compared packed 4bpp texels and attributes before decoding
the row. It cut `memory` CPU time by 5.0%, while `panic` and `mode3draw`
rose by 4.3% and 3.9%. All sampled frames matched. The packed source was
dropped. [Local profiles and trials](../.zig-cache/bench/memory-followup/)

The retained path decodes tile-aligned 4bpp rows whose map entries and
offscreen fetch fit in one screen block. It writes indices into the
existing row cache format and samples the final VRAM word, including
horizontal flip. Unbacked tiles use the ordered text fetcher.

In six alternating 12,000-frame pairs, `memory` fell from 226.5 ms to
208.8 ms (7.9% median paired CPU reduction). `swiVsync` improved 2.2%.
`panic`, `mode3draw`, scrolling `tileDemo`, and `gbadapp` stayed within
0.9% of baseline. All 399 sampled frames matched across the six routes.
The row test compares the optimized output and latch against full
composition, including an offscreen tile that becomes unbacked.

The final headless comparison measured `memory` at 51,865 FPS in Zaza
and 75,292 FPS in mGBA (0.69×), and `panic` at 74,833 FPS and 81,300 FPS
respectively (0.92×).

### Reusing backed text rows across frames

At `934e921`, a write census for `memory` found map changes in screen block
31 at startup and tile changes in 2 KiB blocks 0–8 over frames 4–13.
Background VRAM received zero writes from frames 14 through 12,300.

Fully backed, aligned 4bpp rows can now reuse their palette indices and
final VRAM latch when the map start, character base, tile row, and
background VRAM revision match. CPU and DMA writes advance the revision
before the next affected scanline. The existing live palette comparison
still governs RGB reuse.

| Workload | Baseline CPU ms | With text reuse CPU ms | Median paired change |
| --- | ---: | ---: | ---: |
| `memory` | 212.0 | 151.2 | −28.2% |
| `swiVsync` | 528.3 | 494.8 | −7.1% |

Six alternating pairs of 12,000 frames per row. Seven controls, including
scrolling `tileDemo`, rotating `bgAffine`, Zeleste, and Bad Apple, stayed
within 1.0% of baseline. All 601 captures matched across the nine routes.

Over frames 301–12,300, Zaza took 147.3 CPU ms versus mGBA's 125.7 ms.
The 13-pixel timing-column difference was unchanged. The standard
3,000-frame benchmark measured 68,556 FPS for Zaza and 71,886 FPS for
mGBA (0.95×).
[Local write census and benchmark data](../.zig-cache/bench/memory-static/)

### HBlank IRQ wrapper cost in `interrupts.gba`

On `89a0853`, six alternating pairs measured host CPU time over frames
301–3,300 with no input, the same emibios, and mGBA's initial display
phase aligned to Zaza's. The ROM redraws 14 interrupt labels after
`VBlankIntrWait` and records the frame number for each active IRQ flag.

| ROM configuration | Zaza CPU ms | mGBA CPU ms | Gap ms |
| --- | ---: | ---: | ---: |
| Original | 1,054 | 627 | 427 |
| HBlank IRQ disabled | 556 | 485 | 71 |
| Recurring redraw disabled | 794 | 334 | 460 |
| HBlank IRQ and recurring redraw disabled | 39 | 33 | 7 |
| Redraw disabled, Thumb callback returns immediately | 704 | 248 | 457 |
| Redraw disabled, ARM wrapper returns after IRQ acknowledgement and BIOS flag update | 363 | 140 | 223 |

Both cores produced identical pixels at frames 300 and 3,300 for each
configuration. A separate 30-frame instruction trace after warmup counted
6,902 entries to the cartridge IRQ wrapper on each core for the original,
redraw-disabled, empty-callback, and acknowledgement-only ROMs.

Disabling HBlank IRQs removed 83% of the original gap. Removing the Thumb
callback body saved about 90 ms in Zaza and 87 ms in mGBA, leaving the gap
nearly unchanged. Skipping the rest of the ARM wrapper, including the
callback round trip, narrowed the gap by a further 234 ms. That region
saves and restores registers, changes CPU modes, and accesses IE and IME.
The 223 ms remaining includes the acknowledgement, BIOS code, waiting,
and ordinary frame work.

CPU and bus work accounted for 1,273 of 1,366 Zaza samples and 797 of 914
mGBA samples on the original ROM. With redraws disabled, Zaza's most
frequent sampled functions were `bus.fetch`, `machine.runBatch`, and
`timing.gamePakAccessCycles`. A further comparison can isolate the
wrapper's stack transfers from its interrupt-register accesses.
[Timings, host samples, and IRQ counts](../.zig-cache/bench/irq-versus-89a0853/)

#### Separating the ARM wrapper operations

At the same revision, nine scratch variants started from the redraw-disabled
ROM with an empty Thumb callback. Six rounds rotated the variant order and
alternated the emulator order. Each measured frames 301–3,300. Both cores
entered the wrapper 6,902 times over a separate 30-frame trace in every
variant. All frame-300 and frame-3,300 captures matched the control.

| Wrapper variant | Zaza CPU ms | mGBA CPU ms | Median paired gap ms |
| --- | ---: | ---: | ---: |
| Empty callback | 692 | 249 | 443 |
| Omit the callback call and return | 656 | 230 | 421 |
| Also keep IRQs masked in system mode | 670 | 233 | 437 |
| Masked, omit stack transfers | 606 | 222 | 385 |
| Masked, omit IE and IME accesses and mask calculation | 613 | 206 | 406 |
| Masked, omit both groups | 586 | 196 | 389 |
| Omit callback and status-register operations, stay in IRQ mode | 668 | 225 | 444 |
| Replace the entire wrapper tail with simple register instructions | 548 | 183 | 367 |
| Return immediately after acknowledgement | 365 | 142 | 223 |

The masked control keeps IRQ delivery disabled while testing the removal of
IME writes. The stack variant restores the known IME value in a register.
Omitted instructions otherwise occupy their original slots as ARM no-ops.
The stack and interrupt-register effects interact, so their individual
gap reductions cannot be added. Executing the 26 simple instructions
between acknowledgement and return still contributed about 144 ms to the
gap, including their effect on the remaining time spent halted.
[Diagnostic harness](../.zig-cache/bench/irq-versus-89a0853/wrapper-split.py)

Cartridge wait-state calculation accounted for 50 of 904 Zaza host samples
with redraws disabled. A compile-time table now supplies the bus cycles
for each ROM window, WAITCNT setting, access width and access sequence.
In 12 alternating pairs against `89a0853`, the stock ROM used 2.0% less
CPU time (8 of 12 pairs faster). The redraw-disabled ROM used 5.5% less
(12 of 12 faster). Six-pair median reductions were 1.5% with keypad input,
1.0% on Bad Apple, 0.4% on Zeleste and 1.4% on SM64. All 136 distinct
frame checkpoints across those six routes matched the baseline.
[First timing run](../.zig-cache/bench/irq-versus-89a0853/compare-wait.log)
and [confirmation run](../.zig-cache/bench/irq-versus-89a0853/confirm-wait.log).

### ARM and Thumb dispatch on the stock interrupt demo

Against `ba29b4e`, the retained change uses opcode bits already present in
the dispatch table to specialize common ARM immediate loads and stores,
overlapping ARM encodings, Thumb immediate shifts and conditional branches.
The handlers use the existing transfer, ALU, and condition rules. The
ReleaseFast CLI grew by 47,840 bytes.

| 3,000-frame replay | Baseline CPU s | Candidate CPU s | Median paired change |
| --- | ---: | ---: | ---: |
| Stock `interrupts` | 1.017 | 0.983 | −3.2% |
| With keypad input | 1.015 | 0.986 | −2.7% |
| Redraw disabled | 0.741 | 0.710 | −3.7% |

Six alternating pairs per route. A separate nine-round stock comparison
measured a 3.4% reduction. An ARM fetch shortcut for the first cartridge
window and word-wide IRQ register access each changed stock CPU time by
less than 1%. Extending the IWRAM runner to execute BIOS instructions was
flat on stock. Batching Thumb shift/branch pairs slowed stock by 4.5%
despite improving the redraw-disabled replay by 2.1%.
[Paired timings and control replays](../.zig-cache/bench/irq-stock-ba29b4e/final.log)

The standard whole-process comparison measured 2,982 FPS for Zaza and
4,594 FPS for mGBA (0.65×). Bad Apple, SM64 and Zeleste stayed within
0.5% of baseline in the six-pair comparison. All 136 sampled frames
matched across the six routes. All 50,000 ARM immediate-offset transfer
vectors passed. The streamed Thumb test compares all 96 immediate shift
encodings and subsequent branches against timed single stepping.

In the final stock profile, 195 of 915 Zaza samples landed directly in
`runRomThumb`, including 36 at its indirect opcode dispatch and 19 at
the per-instruction deadline check. Measure how often the same Thumb
instruction sequences recur between device deadlines before changing
that loop. [Final host profile](../.zig-cache/bench/irq-stock-ba29b4e/hotspots.log)

### Instruction mix inside the interrupt demo’s Thumb runner

A per-PC counter on `bbd0a67` measured the stock 3,000-frame replay from
boot. The ROM Thumb runner completed 103,760,838 instructions. Of these,
94,233,925 immediately followed the instruction at the preceding halfword
within the same call (90.8%). Six instructions at `0x08000AFC–0x08000B06`
in the glyph loop accounted for about 13 million executions. The interrupt
callback’s `BX r0` at `0x08000498` accounted for 689,693 of 844,745
handoffs to scalar execution. Stack-relative word loads and stores
accounted for 20.23 million completed instructions across the ROM.
[Per-PC counts](../.zig-cache/bench/thumb-irq-bbd0a67/census.log)

| Trial against `bbd0a67` | Stock CPU time change | Redraw disabled |
| --- | ---: | ---: |
| Track the sequential PC in a local across handler calls | +3.1% | +2.2% |
| Dispatch queued Thumb BX directly | +0.5% | +3.1% |
| Specialize immediate and three-operand ALU instructions by dispatch prefix | +0.2% | −0.5% |
| Accumulate non-fetch cycles only on instructions that use them | +8.4% | +5.1% |
| Resolve the active SP bank once per streamed run | +5.0% | +4.6% |
| Execute conditional branches directly in the streaming loop | +3.6% | +2.4% |
| Keep the ROM slice in a local and mask cartridge addresses | +0.9% | +0.1% |

Each row uses six alternating ReleaseFast pairs per route. All 22 sampled
frames per route matched the baseline. These trials were dropped.

A compact dispatcher mapped the 1,024 prefix slots to 181 distinct
handlers, so the compiler could inline a switch into the runner. Stock CPU
time fell 3.2% across 12 alternating pairs (11 pairs faster). Keypad
CPU time fell 1.7%, the redraw-disabled replay rose 0.5% and SM64 fell
0.1%. Zeleste rose 4.9% and Bad Apple rose 2.2%. All 136 distinct frame
checkpoints matched. Sharing shift amounts between handlers made stock
flat and increased Zeleste CPU time 5.7%. Keeping memory handlers out of
line increased it 2.9% on stock and 9.0% on Zeleste. All three variants
were dropped. [Interrupt replays](../.zig-cache/bench/thumb-irq-bbd0a67/compact-check.log)
and [confirmation and controls](../.zig-cache/bench/thumb-irq-bbd0a67/controls.log).

Looking for consecutive untaken LSL/BMI pairs only after branch refills
cost 1.1% on stock and 5.1% on Zeleste, despite saving 1.0% with redraws
disabled. Restricting the search to taken sign branches left stock flat
and cost 3.2% on Zeleste. Changing the prefetch FIFO’s progress calculation
to an add followed by a clamp changed both stock and Zeleste by less than
0.3%. These trials were also dropped.

The final standard comparison on the retained build measured 2,923 FPS
for Zaza and 4,650 FPS for mGBA (0.63×) on stock `interrupts.gba`.
[Whole-process timings and ROM hash](../.zig-cache/bench/thumb-irq-bbd0a67/standard.log)

Of the 20.23 million stack-relative transfers, 17.92 million were in
`interrupts.drawInterruptNames` and 2.31 million in `TextLayout.layoutGlyph`.
Across the replay, 6.43 million immediately followed another stack-relative
transfer within the same streamed run. Specializing the transfer’s low
register in the dispatch table changed stock CPU time by +0.1%. To narrow
the remaining memory cost, measure the host time for these drawing
routines’ aligned IWRAM accesses against the same guest PCs in mGBA.

### Thumb stack accesses in the interrupt demo’s drawing routines

On `bbd0a67`, 31 host-sampled replays per core recorded the active guest
PC while the stock ROM ran frames 301–3,300. The guest ELF identifies the
two drawing routines. The sample shares below are scaled to the median
process CPU time from six separate, uninstrumented pairs (986 ms Zaza,
625 ms mGBA). The captures at frames 300 and 3,300 matched across cores
at GBA color depth. [Paired timings](../.zig-cache/bench/draw-stack-bbd0a67/aligned-timing.log)

| Guest code | Zaza CPU ms, estimated | mGBA CPU ms, estimated |
| --- | ---: | ---: |
| `drawInterruptNames`, CPU and bus work | 288 | 254 |
| Its aligned SP-relative IWRAM word handlers | 37 | 53 |
| `TextLayout.layoutGlyph`, CPU and bus work | 46 | 34 |
| Its aligned SP-relative IWRAM word handlers | 4 | 6 |
| Cartridge ARM IRQ wrapper, CPU and bus work | 362 | 128 |

The handler rows are subsets of their routines. They count samples inside
the load or store handler and mGBA’s called memory function at matching
guest opcodes. Fetch, dispatch and timing around the handler remain in
the routine total. The sampler recovered a guest PC for 5,496 of 5,645
Zaza samples and all 3,706 mGBA samples. The wrapper’s acknowledgement
and masking instructions at `0x08000100–0x0800012C` accounted for about
134 ms in Zaza versus 48 ms in mGBA. Trace the scalar ARM instruction
fetches in that range when investigating the remaining gap.
[Guest-PC attribution](../.zig-cache/bench/draw-stack-bbd0a67/attribution.log)
and [wrapper breakdown](../.zig-cache/bench/draw-stack-bbd0a67/wrapper.log).

The retained Thumb runner change sends aligned SP-relative IWRAM word
loads and stores through the existing work RAM helper with their width
and memory region known. In six alternating 3,000-frame ReleaseFast pairs
against `bbd0a67`, stock CPU time fell 1.5% (median 1.013 s to 0.999 s),
keypad fell 1.7%, and the redraw-disabled replay fell 0.7%. Zeleste fell
1.7%, SM64 fell 0.5%, and Bad Apple rose 0.5%. All 136 framebuffer
checkpoints matched. The timed single-step comparison also exercises
banked SP, aligned and misaligned stack slots, IWRAM mirrors and EWRAM.
[Paired controls](../.zig-cache/bench/draw-stack-bbd0a67/final.log)

The standard fresh-boot comparison measured 3,012 FPS for Zaza and 4,671
FPS for mGBA (0.64×). [Whole-process timings](../.zig-cache/bench/draw-stack-bbd0a67/standard.log)

### ARM fetch and dispatch during IRQ acknowledgement

A temporary counter on `1d0a520` traced the twelve ARM instructions at
`0x08000100–0x0800012C` in stock `interrupts.gba`. Each executed 689,695
times in 3,000 frames. All 8,276,340 sequential lookahead fetches came
from the first Game Pak window with prefetch disabled and no immediate DMA
pending. Eight of the twelve fetches per visit paid the nonsequential
cost. The IRQ line was asserted at each of the first five instructions, through
the IF acknowledgement. The generic runner continued after IF cleared.
Only 45 instructions in the entire block used direct ARM dispatch.
[Per-instruction counters](../.zig-cache/bench/irq-fetch-1d0a520/trace.log)

Two changes address those costs. Backed ARM lookahead reads in the first
window use the fixed word timings when WAITCNT selects the default waits
and disables prefetch. A preceding data access or a 128 KiB boundary
still selects the first-access timing. Cartridge ARM code can also stay
in direct dispatch while the CPU masks an asserted IRQ. A write that
unmasks IRQs ends the batch before the next queued instruction.

In six alternating stock pairs per trial, the fetch change alone saved
4.3% CPU time and masked ARM dispatch alone saved 4.8%. Looking up
non-default wait settings on every prefetch-disabled fetch saved 3.5%
on stock. [Fetch trial](../.zig-cache/bench/irq-fetch-1d0a520/default.log),
[dispatch trial](../.zig-cache/bench/irq-fetch-1d0a520/masked.log) and
[variable wait-state trial](../.zig-cache/bench/irq-fetch-1d0a520/wait.log).

With both changes, the median paired CPU time fell 9.0% on stock, 5.8%
with keypad input, and 8.6% with redraws disabled. Each route ran six
alternating 3,000-frame pairs against `1d0a520`. Zeleste used 0.9% less
CPU time, SM64 used 1.7% more, and Bad Apple used 0.4% more. All 136
framebuffer checkpoints matched. The standard fresh-boot comparison
measured 3,289 FPS for Zaza and 4,555 FPS for mGBA (0.72×).
[Paired controls](../.zig-cache/bench/irq-fetch-1d0a520/final.log) and
[whole-process timings](../.zig-cache/bench/irq-fetch-1d0a520/standard.log).

A guest-PC profile over frames 301–3,300 estimated the CPU and bus cost
of the ARM wrapper at 383 ms before the change, 316 ms after, and 137 ms
in mGBA. Acknowledgement and masking accounted for 142, 115, and 57 ms
respectively. These estimates use 31 sampling intervals per build and
six uninstrumented timings. Zaza and mGBA produced identical 5-bit RGB
pixels at frames 300 and 3,300.

Within the updated acknowledgement block, 320 of 1,469 samples landed
in the host function for `advanceArmPipeline`, including its inlined bus
work. The next experiment is to keep the two queued ARM words local
across straight-line cartridge instructions and measure the effect on
that block. Pipeline refills and device deadlines provide comparison
points against single stepping. [Guest-PC breakdown](../.zig-cache/bench/irq-fetch-1d0a520/summary.log)
and [inline attribution](../.zig-cache/bench/irq-fetch-1d0a520/ack-hosts.log).

### ARM pipeline advance on the stock interrupt demo

On `e0f09d8`, a trial carried both queued ARM words across straight-line
arithmetic and memory transfers in cartridge code. It restored the pair
before handing an instruction back to the regular dispatcher. Across six
alternating 3,000-frame pairs, stock CPU time rose 4.5% and the
redraw-disabled replay rose 6.2%. All 44 framebuffer checkpoints matched.
[Queue trial](../.zig-cache/bench/arm-queue-e0f09d8/queue.log)

In the baseline acknowledgement profile, 145 of the 320 samples in
`advanceArmPipeline` landed on its two host register-restore instructions.
That concentration motivated a separate trial inlining the advance inside
the opcode handlers. Updating only the live pipeline payload and reusing
the fetch address, with the existing call boundaries, saved 0.4% on stock.
[Host instruction samples](../.zig-cache/bench/arm-queue-e0f09d8/locations.log)
and [scalar trial](../.zig-cache/bench/arm-queue-e0f09d8/scalar.log).

| Inlining trial | Stock CPU time | Redraw disabled |
| --- | ---: | ---: |
| [Inline the advance in every ARM handler](../.zig-cache/bench/arm-queue-e0f09d8/inline.log) | −2.5% | −3.7% |
| [Let the compiler share the word fetch](../.zig-cache/bench/arm-queue-e0f09d8/shared.log) | +1.6% | −0.5% |
| [Force inlining only in single and block transfers](../.zig-cache/bench/arm-queue-e0f09d8/transfers.log) | +0.4% | −2.7% |
| [Share only the non-default fetch path](../.zig-cache/bench/arm-queue-e0f09d8/cold.log) | −1.8% | −4.3% |

The first version was retained. Across both sets of six stock pairs,
median CPU time fell from 0.890 s to 0.867 s. The median paired reduction
was 2.7%, with 11 of 12 pairs faster. Six pairs each measured reductions
of 2.6% with keypad input, 0.1% on Zeleste, 1.1% on SM64, and 0.2% on
Bad Apple. All 136 distinct framebuffer checkpoints matched. Inlining
added 49,248 bytes to the macOS arm64 ReleaseFast CLI.
[Confirmation and control replays](../.zig-cache/bench/arm-queue-e0f09d8/inline-controls.log)

The standard fresh-boot comparison measured 3,468 FPS for Zaza and
4,741 FPS for mGBA (0.73×). All 162 unit tests and 50,000 ARM
immediate data-processing vectors passed.
[Whole-process timings](../.zig-cache/bench/arm-queue-e0f09d8/standard.log)

Over frames 301–3,300, the 31-interval guest-PC profile estimated
acknowledgement and masking at 102 ms before and 90 ms after, versus
54 ms in mGBA. Sampling uncertainty spans zero for the before/after
difference, so the profile cannot establish how much of the whole-ROM
gain came from this block. Zaza and mGBA matched at both capture frames.
The masked ARM batch runner accounted for 105 of the 479 samples in the
updated block, including opcode dispatch and cycle accounting. A next
trial can keep the runner's elapsed-cycle count local until it reaches a
device deadline or returns, while preserving the bus time observed by
each IRQ register access.
[Guest-PC profile](../.zig-cache/bench/arm-queue-e0f09d8/summary.log),
[interval estimates](../.zig-cache/bench/arm-queue-e0f09d8/intervals.log)
and [batch runner samples](../.zig-cache/bench/arm-queue-e0f09d8/batch-sites.log).

### IRQ batch clocks and control-register access

Against `97cc7ce`, keeping the masked ARM runner's elapsed-cycle count
local changed stock CPU time by +0.4%. Carrying the bus and internal-cycle
counters across instructions in both direct ARM runners changed it by
−0.1%. Both used six alternating 3,000-frame pairs on stock and with
redraws disabled. [Masked clock trial](../.zig-cache/bench/irq-clock-97cc7ce/masked.log)
and [carried counter trial](../.zig-cache/bench/irq-clock-97cc7ce/carried.log).

| Bus trial | Stock CPU time | Redraw disabled |
| --- | ---: | ---: |
| [Inline the IRQ synchronization check alone](../.zig-cache/bench/irq-clock-97cc7ce/sync.log) | +1.2% | −1.9% |
| [Route control accesses directly, with byte-wise writes](../.zig-cache/bench/irq-clock-97cc7ce/routed.log) | −5.4% | −9.0% |
| [Direct route with word masks for writes](../.zig-cache/bench/irq-clock-97cc7ce/word.log) | −6.5% | −8.0% |

The direct route recognizes IE, IF, WAITCNT and IME after DMA arbitration
and charges the I/O bus beat once. IRQ register reads and writes before
the device deadline use the live flags. WAITCNT accesses still synchronize
the devices, and a write that exposes an IRQ still ends the batch.

On the retained build, 11 of 12 stock pairs were faster. Median CPU
time fell from 0.901 s to 0.862 s, a 4.6% median paired reduction.
[Stock confirmation](../.zig-cache/bench/irq-clock-97cc7ce/confirm.log)

Six paired replays measured 5.0% less CPU time
with keypad input and 8.7% less with redraws disabled. Zeleste used 0.9%
more, SM64 used 0.7% more, and Bad Apple used 0.5% less. All 136
framebuffer checkpoints matched the baseline. The 163 passing tests
include IRQ acknowledgement at HBlank and timer edges, high-byte writes
to IE and IF, and the prefetch FIFO's progress on each control-register
access. The standard fresh-boot replay measured 3,496 FPS for Zaza and
4,560 FPS for mGBA (0.77×). [Paired controls](../.zig-cache/bench/irq-clock-97cc7ce/final.log)
and [whole-process timings](../.zig-cache/bench/irq-clock-97cc7ce/standard.log).

Across frames 301–3,300, the 31-interval guest-PC profile estimated the
acknowledgement and masking block at 105 ms before and 80 ms after the
change, versus 55 ms in mGBA. The estimated reduction was 25 ms, with a
95% interval of 17–34 ms when resampling the profiling intervals. Zaza
and mGBA produced identical 5-bit RGB captures at frames 300 and 3,300.
[Guest-PC breakdown](../.zig-cache/bench/irq-clock-97cc7ce/summary.log)
and [interval estimates](../.zig-cache/bench/irq-clock-97cc7ce/intervals.log).

The wrapper's ARM block-transfer handlers accounted for about 51 ms in
Zaza and 19 ms in mGBA. The two stack restores alone accounted for
27 ms versus 9 ms. Profile the two- and four-register `LDMIA sp!`
instructions separately to distinguish IWRAM read costs from banked
register writes before revisiting the earlier contiguous-RAM trial.

### Corpus review after the IRQ work

The six commits from `89a0853` through `bf67c8a` were timed again with
the same BIOS and 31 ROMs as the original corpus sweep. Each ROM ran for
3,000 frames from a fresh start. The two Zaza builds and mGBA ran on the
same host with the order reversed on the middle of three runs.

| Measure | Before the six commits | After |
| --- | ---: | ---: |
| Stock `interrupts.gba` FPS | 2,837 | 3,568 |
| Stock interrupts FPS relative to mGBA (4,718 FPS) | 0.60× | 0.76× |
| Geometric mean FPS relative to mGBA across 31 demos | 1.41× | 1.47× |
| Demos ahead of mGBA on median wall time | 17 | 17 |

Across the 30 other demos, the median per-ROM change in Zaza CPU time
was −3.5%. The sum of their median CPU times fell 4.1%. The set measured
here excludes `stopWake.gba`, which was absent from the original sweep.
[Per-ROM timings](../.zig-cache/bench/corpus-bf67c8a/sweep.log)

Using `1d0a520` as the baseline isolates the last three commits. They
reduced stock interrupt-demo CPU time by 11.6%. Across the other 30
demos the median reduction was 0.85%, and the sum of median CPU times
fell 1.46%. This is the relevant comparison for deciding whether to
continue tuning the IRQ wrapper.
[Full results by ROM](../.zig-cache/bench/corpus-bf67c8a/roms.md)

| Active 3,000-frame scene | All six commits, CPU time | Last three commits, CPU time |
| --- | ---: | ---: |
| Harvest Moon farmhouse walk | −1.7% | −0.9% |
| Pokémon LeafGreen Pallet Town walk | −1.0% | +0.3% |
| Zeleste room (1, 4) | −1.9% | −0.05% |

Each comparison used six paired replays from in-memory checkpoints,
with scene setup excluded. The three builds produced identical final
framebuffers on each route. [Gameplay timings](../.zig-cache/bench/corpus-bf67c8a/scenes.log)

Ten additional paired runs put `first` and `keydemo` within 0.2% of
`1d0a520`. On SM64, the latest control-register change alone cost 1.1%
CPU time (slower in eight of ten pairs). Across the last three commits
SM64 used 0.4% more CPU time, and across all six it used 0.15% less.
Bad Apple used 0.6% less across the last three.
[Regression rechecks](../.zig-cache/bench/corpus-bf67c8a/recheck.log)

Retire stock `interrupts.gba` as the optimization target and keep it
as an IRQ timing and throughput control. Revisit its two stack restores
if a representative gameplay profile identifies the same cost.

### Looking for the next ROM after interrupts

On `bf67c8a`, all 32 ROMs in `../ziggba/zig-out` finished the standard
3,000-frame benchmark. Zaza was faster on 18. The median per-ROM FPS
ratio was 1.17× mGBA and the geometric mean was 1.50×. The sweep also
covered the ten ROMs in `~/Games/gba` and four neighboring project ROMs.
Each result is the median of three runs per emulator with alternating
order, a fresh boot, the same emibios and no input.
[All 46 FPS and CPU results](../.zig-cache/bench/rom-gap-bf67c8a/results.md)

| ROM | Zaza FPS | mGBA FPS | Zaza / mGBA | Extra Zaza CPU time over 3,000 frames |
| --- | ---: | ---: | ---: | ---: |
| ziggba hello | 55,616 | 75,738 | 0.73× | 14 ms |
| ziggba interrupts | 3,598 | 4,707 | 0.76× | 196 ms |
| Shrek, GBA Video Rev 6 | 1,943 | 6,248 | 0.31× | 1,062 ms |
| Ohanaya-san Monogatari | 3,733 | 6,624 | 0.56× | 351 ms |
| Classic NES Donkey Kong | 1,215 | 1,869 | 0.65× | 864 ms |

At frames 500, 1,500 and 3,000, all 38,400 pixels on each of the three
commercial ROMs matched between emulators at GBA color depth. Shrek
reaches its Play menu, Ohanaya-san stays on its title screen, and Donkey
Kong runs its attract sequence. Donkey Kong provides a repeatable
gameplay workload from a fresh boot with no save or input script.

Three 10,000-frame runs per build confirmed the no-input ratios for
Shrek (0.308×), Ohanaya-san (0.557×) and Donkey Kong (0.656×). Compared
with the Zaza build at `89a0853`, CPU time on `bf67c8a` fell 4.0% on
Shrek and 1.1% on Ohanaya-san, and rose 3.4% on Donkey Kong.
[Three-build timings](../.zig-cache/bench/rom-gap-bf67c8a/confirm.log)

Shrek playback has a smaller gap than the Play menu. Wait 1,500 frames,
press A for three, release for 180, then measure the next 3,000 frames.
Across six alternating pairs, the movie took 2.376 CPU seconds in Zaza
and 1.876 in mGBA (0.79× throughput). Both showed the same scenes. Of
38,400 pixels, 0, 473 and 47 differed at frames 1,683, 2,183 and 4,683.
[Playback timings](../.zig-cache/bench/rom-gap-bf67c8a/play.log) and
[frame comparisons](../.zig-cache/bench/rom-gap-bf67c8a/play-screens.png).

Four more runs of the 3,000-frame Donkey Kong attract sequence on each
of the seven Zaza revisions localized the regression. Opcode dispatch
specialization (`bbd0a67`) added 1.64% CPU time against its parent,
and masked IRQ dispatch plus cartridge fetch changes (`e0f09d8`) added
1.31%. Both were slower in all four pairs. The last two commits changed
Donkey Kong by +0.01% and +0.09% respectively. Keep the six commits
given the corpus gains. Profile Donkey Kong's attract sequence against
mGBA next, using those two parent/child pairs to check whether a change
to the hot path also recovers the measured regression.
[Per-revision CPU timings](../.zig-cache/bench/rom-gap-bf67c8a/dk.log)

### Classic NES Donkey Kong attract sequence

On `bf67c8a`, the first 3,000 frames from a fresh boot with no input took
2.486 CPU seconds in Zaza and 1.627 in mGBA `feeea8f5c`. Median wall
throughput was 1,206 and 1,842 FPS respectively (0.65×). Four uninstrumented
runs per build supplied the timings. Both cores used the same emibios and
the USA/Europe cartridge with SHA-256
`eb95e91780768410ed5236e9e19c30796b69b1f0386564045a2d2c11497c5d09`.

| Host work over 3,000 frames | Zaza CPU ms | mGBA CPU ms | Difference |
| --- | ---: | ---: | ---: |
| ARM/Thumb execution and bus accesses | 2,155 | 1,263 | +892 |
| Software rendering | 187 | 152 | +35 |
| Device timing and service | 127 | 196 | −69 |
| Other | 16 | 16 | 0 |

These are sample estimates. Twelve replays per core used varied sampling
intervals. Each replay's sample shares were scaled to its core's median
uninstrumented CPU time, then averaged. The largest guest-code difference
was the 256-byte page at `0x03004A00`, about 552 ms in Zaza and 271 ms
in mGBA. At `0x03004A40` alone the saved guest PC accounted for about
110 ms versus 21 ms. A PC can change during a pipeline refill, so attribution
at a single instruction is approximate.
[Host and guest samples](../.zig-cache/bench/donkey-kong-bf67c8a/whole.log)

An independent mGBA instruction count found 295.95 million ARM instructions
fetched from internal work RAM (IWRAM), 98.75% of all 299.71 million guest
instructions. The ten-instruction sequence at `0x03004A1C–0x03004A40`
ran 6.86 million times. It reads a byte from external work RAM, updates
a byte in internal RAM and conditionally loads the next handler address
from a jump table. Other handlers use the same dispatch instruction.

Across the whole replay, mGBA counted 23,874,606 executions of
`LDR pc, [r12, r1, LSL #2]` with the condition satisfied. A separate
Zaza counter recorded exactly the same count. Zaza's fast ARM loop
declines loads into PC, so it hands this instruction to the ordinary
handler to decode the address, read the word and refill the pipeline.
This one instruction form ended 23.79 million of the 27.28 million
IWRAM runs (87.2%). On 23.45 million occasions the table word and both
refill words were aligned and in IWRAM, with room for all five cycles
before the deadline. The counter build matched stock Zaza framebuffers
at frames 500, 1,500 and 3,000. The single-stepped mGBA run also matched
stock Zaza at frame 3,000 at GBA color depth.
[Instruction counts](../.zig-cache/bench/donkey-kong-bf67c8a/sites.log) and
[Zaza loop counters](../.zig-cache/bench/donkey-kong-bf67c8a/counters.log).

The two earlier regressions reproduced on this run. Median paired CPU
time rose 2.0% across `ba29b4e..bbd0a67` and 1.2% across
`1d0a520..e0f09d8`. Both parents already used roughly 2.4 CPU seconds.
Eight host profiles per historical build still put most time in CPU and
bus work. They do not resolve the small revision differences to a single
function. [Revision timings](../.zig-cache/bench/donkey-kong-bf67c8a/time.json)

A scratch build kept aligned `LDR pc, [Rn, Rm, LSL #2]` in the IWRAM
runner when the table read and both refill words fit in that region and
the five cycles fit the budget. It used the ordinary handler at other
addresses and deadlines. Six fresh-start runs per build with the standard
CLI rotated all six orderings of stock, trial and mGBA.

| Same 3,000-frame comparison | Stock Zaza | IWRAM jump trial | mGBA |
| --- | ---: | ---: | ---: |
| Median FPS | 1,151 | 1,438 | 1,749 |
| Median CPU seconds | 2.600 | 2.051 | 1.708 |
| FPS relative to mGBA | 0.66× | 0.82× | 1.00× |

The trial reduced Donkey Kong CPU time by 21.5% (median paired change)
and recovered 62% of the stock-to-mGBA difference in median CPU time.
Separate builds using the desktop save-state serializer produced identical
state hashes and framebuffers at 12 Donkey Kong checkpoints and three each
on `interrupts` and SM64. The standard CLI trial cost 1.27% CPU time on
`interrupts` (all six pairs slower) and 0.95% on SM64 (five of six).
The trial stays in the benchmark cache. Next, move the eligibility check
to the existing load-into-PC fallback so ordinary transfers avoid the
added check. Remeasure these three ROMs and the ziggba corpus before
adopting it. [Timing results](../.zig-cache/bench/donkey-kong-bf67c8a/confirm.log)
and [checkpoint comparisons](../.zig-cache/bench/donkey-kong-bf67c8a/trial.json).

### Handling IWRAM jumps at the end of a batch span

The placement of the redirect matters on other ROMs. The first version
checked the destination in the inner transfer path. It saved 14.9% CPU
time on Donkey Kong but cost 3.3% on `interrupts` and 2.8% on SM64.
Moving the check to the point where an IWRAM span already hands an
instruction to the scalar handler lets ordinary instructions run through
the existing loop. The batch can continue at the target before the next
device event. [Placement comparisons](../.zig-cache/bench/iwram-ldr-pc/controls.log)

The redirect handles conditional, pre-indexed ARM word loads into PC
with no writeback. The offset may be an immediate or a register shifted
left by an immediate. The data word and both instruction refill words
must be in IWRAM, the data address must be aligned, and all five cycles
must fit before the next device event. Other addressing modes or mappings
continue through the scalar handler. The handler reads the current table
entry and target instructions each time, including through IWRAM mirrors.

The retained version recognizes register-indexed loads into PC before
the ordinary transfer handler evaluates the offset. Testing every PC
destination at that point had slowed the audio demos and the IRQ control.

| Donkey Kong, 3,000 frames | Stock `bf67c8a` | Updated Zaza | mGBA |
| --- | ---: | ---: | ---: |
| Median FPS | 1,191 | 1,473 | 1,824 |
| Median host CPU seconds | 2.517 | 2.035 | 1.642 |
| FPS relative to mGBA | 0.65× | 0.81× | 1.00× |

Six fresh boots per build measured 19.0% less CPU time on Donkey Kong
(median paired change), recovering 55% of the gap in median CPU time.
The same comparison measured −1.1% on SM64, −0.04% on `interrupts` and
−1.1% on `audio`. [Paired timings](../.zig-cache/bench/iwram-ldr-pc/indexed-shifter.log)

Across all 32 ziggba ROMs, the median per-ROM CPU change was +0.33%,
and the sum of the median CPU times rose 0.12%. Eight more alternating
pairs on the three largest apparent slowdowns measured +0.68% on
`save`, +0.10% on `stopWake` and −0.12% on `panic`.
[All ROM results](../.zig-cache/bench/iwram-ldr-pc/results.md) and
[repeat timings](../.zig-cache/bench/iwram-ldr-pc/indexed-recheck.log).

Stock and updated Zaza produced identical framebuffers and serialized
states at 12 Donkey Kong checkpoints and three each on SM64 and
`interrupts`. Differential tests cover ARM condition flags, unaligned
table reads, IWRAM mirrors, writeback and a load ending at HBlank.
[Checkpoint comparisons](../.zig-cache/bench/iwram-ldr-pc/indexed-states.log)

### Donkey Kong after the IWRAM jump-table change

On `7df6993`, the first 3,000 frames of the Donkey Kong attract sequence
used **382.5 ms more host CPU time** in Zaza than in mGBA. The SM64 demo
used 33 ms less in Zaza. Both ran from fresh boot with no input, the same
emibios and software rendering. The table gives medians from six
uninstrumented runs per ROM and core, alternating the run order.

| ROM | Zaza FPS | mGBA FPS | Zaza CPU seconds | mGBA CPU seconds |
| --- | ---: | ---: | ---: | ---: |
| Classic NES Donkey Kong (USA/Europe) | 1,475 | 1,816 | 2.032 | 1.649 |
| `sm64bench.gba` | 2,066 | 2,016 | 1.450 | 1.483 |

Twelve additional profiles per ROM and core sampled the host stack and
guest PC at varied intervals. Each run's sample shares were scaled to its
core's median uninstrumented CPU time before averaging. On Donkey Kong,
CPU execution and bus access accounted for an estimated **409 ms** of
excess time. Rendering added 43 ms, device service saved 74 ms, and
other work added 4 ms. The page at `0x03004A00` still had the largest
gap at 446 ms versus 284 ms. [Timings](../.zig-cache/bench/dk-post-ldr-pc/times.json)
and [sample breakdown](../.zig-cache/bench/dk-post-ldr-pc/profile.log).

| Selected ARM instructions executing in IWRAM | Donkey Kong Zaza ms | Donkey Kong mGBA ms | Difference |
| --- | ---: | ---: | ---: |
| Immediate-operand data processing | 410 | 300 | +110 |
| Register-operand data processing | 324 | 218 | +107 |
| Byte loads and stores with an unshifted register offset | 201 | 106 | +96 |
| Register-indexed word loads into PC | 212 | 132 | +80 |
| Post-increment byte loads with offset +1 | 246 | 241 | +6 |

These are sampled guest-PC costs, including fetch, dispatch and retirement.
The PC can advance during a multiply or refill, which limits attribution
at adjacent instructions. Differences use unrounded estimates. The
immediate and register ALU gaps combined were 217 and 216 ms in the two
interleaved halves of the Donkey Kong profiles. The instruction census
counted 44.32 million post-increment byte loads with offset +1, yet their
total time was close in the two cores.

This profile motivated the IWRAM ALU dispatch trial below. On Donkey Kong,
samples at ALU guest PCs attributed 419 ms to Zaza's runner and data-processing decoder,
versus 221 ms to mGBA's dispatch loop. SM64 showed the same pattern at
253 ms versus 139 ms, and its register-operand ALU instructions alone
accounted for 127 ms of excess time. Those host functions also perform
other loop work, so measuring the savings from decode requires a trial.
The narrower Donkey Kong candidate is unshifted register-offset byte access, particularly
`ldrb r3, [sp, r0]` and `strb r3, [sp, r0]`.

### Folding IWRAM arithmetic recognition into dispatch

The fastest Donkey Kong trial used the existing 64-entry handler table for
immediate operands and immediate shifts in user or system mode. Each
handler supplied its known opcode bits to the scalar decoder. These forms
need only the fetch cycle, so the runner could skip the register-shift
deadline check. The Donkey Kong instruction census counted 142.31 million
executed ALU instructions with these operand forms and a destination other
than PC, out of 143.36 million executed ALU instructions in IWRAM.

| Fresh boot, 3,000 frames | Stock `7df6993` FPS | Trial FPS | Paired CPU time change |
| --- | ---: | ---: | ---: |
| Classic NES Donkey Kong | 1,474 | 1,503 | −1.97% |
| SM64 tour | 2,056 | 2,107 | −2.45% |
| `interrupts` | 3,518 | 3,469 | +2.18% |
| `audio` | 5,401 | 5,183 | +4.15% |
| `soundDemo` | 6,854 | 6,575 | +4.63% |

Six runs per build rotated the execution order. Both games improved in
all six comparisons. Both sound demos slowed in all six, and `interrupts`
slowed in five. The trial saved about 39 ms on Donkey Kong over 3,000 frames.
Across all 32 ziggba ROMs,
the median paired change per ROM was +0.01%, and the sum of median CPU
times rose 0.76%. [Confirmation runs](../.zig-cache/bench/iwram-alu-dispatch/confirm.log)
and [corpus timings](../.zig-cache/bench/iwram-alu-dispatch/corpus.log).
The trial matched stock framebuffer and serialized state hashes at 12 Donkey Kong
checkpoints and three each on SM64 and `interrupts`.
[Replay checks](../.zig-cache/bench/iwram-alu-dispatch/states.log)

Other ways to recognize the instruction also incurred costs. A 1,024-entry
handler lookup increased Donkey Kong CPU time by 1.60% after the branch
and transfer checks and by 2.26% before them. Classifying all IWRAM ARM
instructions through a 4,096-entry family table cost 1.20%. Moving banked
arithmetic, failed conditions and register-specified shifts into a
separate helper cost 4.29% on Donkey Kong. [Lookup placement](../.zig-cache/bench/iwram-alu-dispatch/first-pass.log),
[dispatch layouts](../.zig-cache/bench/iwram-alu-dispatch/layouts.log)
and [helper and sound-demo comparisons](../.zig-cache/bench/iwram-alu-dispatch/final.log).

The sound and interrupt regressions reproduced in separate comparisons,
so the stock ALU dispatcher was retained.

### Unshifted register offsets for IWRAM ARM byte transfers

The preceding Donkey Kong profile attributed about 96 ms of excess time
to ARM byte transfers with an unshifted register offset. The instruction
census counted 11,527,595 loads and 8,640,281 stores of the form
`LDRB/STRB Rd, [Rn, Rm]` in the 3,000-frame attract sequence. The IWRAM
runner can read the two registers, add them and use the existing work-RAM
access path, which checks the mapping and device deadline before updating
memory or registers. This covers positive, pre-indexed byte transfers
without writeback, including when the data is in external work RAM.

Three ReleaseFast trials compared with `7df6993` over four fresh boots per
build. Skipping the shifter for an offset encoded with `LSL #0` in the shared
transfer decoder saved 1.68% CPU time on Donkey Kong. Using the
immediate-shift helper for all register offsets cost 1.45%. Handling the
byte instruction directly in the IWRAM runner saved 3.55%.
[Screening runs](../.zig-cache/bench/iwram-byte-offset/screen.log)

| Fresh boot, 3,000 frames | Stock FPS | IWRAM byte path FPS | mGBA FPS | Paired change in Zaza CPU time |
| --- | ---: | ---: | ---: | ---: |
| Classic NES Donkey Kong | 1,462 | 1,522 | 1,811 | −4.08% |
| SM64 tour | 1,998 | 1,966 | — | +0.56% |
| `interrupts` | 3,419 | 3,412 | — | +0.02% |
| `audio` | 5,433 | 5,465 | — | −0.69% |
| `soundDemo` | 6,864 | 6,841 | — | +0.03% |

Six runs per build rotated the execution order. FPS uses median wall time.
The CPU column uses the median of the changes within each pair. Donkey
Kong used less CPU time in all six comparisons. The medians were 2.050 s
for stock, 1.968 s for the byte path and 1.654 s for mGBA. The change
closed 21% of the remaining gap in host CPU time.
[Confirmation runs](../.zig-cache/bench/iwram-byte-offset/confirm.log)

Across 32 ziggba ROMs, the median per-ROM CPU change was −0.32% over
three pairs each. The sum of median CPU times rose 0.05%. The three
largest apparent slowdowns were `secondsTimer`, `objDemo` and `bgAffine`.
Eight more pairs measured −0.22%, −0.74% and −0.03% respectively.
SM64's eight-pair repeat measured +0.04%. The IWRAM byte path was retained.
[Corpus timings](../.zig-cache/bench/iwram-byte-offset/corpus.log),
[ziggba repeats](../.zig-cache/bench/iwram-byte-offset/recheck.log) and
[SM64 repeat](../.zig-cache/bench/iwram-byte-offset/sm64-repeat.log).

A differential test covers banked SP, PC as an offset, an EWRAM load
crossing the device deadline, and neighboring shift and writeback
encodings. All 165 unit tests passed. Framebuffers and serialized states
matched stock at 12 Donkey Kong checkpoints and three each on SM64 and
`interrupts`. [Replay checks](../.zig-cache/bench/iwram-byte-offset/states.log)

### Donkey Kong profile after the indexed byte-transfer change

On the same 3,000-frame attract sequence, `7df6993` ran at 1,435 FPS,
`1906434` at 1,489 FPS and mGBA `feeea8f5c` at 1,785 FPS. Median host
CPU times were 2.087, 2.009 and 1.677 seconds. The newer Zaza build saved
78 ms and finished ahead of its parent in all six timing rounds. The
remaining difference against mGBA was 332 ms. Each round used a different
ordering of the three builds. [Uninstrumented timings](../.zig-cache/bench/dk-post-byte/times.json)

Eighteen additional replays per build sampled the host stack and guest PC
at matched, varied intervals. Each replay's sample shares were scaled to
its build's median uninstrumented CPU time and then averaged. There were
10,989 samples for the parent, 10,632 for the current build and 8,826 for
mGBA. The table shows selected instruction families across the whole replay.

| Guest ARM instructions in IWRAM | Parent CPU ms | Current CPU ms | mGBA CPU ms | Current gap |
| --- | ---: | ---: | ---: | ---: |
| Arithmetic and logic | 738 | 736 | 562 | +174 ms |
| Byte loads with post-increment by one | 269 | 278 | 234 | +44 ms |
| Register-indexed word loads into PC | 199 | 185 | 143 | +42 ms |
| Positive, unshifted indexed byte loads and stores handled by the change | 212 | 107 | 114 | −6 ms |

Arithmetic had the largest remaining gap in both interleaved halves
(175 and 174 ms). Samples at the indexed byte instructions decreased by
104 ms overall, with reductions of 113 and 96 ms in the two halves.
The sampled change for one instruction family can exceed the net saving
across the process. [Host and guest profile](../.zig-cache/bench/dk-post-byte/profile.log)

Within the ten instructions at `0x03004A1C–0x03004A40`, current Zaza used
an estimated 363 ms versus 277 ms in mGBA. The 86 ms gap comprised 29 ms
across five arithmetic instructions, 26 ms at the indirect jump, 23 ms at
the two post-increment byte loads and 7 ms at the indexed byte load/store
pair. The jump at `0x03004A40` had the largest difference at a single PC.
Instruction-boundary attribution is approximate. For example, about 21 ms
sampled at unconditional post-increment byte-load PCs across the ROM fell
inside Zaza's jump helper, which had already written the target PC.

This profile suggested deferring the sequential PC store across consecutive
IWRAM arithmetic instructions that cannot observe R15. At arithmetic guest
PCs, 35 ms of Zaza samples landed on the host instruction that adds four
to the PC and 30 ms on the following store to `instruction_address`.
The hot loop contains four consecutive arithmetic instructions at
`0x03004A24–0x03004A30`. A trial should still publish the exact PC at
every handoff and device deadline. The 65 ms includes work to advance
the PC that the runner still needs, so savings require a paired replay.

### Deferring the guest PC across IWRAM arithmetic and logic

On `1906434`, the 3,000-frame Donkey Kong attract replay executed 143.02
million IWRAM ARM data-processing instructions with an ordinary destination.
Only 537,885 (0.38%) read R15 as an operand. Four ReleaseFast runs per build
compared ways to keep the sequential PC in a local variable. Guarding PC
reads in the runner cost 4.44% CPU. Moving that check into the opcode handlers
cost 2.25%. Passing the local PC directly to the operand reader cost 0.38%.
Executing one extra arithmetic instruction cost 0.85% with the intermediate
PC store deferred and 0.60% with the store retained.
[Donkey Kong screening runs](../.zig-cache/bench/iwram-alu-pc/screen.log)

Sharing one step and cycle budget across a run of one-cycle ALU instructions
saved 1.48% CPU on Donkey Kong in the first screen. In a second four-round
comparison, the same loop saved 1.07% with the intermediate stores deferred
and cost 0.46% with every PC stored. Allowing PC sources by passing the current
address to the operand reader saved 1.93% on Donkey Kong, but cost 2.92% on
SM64, 1.65% on `interrupts`, 4.42% on `audio` and 4.50% on `soundDemo`.
[Batch and PC-store controls](../.zig-cache/bench/iwram-alu-pc/spans.log)

A separate instrumented replay counted how often enough arithmetic followed
to justify entering the batch. Of 40.28 million entries on Donkey Kong,
42.6% consumed at most one additional instruction. On SM64 the corresponding
figures were 26.59 million and 51.3%. Requiring both upcoming words to have
the shape of one-cycle ALU instructions would retain 82.6% of the additional
instructions on Donkey Kong and 83.5% on SM64. The interrupt demo never
entered the batch. Any timing change there came from outside the batch body.
[Entry and length counts](../.zig-cache/bench/iwram-alu-pc/census.log)

With the two-word lookahead, passing the PC to the operand reader saved
2.21% on Donkey Kong but cost 3.28% on SM64. Excluding PC sources instead
saved 0.69% on Donkey Kong and cost 5.02% on SM64. Moving that loop into
a separate non-inlined function cost both games over 5%.
[Lookahead and function placement](../.zig-cache/bench/iwram-alu-pc/gates.log)

Six fresh boots per build confirmed the two-word lookahead with PC operands.
All builds used the same BIOS and 3,000 frames without input. Run order
rotated and reversed. FPS uses median wall time. The last column is the median
of the trial's CPU time change within each pair.

| ROM | Stock FPS | Trial FPS | Paired CPU change |
| --- | ---: | ---: | ---: |
| Classic NES Donkey Kong | 1,490 | 1,549 | −3.04% |
| SM64 tour | 2,045 | 1,971 | +3.62% |
| `interrupts` | 3,507 | 3,522 | −0.13% |
| `audio` | 5,360 | 5,393 | −0.67% |
| `soundDemo` | 6,760 | 6,528 | +2.04% |

mGBA reached 1,804 FPS on Donkey Kong in the same runs. The trial used less
CPU on Donkey Kong and more on both SM64 and `soundDemo` in all six pairs.
Those repeatable regressions ruled out adopting the new loop. The trial
passed 166 tests, including a scalar comparison across display boundaries and
PC operands. Serialized state and framebuffer hashes matched stock at 12
Donkey Kong checkpoints and three each on SM64 and `interrupts`.
[Confirmation runs](../.zig-cache/bench/iwram-alu-pc/confirm.log) and
[checkpoint comparisons](../.zig-cache/bench/iwram-alu-pc/states.log).

### Post-increment byte loads in Donkey Kong

Reclassifying the 18 sampled replays per emulator from the
`1906434` profile separated time in the preceding jump from time in the
byte transfer. At unconditional `LDRB Rd, [Rn], #1` addresses, Zaza
spent an estimated 157 ms and mGBA 105 ms per 3,000 frames. The full
Zaza stacks put 24 ms inside `tryIwramLoadPc`, including its inlined
callees. At conditional forms, the totals were 121 and 129 ms, with
less than 1 ms inside the jump helper. Across both conditions, Zaza
spent 52 ms decoding the transfer. Each estimate uses the sample share
of each replay scaled to uninstrumented CPU time.
[Zaza call stacks](../.zig-cache/bench/iwram-post-byte/zaza-profile.log)
and [mGBA call stacks](../.zig-cache/bench/iwram-post-byte/mgba-profile.log).

The Zaza IWRAM runner attempted 44.16 million of these loads. Of those,
44.01 million targeted EWRAM, and the base and destination were both in
R0–R7 for 99.8% of attempts. The SM64 tour never attempted this encoding
in the runner. These counters include attempts handed off at a device
deadline or outside work RAM. [Address and register counts](../.zig-cache/bench/iwram-post-byte/count.log)

Four fresh boots compared ways to bypass the generic transfer decoder.
Specializing just the +1 encoding saved 2.49% CPU on Donkey Kong.
Handling every positive immediate inline saved 1.86%, moving that case to
a non-inlined helper saved 2.61%, and specializing R0–R7 saved 3.03%.
All used the same work-RAM access and deadline checks.
[Screening runs](../.zig-cache/bench/iwram-post-byte/screen.log)

The next trial used bits 25–20 of the instruction to select among the
existing word load, the unshifted indexed byte transfer and the new
post-indexed byte load. It used the active register bank and wrote back
the incremented base only after a successful read into a different
register. Six fresh boots per build used the same BIOS and 3,000 frames
without input, rotating and reversing the execution order.

| Workload | Stock FPS | Opcode switch FPS | Median paired CPU change |
| --- | ---: | ---: | ---: |
| Classic NES Donkey Kong | 1,532 | 1,584 | −3.24% |
| SM64 tour | 2,059 | 2,059 | +0.01% |
| `interrupts` | 3,546 | 3,575 | −0.65% |
| `audio` | 5,603 | 5,594 | +0.13% |
| `soundDemo` | 7,010 | 7,019 | −0.26% |

mGBA reached 1,823 FPS on Donkey Kong in the same runs. The opcode
switch saved CPU time on DK in all six pairs. The low-register trial
saved 2.81% on DK but cost 4.37% on `audio` and 3.55% on `soundDemo`.
[Confirmation timings](../.zig-cache/bench/iwram-post-byte/confirm.log)

Across all 32 ziggba ROMs, three alternating pairs per ROM gave a median
CPU change of −0.04%. The sum of per-ROM median CPU times fell 0.05%.
The two largest apparent slowdowns, `mode4flip` and `screenBlock`, measured
+0.43% and +0.49% over eight more pairs. The opcode switch was retained.
[Corpus results](../.zig-cache/bench/iwram-post-byte/corpus-summary.log) and
[repeat timings](../.zig-cache/bench/iwram-post-byte/repeat.log).

All 166 tests passed. A scalar comparison covers a deadline too short
for the EWRAM read, a failed condition, a larger immediate offset,
overlapping registers and banked SP writeback. Framebuffer and serialized
state hashes matched stock at 12 Donkey Kong checkpoints and three each
on SM64 and `interrupts`. [Replay checkpoints](../.zig-cache/bench/iwram-post-byte/states-dispatch.log)

Twelve further profiles per Zaza build used matching sampling intervals and
the same guest-PC capture point in the runner. Across the post-increment
byte-load addresses, estimated time in the generic transfer decoder fell
from 48 ms to 2 ms. Total time attributed to those addresses fell from
288 ms to 234 ms, including neighboring jump work. At the indirect jump
itself (`0x03004A40`), the updated build still sampled at 53 ms against
23 ms for mGBA. Measuring the cost of leaving and re-entering the runner
at that jump separately from its table read and pipeline refill is the
next experiment. [Stock profile](../.zig-cache/bench/iwram-post-byte/fresh-stock.log),
[updated profile](../.zig-cache/bench/iwram-post-byte/matched-trial.log),
[Zaza instruction costs](../.zig-cache/bench/iwram-post-byte/next-trial.log)
and [mGBA instruction costs](../.zig-cache/bench/iwram-post-byte/next-mgba.log).

### Word-indexed IWRAM jumps and the cost of a batch handoff

On `5a48b21`, four fresh 3,000-frame Donkey Kong replays per build
compared where to handle a load into PC. Recognizing the common jump-table
form, `LDR pc, [Rn, Rm, LSL #2]`, before ordinary transfers and continuing
from the refilled queue saved 5.45% CPU. Specializing the address calculation
while keeping the existing batch handoff saved 3.03%. Trying every supported
PC load only after the ordinary transfer failed gave a +0.09% change.
Testing the destination earlier saved 3.14%. Each version read the live
table word and both target instructions and required five cycles before
the device deadline. [Jump placement trials](../.zig-cache/bench/iwram-jump-run/screen.log)

In three more DK runs, the word-indexed version saved 5.59%. A control
used the same table read and refill but ended the CPU span at each
successful jump. That control saved 1.31%. Continuing at the target
explained about four percentage points of the difference in these builds.
The faster version also cost 2.07% on SM64, 2.41% on `interrupts`,
4.96% on `audio` and 4.42% on `soundDemo`.
[Handoff and regression comparisons](../.zig-cache/bench/iwram-jump-run/shortlist.log)

A separate counter in the stock boundary handler recorded 23,869,261
successful redirects on DK and zero on the other four ROMs. SM64 reached
the opcode check 8,534 times with a matching instruction and sufficient
budget, and none passed all checks. The sound demos called the handler
but never passed the opcode check. The interrupt demo never called it.
[Boundary counts](../.zig-cache/bench/iwram-jump-run/count.log)

Recognizing only the scaled jump after an ordinary transfer declined it
did better in the six-round confirmation. DK rose from 1,568 to 1,664 FPS,
with 6.16% less CPU. mGBA reached 1,822 FPS. SM64's paired change was
−0.23%, but `soundDemo` used 1.46% more CPU in all six pairs. Across the
32 ziggba demos the median per-ROM CPU change was +0.91%, and their summed
median CPU time rose 1.35%. The new test and 18 state and framebuffer
checkpoints passed. [Six-round comparison](../.zig-cache/bench/iwram-jump-run/confirmation.log),
[corpus results](../.zig-cache/bench/iwram-jump-run/corpus-summary.log)
and [replay checks](../.zig-cache/bench/iwram-jump-run/states-tailword.log).

A boundary-only variant recognized the scaled address directly and skipped
the flag lookup on unconditional loads. In a seven-build sweep it appeared
6.88% faster on DK. In eight fresh comparisons with stock and mGBA, the
median paired CPU saving was 0.42% (1,592 to 1,595 FPS, mGBA 1,819 FPS).
Across the 32-ROM stock comparison the median per-ROM CPU change was −0.15%
and the sum of median CPU times rose 0.01%. Eight further pairs measured
+0.98% for `interrupts` and +1.14% for `audioSmoke`. The larger DK saving
from the sweep did not reproduce. [Sweep](../.zig-cache/bench/iwram-jump-run/sweep.log),
[eight-round comparison](../.zig-cache/bench/iwram-jump-run/release.log),
[corpus](../.zig-cache/bench/iwram-jump-run/release-corpus-summary.log)
and [outlier repeats](../.zig-cache/bench/iwram-jump-run/outliers.log).

The batch-local version starts with the existing IWRAM runner. Once the
boundary handler takes an eligible table jump, the rest of that device
interval can handle subsequent word-indexed jumps directly in the local
queue. The first redirect pays the original handoff cost. The next batch
starts in the ordinary runner. Keeping the specialization active for the
rest of a frame saved more CPU on DK but added 2.33% on `interrupts`.
[Batch and frame comparison](../.zig-cache/bench/iwram-jump-run/adaptive.log)

| 3,000 frames from boot | Stock FPS | Batch-local FPS | Median paired CPU change |
| --- | ---: | ---: | ---: |
| Classic NES Donkey Kong | 1,573 | 1,630 | −3.65% |
| SM64 tour | 2,094 | 2,082 | −0.16% |
| `interrupts` | 3,572 | 3,590 | −0.04% |
| `audio` | 5,691 | 5,671 | +0.33% |
| `soundDemo` | 7,127 | 7,145 | −0.11% |

mGBA reached 1,826 FPS on DK in those runs. The batch-local build used
less CPU in all six DK pairs. Median CPU time fell from 1.904 to 1.838 s,
closing 25% of the 0.265 s difference from mGBA.
[Six-round release timings](../.zig-cache/bench/iwram-jump-run/production.log)

All 167 tests passed. The differential test rewrites the jump table
between two branches using a banked FIQ register and moves the display
deadline across both refills. Framebuffer and serialized state matched
stock at 12 DK checkpoints and three each on SM64 and `interrupts`.
[Replay comparisons](../.zig-cache/bench/iwram-jump-run/states-production.log)

The batch-local version was retained. Across all 32 ziggba ROMs, three
pairs per ROM measured +0.12% median paired CPU time and +0.20% in the
sum of per-ROM medians. Eight additional pairs on the four largest
apparent slowdowns measured +0.71% on `secondsTimer`, +0.82% on
`mode3draw`, +0.79% on `surfaces` and 0.00% on `keydemo`.
[Corpus timings](../.zig-cache/bench/iwram-jump-run/production-corpus-summary.log)
and [repeat timings](../.zig-cache/bench/iwram-jump-run/production-repeat.log).

### Corpus after the Donkey Kong jump-table change

At `ab72c8e`, Donkey Kong reached 0.90× mGBA throughput. Advance Wars 2 had the largest gap across 49 ROMs at 0.30×. The intro profile attributed about 0.97 seconds of the 3,000-frame gap to CPU and bus work and 0.44 seconds to rendering. On the Mission 1 map, disabling mGBA’s cartridge-specific idle-loop removal explained 0.520 seconds (45%) of the gap. The intro still showed about 0.41 seconds of excess rendering time with removal disabled. [Full FPS comparison and Advance Wars 2 profile](rom-benchmark-ab72c8e.md)

### First cartridge execution profile

This mixer experiment was removed after the polling experiment below. The current US Advance Wars 2 profile accelerates only the idle loop. In the benchmarked mGBA revision, the US and European entries each supply one idle-loop address along with the flash save type and cartridge hardware configuration. [mGBA cartridge table](https://github.com/mgba-emu/mgba/blob/feeea8f5c2f53f3fc10e534b54c1b4f7366a42f2/src/gba/overrides.c#L19-L21)

On top of `ab72c8e`, Zaza groups eight register-only ARM instructions in the
US Advance Wars 2 mixer at `0x030012AC`. The observed block occurs in both the
intro and Mission 1. It includes three multiplies with operand-dependent timing.
The profile recognizes the exact ROM and rechecks the queued and live IWRAM
instructions before using the block. The game still runs the callback and
keypad checks measured in the idle-loop experiment. [Adding a profile](profiling.md#cartridge-execution-profiles)

Selecting the profile at each IWRAM batch reduced median paired CPU time by
0.85% in the intro and 2.65% on the mission map across six alternating pairs.
The retained version selects once per frame. Across four alternating pairs it
reduced CPU time by **2.16% in the intro and 2.53% on the map**. Classic NES
Donkey Kong took 0.96% more CPU time. Three pairs each on `interrupts` and
SM64 measured +0.04% and +0.23%. Each process restored its starting
checkpoint before timing the 3,000-frame window. [Batch-selection trial](../.zig-cache/bench/aw2-profile/final.log) ·
[Frame-selection timings](../.zig-cache/bench/aw2-profile/frame.log) · [Additional controls](../.zig-cache/bench/aw2-profile/frame-controls.log)

The block matched stock framebuffer and serialized machine state at eleven
checkpoints spanning the intro, map and reset-key chord in the batch-selection
trial. The timed-step differential also covers rewritten code, banked registers,
instruction limits and a display deadline at each cycle of the block.
The retained build produced byte-identical final frames and audio with capture enabled for
all 9,088 frames of the mission replay. [State comparisons](../.zig-cache/bench/aw2-profile/verify.log) · [Audio and framebuffer comparison](../.zig-cache/bench/aw2-profile/frame-verify.log)

### Advance Wars 2 polling callbacks

Zaza's Thumb trace showed the US game repeatedly checking the keypad, calling a function through a pointer in IWRAM and returning to the keypad. While the byte at `0x03004094` was set, two callbacks returned early. Each loop arrived back at `0x08036E1E` with the same registers, stack contents and cartridge fetch state. The cartridge profile batches whole iterations in that state and resumes instruction execution before a device event can change the result. The first comparison below kept the mixer shortcut enabled in both builds. [Trace](../.zig-cache/bench/aw2-poll/trace.log) · [Profile implementation](../src/hardware/cartridge_profile.zig)

| 3,000-frame replay window | Guest instructions per pass | Guest cycles per pass | Median CPU time at `c0c619d` | With batching | Median paired change |
| --- | ---: | ---: | ---: | ---: | ---: |
| Intro | 29 | 143 | 2.047 s | 1.566 s | −23.4% |
| Mission 1 map | 31 | 156 | 1.987 s | 1.593 s | −20.1% |

Each window used five alternating pairs from the same starting checkpoint. In the separate 3,000-frame benchmark from boot, six runs per binary measured **1,450 FPS** at `c0c619d`, **1,887 FPS** with batching and **4,782 FPS** for mGBA with idle detection enabled. Zaza rose from 30.3% to 39.5% of mGBA throughput. Isolated control reruns measured +0.42% paired CPU time on `interrupts`, +0.45% on Donkey Kong and +0.55% on SM64. [Replay timings](../.zig-cache/bench/aw2-poll/timings.log) · [Boot timings](../.zig-cache/bench/aw2-poll/fps.json) · [Interrupt control](../.zig-cache/bench/aw2-poll/interrupts-repeat.log) · [Other controls](../.zig-cache/bench/aw2-poll/other-repeat.log)

The differential test compares the batched paths against timed single instructions at display and instruction-budget boundaries. Framebuffers and serialized machine states matched stock at 17 checkpoints, including a reset-chord replay. The full 9,088-frame mission replay also produced byte-identical audio and final video output. [Replay verification](../.zig-cache/bench/aw2-poll/verify.log)

After removing the mixer shortcut, six 3,000-frame boot runs per binary measured 1,420 FPS for Zaza before cartridge profiles (`ab72c8e`), **1,805 FPS with only idle-loop batching** and 4,789 FPS for mGBA. The idle loop alone improved Zaza throughput by 27.1%. The 9,088-frame replay again produced byte-identical final frames and WAVs between the two Zaza builds. [Idle-loop-only timings and replay hashes](../.zig-cache/bench/aw2-poll/idle-only.json)

### Shared renderer skips ineffective color effects

At `6b26acd`, 365,440 scanlines in the 3,000-frame Advance Wars 2 intro entered the color-effects compositor. Of their 87.7 million pixels, 12.5 million changed color. Many lines selected backgrounds as second blend targets even when only a semitransparent sprite could initiate a blend. The renderer now intersects the blend targets with the layers visible through a uniform window. It also recognizes alpha weights of 16 and 0, which return the foreground color. When only semitransparent sprites could blend, it checks the scanline's latched sprite attributes before choosing the cheaper compositor. [Renderer](../src/display/compositor.zig)

The same intro then sent 178,860 scanlines through the effects compositor, a 51.1% reduction. Both builds counted exactly 12,505,815 pixels whose color changed. Framebuffers matched at 25 checkpoints across the AW2 intro and mission replay, Pokémon LeafGreen, Harvest Moon and ziggba's `bgAffine`. A differential test covers a vertically wrapped semitransparent sprite, identity alpha and brightness on an exposed background. [Baseline counts](../.zig-cache/bench/shared-effects/intro.baseline-counts) · [Updated counts](../.zig-cache/bench/shared-effects/intro.counts) · [Framebuffer comparisons](../.zig-cache/bench/shared-effects/verify.log)

| 3,000-frame window | Baseline CPU seconds | Updated CPU seconds | Median paired change |
| --- | ---: | ---: | ---: |
| AW2 intro | 1.711 | 1.565 | −8.55% |
| AW2 Mission 1 map | 1.701 | 1.698 | −0.22% |
| Pokémon LeafGreen intro | 1.335 | 1.332 | −0.31% |
| Harvest Moon intro | 0.965 | 0.963 | −0.21% |
| ziggba `bgAffine` | 0.253 | 0.254 | +0.37% |

Each workload used four alternating release-build pairs from the same checkpoint. In the separate fresh-boot AW2 comparison, six runs per binary measured 1,730 FPS for the baseline, **1,882 FPS** for the updated renderer and 4,584 FPS for mGBA. [Paired timings](../.zig-cache/bench/shared-effects/timing.log) · [Boot timings](../.zig-cache/bench/shared-effects/line-fps.json)

LeafGreen still sent 227,901 scanlines through the effects compositor with only 192,645 changed pixels across the entire intro. Profile partial-width windows in that replay to locate the remaining per-pixel work. [LeafGreen counts](../.zig-cache/bench/shared-effects/leaf.counts)

### Why Advance Wars 2 still trails mGBA

At Zaza `81ca02e` and mGBA `feeea8f5c`, both cores used the US ROM, bundled BIOS, empty save and software rendering. The intro timer covered frames 1–3,000. The Mission 1 timer covered frames 6,089–9,088 of the same input tape. CPU seconds below are medians of four runs per configuration with setup excluded. The off controls selected Zaza's standard runner for the same ROM and set mGBA's idle mode to `ignore`. [Input tape](replays/aw2-cleanup.input) · [Timing runs](../.zig-cache/bench/aw2-gap-81ca02e/times.log)

| 3,000-frame window | Zaza | mGBA | Gap | Zaza idle shortcut off | mGBA idle shortcut off | Gap with both off |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Intro | 1.566 s | 0.622 s | 0.944 s | 2.060 s | 1.244 s | 0.816 s |
| Mission 1 map | 1.704 s | 0.875 s | 0.829 s | 2.112 s | 1.408 s | 0.705 s |

The shortcuts do different amounts of work. Zaza batches complete, verified iterations before the next device deadline. mGBA halts on repeated visits to its configured loop address. The diagnostic builds counted the following events separately from timings. Turning off mGBA's shortcut raised intro Thumb instructions from 19.30 million to 159.44 million while its ARM instruction count stayed at 73.36 million. [Counters](../.zig-cache/bench/aw2-gap-81ca02e/counts.log) · [mGBA idle handling](https://github.com/mgba-emu/mgba/blob/feeea8f5c2f53f3fc10e534b54c1b4f7366a42f2/src/gba/memory.c#L252-L259)

| Count with default behavior | Intro | Mission 1 map |
| --- | ---: | ---: |
| Zaza polling iterations handled in batches | 3,053,893 | 2,351,791 |
| Zaza explicit keypad reads | 1,433,093 | 1,243,161 |
| mGBA explicit keypad reads | 8,870 | 9,000 |
| Zaza executions of the mixer multiply at `0x030012AC` | 2,158,232 | 2,266,563 |
| mGBA executions of the same multiply | 2,153,304 | 2,266,563 |

At the recognized keypad instruction in the intro, 1,012,703 batch attempts succeeded. Another 1,425,566 reached a known busy callback with too few cycles left for one complete pass. The limiting event was a display edge in 980,870 cases and a timer overflow in 444,696. Short intervals account for over 99% of all declined attempts at that instruction. Start with the partial iteration at a display edge when improving the existing wait path. [Deadline counters](../.zig-cache/bench/aw2-gap-81ca02e/deadlines.log)

Five host profiles per core and scene used separate runs and five sampling intervals. Scaling each core's mean sample shares by its uninstrumented CPU median gives an estimated **0.62 s of intro gap in CPU and bus execution, 0.29 s in LCD rendering and 0.03 s in device service**. Within CPU and bus execution, samples with a known guest PC attributed about 0.26 s of excess host time to the polling code and 0.12 s to the IWRAM mixer region at `0x03001180–0x0300132F`. Some guest PCs were unavailable, so those figures are approximate. Forcing mGBA's software renderer to redraw clean scanlines cost it 0.087 s in the intro and 0.051 s on the map. Row reuse explains part of its renderer advantage. [Host profiles](../.zig-cache/bench/aw2-gap-81ca02e/profiles.log) · [Timing controls](../.zig-cache/bench/aw2-gap-81ca02e/study.py)

A diagnostic Zaza build entered HALT after an already verified idle batch if no enabled interrupt was pending. This saved another 0.348 s in the intro and 0.317 s on the map. Its framebuffer matched at 17 checkpoints and the 9,088-frame replay WAV matched byte for byte. However, the guest PC, registers and IWRAM contents differed from stock at 13 of 15 architectural checkpoints. At frame 500 stock reached VBlank at PC `0x08036E18`, four cycles later than the experiment at `0x08036E1E`. This experiment was discarded. To recover that time faithfully, a wait optimization must reproduce where the CPU is inside the loop when an interrupt or DMA can observe it. [Replay comparison](../.zig-cache/bench/aw2-gap-81ca02e/diag-verify.log) · [Architectural comparison](../.zig-cache/bench/aw2-gap-81ca02e/states.log)

### Advance Wars 2 idle loop at device boundaries

Starting from `81ca02e`, the AW2 runner records one busy pass with the timed Thumb interpreter, including the CPU registers, active stack words, instruction queue, cartridge prefetch and cycle counters after every instruction. It uses those instruction boundaries to service display and timer events at the same point in a partial iteration as the interpreter. The data lives in the frame runner's cache. A changed callback, keys, stack pointer, saved register or flag invalidates the recorded inputs.

| Explicit keypad reads over 3,000 frames | Baseline Zaza | Partial iterations | With DMA resumption | mGBA default |
| --- | ---: | ---: | ---: | ---: |
| AW2 intro | 1,433,093 | 45,345 | 15,962 | 8,870 |
| Mission 1 cursor replay | 1,243,161 | 41,640 | 16,152 | 9,000 |

The first version dropped out of the idle loop at 30,970 DMA stalls in the intro. The retained version checks the loop's RAM inputs, keys, wait states and stack after DMA. It executes ordinary instructions until the fetch state matches the recorded instruction boundary again. [Initial counters](../.zig-cache/bench/aw2-phase/reasons.log) · [Final counters](../.zig-cache/bench/aw2-phase/final-counts.log)

In the standard 3,000-frame boot benchmark, median Zaza throughput rose from 1,838 to 2,283 FPS (+24.2%). mGBA reached 4,511 FPS on the same ROM. An earlier six-run comparison measured 1,868, 2,240 and 4,392 FPS respectively (+19.9% for Zaza). Five alternating pairs of replay runs reduced host CPU time by a median of 18.8% in the intro and 15.7% on the Mission 1 map. The same comparison on Donkey Kong and the interrupts demo stayed within 0.4% of baseline. Most of the speedup came from handling partial iterations. Resuming after DMA cut the remaining explicit reads by over 60%, with mixed timing results across three pairs (0.5% faster in the intro, 1.0% slower on the map). [Boot benchmark](../.zig-cache/bench/aw2-phase/native-fps.log) · [Earlier run](../.zig-cache/bench/aw2-phase/final-fps.log) · [Replay timings](../.zig-cache/bench/aw2-phase/final-timings.log) · [DMA comparison](../.zig-cache/bench/aw2-phase/dma-pairs.log)

The differential test places HBlank DMA at every cycle of both callback paths. DMA reads the live stack word and either overwrites the busy flag or writes unrelated RAM. The test compares CPU, bus and elapsed cycles against single stepping. The two release builds with state-dump instrumentation also matched at all 17 framebuffer and serialized-state checkpoints, including the reset-key chord. The production builds produced byte-identical audio and final frames across the full 9,088-frame replay. [State and output comparisons](../.zig-cache/bench/aw2-phase/final-states.log)

### Advance Wars 2 after partial idle-loop batching

At `62bb3eb`, five runs per configuration used the same bundled BIOS, empty save, input tape and two 3,000-frame windows as the earlier gap measurement. The table gives median host CPU seconds with scene setup excluded. The Zaza pixel-output control bypassed drawing at HBlank while retaining display scheduling and OAM latching. The mGBA control selected its no-video renderer. A third Zaza build retained text fetches and their bus latch while omitting subsequent composition on complex scanlines. These diagnostic builds measure rendering cost and cannot serve as playable configurations. [Input tape](replays/aw2-cleanup.input) · [Timing driver](../.zig-cache/bench/aw2-post62/study.py) · [Timings](../.zig-cache/bench/aw2-post62/times.log)

| 3,000-frame window | Zaza | mGBA | Gap | Zaza without pixels | mGBA without pixels | Gap without pixels |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Intro | 1.276 s | 0.628 s | 0.648 s | 0.835 s | 0.443 s | 0.392 s |
| Mission 1 map | 1.415 s | 0.860 s | 0.555 s | 1.012 s | 0.593 s | 0.420 s |

Subtracting the no-video gaps attributes 0.256 s of the intro gap (40%) and 0.135 s of the map gap (24%) to the difference in rendering costs. The intermediate Zaza control took 0.881 s and 1.091 s respectively. Within Zaza, most drawing time remained downstream of text fetching. Resolving eight identical Mode 0 effect pixels only once saved 1.6% in the intro and cost 0.2% on the map over five paired comparisons. That trial stayed out of the shared renderer. [Renderer trial](../.zig-cache/bench/aw2-post62/blocks-times.log)

Five separate host profiles per core and scene sampled both the host stack and guest PC. Scaling the sample shares by the uninstrumented medians puts the IWRAM mixer at roughly 0.15 s of extra time in each window. ARM BIOS execution accounts for about 0.07 s of excess in the intro and 0.09 s on the map. The recognized polling code accounts for about 0.04 s and 0.03 s respectively. These are approximate, nonexhaustive costs. Some intro samples lack a guest PC, and map samples sometimes land in the Zaza session's command I/O. [Host and guest profiles](../.zig-cache/bench/aw2-post62/profiles.log)

The mixer performs two signed-byte loads near `0x030012EC`. Its source register pointed into Game Pak ROM at all 216 intro and 197 map samples at those loads or their immediately following instructions. The IWRAM runner handles signed-byte loads from work RAM, then falls back to a timed instruction when the address is in ROM. The same mixer also issues three plain ARM multiplies per inner iteration, each entering the general multiply handler. Both costs are in the shared CPU. [Mixer instructions](../.zig-cache/bench/aw2-map/ram.asm) · [IWRAM runner](../src/core/cpu.zig)

The shared IWRAM runner now handles signed-byte loads from backed ROM in the first Game Pak window and ordinary unbanked ARM MUL instructions. Each ROM read pays the selected nonsequential wait state and the load-completion cycle. A batch ending on that read preserves the cartridge data address, which the next IWRAM fetch clears. On their own, the load and multiply changes reduced intro CPU time by 5.1% and 4.5% respectively. [Load trial](../.zig-cache/bench/aw2-post62/rom-load-times.log) · [Multiply trial](../.zig-cache/bench/aw2-post62/multiply-times.log)

Together the changes saved 8.4% of intro CPU time and 7.2% on Mission 1 over five alternating pairs. Donkey Kong, interrupts and SM64 used 2.2%, 2.2% and 1.5% less CPU time in the same comparison. In six fresh-boot runs per binary, median throughput rose from **2,360 to 2,574 FPS** (+9.1%), against **4,696 FPS** for mGBA. The 17 serialized-state and framebuffer checkpoints matched the baseline, as did the final image and WAV from the 9,088-frame replay. [Paired timings](../.zig-cache/bench/aw2-post62/current-times.log) · [Boot timings](../.zig-cache/bench/aw2-post62/boot.json) · [Replay checks](../.zig-cache/bench/aw2-post62/verify.log)

The next CPU experiment is the bundled BIOS block-copy loop at `0x448–0x454`. It copies eight words per iteration with conditional LDM/STM. The surrounding 32-byte block accounted for 4.3% of the map's Zaza samples and 1.4% of mGBA's. Count the source and destination regions before choosing a shared transfer fast path. For video, the larger opportunity is to identify which unchanged complex rows Zaza redraws and what writes invalidate them. [BIOS disassembly](../.zig-cache/bench/aw2-post62/bios.asm) · [Host samples](../.zig-cache/bench/aw2-post62/profiles.log)

### Advance Wars 2 scanline reuse and BIOS block copies

At `f374727`, the diagnostic build compared each complex row with the same screen position in the preceding frame. It compared the RGB output, BG and OBJ VRAM, palette, latched OAM, display registers and windows, per-pixel layer mask and incoming text-fetch latch. The two 3,000-frame windows used the existing intro and Mission 1 replays. The counters ran separately from the release benchmarks. [Counters](../.zig-cache/bench/aw2-rows-bios/counts.log) · [Input tape](replays/aw2-cleanup.input)

| Complex rows | Intro | Mission 1 |
| --- | ---: | ---: |
| Rendered | 457,788 | 480,000 |
| Identical RGB to previous complex row at this position | 269,653 | 383,126 |
| All compared inputs identical | 140,291 | 81,440 |
| BG VRAM changed | 10,605 | 136,800 |
| OBJ VRAM changed | 4,745 | 60,320 |
| Palette changed | 52,287 | 137,440 |
| Latched OAM changed | 63,056 | 326,560 |
| Registers, windows or display control changed | 246,855 | 51,840 |

A row can count in several change categories. On Mission 1, software wrote OBJ VRAM between all 480,000 pairs, yet its contents matched in 419,680. The palette and latched OAM also matched after writes in 342,560 and 153,440 pairs respectively. In the intro, latched OAM matched after writes in 393,996 pairs. A cache comparing whole video memory saved 7.6% of intro CPU time but cost 3.0% on the map and 39.4% on Donkey Kong. Limiting comparisons to stable portions of tiled frames reduced that penalty but saved only 1.9% on the map. [Whole-memory trial](../.zig-cache/bench/aw2-rows-bios/rows.log) · [Stable-frame trial](../.zig-cache/bench/aw2-rows-bios/stable.log)

The retained cache compares the inputs to Mode 0 text color effects after tile fetch, sprite evaluation and window masking. Unchanged visible indices, layer ranks, sprite pixels, window masks, blend settings and palette allow reuse of the framebuffer row. Other compositors invalidate that position. This keeps text-fetch latch updates in the ordinary renderer and adds about 265 KiB of transient cache per machine. The cache reused 24,107 of 110,540 eligible intro rows (22%) and 95,881 of 165,312 eligible map rows (58%). It reduced replay CPU time by 2.4% and 4.7% respectively in isolation. [Reuse counts](../.zig-cache/bench/aw2-rows-bios/reuse.log) · [Renderer timings](../.zig-cache/bench/aw2-rows-bios/pixels.log)

The bundled BIOS copy loop retired 174,564 eight-word ROM-to-VRAM copies and 96,000 each from IWRAM to palette RAM and OAM on Mission 1. The intro had just 4,576 EWRAM-to-VRAM copies and 94,508 IWRAM-to-OAM copies. The shared ARM block-transfer handler now decodes the memory range and charges data beats together when the register list is contiguous and the entire access fits an ordinary mapping. Pending DMA, banked or special register lists, cartridge boundaries and peripheral accesses retain per-beat handling. The isolated transfer trial saved 1.0% in the intro and 3.5% on the map. [Region counts](../.zig-cache/bench/aw2-rows-bios/counts.log) · [Transfer timings](../.zig-cache/bench/aw2-rows-bios/bios.log)

Six alternating pairs of the combined release build saved 2.7% of intro CPU time and 10.0% on Mission 1. The standard boot benchmark measured 2,448 FPS before and 2,508 FPS after, against 4,512 FPS for mGBA in the same run. State and framebuffer output matched at 17 checkpoints, and the complete 9,088-frame replay produced byte-identical audio and final video. [Paired timings](../.zig-cache/bench/aw2-rows-bios/final.log) · [Boot timings and controls](../.zig-cache/bench/aw2-rows-bios/controls.log) · [Replay verification](../.zig-cache/bench/aw2-rows-bios/verify.log)

The combined build used 5.4% less CPU on LeafGreen. Donkey Kong, SM64, bgAffine and the interrupts demo stayed within 1% of baseline, including a second five-pair interrupts run. In the matched AW2 windows, mGBA used 0.645 s for the intro and 0.887 s for the map, against 1.151 s and 1.225 s for the updated Zaza. The next renderer measurement should split the 347,248 intro complex rows outside this cache by display mode and composition path, then time the largest group against mGBA. [Control and mGBA timings](../.zig-cache/bench/aw2-rows-bios/controls.log)

### Executing hot IWRAM blocks as native code

At `a26b55f`, the architectural question was whether to keep tuning ARM instruction handlers or change the unit of execution. Two experiments used the same 3,000-frame AW2 intro and Mission 1 input windows as the preceding study. All timing runs used release binaries without counters.

First, disabling pixel output separately in each core left **0.267 CPU seconds of excess Zaza time in the intro and 0.247 s on Mission 1**. In the intro the full gap was 0.515 s, so rendering accounted for roughly 0.248 s (48%). On Mission 1 the full gap was 0.340 s, of which rendering accounted for roughly 0.093 s (27%). This subtraction includes CPU and device work in the remaining gap. The Zaza control retained display edges, interrupts and OAM latching. [Six-run video controls](../.zig-cache/bench/aw2-architecture/video.log)

Next, an instrumented build counted instruction addresses in the shared IWRAM runner during 3,000 boot frames each of AW2, Donkey Kong and SM64. An offline generator selected 142 hot, contiguous sequences across those three traces and compiled them into **one binary**. It used the existing Zig ALU, multiply and load semantics with constant instruction words, allowing the host compiler to optimize across guest instruction boundaries. Selection used execution frequency and supported instructions. Dispatch indexed the live IWRAM address and checked the queued words, remaining code bytes, register bank, instruction budget and device deadline before entering a block. Code writes, unsupported instructions and short intervals could fall back to the ordinary runner. Mission 1 supplied no training data. [Generator](../.zig-cache/bench/aw2-architecture/blocks.py) · [Local native-block CLI](../.zig-cache/bench/aw2-architecture/blocks/bin/zaza-cli)

| Rendered 3,000-frame window | Stock CPU seconds | Native blocks | Median paired CPU reduction | Share of IWRAM runner instructions executed in native blocks |
| --- | ---: | ---: | ---: | ---: |
| AW2 intro | 1.129 | 0.968 | 14.2% | 84.7% |
| AW2 Mission 1 | 1.249 | 1.069 | 14.4% | 85.0% |
| Donkey Kong | 1.959 | 1.545 | 20.6% | 58.8% |
| SM64 benchmark | 1.557 | 1.371 | 11.8% | 39.3% |

Six order-rotated runs per build measured host CPU time with setup excluded. A second experiment gave an interpreter the same block selection, guards and predecoded operations, then dispatched each operation at runtime. It used **4.8% more CPU in the AW2 intro and 3.5% more on Mission 1** than stock. In those same four runs the native blocks used 14.8% and 13.6% less. This supports testing native execution across instruction boundaries. Caching decoded words by itself failed to reproduce the gain. The prototype binary grew by 285 KiB and paid compilation costs offline. [Six-run timings](../.zig-cache/bench/aw2-architecture/factor.log) · [Matched dispatch controls](../.zig-cache/bench/aw2-architecture/control.log) · [Instruction coverage](../.zig-cache/bench/aw2-architecture/coverage.log)

In the standard fresh-boot AW2 benchmark, six runs per binary measured **2,602 FPS for stock, 3,033 FPS with native blocks (+16.6%), and 4,615 FPS for mGBA**. On untrained LeafGreen the same executable consumed 1.5% more CPU, reproduced in a second seven-pair run. Untrained interrupts and memory were within about 1% of stock. A runtime implementation needs a cheap miss path as well as a fast hit path. [Boot samples](../.zig-cache/bench/aw2-architecture/boot.json) · [Untrained controls](../.zig-cache/bench/aw2-architecture/holdout.log) · [LeafGreen repeat](../.zig-cache/bench/aw2-architecture/leaf-factor.json) · [Local rerun instructions](../.zig-cache/bench/aw2-architecture/README.md)

A separate diagnostic measured the opportunity in skipping unchanged rows before any fetch or composition work. A prior run recorded whether each RGB row matched the existing framebuffer and what the text-fetch latch became. Replaying that information skipped 280,960 of 480,000 rows in the intro and 383,126 on Mission 1. It saved 16.0% and 20.0% of total CPU on its own. With native blocks the savings reached **30.2% and 34.8%**. This is an optimistic estimate for exact unchanged-row reuse on this input tape. A live renderer must discover those dependencies and maintain its latch. [Row counts](../.zig-cache/bench/aw2-architecture/oracle-counts.log) · [Four-way comparison](../.zig-cache/bench/aw2-architecture/factor.log)

The native build matched stock framebuffer and serialized state at 25 checkpoints across AW2, the reset chord, Donkey Kong and SM64. The combined diagnostic matched all 15 checkpoints on its recorded route. Both also matched the final framebuffer and the full 9,088-frame WAV. The first milestone for an on-demand native backend is to reach similar IWRAM coverage on an untrained ROM, charging block discovery, compilation and invalidation to the benchmark. Keep the first backend limited to the instructions exercised here and use the existing interpreter at device boundaries. [Replay verification](../.zig-cache/bench/aw2-architecture/verify.log)

### On-demand IWRAM translation

A local Apple Silicon CLI prototype discovered blocks during execution. The source patch and timings are archived with the experiment. After eight visits to an IWRAM address, it examines up to 20 ARM instructions and caches a sequence if it can retire at least two together. It emits AArch64 code for supported register operations and multiplies. A block can also start with a checked load and end with a shared ALU handler and direct branch. The load runs first so an unsupported address or short device budget can return to the interpreter before any register changes. Selection uses the current instruction stream across cartridges. [Archived prototype](../.zig-cache/bench/iwram-runtime/parked/iwram-native.patch) · [Fresh-start benchmark](profiling.md#repeat-the-fresh-start-comparison)

Every hit checks both prefetched instructions and the remaining live code bytes. A mismatch discards that entry. The 512 KiB code arena is recycled by clearing its lookup table before reuse. Executable mappings belong to the host session and are excluded from guest state. The emitter uses Darwin's JIT mapping, thread write protection and instruction-cache synchronization. [Apple Silicon JIT guidance](https://developer.apple.com/documentation/apple-silicon/porting-just-in-time-compilers-to-apple-silicon)

All FPS measurements below cover 3,000 rendered frames from a fresh process with an empty cache. Six runs per binary used the same ROM, bundled BIOS and existing headless benchmark settings. The coverage column counts guest instructions retired by a block, including its shared load, ALU and branch handlers. Coverage counters ran in a separate executable.

| ROM | Interpreter FPS | On-demand FPS | IWRAM runner instructions in blocks |
| --- | ---: | ---: | ---: |
| Advance Wars 2 | 2,607 | 2,913 | 87.8% |
| Pokémon LeafGreen | 2,551 | 2,824 | 88.0% |
| SM64 benchmark | 1,951 | 2,102 | 71.6% |
| Donkey Kong | 1,591 | 1,621 | 59.9% |
| Crash Bandicoot | 4,320 | 4,372 | 77.9% |
| ziggba memory | 66,499 | 66,098 | 49.4% |
| ziggba interrupts | 3,473 | 3,448 | No IWRAM runner instructions retired |

mGBA measured **4,619 FPS** on AW2 in the same boot comparison. For Mission 1, six pairs started fresh, played the 6,088-frame setup and measured the following 3,000 gameplay frames. Median map CPU time fell from **1.205 to 1.073 s**, a 10.9% paired reduction. Across the entire 9,088-frame route, including setup and compilation, the two processes used 3.773 and 3.413 CPU seconds through the last frame, a 9.5% paired reduction. [Final timings](../.zig-cache/bench/iwram-runtime/final.log) · [AW2 and DK repeat](../.zig-cache/bench/iwram-runtime/repeat.log) · [Map replay](../.zig-cache/bench/iwram-runtime/final-map.json)

An earlier register-only variant saved 2.3% of AW2 CPU time but cost 16.4% on DK. The wider variant also improved the lookup path for rejected blocks. AW2 compiled 68 blocks into 4,040 bytes and retired an average of 4.62 guest instructions per successful dispatch. LeafGreen, absent from the earlier offline training set, compiled 111 blocks and averaged 4.53 instructions. DK averaged 2.66 instructions and gained much less. These cold starts recorded zero positive-entry invalidations. The self-modification test exercises invalidation explicitly. [Register-only control](../.zig-cache/bench/iwram-runtime/compare.log) · [Block counts](../.zig-cache/bench/iwram-runtime/final-coverage.log)

The opt-in backend matched 33 serialized-machine and framebuffer checkpoints across AW2, the reset chord, DK, SM64, LeafGreen and Crash. Restoring an SM64 checkpoint taken before IWRAM upload also reproduced frame 3,000 with the populated host cache. The 9,088-frame AW2 replay produced byte-identical BMP and WAV files. Differential tests compared 1,024 generated instruction sequences and checked multiply timing, instruction and device budgets, a write to an already-prefetched instruction, and DMA replacing code through an IWRAM mirror. [Replay checks](../.zig-cache/bench/iwram-runtime/final-verify.log) · [Checkpoint restore](../.zig-cache/bench/iwram-runtime/restore.log) · [Archived differential tests](../.zig-cache/bench/iwram-runtime/parked/native_iwram_tests.zig)

The earlier replay estimated a 16–20% saving from reusing unchanged scanlines. The live experiment below includes the cost of detecting changes and checking the outgoing fetch latch. [Live scanline reuse](#reusing-tiled-scanlines-before-drawing)

### Why the interpreters differ on Advance Wars 2

These measurements compare stock Zaza at `a26b55f` and mGBA at `feeea8f5c` on the same BIOS, empty save and input tape. The six-run pixel-output controls split elapsed host CPU time as follows. The remaining column includes CPU emulation, memory accesses and device service. [Raw video controls](../.zig-cache/bench/aw2-architecture/video.log)

| 3,000 frames | Zaza / mGBA CPU time | Excess Zaza time | From pixel output | Remaining with pixels disabled |
| --- | --- | ---: | ---: | ---: |
| Intro | 1.142 / 0.627 s | 515 ms | 248 ms | 267 ms |
| Mission 1 | 1.215 / 0.875 s | 340 ms | 93 ms | 247 ms |

mGBA's dirty-line test returned before drawing on 169,648 of the intro's 480,000 visible lines. Forcing it to draw every line increased the median from 0.622 to 0.708 s across five runs. Zaza's Mode 0 effects cache checks for reuse after fetching background indices, evaluating sprites and preparing window masks. Rows that need composition also go through layer ranking, palette lookup and color effects. The redraw control accounts for 86 ms of mGBA's advantage on this scene. The cost difference between the two rendering pipelines extends beyond early row reuse. [Redraw and polling controls](../.zig-cache/bench/aw2-interpreter-gap/control.log) · [mGBA line counts](../.zig-cache/bench/aw2-interpreter-gap/intro-Mcache.lines) · [Zaza effects compositor](../src/display/compositor.zig)

A separate pair of counter builds counted exactly **4,950,617 guest ARM instructions** inside the bundled BIOS decompression range `0x640–0x73F` on each emulator in the intro. Of these, 1,703,101 were `MOV r0,r0` padding instructions. Neither emulator executed this range in the measured Mission 1 window. Host samples attributed about **72 ms on Zaza and 15 ms on mGBA** to that same intro work. Zaza routes BIOS execution through its generic timed step. The step, bus fetch, pipeline advance and IRQ checks all appear in the samples. mGBA fetches directly from the active region and dispatches to a precompiled instruction handler until its event deadline. [Exact guest counts](../.zig-cache/bench/aw2-interpreter-gap/counts.log) · [Host sample breakdown](../.zig-cache/bench/aw2-interpreter-gap/leaves.log)

The IWRAM mixer at `0x03001180–0x0300132F` accounted for about **251 ms on Zaza and 178 ms on mGBA** in the intro. Zaza's sampled work includes instruction classification, transfer decoding and shifter handling. mGBA dispatches directly to handlers specialized for forms such as ADD with ROR and ADD with ASR. These are observations about the execution paths. The samples do not isolate the cost of any one dispatch decision. Estimates weight each sampling run equally and scale by the uninstrumented CPU medians. The Zaza intro sampler replayed the boot checkpoint after acquiring the guest PC pointer. [Zaza and mGBA intro profiles](../.zig-cache/bench/aw2-interpreter-gap/intro-warm.log) · [Cost calculation](../.zig-cache/bench/aw2-interpreter-gap/costs.py)

A temporary Zaza control entered HALT after a verified busy polling span when no enabled interrupt was pending. It saved about **50 ms in the intro and 46 ms on the map** versus stock. This control changes how CPU state advances through the wait. Its timings measure sensitivity to that shortcut, and overlap with the CPU samples. The earlier 159-million versus 19-million Thumb instruction comparison measured two configurations of mGBA. Zaza's current polling path already batches partial iterations across device events. [Five-run control](../.zig-cache/bench/aw2-interpreter-gap/control.log) · [Zaza keypad counts](../.zig-cache/bench/aw2-phase/final-counts.log)

### Reusing tiled scanlines before drawing

The shared software renderer can keep a completed scanline in tiled modes 0–2. On a hit it keeps the framebuffer pixels and restores the text fetch latch, skipping tile reads, sprite evaluation, layer ranking and color effects. All cartridges use the same checks. The first eligible row takes a snapshot of video memory. On subsequent frames the renderer compares changed BG and OBJ VRAM regions in 2 KiB and 1 KiB pages and compares the palette in 16-color banks. A text row depends on its screen entries, tile pages and palette banks, including the tile fetched past the right edge. Affine backgrounds conservatively depend on all BG pages and banks. Moving a sprite invalidates its old and new scanlines. [Row validation](../src/display/tiled_rows.zig) · [Background and sprite dependencies](../src/display/compositor.zig)

The frame runner also copies the 1 KiB sprite attribute table at its hardware latch only when OAM has changed since the preceding latch. CPU and DMA writes mark the table dirty. The first latch in each frame run reads it afresh so edits to the backing memory between host calls are visible. The single-step entry point samples it at each latch.

An HBlank write to VRAM makes subsequent tiled rows fall back to drawing for that frame. If this happens repeatedly, Zaza checks for a stable frame before it tries the cache again. The fallback matters on Donkey Kong, which reused zero complex rows in the boot benchmark. An instrumented build redrew every hit independently and compared all 240 pixels and the outgoing bus latch. The AW2 intro reused 169,625 of 457,788 complex rows (37.1%). The Mission 1 replay reused 306,190 of 480,000 (63.8%). All 33 framebuffer and serialized-machine checkpoints matched stock across the AW2 route and reset, Donkey Kong, SM64, LeafGreen and Crash. The full 9,088-frame AW2 replay also matched the stock BMP and WAV byte for byte. [Hit counts](../.zig-cache/bench/aw2-render-live/oam-coverage.log) · [Replay checks](../.zig-cache/bench/aw2-render-live/oam-verify.log)

Each fresh process ran 3,000 frames against the same BIOS and an empty save. The table reports median wall-clock FPS and the median paired change in CPU time over six runs per build. Stock is `a26b55f`. mGBA measured **4,680 FPS** on the AW2 intro in the same rotation. [Fresh-start benchmark](profiling.md#repeat-the-fresh-start-comparison) · [Measurements](../.zig-cache/bench/aw2-render-live/retained.log)

| ROM | Stock FPS | Early reuse FPS | CPU time change |
| --- | ---: | ---: | ---: |
| Advance Wars 2 intro | 2,646 | 2,811 | -6.0% |
| Donkey Kong | 1,621 | 1,590 | +1.9% |
| Pokémon LeafGreen | 2,593 | 2,743 | -5.4% |
| SM64 benchmark | 2,027 | 2,018 | +0.4% |
| ziggba bgAffine | 11,888 | 27,074 | -56.4% |
| ziggba objDemo | 8,469 | 15,862 | -46.9% |
| ziggba mode4flip | 52,621 | 53,563 | -1.9% |

On Mission 1, six alternating pairs measured the same 3,000 frames of map panning after the 6,088-frame setup. Median CPU time fell from **1.180 s to 1.048 s**, or **11.3%** by paired change. [Input tape](replays/aw2-cleanup.input) · [Mission 1 measurements](../.zig-cache/bench/aw2-render-live/retained-map.log)

### BIOS LZ77 decompression in the ARM interpreter

At `8f16d40`, the bundled BIOS decompressed AW2's graphics using an ARM loop with conditional branches, shifts, byte reads and halfword stores. During the 3,000-frame intro, 1,703,101 instructions in that range were `MOV r0,r0` padding. Each BIOS instruction fetch takes one guest cycle. The interpreter now reads consecutive words directly from the BIOS image and carries the two-word instruction queue through arithmetic, BIOS-local branches and ordinary byte or halfword transfers. A padding instruction still consumes its instruction slot and fetch cycle. On leaving the batch, the interpreter publishes its cycle totals, Game Pak sequence state and protected BIOS fetch word. The timed interpreter handles peripheral accesses, exceptions and the instruction that reaches a device deadline. Any cartridge or BIOS image can use the same path. [BIOS interpreter](../src/core/cpu.zig) · [Device deadlines and differential tests](../src/core/machine.zig)

In the intro, 4,931,272 of the 4,950,617 instructions at `0x640–0x73F` retired in the batch (99.6%). The total matches the earlier counts from stock Zaza and mGBA. Mission 1 executed zero instructions in this range during the measured map window. A separate 90-frame cartridge repeatedly invoked `LZ77UnCompVram` with two literal bytes followed by 455 overlapping 18-byte backreferences at distance two, expanding to 8 KiB. In the initial four-run experiment, batching arithmetic and branches saved 47% of CPU time on that cartridge. Including VRAM byte reads and halfword stores raised the saving to 62%. The retained version also handles WRAM byte stores and backed Game Pak byte reads. [Instruction counts](../.zig-cache/bench/bios-lz/counts.log) · [Isolated experiments](../.zig-cache/bench/bios-lz/trials.log)

Nine fresh runs per emulator measured the decompression-heavy windows below, including process startup. Both ziggba demos decompress their images at boot. Afterward they mostly wait for VBlank and flip pages every 120 frames. The 30-frame window shows the startup improvement more clearly than the standard 3,000-frame score. [Short-window timings](../.zig-cache/bench/bios-lz/short.log)

| Workload | Frames | Previous FPS | Updated FPS | mGBA FPS | Paired Zaza CPU change |
| --- | ---: | ---: | ---: | ---: | ---: |
| Repeated BIOS LZ77 backreferences to VRAM | 90 | 427 | 1,075 | 1,665 | −60.6% |
| ziggba mode4fliplz, WRAM destination | 30 | 2,995 | 3,941 | 3,292 | −27.9% |
| ziggba mode4flip, VRAM destination | 30 | 1,466 | 2,849 | 2,641 | −52.1% |

Both BIOS calls produced the expected bytes in differential tests against single steps. The tests compare the CPU, bus and elapsed cycles across instruction budgets, a display edge, a peripheral read and the return to cartridge code. Stock and candidate matched at all 37 serialized-state and framebuffer checkpoints across AW2 (including reset), DK, SM64, LeafGreen and both ziggba demos. AW2 also produced byte-identical WAV and BMP files over the 9,088-frame route. [Replay verification](../.zig-cache/bench/bios-lz/verify.log)

Six runs per build measured the standard 3,000-frame boot window. The AW2 intro reached **2,884 FPS** against mGBA's **4,616 FPS** in the same rotation. [Fresh-start timings](../.zig-cache/bench/bios-lz/boot.log)

| ROM | Previous FPS | Updated FPS | Paired Zaza CPU change |
| --- | ---: | ---: | ---: |
| Advance Wars 2 intro | 2,766 | 2,884 | −4.3% |
| ziggba mode4fliplz | 63,089 | 66,909 | −5.7% |
| ziggba mode4flip | 52,077 | 63,013 | −18.2% |
| ziggba interrupts | 3,350 | 3,306 | +1.0% |
| Donkey Kong | 1,560 | 1,523 | −0.3% |
| SM64 benchmark | 1,993 | 1,998 | +0.1% |

Mission 1 took **1.097 s before and 1.068 s after** over 3,000 map frames (−2.5% paired CPU time). Other BIOS code can use the same interpreter path, so this scene measures its broader effect. [Mission 1 replay timings](../.zig-cache/bench/bios-lz/map.log)

Donkey Kong and interrupts both lost wall-clock FPS in the fresh-start run. Five more pairs replayed the same window from an in-process checkpoint, alternating build order. Median paired CPU time changed by −0.01% on Donkey Kong and −0.13% on interrupts. [Control repeats](../.zig-cache/bench/bios-lz/controls.log)

### IWRAM ARM arithmetic in the Advance Wars 2 audio mixer

At `55e4433`, the three multiplies in the interpolation and stereo packing loop at `0x030012AC–0x030012CC` executed 6,474,696 times during the 3,000-frame intro and 6,799,689 times during 3,000 frames of Mission 1 map panning. Each pass scales the sample delta, applies a gain to each channel and adds the results to packed output words. The signed sample reads at `0x030012EC` and `0x030012F0` executed another 2,661,647 times in the intro. [Retired instruction counts](../.zig-cache/bench/mixer-arm/counts.log)

The shared ARM interpreter now follows an unbanked multiply through consecutive unconditional multiplies, shifted adds, immediate masks and offsets. It reads live prefetched instructions, charges each fetch and the operand-dependent multiply cycles, and stops before exceeding either the instruction limit or the device deadline. Signed byte loads also decode their address once for both Game Pak and work RAM. The same interpreter path is available to every cartridge. [IWRAM runner](../src/core/cpu.zig)

To isolate the cost, a local test cartridge relocates the guest loop at `0x030012A4–0x0300130C` to the start of IWRAM and feeds it synthetic signed ROM samples. It mixes 256 output samples per group with fixed pitch and gains. Decoding the signed loads once saved about 4% of CPU time on this cartridge. An early arithmetic implementation also sped up the mixer but added about 6% CPU time on Donkey Kong. Passing the prefetched words and remaining budgets by value kept that cost out of the surrounding interpreter loop. [Local benchmark setup](../.zig-cache/bench/mixer-arm/kernel.py) · [Arithmetic trials](../.zig-cache/bench/mixer-arm/round2.log)

Six fresh runs per build and workload used the same BIOS, software rendering and empty saves, rotating the order of the three executables. FPS is the median wall throughput. The last column is the median paired change in Zaza process CPU time. [Fresh-start comparison](profiling.md#repeat-the-fresh-start-comparison) · [Measurements](../.zig-cache/bench/mixer-arm/final-targets.log)

| Workload | Frames | Previous FPS | Updated FPS | mGBA FPS | Zaza CPU change |
| --- | ---: | ---: | ---: | ---: | ---: |
| Isolated stereo mixer loop | 350 | 1,168 | 1,474 | 1,607 | −21.3% |
| Advance Wars 2 intro | 3,000 | 2,774 | 2,896 | 4,422 | −4.4% |

On Mission 1, six alternating pairs replayed the same 3,000 map frames from the frame-6,088 checkpoint. Median CPU time fell from **1.091 s to 1.039 s** (−5.0% paired). The isolated loop reached 92% of mGBA's throughput. The full intro reached 65%. [Mission 1 replay timings](../.zig-cache/bench/mixer-arm/final-map.log)

The timed interpreter and the batched path matched across cycle and instruction limits, including a deadline too short to retire a multiply, a rotate through carry and a prefetched instruction overwritten at an IWRAM mirror boundary. All 37 serialized-state and framebuffer checkpoints matched across AW2, its reset sequence, Donkey Kong, SM64, LeafGreen and the two ziggba sound demos. The full 9,088-frame AW2 replay also produced byte-identical WAV and BMP files. [Differential tests](../src/core/machine.zig) · [Replay checks](../.zig-cache/bench/mixer-arm/verify.log)

Six alternating fresh-start pairs per control ROM covered 3,000 frames each. Donkey Kong and SM64 stayed within 0.2% of their previous CPU time. [Control measurements](../.zig-cache/bench/mixer-arm/final-controls.log)

| Control ROM | Previous FPS | Updated FPS | Paired CPU change |
| --- | ---: | ---: | ---: |
| Donkey Kong | 1,533 | 1,535 | +0.02% |
| SM64 benchmark | 1,938 | 1,945 | −0.11% |
| ziggba interrupts | 3,248 | 3,348 | −3.32% |
| ziggba audio | 5,138 | 5,267 | −2.26% |
| ziggba soundDemo | 6,459 | 6,673 | −3.27% |
| Pokémon LeafGreen | 2,656 | 2,783 | −4.84% |

### Advance Wars 2 intro after the IWRAM mixer change

Over the first 3,000 frames, the mixer build above reached **3,025 FPS** against **4,598 FPS** for mGBA `feeea8f5c` in six alternating fresh-start pairs. Both used the bundled BIOS, empty saves, no input and software rendering. Six separate timings excluding process startup put the median host CPU cost at **974 ms for Zaza and 624 ms for mGBA**, a 351 ms gap before rounding. [Fresh-start procedure](profiling.md#repeat-the-fresh-start-comparison) · [Timings](../.zig-cache/bench/aw2-after-mixer/times.log)

| Host work over 3,000 frames | Zaza CPU ms | mGBA CPU ms | Estimated excess ms |
| --- | ---: | ---: | ---: |
| LCD rendering | 357 | 172 | 185 |
| CPU interpreter and bus | 504 | 347 | 156 |
| Device timing and service | 111 | 102 | 9 |
| Other host work | 3 | 2 | 1 |

The table scales ten host-stack profiles per core by its uninstrumented median CPU time. Each run used a different sampling interval and received equal weight. Both interleaved halves ranked rendering first (184–186 ms of excess) and CPU/bus second (152–161 ms). In a separate control, disabling drawing in both cores reduced the gap to **165 ms**. Zaza still serviced display edges and latched OAM. The difference between the full and drawing-disabled gaps attributes **185 ms**, or **53%**, to rendering. [Host and guest-PC samples](../.zig-cache/bench/aw2-after-mixer/profiles.log) · [Breakdown and split checks](../.zig-cache/bench/aw2-after-mixer/breakdown.log)

Within CPU/bus execution, the mixer at `0x03001180–0x0300132F` took about **210 ms versus 184 ms**. The sampler read the live guest PC from the arithmetic runner's host register, so its batched instructions could be attributed individually. The polling loop and its busy callbacks accounted for another **28 ms** of excess, the rest of Thumb ROM for **36 ms** across many addresses, and BIOS LZ77 for **12 ms**. These are components of the 156 ms CPU/bus gap. All 5,326 Zaza samples had a valid guest PC, as did 3,717 of 3,755 mGBA samples. [Guest attribution](../.zig-cache/bench/aw2-after-mixer/breakdown.log)

Zaza spent an estimated **197 ms** in color-effects composition and its callees. Two diagnostic builds kept the upstream text fetches and sprite evaluation, then skipped effects composition for one video mode. Across six comparisons per build, skipping Mode 0 saved **99 ms** of host CPU and skipping Mode 1 saved **103 ms**. These controls omit pixels and measure the cost of the whole stage. [Per-mode timing controls](../.zig-cache/bench/aw2-after-mixer/modes.log)

**The next experiment is to apply brightness after choosing the front pixel on eligible Mode 1 rows.** Of 68,320 Mode 1 rows entering the effects compositor, 27,520 (40.3%) could exclude alpha blending from the blend settings and the scanline's sprite pixels. All 6,604,800 pixels on those rows used brightness increase. The shared renderer currently ranks the two frontmost layers and resolves palette colors on that path. Measure the saving from tracking only the winning layer, retaining its identity for brightness targeting and preserving the existing text fetches, windows and semitransparent sprite behavior. [Pixel and row counters](../.zig-cache/bench/aw2-after-mixer/census.log) · [Renderer](../src/display/compositor.zig)

### Uniform Mode 1 brightness fades

The 27,520 eligible AW2 intro scanlines fall in three fades at frames 251–281, 359–452 and 777–823 (inclusive). Each uses a uniform window and selects every visible layer, including the backdrop, as a brightness target. The renderer can choose the winning text, affine, OBJ or backdrop pixel with its existing front-layer compositor and apply the same five-bit brightness calculation to the completed row. At maximum intensity it fills the row after the text fetches update the bus latch. A possible semitransparent OBJ blend still needs the second layer, even when its alpha weights would exactly reproduce the OBJ color. [Frame counts](../.zig-cache/bench/mode1-bright/frames.log) · [Renderer](../src/display/compositor.zig)

A diagnostic build redrew every optimized row through the per-pixel compositor and compared all 240 RGB pixels and the outgoing text-fetch latch. All 27,520 intro rows matched, as did all 32,526 optimized rows over the full 9,088-frame replay. The differential test covers both fade directions at factors 0–16, selective targets, identity alpha on a semitransparent OBJ, and green swap. [Differential test](../src/display/compositor.zig) · [Replay checks](../.zig-cache/bench/mode1-bright/verify.log)

Ten alternating pairs timed the three fades from checkpoints immediately before their first frames. Together the 172 frames took **81.7 ms before and 57.4 ms after**, a **29.7%** median paired reduction in host CPU time. The table gives median CPU milliseconds per window. The baseline includes the IWRAM mixer change. [Checkpoint timings](../.zig-cache/bench/mode1-bright/fades.log)

| AW2 frames | Previous ms | Updated ms |
| --- | ---: | ---: |
| 251–281 | 13.9 | 11.0 |
| 359–452 | 46.5 | 30.6 |
| 777–823 | 21.3 | 15.8 |

Six fresh runs per build covered the standard 3,000-frame boot window. The AW2 intro gained **84 FPS** and used **2.66% less CPU**. The 46 serialized-state and framebuffer checkpoints matched the previous build across the AW2 route and reset, DK, SM64, LeafGreen, bgAffine and objAffine. The final AW2 BMP and WAV were byte-identical over 9,088 frames. [Fresh-start timings](../.zig-cache/bench/mode1-bright/boot.log) · [Replay verification](../.zig-cache/bench/mode1-bright/verify.log)

| ROM | Previous FPS | Updated FPS | Paired CPU change |
| --- | ---: | ---: | ---: |
| Advance Wars 2 intro (mGBA 4,586 FPS) | 3,021 | 3,105 | −2.66% |
| Donkey Kong | 1,554 | 1,550 | +0.02% |
| SM64 benchmark | 1,932 | 1,923 | −1.01% |
| ziggba bgAffine | 27,478 | 27,394 | −0.09% |
| ziggba objDemo | 15,634 | 15,595 | +0.28% |
| Pokémon LeafGreen | 2,815 | 2,816 | +0.03% |

Mission 1 map panning took 1.008 s before and 1.001 s after over six pairs (−0.45% paired CPU time). The larger remaining rendering experiment is Mode 0 effects composition. The prior intro counter observed 3.75 million alpha blends among 19.92 million Mode 0 effects pixels. Measuring where the second layer can be skipped within those rows would guide a separate change. [Mission 1 timings](../.zig-cache/bench/mode1-bright/map.log) · [Effects counters](../.zig-cache/bench/aw2-after-mixer/census.log)

### Mode 0 palette reads for alpha blending

At `ff9db88`, the Mode 0 text-effects compositor resolved two background colors per pixel before inserting the visible sprite and checking BLDCNT. Counters on cache misses found that only **3,748,671 of 19,924,080** output pixels blended during the 3,000-frame AW2 intro (18.8%). On the 3,000-frame Mission 1 map replay the count was **570,958 of 13,963,440** (4.1%). In both windows, every pixel that could start an alpha blend had a valid second target. The intro had 1,961,052 eight-pixel groups with no blend at all (78.7%) and the map had 1,633,815 (93.6%). [Pixel and group counters](../.zig-cache/bench/mode0-blend/counts.log)

The shared compositor now ranks the visible sprite and text backgrounds together using their palette indices. It carries each layer's BLDCNT target bits alongside its hardware priority. A group with any potential alpha blend finds the next visible layer underneath each winner. Only pixels that actually blend read a second palette color. A semitransparent OBJ can initiate a blend regardless of the selected effect mode, and an intervening layer blocks blending with a deeper target. Window masks apply per pixel. The existing scalar path handles horizontal BG mosaic. [Renderer and differential test](../src/display/compositor.zig)

The retained implementation processes colors across eight pixels. In four alternating intro runs, a trial that deferred second-layer ranking but resolved palette colors and effects one pixel at a time saved 2.7% CPU. The vector color calculation with deferred ranking saved 6.1% in that comparison. Separate five-run trials that always ranked two layers and deferred only the second color read saved 5.1–5.8%. These timings cover the whole intro. [Deferred-ranking trial](../.zig-cache/bench/mode0-blend/deferred.log) · [Color calculation trials](../.zig-cache/bench/mode0-blend/trials.log)

An instrumented build redrew every Mode 0 text-effects row through the scalar compositor. All 84,305 intro rows matched across all 240 pixels, including row-cache hits. All 351,545 such rows matched over the 9,088-frame route. The previous and updated builds matched at 46 framebuffer and serialized-state checkpoints across AW2 and its reset, Donkey Kong, SM64, LeafGreen, objDemo and objAffine. The final AW2 BMP and WAV matched byte for byte. [Replay checks](../.zig-cache/bench/mode0-blend/verify.log)

Keeping the text-effects compositor out of the general render loop mattered on a control that never entered it. Each of six checkpoint measurements timed four replays of the same 3,000 frames. On objDemo, the inlined trial used 1.87% more CPU than baseline and the out-of-line version used 0.14% more. On bgAffine the respective changes were +0.85% and +0.52%. In the same executable comparison the out-of-line path saved 5.19% CPU on the AW2 intro. [Inlining control](../.zig-cache/bench/mode0-blend/control.log)

Six runs per build measured the standard 3,000-frame fresh start. AW2 reached **3,308 FPS**, up from **3,134 FPS**, against mGBA's **4,637 FPS** in the same rotation. LeafGreen also benefited. Both ziggba controls lost throughput in this window. [Fresh-start timings](../.zig-cache/bench/mode0-blend/boot.log)

| ROM | Previous FPS | Updated FPS | Paired CPU change |
| --- | ---: | ---: | ---: |
| Advance Wars 2 intro | 3,134 | 3,308 | −5.59% |
| Pokémon LeafGreen | 2,765 | 2,915 | −4.81% |
| Donkey Kong | 1,563 | 1,561 | −0.67% |
| SM64 benchmark | 1,931 | 1,923 | +0.44% |
| ziggba bgAffine | 27,179 | 26,255 | +1.96% |
| ziggba objDemo | 15,098 | 14,695 | +1.01% |

On Mission 1, six alternating pairs replayed 3,000 map frames from the same checkpoint. Median CPU time fell from **1.024 s to 0.987 s** (−3.20% paired). [Mission 1 timings](../.zig-cache/bench/mode0-blend/map.log)

Five alternating instrumented runs timed entry to exit of the Mode 0 text-effects compositor, including its cache checks. The median fell from **104.9 to 45.7 ms** in the intro and from **70.4 to 37.9 ms** on the map. These are elapsed times summed across calls. The whole-scene CPU figures above come from uninstrumented binaries. [Compositor timings](../.zig-cache/bench/mode0-blend/final-stage.log)

### Advance Wars 2 after the Mode 0 blending change

At Zaza `77dafa0` and mGBA `feeea8f5c`, the no-input intro ran at **71.5% of mGBA's throughput**. Mission 1 map panning reached **89.3%**. Both used the bundled BIOS, empty saves, software rendering and the established idle-loop settings. Each window covers 3,000 frames. Intro FPS includes process startup. Map FPS starts after the 6,088-frame input sequence and ends at frame 9,088. Wall throughput and process CPU time come from separate sets of six uninstrumented runs per core and window. [Benchmark procedure](profiling.md#repeat-the-fresh-start-comparison) · [Intro wall timings](../.zig-cache/bench/aw2-77dafa0/fps.json) · [Map wall timings](../.zig-cache/bench/aw2-77dafa0/map-fps.log)

| Window | Zaza FPS | mGBA FPS | Zaza CPU ms | mGBA CPU ms | Excess CPU ms | Excess with drawing disabled |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Intro | 3,266 | 4,568 | 903 | 639 | 264 | 173 ms |
| Mission 1 map pan | 3,044 | 3,409 | 986 | 875 | 111 | 191 ms |

The last column compares a Zaza build that skips visible-line drawing while retaining display edges and OAM latching with mGBA's null renderer. Subtracting the gaps using the unrounded medians attributes **92 ms of intro overhead** to drawing. On Mission 1, drawing instead **saves Zaza 79 ms relative to mGBA**. All six paired comparisons gave the same direction in both scenes. [Intro CPU timings](../.zig-cache/bench/aw2-77dafa0/intro-times.json) · [Map CPU timings](../.zig-cache/bench/aw2-77dafa0/map-times.json)

| Host work, estimated excess CPU ms | Intro | Mission 1 |
| --- | ---: | ---: |
| CPU interpreter and bus | +131 | +178 |
| LCD renderer | +117 | −69 |
| Device timing and service | +14 | +1 |
| Other host work | +2 | +1 |

Each estimate weights ten host-stack profiles per core equally and scales the result to its uninstrumented CPU median. The sample intervals ranged from 211 to 1,109 µs. The intro yielded 5,679 Zaza and 4,156 mGBA samples. For the map, Zaza's interactive session overrepresented the 84 progress replies, so the same input was replayed through the transcript reader, which checks the final frame digest. This yielded 5,544 Zaza and 5,648 mGBA samples. The two halves of the intro profile put CPU/bus excess at 121–142 ms and LCD excess at 111–123 ms. On the map, both halves put CPU/bus excess at 176–181 ms. The drawing-disabled control and the stack estimates agree on the direction in both scenes. [Intro breakdown](../.zig-cache/bench/aw2-77dafa0/intro-breakdown.log) · [Map breakdown](../.zig-cache/bench/aw2-77dafa0/quiet-breakdown.log)

The existing IWRAM mixer at `0x03001180–0x0300132F` took about **209 vs 190 ms** in the intro and **223 vs 203 ms** on the map. Polling and its busy callbacks added 26 and 24 ms of excess respectively. Outside those polling ranges, Thumb cartridge execution added 20 ms in the intro and 51 ms on the map, spread over many addresses. BIOS software-interrupt dispatch and return at `0x140–0x188` added 3 ms in the intro and 21 ms on the map. [Intro guest profile](../.zig-cache/bench/aw2-77dafa0/intro-breakdown.log) · [Map guest profile](../.zig-cache/bench/aw2-77dafa0/quiet-breakdown.log) · [Bundled BIOS disassembly](../.zig-cache/bench/aw2-77dafa0/bios.asm)

**The next shared CPU investigation is ARM signed-byte loads in IWRAM.** A separate loop at `0x03000FCC–0x03001004` loads four signed bytes, sums and scales them, and writes two bytes per iteration. The loop took **63 vs 36 ms** in the intro and **60 vs 36 ms** on the map. The four `LDRSB` instructions alone accounted for approximately **22 ms** and **20 ms** of excess. They use register-offset, zero-offset and post-increment addressing. Zaza's general transfer decoder was the sampled host leaf for about 13 ms and 9 ms at those four addresses. A trial that simplifies address decoding in the shared interpreter can be measured against those four guest PCs and both whole-scene timings. The achievable saving remains unmeasured. [Loop disassembly](../.zig-cache/bench/aw2-77dafa0/loop.asm) · [Interpreter](../src/core/cpu.zig) · [Intro guest PCs](../.zig-cache/bench/aw2-77dafa0/intro-breakdown.log) · [Map guest PCs](../.zig-cache/bench/aw2-77dafa0/quiet-breakdown.log)

### Inlined ARM signed-byte address decoding

The IWRAM interpreter now inlines the existing ARM transfer decoder at its signed-byte load call site. This lets the compiler discard unused transfer fields while keeping the shared calculation for register offsets, immediate offsets and writeback. The change applies to any cartridge executing ARM `LDRSB` from IWRAM. [Interpreter](../src/core/cpu.zig)

Six alternating pairs compared the change with `77dafa0` using the same checkpoints and inputs. A diagnostic cartridge repeated the 15-instruction loop at `0x03000FCC` with its data buffers in IWRAM. A second trial passed the known signed-byte operation directly to an extracted address decoder. That trial saved 8.8% on the isolated loop, versus 11.7% for inlining the original decoder in the same rotation. [Paired timings](../.zig-cache/bench/arm-signed-byte/inlined.log) · [Three-build comparison](../.zig-cache/bench/arm-signed-byte/specialized.log)

| Workload | Frames | Baseline CPU ms | Inlined CPU ms | Median paired change |
| --- | ---: | ---: | ---: | ---: |
| Isolated signed-byte loop | 180 | 155 | 137 | −11.67% |
| AW2 intro | 3,000 | 887 | 877 | −1.17% |
| AW2 Mission 1 map pan | 3,000 | 968 | 960 | −0.91% |

Ten host and guest-PC profiles per build and window attributed **32.2 → 20.8 ms** to the four signed-byte loads in the intro and **29.0 → 20.6 ms** on Mission 1. The estimates scale each build's sample fractions to its uninstrumented CPU time above. On both workloads, both alternating halves of the profiles showed a reduction at those four instructions. [Guest-PC attribution](../.zig-cache/bench/arm-signed-byte/attribution.log)

Three differential tests passed against timed single steps, covering signed reads from both work RAM regions and Game Pak ROM, register banking, writeback and device deadlines. The debug test executable needed a 64 MiB stack for its full-machine comparisons. Seven AW2 framebuffer checkpoints matched the baseline, and the complete 9,088-frame replay produced byte-identical BMP and WAV output. Fresh-start controls measured a paired CPU change of −0.52% on Donkey Kong and +0.03% on ziggba interrupts. [Replay comparisons](../.zig-cache/bench/arm-signed-byte/verify.log) · [Control timings](../.zig-cache/bench/arm-signed-byte/fps.log)

In a separate six-run wall-clock comparison, intro throughput rose from **3,279 to 3,311 FPS**, against **4,578 FPS** for mGBA. Mission 1 rose from **3,053 to 3,070 FPS**, against **3,428 FPS** for mGBA. The map timings exclude the 6,088 setup frames. The larger remaining opportunity specific to the intro is its renderer. Timing both emulators across the same scene transitions would locate where its roughly 0.1 s excess concentrates. [Wall timings](../.zig-cache/bench/arm-signed-byte/final-wall.log)

### Affine color effects and regular sprite tile rows

At `82c1635`, frames 453–1,000 accounted for approximately **49 ms of the 103 ms rendering gap** in the 3,000-frame AW2 intro. The measurement ran the same intro with drawing enabled and disabled in each core. Six runs per configuration measured process CPU at scene boundaries and at 100-frame intervals. In Zaza, eligible Mode 1 rows still sampled affine backgrounds and ranked effect targets one pixel at a time. Regular sprites also recalculated tile addresses at each column. [Frame-window measurements](../.zig-cache/bench/affine-effects/phase.log)

Modes 1 and 2 now fetch each affine background's palette indices across a clipped scanline. The shared eight-pixel compositor ranks those indices alongside the text layers and OBJ, then resolves the palette colors needed for the selected effect. The row cache can also reuse the result when those inputs match. Horizontal BG mosaic uses the scalar compositor. [Affine sampling and composition](../src/display/affine_background.zig)

Regular sprites now decode each tile row once. Eight adjacent pixels share the tile address, flip and palette-bank calculation. Clipping or exhaustion of the OBJ cycle budget can leave a partial tile, which draws only its visible columns. Affine sprites and horizontal OBJ mosaic retain their existing sampling paths. [Sprite drawing](../src/display/sprite_scanline.zig)

Six rotating checkpoint comparisons measured the contributions on the same 3,000 emulated frames. Percentages are median paired changes in process CPU time against the baseline. [Checkpoint trials](../.zig-cache/bench/affine-effects/sprites.log)

| Workload | Baseline CPU ms | Affine change only | Affine and sprite changes |
| --- | ---: | ---: | ---: |
| AW2 intro | 884 | 852 ms (−3.64%) | 822 ms (−7.14%) |
| Mission 1 map pan | 971 | 975 ms (+0.33%) | 957 ms (−1.53%) |

In six wall-clock runs per build, AW2's intro went from **2,950 to 3,183 FPS**, against **4,104 FPS** for mGBA `feeea8f5c`. Map panning went from **3,095 to 3,160 FPS**, against **3,458 FPS** for mGBA. The map window starts after frame 6,088. Both cores used the bundled BIOS and their usual idle-loop settings. [FPS and control timings](../.zig-cache/bench/affine-effects/final.log)

An instrumented build drew a fresh reference row with the previous renderer at each supported visible HBlank and compared all 240 RGB pixels and the outgoing text fetch latch. The comparisons passed for the 9,088-frame AW2 route and 3,000 frames each of Donkey Kong, LeafGreen, bgAffine, objAffine, objDemo and mode4flip. The two release builds also produced byte-identical final BMP and WAV files on AW2. The display tests exercise Mode 1 and 2 against scalar composition and compare clipped sprite tiles with individual texels, including flips, priority ties, OBJ windows, palette banks and character-memory wrap. [Replay verification](../.zig-cache/bench/affine-effects/verify.log) · [Differential tests](../src/display/compositor.zig)

A final five-rotation comparison repeated the frame windows with both Zaza release builds, the Zaza drawing-disabled control, and mGBA with its software and null renderers. Subtracting the drawing-disabled CPU medians estimates the cost of drawing. Across the intro, Zaza fell from **293 to 225 ms**, with mGBA at **186 ms**. This closed about **63% of the measured rendering gap**. Independent window medians need not sum to the full-window median. [Drawing controls by frame window](../.zig-cache/bench/affine-effects/final-phase.log)

| Intro frames | Previous rendering gap | Updated rendering gap |
| --- | ---: | ---: |
| 1–452 | 13.1 ms | 13.4 ms |
| 453–1,000 | 49.8 ms | 12.6 ms |
| 1,001–1,600 | 15.1 ms | 1.3 ms |
| 1,601–3,000 | 29.0 ms | 11.9 ms |
| **All 3,000** | **107.6 ms** | **39.3 ms** |

Of the seven control ROMs, objAffine had the largest paired CPU increase (+0.25%) and LeafGreen had the largest saving (−1.89%). The next rendering investigation is frames 1–452, where the remaining gap is 13.4 ms and the two changes saved no measurable time. [Control results](../.zig-cache/bench/affine-effects/final.log)

### Reuse palette colors across uniformly faded scanlines

At `df42c70`, AW2's first 452 frames spent about 8.4 ms looking up and expanding indexed colors to RGB. On 14,560 scanlines the renderer then spent another 6.8 ms adjusting the three color channels of 3.49 million output pixels. The same palette and brightness setting applied to many consecutive rows. Four instrumented runs timed the stages separately at scene boundaries. [Stage timings and row counts](../.zig-cache/bench/aw2-early/stages.log)

The shared renderer now applies uniform brightness to the 512 background and OBJ palette entries and looks up the resulting RGB value for each winning pixel. The first eligible row after a palette or fade change draws directly. A second eligible row with identical palette bytes and fade builds the table, so games that change colors on every scanline avoid rebuilding it. The existing compositor resolves per-pixel effects and sprite blending. [Renderer](../src/display/compositor.zig)

In a 12-rotation checkpoint trial, fusing RGB conversion and brightness in one pass saved 4.1% of total CPU time. Caching both faded and ordinary palette colors saved 6.4%. A follow-up found that including ordinary colors slowed bgAffine by 3.8%. Restricting the lookup to uniformly faded rows retained most of the AW2 gain and recovered bgAffine's performance. [Prototype trials](../.zig-cache/bench/aw2-early/experiments.log) · [Scope comparison](../.zig-cache/bench/aw2-early/check-narrow.log)

Ten rotating runs measured release-build process CPU from boot through frame 452. Subtracting each emulator's drawing-disabled median estimates rendering cost. Both Zaza builds share the same drawing-disabled control. [Frame-window measurements](../.zig-cache/bench/aw2-early/phase.log)

| Frames 1–452 | Zaza before | Zaza after | mGBA |
| --- | ---: | ---: | ---: |
| Total CPU | 127.52 ms | 120.78 ms | 84.13 ms |
| Drawing disabled | 93.63 ms | 93.63 ms | 62.04 ms |
| Estimated drawing cost | 33.89 ms | 27.15 ms | 22.09 ms |

This closed 6.74 ms (57%) of the 11.80 ms rendering gap. Frames 251–281 went from 4.04 to 1.75 ms of drawing time (mGBA 1.69 ms). Frames 359–452 went from 10.78 to 6.12 ms (mGBA 6.87 ms). The remaining renderer target is frames 1–250, at 14.30 ms against mGBA's 8.74 ms. Across all 452 frames the larger end-to-end difference, 31.59 ms, is already visible with drawing disabled.

The standard fresh-process wall-clock benchmark measured **3,198 → 3,357 FPS** for Zaza, with mGBA at **4,143 FPS**, over six runs per build. This includes process startup and shutdown. [FPS measurements](../.zig-cache/bench/aw2-early/fps.log)

All 12 display and dependency tests passed. A differential test exercises consecutive indexed rows, independent writes to the backdrop and OBJ palettes, changes of fade direction and level, and green swap. Every supported visible scanline and outgoing text-fetch latch matched the baseline across the 9,088-frame AW2 replay and 3,000 frames apiece of Donkey Kong, LeafGreen, bgAffine, objAffine, objDemo and mode4flip. AW2's final BMP and WAV were byte-identical. [Replay checks](../.zig-cache/bench/aw2-early/verify.log)

Six paired 3,000-frame checkpoint runs measured 1.11% less CPU for the full AW2 intro and 0.02% less on the Mission 1 map pan. In six fresh-process pairs per control, CPU changed by −0.04% on bgAffine, −0.32% on objDemo, −1.48% on mode4flip, +0.33% on LeafGreen and +0.19% on Donkey Kong. [AW2 checkpoints](../.zig-cache/bench/aw2-early/long.log) · [Control results](../.zig-cache/bench/aw2-early/controls.log)

### Thumb execution from writable IWRAM during the AW2 save check

At `9cd2b0e`, host and guest-PC samples with drawing disabled pointed to Thumb code at `0x03007C00–0x03007DFF` during AW2's first 452 frames from an empty save. A separate instruction counter found **1,122,682 instructions** in this range. The two hot loops load and compare bytes or copy them, increment pointers, and branch back. Across that address range, immediate byte transfers issued 143,362 flash reads, 69,632 EWRAM reads and 69,632 EWRAM writes. Zaza already streamed Thumb instructions from cartridge ROM and ARM instructions from IWRAM. These Thumb instructions in IWRAM went through the general interpreter. [Guest profiles](../.zig-cache/bench/aw2-early-cpu/profile.log) · [Executed instructions and disassembly](../.zig-cache/bench/aw2-early-cpu/loops.log) · [Memory access counts](../.zig-cache/bench/aw2-early-cpu/counts.log)

A fetch-only trial sped up IWRAM halfword fetches and paired branch refills and saved 1.85% of opening CPU time. The shared interpreter now keeps the two prefetched Thumb instructions and the open-bus latch locally while running low-register arithmetic, compares, byte transfers and branches in IWRAM. It fetches ahead before each store so that a write to code preserves instructions already in the pipeline. Stable parallel save reads retain their WAITCNT cost. A pending flash erase, an unsupported instruction, or the next device deadline returns control to the existing timed interpreter. [Fetch-only and interpreter trials](../.zig-cache/bench/aw2-early-cpu/stock-fetch-bin-stream-bin-early-14.json) · [Interpreter](../src/core/cpu.zig)

Selecting the new path after the cartridge and BIOS paths mattered for other ROMs. In seven rotating checkpoint comparisons the first placement added 2.38% CPU on bgAffine and 1.87% on interrupts. The retained placement measured +0.14% and −0.15% respectively, while saving 9.15% on AW2's opening. [Dispatch placement trials](../.zig-cache/bench/aw2-early-cpu/routing.log)

Twelve rotating release-build runs measured CPU from boot through frame 452. Six fresh-process wall-clock runs per build measured FPS, including startup and shutdown. Both emulators used the bundled BIOS, empty saves and their usual idle-loop settings. [CPU timings](../.zig-cache/bench/aw2-early-cpu/phase.log) · [FPS timings](../.zig-cache/bench/aw2-early-cpu/fps.log)

| AW2 frames 1–452 | Zaza before | Zaza after | mGBA |
| --- | ---: | ---: | ---: |
| FPS with drawing | 3,334 | 3,617 | 4,116 |
| Total CPU | 121.42 ms | 110.74 ms | 84.61 ms |
| CPU with drawing disabled | 93.62 ms | 83.46 ms | 62.67 ms |

The change saved 10.68 ms with drawing enabled and closed 33% of the drawing-disabled gap. A differential test compared CPU, bus, elapsed cycles and pending DMA with single stepping through self-modifying code, a mirrored IWRAM branch, HBlank DMA, and reads during a flash erase. The release outputs matched at eleven framebuffer checkpoints through frame 9,088. The 64 KiB save at frame 452 and the final BMP and WAV were byte-identical. [Differential test](../src/core/machine.zig) · [Replay verification](../.zig-cache/bench/aw2-early-cpu/verify.log)

Six paired 3,000-frame benchmarks put the AW2 intro at **3,723 → 3,849 FPS** against **4,750 FPS** for mGBA. Mission 1 map panning used 0.50% more CPU. Fresh-process control CPU changed by +1.04% on interrupts, −0.31% on bgAffine, −1.98% on LeafGreen and +0.02% on Donkey Kong. [Full intro and controls](../.zig-cache/bench/aw2-early-cpu/controls.log) · [Map panning](../.zig-cache/bench/aw2-early-cpu/map.log)

Thirty-two bounded, drawing-disabled profiles per build estimated that CPU and bus work in the Thumb save routines fell from **9.7 to 2.4 ms**, with mGBA at **1.1 ms**. Across the rest of the opening, cartridge Thumb code outside the known poll measured about **14.5 vs 8.1 ms**. The ARM mixer measured about **24.3 vs 19.6 ms**. Some samples lacked a guest PC, so these estimates only include samples assigned to the specified regions. The next experiment is to count why the cartridge Thumb runner hands instructions back to the general interpreter and time the most frequent handoffs. [Guest-PC samples](../.zig-cache/bench/aw2-early-cpu/residual.log) · [Remaining CPU breakdown](../.zig-cache/bench/aw2-early-cpu/next.log)

### Cartridge Thumb execution during the AW2 opening

At `632a200`, both emulators entered the flash byte-program routine at `0x0808B184` exactly 4,096 times in the first 452 frames from an empty save. Both executed the timer setup store at `0x0808ACCE` 4,097 times. Outside the three known polling ranges, the Zaza execution probes counted 3.00 million individually executed cartridge Thumb instructions. The stable-loop path also credited 0.17 million skipped instructions across the opening. mGBA executed 3.38 million cartridge Thumb instructions outside the same ranges. Repeating the flash driver more often does not explain Zaza's higher cost. [Zaza counts](../.zig-cache/bench/rom-thumb-632/census.log) · [mGBA counts](../.zig-cache/bench/rom-thumb-632/mgba-census.log)

Reclassifying the 32 drawing-disabled profiles by guest address puts about 40% of the cartridge Thumb gap in three small ranges. The times below estimate host CPU and bus work while the guest PC was in each range. They exclude device service and time spent in callees outside those addresses. [Sample breakdown](../.zig-cache/bench/rom-thumb-632/regions.log) · [Guest disassembly](../.zig-cache/bench/rom-thumb-632/guest.asm)

| Guest code, frames 1–452 | Zaza | mGBA |
| --- | ---: | ---: |
| Timer setup and shutdown, `0x0808AC80–0x0808AD3F` | 2.48 ms | 0.43 ms |
| Flash byte programming, `0x0808B180–0x0808B1BF` | 0.79 ms | 0.26 ms |
| All other cartridge Thumb outside the known polls | 11.19 ms | 7.38 ms |

Five separately instrumented Zaza runs timed the three parts of the cartridge Thumb batch. Median times were 4.47 ms in the read-only prefix (750,488 guest steps including skipped iterations), 11.78 ms in the streaming runner (2,320,900 steps) and 1.42 ms inside the 106,019 scalar fallback instructions. The fallback timer excludes publishing the runner state, advancing devices and entering the next batch. These instrumented timings cover the entire cartridge Thumb batch and use a different denominator from the drawing-disabled samples above. [Batch timings](../.zig-cache/bench/rom-thumb-632/counts.log)

All 57,884 immediate halfword-store fallbacks targeted I/O, including 12,291 writes to timer 2 control and 8,194 to its reload register. Another 16,396 byte stores targeted flash. Letting the runner handle display-setting writes reduced opening CPU time by 0.52% in one rotation and 1.63% in another, but only 0.35% over the full 3,000-frame intro. Specializing common zero-offset transfers and high-register moves yielded less than 0.5% in the opening and no gain over the full intro. [Access counts](../.zig-cache/bench/rom-thumb-632/addresses.log) · [Display trial](../.zig-cache/bench/rom-thumb-632/first.log) · [Opening and intro trials](../.zig-cache/bench/rom-thumb-632/operands.log)

A switch on the upper opcode byte increased paired CPU time by 1.58% in the opening and 0.90% on `interrupts.gba` over ten rotations. The separate trial inlining all 1,024 dispatch entries was stopped during compilation and has no runtime measurement. [Grouped-dispatch trial](../.zig-cache/bench/rom-thumb-632/grouped.log)

Six fresh-process runs per build, with empty saves and drawing enabled, gave the following median wall-clock FPS. The full intro gained 22 FPS from the display-write prototype against a 911 FPS baseline gap. All runtime experiments stayed in scratch builds. [Fresh-process measurements](../.zig-cache/bench/rom-thumb-632/fps.log)

| AW2 from boot | Zaza at `632a200` | Display-write trial | mGBA |
| --- | ---: | ---: | ---: |
| 452 frames | 3,486 | 3,492 | 3,955 |
| 3,000 frames | 3,704 | 3,726 | 4,615 |

In seven instrumented openings all 20,494 timer halfword accesses ended the batch. On 20,493 subsequent scheduler entries the probe observed a pending timer write, which selects `stepTimed` for the following instruction. The timer accesses themselves took 0.36 ms and finishing their batches took another 0.20 ms. [Handoff and re-entry measurements](../.zig-cache/bench/rom-thumb-632/resume.log)

A separate probe timed the following `stepTimed` call in nine fresh-save runs. All 20,494 calls occurred by frame 452. The counts and cumulative times stayed flat through frame 3,000. The times include executing the next CPU instruction and advancing devices. The sum of the per-category medians was 0.55 ms before subtracting any measurement overhead. Back-to-back clock reads accumulated 0.11 ms across the same calls. [Follow-up step timings](../.zig-cache/bench/rom-thumb-632/follow.log)

| Previous timer write | Following steps | Time in following steps |
| --- | ---: | ---: |
| Reload | 8,197 | 0.185 ms |
| Start | 4,100 | 0.118 ms |
| Stop | 4,099 | 0.095 ms |
| Control write while already stopped | 4,098 | 0.152 ms |

A shared scheduler prototype allowed batching after a reload-only write. The bus still applied the write one clock later. The current counter determines the first overflow, and the new reload sets the period after it. In twelve alternating ReleaseFast pairs, opening CPU time rose 0.09% and full-intro CPU time fell 0.25%. The prototype was dropped. [Paired CPU measurements](../.zig-cache/bench/rom-thumb-632/defer-reload.log)

Six fresh-save runs per configuration measured the later intro scenes on the baseline and mGBA, with drawing enabled and disabled. Frames 453–3,000 used 669.0 ms on Zaza and 527.7 ms on mGBA, a 141.3 ms gap. With drawing disabled the gap was still 119.4 ms. The next profiling window is frames 1,001–2,000, where 56.4 ms of the 59.9 ms gap remained with drawing disabled. Compare guest-PC and device-service samples in that window to identify which subsystem accounts for the difference. [Scene CPU measurements](../.zig-cache/bench/rom-thumb-632/follow-phase.log)

### PSG noise generation in AW2 frames 1,001–2,000

At `632a200`, eighteen drawing-disabled profiles per emulator sampled only this window, after booting with an empty save. Zaza spent an estimated 159 ms in CPU and bus execution against 117 ms in mGBA. Device timing and service accounted for about 33 and 31 ms respectively. Within Zaza, roughly 16 ms landed on the loop that shifts the PSG noise register. A separate counter found 8,778,000 noise clocks in 886,786 updates, all in 15-bit mode. Individual updates ran up to 32 clocks. [Bounded profiles](../.zig-cache/bench/aw2-middle/profile.log) · [Noise loop samples](../.zig-cache/bench/aw2-middle/noise-lines.log) · [Clock counts](../.zig-cache/bench/aw2-middle/count.log)

The shared PSG now advances up to 14 noise clocks together. The GBA inserts the XOR of bits 0 and 1 at bit 14. For the first 14 clocks neither tap can see a newly inserted bit, so adjacent bit pairs in the original register give all 14 feedback bits. The implementation shifts in those bits directly and handles a partial group with the same rule. A differential test checks the full register against single-clock updates around the 14-clock boundary, through changes of width and across a frame-sequencer tick. [Noise generator](../src/audio/psg.zig) · [Audio tests](../src/audio/audio.zig)

With drawing enabled, six rotating fresh-save runs measured median CPU time for the 1,000 target frames. Each emulator ran the first 1,000 frames before timing began. Zaza saved 15.84 ms and closed 27% of the 58.19 ms baseline gap. Eight checkpoint-based comparisons independently measured a 5.51% median paired CPU reduction. [Fresh-save comparison](../.zig-cache/bench/aw2-middle/result.log) · [Checkpoint comparison](../.zig-cache/bench/aw2-middle/variants.log)

| AW2 frames 1,001–2,000 | Zaza before | Zaza after | mGBA |
| --- | ---: | ---: | ---: |
| Median CPU time | 290.61 ms | 274.77 ms | 232.42 ms |

All eight audio tests passed. The 9,088-frame AW2 replay and 3,000 frames apiece of ziggba's `soundDemo` and `audio` produced byte-identical WAV files and final framebuffers before and after the change. [Replay hashes](../.zig-cache/bench/aw2-middle/verify.log)

Six rotating fresh-process runs of the full 3,000-frame intro measured **3,800 → 4,039 FPS** for Zaza and **4,719 FPS** for mGBA, including process startup and shutdown. Median paired process CPU time fell 6.04%. In six pairs per control, CPU time changed by +0.48% on soundDemo, −0.33% on audio, −1.47% on Donkey Kong and −0.62% on interrupts. [Full intro and control timings](../.zig-cache/bench/aw2-middle/controls.log)

The next target in this window is the guest ARM mixer at `0x03001180–0x0300132F`. In the baseline samples it accounted for 65.9 ms on Zaza and 55.3 ms on mGBA. Split the conditional branches, sample loads and arithmetic around `0x030012C0–0x030012FF` before extending the existing multiply optimization. [Guest-PC breakdown](../.zig-cache/bench/aw2-middle/profile.log)

### IWRAM mixer branches and signed sample loads

At `7746465`, an instruction counter recorded 642,424 visits to the interpolation loop at `0x030012AC` during AW2 frames 1,001–2,000. On 42,856 visits the input sample index stayed put. The two signed loads at `0x030012EC` and `0x030012F0` executed 307,288 and 599,565 times respectively. Grouping the preceding drawing-disabled guest-PC samples by instruction range showed where Zaza spent extra time. The values are estimates of host CPU and bus work attributed to a guest PC. [Instruction counts](../.zig-cache/bench/middle-mix/count.log) · [Sample breakdown](../.zig-cache/bench/middle-mix/sites.log)

| Interpolation loop instructions | Zaza | mGBA |
| --- | ---: | ---: |
| Multiply and pack, `0x030012AC–0x030012CC` | 14.4 ms | 18.0 ms |
| Advance the sample index and branch, `0x030012D0–0x030012E8` | 17.9 ms | 11.3 ms |
| Two signed sample loads, `0x030012EC–0x030012F0` | 10.8 ms | 5.5 ms |
| Update output and loop, `0x030012F4–0x0300130C` | 10.8 ms | 7.8 ms |

The most promising shared trial advanced the fetch queue immediately when an ARM condition failed, avoiding instruction decoding. It saved 6.6% CPU on the existing isolated mixer. That cartridge uses a fixed pitch below one input sample per output, so it never takes the multiple-sample path. A second probe alternated phase increments of `0x6F0000` and `0xFA0000` every 256 outputs to approximate the game's proportions of zero, one and multiple sample advances. In six fresh-process rotations the trial saved 4.7% CPU on this probe. Specializing signed loads, combining flag updates with the following branch and extending the arithmetic runner through conditional branches each changed the AW2 window by less than 1% in their initial trials. [Instruction trials](../.zig-cache/bench/middle-mix/first.log) · [Arithmetic runner trials](../.zig-cache/bench/middle-mix/tail.log) · [Fixed-pitch comparisons](../.zig-cache/bench/middle-mix/gate.log) · [Alternating-pitch comparison](../.zig-cache/bench/middle-mix/pitch.log)

The early condition check saved 1.1% in ten checkpoint pairs for the actual 1,000-frame window. In six fresh-save rotations of the same window it used 1.9% more CPU. Full-intro throughput went from 3,860 to 3,919 FPS, with mGBA at 4,539 FPS. In the same fresh-process comparison `interrupts` used 3.1% more CPU and `soundDemo` used 5.7% more. Ten checkpoint pairs confirmed the interrupts regression at 3.7%. The trial stayed in the scratch build. [Checkpoint repeat](../.zig-cache/bench/middle-mix/recheck.log) · [Fresh-save window](../.zig-cache/bench/middle-mix/result.log) · [Full intro and controls](../.zig-cache/bench/middle-mix/compare.log)

The next candidate in the same window is the cartridge ARM routine at `0x08000234–0x08000300`. It updates three channel bytes, clamps the output values to five bits each and packs them into a color. It accounted for an estimated 13.2 ms on Zaza and 4.3 ms on mGBA. Compare guest instruction counts and scalar bus accesses there before changing the cartridge interpreter. [Guest disassembly](../.zig-cache/bench/middle-mix/color.asm) · [Guest-PC samples](../.zig-cache/bench/middle-mix/color.log)

### AW2 color channel updates in cartridge ARM code

At `7746465`, both emulators called the routine 66 times during frames 1,001–2,000 of a fresh-save boot. Counts matched at all 52 instruction addresses, totaling 1,077,966 guest instructions. For each of the 33,792 colors, the game read and wrote three EWRAM channel bytes, clamped the results and wrote one packed halfword to IWRAM. Zaza executed 1,075,863 instructions through scalar dispatch. The cartridge arithmetic runner stopped at the intervening transfers and branches. [Zaza counts](../.zig-cache/bench/rom-color/zaza.log) · [mGBA counts](../.zig-cache/bench/rom-color/mgba.log)

A shared interpreter trial handled RAM transfers, ROM literal loads, arithmetic and short branches in the same cartridge runner. It handled 1,030,970 instructions in this routine. Six rotating fresh-save comparisons timed entry through return with drawing enabled, including device work that fell inside each call. Figures are medians summed over the 66 calls per run. [Entry-to-return timings](../.zig-cache/bench/rom-color/times.log)

| Time for all color updates | Zaza baseline | Shared runner trial | mGBA |
| --- | ---: | ---: | ---: |
| Elapsed time | 13.36 ms | 8.61 ms | 6.62 ms |

The trial saved 4.75 ms inside the routine. Across the whole 1,000-frame window, paired CPU time fell only 0.49% in six fresh-save rotations and 0.66% in nine checkpoint rotations. Full-intro throughput was 3,821 FPS on stock Zaza, 3,829 on the trial and 4,474 on mGBA. The same trial raised CPU time by 4.14% on `soundDemo` and 5.13% on `audio`. The broader runner stayed in the scratch build. [Window comparison](../.zig-cache/bench/rom-color/result.log) · [Checkpoint trials](../.zig-cache/bench/rom-color/first.log) · [Full intro and controls](../.zig-cache/bench/rom-color/controls.log)

A smaller trial let scalar ARM fetches consume a continuing cartridge prefetch directly. In ten checkpoint pairs it reduced CPU time by 1.60% in the target window and 0.21% in the full intro. In six fresh-process pairs the full intro used 0.84% more CPU. The fresh-process control changes were +0.07% on SM64 and −0.32% on Zeleste. Neither trial justified a production change. [Scalar checkpoint results](../.zig-cache/bench/rom-color/scalar.log) · [Scalar fresh-process results](../.zig-cache/bench/rom-color/scalar-controls.log)

The existing samples point to the BIOS LZ77 copy loop as a separate target. Addresses `0x6C0–0x73F` accounted for an estimated 12.1 ms of CPU and bus work on Zaza and 7.5 ms on mGBA in the same window with drawing disabled. The existing BIOS runner already covers 99.6% of the broader decompression routine in the full intro. Measure its byte-load, register-shift and halfword-store costs on the existing LZ77 test cartridge before changing dispatch again. [BIOS sample breakdown](../.zig-cache/bench/rom-color/bios.log) · [Loop disassembly](../.zig-cache/bench/rom-color/bios-sites.asm)

### Shrek Play menu and ARM execution from EWRAM

At `7746465`, GBA Video: Shrek (USA, Rev 6) waited on the Play menu in both emulators. Each run booted from a fresh cartridge copy with the same emibios and no input. CPU timing began after frame 1,000 and ended at frame 2,000. Framebuffers at 1,000, 1,500 and 2,000 matched across emulators at all 38,400 pixels at GBA color depth. The scene used Mode 3.

| Settled menu, median process CPU over six runs | Zaza | mGBA |
| --- | ---: | ---: |
| Software drawing | 508.77 ms | 158.85 ms |
| Drawing disabled | 456.66 ms | 157.45 ms |

With drawing disabled, 299.21 ms of the 349.92 ms gap remained. Turning off mGBA idle detection with drawing enabled gave 157.19 ms. In detect mode mGBA still had no idle-loop address at frame 2,000. [Scene timings](../.zig-cache/bench/shrek-menu/timing.log) · [Effective idle setting](../.zig-cache/bench/shrek-menu/M-idle.log)

The game polls KEYINPUT in a 20-instruction ARM loop at `0x020003C0–0x0200040C` in external work RAM. It reads the previous key state from the stack, computes the button changes, writes the state back and branches to the keypad read while the result is zero. Exact counters in the two interpreters found 2,049,446 keypad reads on Zaza and 2,049,489 on mGBA. That is about 41 million guest instructions on each. The conditional stack store also executed about 2.05 million times on each. A polling shortcut would have to account for that write, input changes, interrupts and writable code. [Guest disassembly](../.zig-cache/bench/shrek-menu/warm.asm) · [Zaza counts](../.zig-cache/bench/shrek-menu/zaza-count.log) · [mGBA counts](../.zig-cache/bench/shrek-menu/mgba-count.log)

Eight bounded profiles per emulator put 83.1% of Zaza samples and 89.3% of mGBA samples in CPU and bus work on EWRAM ARM instructions. At the uninstrumented scene times, that represents roughly 423 ms versus 142 ms. Zaza samples frequently landed directly in the generic instruction step (23.5% of all samples) and bus fetch (15.4%). Zaza's existing ARM runners cover BIOS, IWRAM and cartridge ROM. EWRAM takes the generic path, which checks IRQ and instruction-set state per instruction and routes fetches through the bus. mGBA maps EWRAM as the active instruction region and dispatches ARM instructions until an event is due. The ROM's Matrix mapper is outside the hot loop. [Host and guest profiles](../.zig-cache/bench/shrek-menu/profile.log)

| Shared EWRAM trial, drawing enabled | Median CPU for 1,000 frames | Median paired change |
| --- | ---: | ---: |
| Stock in the four-build comparison | 511.34 ms | — |
| Route ARM EWRAM to existing ARM dispatch until the device deadline | 432.94 ms | −15.36% |
| Shorten scalar EWRAM word fetches | 472.69 ms | −7.56% |
| Combine the two | 395.56 ms | −22.61% |
| Carry the two-word instruction queue through arithmetic, RAM transfers and branches | 334.20 ms | −34.60% |

The first three trials ran in twelve checkpoint rotations. The instruction-queue trial ran in eight alternating pairs against a 510.91 ms stock median. It executes the loop instructions individually and leaves the keypad access to the timed interpreter. It applies to ARM code executing from EWRAM across cartridges. Seven framebuffer checkpoints matched stock from the settled menu through pressing A and 3,000 frames of movie playback. These are diagnostic builds. A production runner needs differential checks of writable lookahead, mirrored EWRAM, device deadlines and IRQ delivery. [Dispatch and fetch trials](../.zig-cache/bench/shrek-menu/comparison.log) · [Instruction-queue trial](../.zig-cache/bench/shrek-menu/span.log) · [Menu and playback hashes](../.zig-cache/bench/shrek-menu/verify.log)

Six rotating fresh-process runs of the standard 3,000-frame boot measured 2,106 FPS on stock Zaza, 2,880 FPS with the EWRAM runner and 6,013 FPS on mGBA. The trial reduced paired Shrek CPU time by 26.67%. In six pairs per control it increased CPU time by 3.05% on ziggba `interrupts` and 0.47% on Donkey Kong. Isolate the EWRAM dispatch change and recheck `interrupts` alongside the writable-code and timing tests before promoting the runner. [Full boot and controls](../.zig-cache/bench/shrek-menu/controls.log)

### Shared mapped instruction dispatch

Starting from `7746465`, the scheduler resolves the active instruction mapping at batch entry. The ARM and Thumb RAM runners use it to fetch from EWRAM, IWRAM and VRAM. The mapping supplies the backing bytes, mirror mask and fetch cost. The same interface supplies bytes to the BIOS ARM and cartridge runners, which retain their BIOS fetch latch and Game Pak wait-state and FIFO handling. A checkpoint contains the guest pipeline and bus state. The next batch resolves its backing bytes again after a restore. [Instruction mappings](../src/core/bus.zig) · [RAM dispatch](../src/core/cpu.zig) · [Batch selection](../src/core/machine.zig)

An initial implementation selected the memory behavior inside the scalar fetch path. It reduced paired CPU time on the settled Shrek menu by 15.5% and raised it on `interrupts` by 7.7%. Selecting the fetch and timing rules at batch entry let the RAM runners retire multiple instructions with the queue in hand. In six rotating checkpoint comparisons, stock used 505.78 ms for Shrek frames 1,001–2,000 and the shared runners used 320.01 ms, a 36.85% median paired reduction. The guest still executes the keypad loop. [Scalar trial](../.zig-cache/bench/mapped-dispatch/first.log) · [Batch comparisons](../.zig-cache/bench/mapped-dispatch/layout.log)

The machine tests compare batched execution with individual timed steps, including a new case that uses HBlank DMA to overwrite a prefetched ARM instruction. It executes the old opcode once, sees the replacement after branching, and switches to Thumb. The test exercises both work RAM mirror boundaries and the VRAM alias, comparing the CPU, bus and elapsed cycles at each stop. [Differential test](../src/core/machine.zig) · [Test results](../.zig-cache/bench/mapped-dispatch/active-tests.log)

Six fresh-process rotations of the 3,000-frame Shrek boot measured **2,117 → 2,940 FPS**, with mGBA at **6,004 FPS**. Paired CPU time fell 27.94%. Paired CPU changes on the controls were −0.41% on `interrupts`, −0.60% on Donkey Kong, −0.01% on `audio`, +1.27% on AW2 and +2.46% on SM64. The settled Shrek window exercises EWRAM for most instructions, while earlier SM64 samples predominantly showed ARM in IWRAM and Thumb in ROM. SM64 remains a regression to investigate. A variant with fixed-size backing pointers and a hoisted cycle-budget check still used 1.96% more CPU on SM64. [Boot and control timings](../.zig-cache/bench/mapped-dispatch/active-gates.log) · [SM64 follow-up](../.zig-cache/bench/mapped-dispatch/fixed.log)

Across all 32 ziggba ROMs, three fresh 3,000-frame pairs per ROM gave a 0.74% median per-ROM CPU increase and a 0.38% increase in the sum of per-ROM median CPU times. Seven Shrek framebuffers matched stock across menu and playback. Final framebuffers and WAVs matched stock for the 9,088-frame AW2 replay and 3,000 frames each of SM64, Donkey Kong, interrupts and audio. [Corpus measurements](../.zig-cache/bench/mapped-dispatch/active-corpus.json) · [Shrek checks](../.zig-cache/bench/mapped-dispatch/active-verify.log) · [Audio and video comparisons](../.zig-cache/bench/mapped-dispatch/active-captures.log)

### Shrek Play menu, peripheral reads, bitmap rows and cartridge loading

At `2707ee4`, the mapped ARM runner could fetch the entire polling loop from EWRAM. Each read of KEYINPUT still handed control back to the timed interpreter and ended the batch. The display also recomposited 64 of the 160 rows in every settled menu frame. Eight host profiles per emulator attributed about 71% of Zaza's time to CPU and bus work and 17% to the LCD, compared with 89% and 2% on mGBA. [Starting profiles](../.zig-cache/bench/shrek-gap/profile.log)

Six checkpoint rotations isolated the costs in frames 1,001–2,000. Median CPU time was **323 ms** on stock, **244 ms** with keypad reads kept in the batch, **276 ms** with composited bitmap rows cached, and **198 ms** with both changes. A separate ARM dispatch trial selected the register shifter along with the opcode and reduced the combined time from 200 to 194 ms. [Independent trials](../.zig-cache/bench/shrek-gap/first.log) · [ARM dispatch trial](../.zig-cache/bench/shrek-gap/dispatch.log)

The shared bus now distinguishes registers whose values can change only through writes or host input. Reads of KEYINPUT/KEYCNT and DISPCNT/GREENSWAP can retire within the current device budget. DISPSTAT and VCOUNT still sample the timed bus. The scanline cache now accepts composited rows from bitmap modes 3–5, checks the full display register set, and invalidates bitmap rows when either physical VRAM region, the palette or latched OAM changes. A counter build recorded **2,049,446 keypad reads** both before and after in the settled window. The mapped runner handled 2,022,774 directly. Full compositor calls fell from **64,000 to zero**. [Work counters](../.zig-cache/bench/shrek-gap/counts.log) · [Bus reads](../src/core/bus.zig) · [Row reuse](../src/display/tiled_rows.zig)

The standard benchmark includes cartridge loading. Four profiles through the first frame placed most samples in the substring search used to identify the save chip. A ROM without a signature went through six searches. All supported SDK signatures end in `_V`, so the detector now visits candidates in one forward scan and preserves the original signature priority regardless of their order in the ROM. Across five fresh starts, process CPU time through Shrek's first frame dropped from **191 to 15 ms** with this change alone. This accounts for a large part of the 3,000-frame score and applies only once per load. [Startup timing](../.zig-cache/bench/shrek-gap/startup.log) · [Save detection](../src/hardware/save_memory.zig)

The first integrated build regressed on AW2. Its existing idle-loop detector inspects the PC immediately after the Thumb keypad load. Closing the batch on every keypad read used to expose that PC as a side effect. Once the read could retire in a batch, the interpreter could run past the detector. A smaller ALU table and moving the load handler out of line both reproduced the regression. A trial that stopped the Thumb runner at the profiled PC recovered AW2's intro and map but added 5.9% CPU on `interrupts`. The retained version lets the existing profile name the register read after which it needs to inspect the PC. The scheduler installs this observation for the duration of an ordinary cartridge Thumb batch. All games share the interpreter loop. In five checkpoint rotations this recovered the AW2 intro and kept `interrupts` within 0.2% of stock. [PC-boundary trial](../.zig-cache/bench/shrek-gap/observe.log) · [Register-read observation](../.zig-cache/bench/shrek-gap/watch.log) · [Cartridge profile](../src/hardware/cartridge_profile.zig)

Six fresh-process rotations of the standard 3,000-frame benchmark measured **2,922 FPS on stock, 5,033 FPS on the retained build and 5,987 FPS on mGBA**. Median wall time fell from 1.027 s to 0.596 s against mGBA's 0.501 s, closing 82% of the original time gap. To reproduce the full-boot measurement, run `python3 scripts/bench.py --frames 3000 "/path/to/Shrek.gba"` with the software-rendered mGBA benchmark. [Full-boot and control timings](../.zig-cache/bench/shrek-gap/current-gates.log) · [Benchmark setup](profiling.md)

On fresh launches timed only between frames 1,000 and 2,000, stock took **323.72 ms**, the retained build **201.66 ms**, and mGBA **159.24 ms**. Applying the sampled CPU-and-bus shares to these final timings gives roughly 179 ms versus 142 ms. That accounts for about 37 ms of the 42 ms still available in the settled scene. The largest remaining group in Zaza was the mapped instruction loop in `machine.runBatch`. A finer comparison should count host instructions per guest loop iteration before adding another opcode specialization. [Settled-window timing](../.zig-cache/bench/shrek-gap/current-fresh.log) · [Final host profiles](../.zig-cache/bench/shrek-gap/current-profile.log)

Movie playback is a separate workload. After the standard Play input, six rotations over 3,000 movie frames measured 2.171 CPU seconds on stock, 2.114 s on the retained build and 1.934 s on mGBA. The control boots used 3.17% less CPU on SM64 and 1.03% less on AW2, with `interrupts` and `audio` within 0.2%. Donkey Kong used 3.02% more CPU and fell from 1,601 to 1,554 FPS. [Movie measurements](../.zig-cache/bench/shrek-gap/current-movie.log) · [Control boots](../.zig-cache/bench/shrek-gap/current-gates.log)

Across all 32 ziggba ROMs, three fresh 3,000-frame pairs per ROM gave a **0.15% median per-ROM CPU increase** and a **0.79% increase** in the sum of median CPU times. Individual changes ranged from −2.08% on `screenBlock` to +2.88% on `arctan2Test`. All seven Shrek framebuffer checkpoints matched stock from the menu into playback. Final BMP and WAV captures also matched stock on the 9,088-frame AW2 replay and 3,000 frames each of Donkey Kong, SM64, interrupts and audio. All 170 machine/core tests and both desktop state-file tests passed. [Corpus](../.zig-cache/bench/shrek-gap/current-corpus.log) · [Shrek checkpoints](../.zig-cache/bench/shrek-gap/current-verify.log) · [BMP and WAV comparisons](../.zig-cache/bench/shrek-gap/current-captures.log)

### Mapped ARM instruction dispatch on the Shrek Play menu

At `0d29b0a`, both cores already fetched the menu code from EWRAM and executed about 2.05 million iterations of the same 20-instruction loop in frames 1,001–2,000. On Apple silicon, process-level retired-instruction counters measured **5.25 billion host instructions in Zaza and 3.23 billion in mGBA**. Dividing the whole window by its guest keypad reads gives about 2,560 versus 1,580 host instructions per poll. This includes LCD, timers, IRQ service and other work between polls. The native disassembly showed repeated ARM family tests, bank selection and shifter timing checks before dispatching ordinary ALU instructions. [Paired hardware counts](../.zig-cache/bench/arm-dispatch/counters.log)

Several changes isolated the cost. Classifying ARM families with a table reduced settled-menu CPU time by 2.7%. Running only arithmetic instructions in a bounded sequence saved 4.7% on Shrek and cost 4.7% on Donkey Kong. Caching decoded words inside each batch increased CPU time on both. The larger gain came from dispatching arithmetic and immediate-offset memory transfers in the same compact interpreter, so a load or store could retire between ALU instructions while the runner held the live fetch queue. The table selects precompiled handlers using opcode bits 27:20 and 7:4. Each handler uses the core's existing arithmetic, memory access and cycle rules. [Family and arithmetic trials](../.zig-cache/bench/arm-dispatch/trials.log) · [Decode-cache control](../.zig-cache/bench/arm-dispatch/more.log) · [Mixed dispatch](../.zig-cache/bench/arm-dispatch/integrated.log)

Entering the compact loop at every opportunity favored the menu but cost 4.2% CPU on the ziggba audio demo, 4.6% on the AW2 boot and 6.2% in Shrek movie playback. A diagnostic build counted 16 instructions per productive stretch on the menu. In the audio demo, 7.08 million stretches retired just one instruction before a branch. The scheduler now tracks eight small dispatch hints for the duration of a frame, indexed by the current code page and RAM region. After 16 samples with sufficient budget, a mean of six or more instructions selects the sequential interpreter for that bucket. Both interpreters fetch live words. The hints hold only counts, so writes to code and collisions require no invalidation. Indexed IWRAM jumps continue through the existing jump-table runner. The ReleaseFast CLI grew by 243 KiB on arm64 macOS. [Unconditional dispatch timings](../.zig-cache/bench/arm-dispatch/gates.log) · [Guest instruction counts](../.zig-cache/bench/arm-dispatch/stops.log) · [Dispatch policy comparison](../.zig-cache/bench/arm-dispatch/adaptive.log)

Six fresh-process rotations on the retained build measured **193.38 → 149.99 ms** of CPU for Shrek frames 1,001–2,000, with mGBA at **153.96 ms**. Process-wide retired instructions fell from **5.25 to 3.56 billion**, versus **3.23 billion** for mGBA. This amounts to **2,563 → 1,738** host instructions per guest keypad poll, versus **1,577** for mGBA. To reproduce the window, boot with no input, step 1,000 frames, then measure the next 1,000. Read macOS `proc_pid_rusage` with `RUSAGE_INFO_V4` at those two boundaries and subtract `ri_instructions`. A separate guest-counter build confirmed 2,049,446 keypad reads and 38,116,339 guest instructions retired in the compact loop. [Guest counts](../.zig-cache/bench/arm-dispatch/selected-guest.log) · [Hardware counters and timings](../.zig-cache/bench/arm-dispatch/selected-counters.log)

The standard no-input 3,000-frame Shrek boot rose from **5,234 to 6,220 FPS**, 0.8% below mGBA's **6,271 FPS**. Across six rotations, Donkey Kong used 1.90% less CPU, ziggba audio 1.28% less, AW2 0.98% less and SM64 0.74% less. Interrupts used 0.66% more. Shrek movie playback still regressed by **1.19%**. For the 3,000 frames after the Play input and a 180-frame warmup, median CPU was 2.031 s before, 2.056 s after and 1.868 s on mGBA. Playback is the remaining Shrek workload to profile. [Full boot and controls](../.zig-cache/bench/arm-dispatch/selected-gates.log) · [Playback timings](../.zig-cache/bench/arm-dispatch/selected-movie.log)

All 171 machine/core tests passed. A new differential test compares full CPU, bus and elapsed-cycle state with timed steps through a self-overwriting loop in EWRAM, IWRAM and VRAM across HBlank. Seven Shrek framebuffer checkpoints matched the baseline through frame 4,683. Final BMP and WAV files also matched on the 9,088-frame AW2 replay and 3,000-frame Donkey Kong, SM64, interrupts and audio runs. [Tests](../.zig-cache/bench/arm-dispatch/selected-tests.log) · [Shrek checkpoints](../.zig-cache/bench/arm-dispatch/selected-verify.log) · [Audio and video](../.zig-cache/bench/arm-dispatch/selected-captures.log)

Across all 32 ziggba ROMs, three fresh 3,000-frame pairs per ROM gave a 0.41% median per-ROM CPU reduction and a 0.57% reduction in the sum of per-ROM median CPU times. The largest increase was 0.49% on `swiDemo`. [Full corpus results](../.zig-cache/bench/arm-dispatch/selected-corpus.log)

### Famicom Mini Zelda signed-byte mixing in IRQ mode

At `e05de79`, the ARM routine at `0x03000728` doubled each signed byte in place, saturated it to −128…127 with CMP/MOVGE and CMP/MOVLT, and advanced to the next byte. For a 3,000-frame boot with no input, entry counts and r1 lengths gave 10,265 calls and 1,638,144 bytes in Zaza, versus 10,262 calls and 1,637,888 bytes in mGBA. Both used 128- and 160-byte IWRAM buffers. All 318 calls inspected during mGBA’s first 100 frames ran in IRQ mode. The earlier guest-PC samples attributed about 97 ms to this routine in Zaza and 40 ms in mGBA.

Zaza previously selected opcode-specialized arithmetic handlers only in user and system modes. The mapped ARM runner now chooses the appropriate handler table once per batch. Both tables use the existing ALU implementation. The privileged-mode handlers resolve the active register bank while specializing the operation, flags and shifter from opcode bits. Extending the sequential runner had no measurable benefit here. Checking each instruction for shared register operands improved Zelda but consistently slowed Donkey Kong by about 3%. Sharing handlers across all banked shift forms saved code space but also slowed Donkey Kong.

Six fresh-process rotations of the retained ReleaseFast build, baseline and mGBA measured 2,329, 2,233 and 2,841 FPS respectively. Zaza host CPU time fell from 1,341 to 1,286 ms. Separate six-pair controls measured 1,591 → 1,583 FPS on Donkey Kong and 3,952 → 3,901 on AW2. The arm64 CLI grew by 335 KiB. Ten Zelda frame captures and the entire 3,000-frame WAV matched the baseline byte for byte. The adjacent five-buffer mixer at `0x03000760` is the next candidate for a fresh guest-PC profile. [Comparison](../.zig-cache/bench/zelda-clamp/compare.log) · [Paired controls](../.zig-cache/bench/zelda-clamp/table.log)

### Famicom Mini Zelda five-buffer mixer at `0x03000760`

On `8fd4714`, eight guest-PC profiles put this routine at about 41 ms of host CPU per 3,000 no-input frames. The earlier mGBA samples attributed about 19 ms to the same routine. Closing that sampled gap would save about 1.7% of Zaza’s 1.31 s run. [Guest-PC profile](../.zig-cache/bench/zelda-mix/profile.log)

The loop at `0x03000798` starts a 32-bit accumulator at `0x80808080`, adds words from buffers 1 and 2, subtracts buffers 3 and 4, adds buffer 5, XORs with `0x80808080`, and writes one word. All six pointers advance by four. It uses ordinary 32-bit arithmetic, including carry and borrow across byte boundaries. Single-stepping mGBA counted 409,592 iterations across 10,265 completed calls. At the last iteration of every call, all six pointers were in IWRAM. Three calls finished in system mode and 10,262 in IRQ mode. The compact sequential ARM runner handles user and system mode, so adding word transfers there reaches very little of this workload. [Guest counter](../.zig-cache/bench/zelda-mix/mcount.py)

Across eight fresh-process rotations, stock reached 2,378 FPS. Specializing positive-immediate post-indexed word loads and stores in the general mapped runner reached 2,353 FPS. Extending the sequential runner reached 2,335 FPS. A narrower aligned-IWRAM load for low registers reached 2,369 FPS. Median paired CPU time increased by 0.80%, 1.61% and 0.19%, respectively. All three trials were dropped. The 256-byte regions at `0x03005c00` and `0x03005e00` together account for about 247 ms in the current Zaza sample and 173 ms in the reference sample. They are the next place to compare guest work. [Rotated timings](../.zig-cache/bench/zelda-mix/confirm.log) · [Regional profile](../.zig-cache/bench/zelda-mix/blocks.log)

### Famicom Mini Zelda line records and graphics conversion

The sampled addresses `0x03005c00` and `0x03005e00` mark 256-byte regions inside larger routines. The first writes three halfwords per eight-byte source-line record in VRAM. The second includes the end of a 64-entry sprite scan, a loop that fills unused entries, and a conversion pass that emits one halfword and one word per GBA output line. Both regions sampled in ARM system mode. On the existing profiles they account for about 247 ms of host CPU in Zaza and 173 ms in mGBA per 3,000 no-input frames.

| Guest work in 3,000 frames | Zaza | mGBA |
| --- | ---: | ---: |
| Source-line records, counted at each of the three stores | 633,654 | 633,868 |
| Sprite entries inspected at `0x03005d6c` | 189,568 | 189,632 |
| Output lines, counted at both `0x03005e58` and `0x03005eb8` | 473,920 | 474,080 |
| Ready-flag loads after conversion at `0x03005edc` | 2,962 | 2,963 |

The difference is one graphics pass of 214 source lines, 64 sprite entries, and 160 output lines. The ready check averaged one load per completed conversion. At the first source-record halfword store, Zaza retired 584,944 instructions in the general mapped runner after adaptive selection, 44,112 in its indexed-jump variant, 104 in sequential dispatch, and 4,494 through scalar execution. At the output-line header load, 468,513 of 473,920 visits used the general runner after adaptive selection. The host-cost gap comes with essentially equal guest work and little scalar fallback. [Zaza retirement counts](../.zig-cache/bench/zelda-lines/zcount) · [mGBA counts](../.zig-cache/bench/zelda-lines/mcount) · [Dispatch counts](../.zig-cache/bench/zelda-lines/routes.log)

In the Zaza host stacks for these two guest regions, 672 samples landed in mapped dispatch outside identifiable ALU and transfer helpers, 327 in transfer code, and 308 in ALU code. The dispatch count includes work inlined into the runner. It does not isolate the cost of the indirect branch itself. Expanding the per-frame ARM dispatch hint table from eight slots to 64 increased paired whole-ROM CPU time by 2.05% in six rotations. [Host samples](../.zig-cache/bench/zelda-lines/host.log) · [Rotated benchmark](../.zig-cache/bench/zelda-lines/final.log)

The retained shared ARM change recognizes positive immediate-offset and post-indexed LDRH/STRH directly in the mapped transfer handler. It uses the existing RAM access and cycle accounting. The first Zelda comparison cost 0.54% more paired CPU, followed by savings of 1.23% and 1.44% in two independent comparisons. In the final eight pairs, median throughput rose from 2,320 to 2,375 FPS. Six-pair controls measured 0.47% less CPU on Donkey Kong and 0.02% more on AW2. Ten Zelda screenshots and the full 3,000-frame WAV matched stock byte for byte. [Zelda recheck](../.zig-cache/bench/zelda-lines/recheck.log) · [Donkey Kong](../.zig-cache/bench/zelda-lines/dk.log) · [AW2](../.zig-cache/bench/zelda-lines/aw2.log)

### Famicom Zelda whole-ROM instruction and dispatch costs

After the shared immediate-halfword change, six rotated 3,000-frame no-input comparisons measured 2,395 FPS and 1,251 ms of host CPU in Zaza versus 2,906 FPS and 1,029 ms in mGBA. Independent macOS process counters on the stock binaries showed the instruction gap persisted after startup. In frames 301–1,500, Zaza retired 10.87 billion host instructions versus 7.62 billion in mGBA. In frames 1,501–3,000 it retired 14.47 billion versus 9.54 billion, using 2.33 billion host cycles versus 1.89 billion. Switching mGBA idle-loop handling from detect to ignore changed its final-window host instruction count by less than 0.01%. These are whole-process counts, including devices and rendering. [Frame-window counters](../.zig-cache/bench/zelda-gap/windows.json) · [Benchmark](../.zig-cache/bench/zelda-gap/bench.log)

Separate instrumented builds counted ARM instructions on the normal execution paths. Over 3,000 frames Zaza executed 159,410,421 from IWRAM and 8,532,878 from VRAM. mGBA executed 159,463,035 and 8,535,245 respectively. Zaza entered its mapped ARM runner 5,111,736 times across those regions. On 3,822,280 exits it still had instruction slots and more than ten guest cycles available. Common boundaries were indexed loads into PC, status-register writes, returns through MOV to PC, and a single PC-relative load into PC in VRAM at `0x0600b168` (596,406 exits). These counts identify interpreter handoffs and do not measure their individual host cost. [Zaza counts and exit sites](../.zig-cache/bench/zelda-gap/sites.log) · [mGBA counts](../.zig-cache/bench/zelda-gap/mcounts.log)

A diagnostic allowed the existing indexed IWRAM jump handler in the ordinary mapped loop immediately, without waiting for the first successful boundary handoff to select it. Median paired whole-ROM CPU time fell 0.94%, closing about 10 ms of the 221 ms gap. This trial stays outside production. The larger unresolved question is the per-instruction cost of Zaza’s general ARM dispatcher across ordinary ALU, memory and redirect instructions. An opcode-mix-matched interpreter comparison would separate that cost from the remaining handoffs and device work.

### Matched ARM instruction sequences from Famicom Zelda

On arm64 macOS, Zaza at `3154305` and the local mGBA performance build ran identical small cartridges through their normal headless frontends with the same BIOS. The kernels ran from IWRAM in ARM system mode unless indicated. Each pair used the same initial registers, buffers and loop count. The line arithmetic copies the eight opcodes at `0x03005e64–0x03005e80` and alternates the input predicate. The mixer copies the fifteen-instruction inner loop at `0x03000798–0x030007d0` and reads five distinct IWRAM buffers. Other kernels isolate the game's addressing and redirect forms. Each cartridge checked the relevant final registers or output, including all 40 mixer words. All 180 runs passed.

The table gives median host instructions and host cycles per guest loop instruction over six alternating pairs. Counts include loop control, frontend device work during the loop, and the short marker/check overhead. Between 10.5 and 23.1 million guest loop instructions ran per launch. The host sampled macOS `ri_instructions` and `ri_cycles` at the guest RUN and PASS markers. mGBA idle detection was disabled for these synthetic loops. These are sequence averages rather than isolated opcode latencies. [ROM generator](../.zig-cache/bench/zelda-sequences/make.py) · [Measurement harness](../.zig-cache/bench/zelda-sequences/measure.py) · [Raw repetitions](../.zig-cache/bench/zelda-sequences/results.json)

| ARM sequence | Zaza host instructions | mGBA host instructions | Zaza host cycles | mGBA host cycles |
| --- | ---: | ---: | ---: | ---: |
| Line arithmetic with conditional ORR | 103.65 | 65.70 | 14.50 | 11.56 |
| Halfword record in IWRAM | 92.49 | 93.39 | 12.04 | 13.73 |
| Halfword record in VRAM | 93.75 | 106.13 | 13.01 | 16.23 |
| Direct branch in IWRAM | 87.19 | 79.00 | 11.94 | 12.37 |
| BX in IWRAM | 91.81 | 80.80 | 13.16 | 12.85 |
| MOV PC in IWRAM | 169.95 | 82.00 | 21.46 | 13.04 |
| Indexed LDR PC in IWRAM | 100.96 | 93.16 | 12.41 | 13.99 |
| Indexed LDR PC out, literal LDR PC back, both in IWRAM | 146.92 | 113.69 | 17.69 | 16.26 |
| Same pair with the return stub in VRAM | 415.97 | 126.02 | 53.35 | 20.24 |
| Five-buffer mixer in system mode | 119.27 | 84.62 | 15.43 | 12.35 |
| Same mixer in IRQ mode | 146.87 | 84.61 | 22.16 | 12.34 |

On the 3,000-frame Zelda run, a separate mGBA diagnostic counted 685,041 ARM loads into PC from IWRAM targeting VRAM and 688,019 in the reverse direction. The literal load at `0x0600b168` accounted for 620,895 returns to IWRAM. Moving only the return stub between mappings added about 1,345 host instructions per five-instruction iteration in Zaza and 62 in mGBA. Extrapolating the difference to 685,041 round trips gives about 0.88 billion host instructions, roughly a tenth of the earlier whole-run excess. That estimate assumes real transfers pay the synthetic penalty. A shared mapped ARM redirect that carries the remaining event budget across a mapping change is the next full-ROM experiment. [Real transfer counts](../.zig-cache/bench/zelda-sequences/mcounts.log) · [All sequence medians](../.zig-cache/bench/zelda-sequences/results.log)

### Carrying the ARM event budget between IWRAM and VRAM

An ARM redirect can now continue in the destination mapping with the time remaining before the next device event. This avoids returning to the scheduler for each half of a short round trip. The runner reads the live jump-table entry and charges the load and pipeline refill. It falls back when the deadline is too close, the destination lacks two mapped ARM words, or BX switches to Thumb. The broader dispatch path becomes active after ARM execution in VRAM during the frame.

In six alternating 3,000-frame Famicom Zelda runs, median throughput rose from 2,397 to 2,454 FPS against mGBA’s 2,890. The new path handled 671,465 transfers into VRAM and 671,274 back into IWRAM. The matched cross-mapping load-to-PC sequence fell from 415.94 to 179.30 retired host instructions per guest instruction, against 126.02 for mGBA. The same sequence entirely in IWRAM went from 146.89 to 148.40. Across six control workloads, the largest median paired CPU-time increase was 0.26% on interrupts. Ten sampled frames and the full audio capture matched the baseline byte for byte. [Zelda timings](../.zig-cache/bench/zelda-cross/retainedbench.log) · [Sequence timings](../.zig-cache/bench/zelda-cross/retainedmicro.log) · [Control workloads](../.zig-cache/bench/zelda-cross/controls-retained.log)

### Specializing ARM register access in IRQ mode

The five-buffer mixer accumulates in r12, which IRQ mode shares with system mode. The mapped ARM ALU previously resolved the active bank repeatedly for high register operands. Selecting an IRQ-specific handler table at batch entry lets each operation access r0–r12 directly and select the IRQ registers for SP and LR. Instructions that change CPU mode already leave the batch.

On the matched mixer ROMs, three alternating pairs measured 146.94 → 127.70 retired host instructions per guest instruction in IRQ mode and 119.33 → 119.34 in system mode. IRQ-mode host cycles fell from 21.73 to 19.03. Six alternating pairs on the full 3,000-frame Zelda boot measured 2,523 → 2,590 FPS. Three separate mGBA runs measured 2,953 FPS. Median paired CPU time fell 2.88% on Zelda and 0.50% on Donkey Kong, and increased 0.46% on Advance Wars 2. The release CLI grew by roughly 174 KiB. Ten Zelda frame captures and the full WAV matched the previous build byte for byte. The mapped-versus-timed register-bank test covers reads and writes to both IRQ SP and LR. [Mixer counters](../.zig-cache/bench/irq-mix/micro.json)

### Metroid Fusion station corridor

The USA cartridge replay starts from an empty save, advances through the opening briefing, and walks Samus left from the ship into the station. Frame 23,268 starts the timed window in the corridor. The following 3,000 frames repeat a short route with directional movement, jumps and beam inputs. This exercises controllable gameplay without requiring an enemy encounter. The runner verifies the transcript first, checkpoints the start of the window, and reports median wall-clock throughput over five restores. Input dispatch is included. Boot, checkpoint, and restore time are excluded.

```sh
python3 scripts/bench_replay.py "$HOME/Games/gba/Metroid Fusion (USA).gba" \
  test/replays/metroid-fusion-corridor.zaza-session --start-frame 23268
```

### Fusion corridor cartridge prefetch trials

At `f880f26`, two ReleaseFast changes targeted cartridge fetch timing in the recorded corridor. Each trial used ten paired 3,000-frame runs against stock, alternating order and restoring frame 23,268 before timing. Checking FIFO progress before computing the remainder on a stream stop increased paired median retired host instructions by 0.20%, host cycles by 1.01% and elapsed time by 0.94%. Skipping FIFO advancement after a ROM data load or an instruction with zero extra cycles reduced retired instructions by 0.61% but increased host cycles by 2.08% and elapsed time by 2.28%. Both changes were dropped. Revisit if a different implementation removes work from the dispatch loop without adding a per-instruction condition. [Stop trial](../.zig-cache/bench/fusion-prefetch/trial.json) · [Advance trial](../.zig-cache/bench/fusion-prefetch/advance.json)

### CPU execution architecture review

The scheduler already selects a code mapping and runs instructions up to a device deadline. The mapped RAM runners carry a pipeline queue through a batch. Cartridge Thumb also carries the Game Pak prefetch FIFO locally, but still dispatches through the opcode table and accounts for fetch state on each instruction. A native block can resolve operands once, keep guest registers in host registers across instructions, and amortize dispatch and timing checks when the cost of the span is known. The existing [native-block experiment](#executing-hot-iwram-blocks-as-native-code) found gains across multiple workloads. Its matched decoded-op interpreter used 3.5–4.8% more CPU on the two AW2 windows. That is evidence against adding a general predecode cache with per-op dispatch as a prerequisite.

Guo and Mullins' R2VM compiles timing-model operations alongside guest instructions. Zaza could use the same principle in its simpler setting by calculating fixed fetch costs at translation time and retaining explicit timing for data-dependent operations. QEMU illustrates guarded block entry, redispatch at timing and I/O boundaries, and invalidation of translated code. Zaza's budget must use guest cycles and bus state, since equal instruction counts can have different timing. Cartridge FIFO fills, Game Pak boundary crossings and ROM data reads change later fetch cost. [R2VM paper](https://arxiv.org/abs/2005.11357) · [QEMU translator internals](https://www.qemu.org/docs/master/devel/tcg.html) · [QEMU instruction counting](https://www.qemu.org/docs/master/devel/tcg-icount.html)

Copy-and-patch shows how to emit cheap native sequences from reusable machine-code templates. TPDE shows how a baseline compiler can combine instruction selection, register allocation and encoding in one pass after analysis. For the first Zaza backend, the parked Zig AArch64 emitter already provides a starting point. Its patch no longer applies cleanly to the mapped ARM runner. [Copy-and-Patch Compilation](https://arxiv.org/abs/2011.13127) · [TPDE](https://arxiv.org/abs/2505.22610) · [Parked IWRAM prototype](#on-demand-iwram-translation)

If native translation is revisited, adapt the archived, opt-in IWRAM ARM prototype to the mapped runner on `main`. Start with the archived instruction coverage. At entry, check the active register bank, queued opcodes and live bytes, instruction limit and device budget. Keep the scheduler responsible for event processing and use the interpreter when a block cannot fit or needs unsupported bus behavior. At exit, commit the same registers, flags, PC, pipeline, bus latch and cycle accounting as the interpreter. Keep the derived code cache outside serialized state, with entry validation covering code changes and checkpoint restores. Use the interpreter on hosts where the tier is unavailable.

Compare stock and translated Zaza on identical workloads. Use fresh-process runs to include lookup, discovery and emission, and checkpoint runs to measure gameplay throughput. Measure host CPU time, successful block length and coverage, with counters in a separate build. Check an IWRAM-heavy route, a short-block workload such as Donkey Kong, and an IRQ-heavy control. Differential checks should cover a deadline inside a block, DMA overwriting already-prefetched code through a RAM mirror, and restoring a checkpoint with a populated cache. Verify the replay's serialized state and frame/audio output before considering wider use. Cartridge Thumb is the next distinct backend question because the IWRAM result alone does not tell us how much FIFO work can be amortized in Fusion.

### Reserving cycles before sequential ARM dispatch

The interpreter trial at `f880f26` reserved worst-case fetch and data cycles for a group of sequential instructions, then charged the actual cost before selecting the next group. This moved the deadline check out of the inner loop and kept the original opcode and live pipeline behavior. Eight alternating 3,000-frame pairs per ROM compared the trial against stock Zaza. Median paired CPU time rose 1.08% on Famicom Zelda, 0.29% on Advance Wars 2 and 0.79% on Donkey Kong, and fell 0.86% on `interrupts`. The change was dropped. Revisit cycle budgeting when an existing span guarantees a single cycle cost for all admitted instructions. [Paired results](../.zig-cache/bench/arm-chunks/results.json)

### Remaining scanline reuse in gameplay

At `f880f26`, the recorder compared each visible row to the preceding frame's pixels and captured its outgoing text-fetch latch. The diagnostic skipped only rows that stock sent to a draw routine and whose pixels matched. It kept the existing framebuffer row and restored the recorded latch, while display edges and OAM latching ran as usual. This estimates the payoff from eliminating known redundant redraws before paying to identify them live. Six alternating pairs timed each 3,000-frame window in ReleaseFast after restoring its start checkpoint.

| Replay | Start frame | Rows sent to draw routines | Identical rows sent to draw routines | Stock CPU | Diagnostic CPU | Median paired CPU saving |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Advance Wars 2 Mission 1 | 6,088 | 173,810 | 76,936 | 898 ms | 883 ms | 1.6% |
| Harvest Moon farmhouse | 12,628 | 479,840 | 237,404 | 873 ms | 740 ms | 15.2% |

Each window had 480,000 visible rows. Nine Mission 1 and eight farmhouse screenshots matched between stock and the diagnostic. A separate build sampled stages in about one of every 31 complex draws. Text fetching and its setup accounted for 27% of sampled draw time in Mission 1 and 28% in the farmhouse. Pixel preparation before objects accounted for 6% and 8%, sprite drawing for 19% and 17%, and the final composition stage for 48% and 47%, respectively. This is a draw-stage breakdown. The whole-process savings above come from the uninstrumented baseline and the separate timing diagnostic. [Local harness](../.zig-cache/bench/renderer-headroom/replays.py) · [Row and stage counts](../.zig-cache/bench/renderer-headroom/record.log) · [Paired timings](../.zig-cache/bench/renderer-headroom/bench.json)

For 224,768 of the farmhouse's 237,404 identical redraws (94.7%), a changed 2 KiB BG VRAM page was the cache rejection. Palette-bank changes accounted for zero farmhouse misses. On Mission 1, the corresponding counts were 13,141 BG page misses, 24,672 palette-bank misses, and 586 where both changed. The next experiment is to refine text-row BG VRAM dependencies below page granularity. Check both map entries and character data, including the right-edge fetch and any open-bus latch dependencies. Measure the validation cost with the synthetic ROM and the gameplay benefit with the farmhouse replay. [Cache-miss counts](../.zig-cache/bench/renderer-headroom/reasons.log)

#### Synthetic Mode 0 tile-map changes

The [ZigGBA benchmark cartridge](../test/render-reuse/main.zig) draws two 4bpp text backgrounds with alpha blending. It sleeps between VBlank interrupts. With no buttons held it leaves VRAM alone. Holding A toggles one tile-map entry per frame, while holding B toggles one in each of the 20 visible tile rows. Two consecutive captures confirmed exactly 0, 64 and 1,280 changed pixels, respectively.

Build against a sibling `ziggba` checkout. The measurements used ZigGBA `1ca12ca` and the installed Mach Zig toolchain.

```sh
zig 2026.4.10-mach build --build-file test/render-reuse/build.zig
printf 'step 4 none\nstep 3000 A\nquit\n' |
  zig-out/bin/zaza-cli session test/render-reuse/zig-out/render-reuse.gba
```

For the other workloads replace `A` in the 3,000-frame step with `none` or `B`. The six order-rotated checkpoint measurements used 39.5 ms CPU for the static scene, 159.4 ms for one tile-map entry per frame, and 401.4 ms for 20 entries. The ROM exposes the cost of coarse invalidation under sparse changes. The farmhouse replay measures whether a cache change pays off in gameplay. [Synthetic timings](../.zig-cache/bench/renderer-headroom/synthetic.json)

#### Revalidate text rows at 64-byte granularity

The renderer now compares 64-byte blocks inside changed 2 KiB BG VRAM pages. A text row tracks the map blocks and character blocks it can read, including the right-edge fetch. If a map block changed, the cache redraws the row before following its live tile indices. Affine backgrounds, unbacked maps and rows that missed multiple snapshots keep conservative invalidation. Visible-period VRAM writes still use the existing redraw path.

The first implementation put detailed masks in each row key and slowed the static and dense-update probes by 11–12%. Moving the masks out of the keys and keeping dirty-row checks out of the hot path avoided those costs. Six alternating 3,000-frame pairs measured the final version against stock Zaza using the same checkpoint and inputs per workload.

| Workload | Stock CPU | Fine BG validation CPU | Median paired CPU change |
| --- | ---: | ---: | ---: |
| Harvest Moon farmhouse | 893.6 ms | 794.3 ms | −11.7% |
| Synthetic, one tile per frame | 165.1 ms | 66.3 ms | −59.8% |
| Synthetic, 20 tiles per frame | 412.9 ms | 384.4 ms | −7.2% |
| Synthetic, static | 41.3 ms | 40.1 ms | −0.7% |
| Advance Wars 2 Mission 1 | 947.0 ms | 949.4 ms | +2.0% |
| ziggba bgAffine | 105.7 ms | 107.6 ms | +0.6% |
| Classic NES Donkey Kong | 1,923.8 ms | 1,912.2 ms | −0.6% |

Ten additional Mission 1 pairs measured a 0.7% increase in CPU time, with medians of 945.3 and 948.8 ms. [First trial](../.zig-cache/bench/renderer-headroom/fine.log) · [Final paired runs](../.zig-cache/bench/renderer-headroom/outlined-harvest-timings.json) · [Mission 1 repeat](../.zig-cache/bench/renderer-headroom/outlined-aw2-timings.json)

An audit independently redrew 1,469,192 cache hits across the two replays and three synthetic modes. Every row's pixels and outgoing text-fetch latch matched. The one-tile mode reused 456,000 rows over 3,000 frames, or 152 out of 160 per frame. Both complete gameplay tapes matched stock in the final BMP and full WAV capture. The Debug suite passed all 194 tests with a temporary 64 MiB test stack, including the right-edge latch and HBlank DMA tests. [Row audit](../.zig-cache/bench/renderer-headroom/audit-fine.log) · [Replay captures](../.zig-cache/bench/renderer-headroom/outlined-captures.log)

#### Wider corpus after fine VRAM validation

At `6a04582`, both ReleaseFast builds came from the same source snapshot. The baseline reversed only the renderer changes from `af7801b`. The sweep used the same bundled BIOS and three alternating pairs of 3,000-frame runs from fresh processes with no input. All 49 ROMs completed. Median paired CPU time per ROM fell 0.26% for the 32 ziggba demos, 0.49% for the 15 top-level library ROMs, and 0.40% for the two project ROMs, SM64 and Bad Apple. Across all ROMs it fell 0.33%. The sum of per-ROM median CPU times was 19.586 s before and 19.581 s after. [All FPS and CPU results](../.zig-cache/bench/fine-rows-wide/wide.csv)

The three initial slowdowns above 2% and 1 ms qualified for ten additional alternating pairs. All three final framebuffer captures matched on recheck. The initial `mode3draw` result was +2.18%, or 0.61 ms, over the entire run. [Recheck results](../.zig-cache/bench/fine-rows-wide/repeat.csv)

| ROM | Initial CPU change | Recheck CPU change | Recheck FPS, before → after |
| --- | ---: | ---: | ---: |
| mode4flip | +3.98% | −0.13% | 66,145 → 67,019 |
| Donkey Kong | +2.44% | +0.46% | 1,529 → 1,522 |
| Zeleste | +4.67% | +0.44% | 16,230 → 16,049 |

The farmhouse gameplay replay on these same binaries used 931.5 ms before and 814.3 ms after in six checkpoint pairs, a 12.65% median paired reduction. Eight sampled screenshots matched. The separate no-input opening sequence used 0.86% more CPU. [Farmhouse checkpoint timings](../.zig-cache/bench/renderer-headroom/wide-current-harvest-timings.json)

### Minish Cap festival

The [USA cartridge replay](../test/replays/minish-cap-festival.zaza-session) starts from an empty save, leaves Link's house and reaches the festival in Hyrule Town. The timed 3,000-frame window starts at frame 15,104, then walks along the bridge and around the booths. The verifier reached frame 18,104 and matched the recorded framebuffer digest.

```sh
zig build cli -Doptimize=ReleaseFast
rom="$HOME/Games/gba/Legend of Zelda, The - The Minish Cap (USA).gba"
python3 scripts/bench_replay.py "$rom" test/replays/minish-cap-festival.zaza-session \
  --start-frame 15104
```

At `6a04582`, the standard sweep measured 7,239 FPS from boot. Seven restores of the festival checkpoint measured 2,135 FPS walking. In a separate alternating comparison from the same checkpoint, eight pairs measured 1.359 s host CPU while walking and 0.920 s while standing still, equivalent to wall throughput of 2,207 and 3,258 FPS. Checkpoint restore and setup were outside the timed interval. [Standard replay results](../.zig-cache/bench/minish-cap/festival-bench.log) · [Matched route timings](../.zig-cache/bench/minish-cap/timings.json)

Separate host profiles collected 11,747 walking samples and 7,918 idle samples at three sampling intervals. CPU and bus work accounted for 78% of walking samples and 87% of idle samples. The renderer accounted for 15% and 6%. Scaling by the uninstrumented timings attributes about 257 ms of the 438 ms walking increase to CPU and bus work and about 149 ms to rendering. Mapped ARM and cartridge Thumb accounted for 4,308 and 2,342 walking samples, respectively. [Host-stack counts](../.zig-cache/bench/minish-cap/profile.json)

The mapped ARM census counted 88.36 million general-loop dispatch attempts walking and 71.88 million standing still, all in IWRAM. An attempt includes entries that handed off to the timed path. Of the 16.48 million extra attempts, 6.23 million were in the 256-byte block at `0x03006600`. The loop checks signed coordinates against 240×160 bounds and packs fields into an eight-byte output record, consistent with preparing guest sprites. The separate multiply tail at `0x030042E8` retired 20.50 million instructions in both windows, consistent with the audio mixer running throughout. The guest sprite preparation loop is the better lead for the walking increase. Its signed coordinate loads frequently resolve to backed Game Pak bytes, and the following unsigned byte reads currently fall back from the mapped ARM RAM transfer handler. Measure the handoff cost at those reads before changing shared dispatch. [Walking census](../.zig-cache/bench/minish-cap/walk-census.log) · [Idle census](../.zig-cache/bench/minish-cap/idle-census.log) · [IWRAM disassembly](../.zig-cache/bench/minish-cap/iwram.txt)

#### Unsigned Game Pak byte loads from IWRAM

Stock `6a04582` handed off 402,426 immediate pre-indexed `LDRB` reads of backed first-window Game Pak bytes to timed stepping with enough cycles remaining for the read. Another 5,217 encountered a short budget. Three sites in the sprite preparation loop accounted for 317,966 of the eligible handoffs. The eligible reads were 0.46% of all general mapped ARM dispatch attempts in the festival window. [Handoff census](../.zig-cache/bench/minish-cap/unsigned-count.log)

The retained path tries a backed ROM byte read after the ordinary RAM transfer handler declines an immediate pre-indexed `LDRB`. It is limited to IWRAM execution and shares the existing signed-byte ROM checks and cycle accounting. The opcode fetch charges the IWRAM cycle and ends the previous Game Pak sequence. The data read charges the first-window nonsequential access and the internal load cycle. Unsupported areas, GPIO, bank-switched cartridges and short device budgets use the timed path.

| Workload, 3,000 frames | Pairs | Median paired CPU change |
| --- | ---: | ---: |
| Minish Cap festival walk | 10 | −0.71% |
| Minish Cap festival walk, repeat | 10 | −1.29% |
| Minish Cap festival idle | 6 | +0.24% |
| Advance Wars 2 | 6 | −0.68% |
| Donkey Kong | 6 | −0.34% |
| ziggba interrupts | 6 | +0.04% |
| Famicom Mini Zelda | 6 | −1.25% |

A second trial recognized both immediate directions in the RAM transfer decoder too. It reduced festival CPU time by 1.32%, but increased Donkey Kong CPU time by 0.79% and retired host instructions by 1.58%. That decoder specialization was dropped. The extended timed stepping test compares signed and unsigned loads, conditions, banked destinations, pipeline and bus state, and display deadlines under two wait-state settings. All 227 tests passed on the retained path, and both trials reproduced the transcript's frame 18,104 framebuffer digest. The retained build also matched stock's final BMP and full WAV byte for byte. [First trial](../.zig-cache/bench/minish-cap/unsigned-fallback.log) · [Repeat and Zelda control](../.zig-cache/bench/minish-cap/unsigned-fallback-repeat.log) · [Decoder trial](../.zig-cache/bench/minish-cap/unsigned-direct.log) · [Capture verification](../.zig-cache/bench/minish-cap/unsigned-fallback-verify.log)

### Golden Sun opening and IWRAM multiply-accumulate

Golden Sun's mixer at `0x03000820–0x030008BC` patches its signed-sample interpolation instructions as the playback rate changes. Four conditional MLA instructions keep the same encoding and passed their condition 5.21 million times in the first 3,000 frames. The mapped IWRAM ARM runner now handles ordinary non-flag-setting MLA directly in user and system modes. It reads all operands before writeback and charges one accumulation cycle in addition to the operand-dependent multiply cycles.

Six alternating fresh-start pairs per ROM compared the candidate with `e940b9c` for 3,000 frames without input. Across 28 equally weighted ROMs the geometric mean of the per-ROM median paired CPU ratios fell by 0.27%. Golden Sun used 4.08% less CPU, Metroid Fusion 1.87% less, Donkey Kong 0.29% more, and All Ten 1.00% more. A separate 12-pair run measured −4.16% on Golden Sun and +0.78% on Donkey Kong. Both games matched stock at eight serialized-state checkpoints, in the final framebuffer, and throughout the audio capture. [All ROM timings](../.zig-cache/bench/golden-mla/suite-summary.txt) · [Pairs and ROM hashes](../.zig-cache/bench/golden-mla/suite.json) · [State comparisons](../.zig-cache/bench/golden-mla/states.log)

### Forced-blank scanline reuse on audioSmoke

The ziggba audioSmoke ROM kept forced blank active on all 480,000 visible scanlines of its first 3,000 frames. The white fill accounted for 1,351 of 2,546 Zaza host samples. The renderer now remembers which rows already contain forced-blank white. The first fill invalidates the previous row's rendering dependencies, and ordinary rendering clears that row's blank marker. In-process checkpoints copy the markers with the framebuffer. Disk state loads rebuild row reuse data.

Across 12 fresh runs per configuration, median process CPU time was 186.6 ms for stock, 83.2 ms with row reuse and 71.6 ms for mGBA with idle detection. The final BMP and full WAV matched stock byte for byte. [Host samples](../.zig-cache/bench/audio-smoke-profile/profile.log) · [Production timings and output hashes](../.zig-cache/bench/audio-smoke-profile/production.log)

### Mode 3 bitmap fades in the SpongeBob opening

A scanline counter found 11,199 full compositor calls in the first 500 frames of GBA Video: SpongeBob SquarePants Volume 1. Every call drew Mode 3 with BG2 selected for brightness increase and a live coefficient of 1–16. The earlier frame-end snapshots read BLDY as zero through mGBA's CPU bus. BLDY is write-only. Those reads cannot establish the fade applied during drawing. [Live row counts](../.zig-cache/bench/bitmap-fade/census.log) · [Display register access](../src/display/registers.zig)

The renderer now applies brightness to a contiguous Mode 3 row when BG2 covers every pixel, windows are disabled, no per-dot mask is active, and latched OAM rules out every sprite on the line. Maximum brightness or darkness fills the row directly. Other fade levels use the same five-bit arithmetic as the existing uniform fade path. The differential test checks brightening and darkening at all 17 levels with green swap enabled. Stock and candidate BMPs matched at each of the first 500 frames and at frame 3,000. [Compositor](../src/display/compositor.zig) · [Capture comparison](../.zig-cache/bench/bitmap-fade/verify.py)

Nine fresh runs per build rotated stock Zaza, the release candidate and mGBA with software drawing, idle detection, the same emibios and no input. Timings cover emulation after frame 1 and use median process CPU time. The third row uses the median of the per-run totals.

| SpongeBob frames | Stock Zaza | Updated Zaza | mGBA | Stock → updated throughput relative to mGBA |
| --- | ---: | ---: | ---: | ---: |
| 2–500 | 63.96 ms | 54.06 ms | 46.00 ms | 71.9% → 85.1% |
| 501–1,000 | 102.06 ms | 96.01 ms | 80.25 ms | 78.6% → 83.6% |
| 2–3,000 | 720.54 ms | 706.22 ms | 576.70 ms | 80.0% → 81.7% |

The same six-window sweep covered the other 16 local ROMs with three runs per build. Across all 17 ROMs the geometric mean change in CPU time was −0.14%. Shrek had the two lowest windows after the change, at 50.5% in frames 2–500 and 57.2% in frames 501–1,000. Its last four windows each reached at least 101%. [SpongeBob timings](../.zig-cache/bench/bitmap-fade/sponge.log) · [Other 16 ROMs](../.zig-cache/bench/bitmap-fade/library.log)

### Shrek boot and BIOS decompression

Six further rotations confirmed 63.01 ms for updated Zaza and 31.93 ms for mGBA in frames 2–500 (50.7%). At frame 500 the two cores agreed on all 38,400 pixels at GBA color depth. Eight of the ten 50-frame checkpoints from frame 50 through 500 matched. Frames 350 and 450 differed by 1,507 and 1,771 pixels, respectively. The fixed-frame timings therefore include some visible differences during transitions. Harvest Moon had the largest whole-run slowdown in the initial sweep (+1.22%). In the six-pair repeat its median paired change was +0.39%. [Repeat timings](../.zig-cache/bench/bitmap-fade/repeat.log) · [Shrek pixel comparisons](../.zig-cache/bench/bitmap-fade/shrek-pixels.log)

The stock opening profile put 149 of 361 Zaza samples directly in the batch function that runs BIOS ARM code. Inline stacks there include ALU execution and register access. mGBA guest samples in the bundled BIOS cluster around the Huffman tree traversal at 0x0CC4–0x0D28. A separate Zaza counter recorded 59,503 single-stepped stack word loads at 0x0CC0, 59,503 conditional word stores at 0x0CAC (including failed conditions), and 59,505 indexed byte loads at 0x0D04. The BIOS Thumb VRAM run-length decoder also single-stepped 746,218 instructions in 0x0EDC–0x0F0F. The counts measure instruction volume. To choose the next change, time the two decoders separately and test batching the repeated BIOS stack load against the current ARM path. [Host and guest profile](../.zig-cache/bench/bitmap-fade/shrek-profile.log) · [Inline sites](../.zig-cache/bench/bitmap-fade/shrek-sites.log) · [Single-step counts, aggregated by four-byte address](../.zig-cache/bench/bitmap-fade/shrek-counts.log)

#### Timing Huffman and run-length decoding separately

Instrumented Zaza and mGBA builds timed each emibios decoder from its branch-exchange entry to its return to the SWI dispatcher. The counters use host thread CPU time, so a call includes any device work performed while it is active. Each core entered Huffman three times and the VRAM run-length decoder twice in frames 2–500. Both were still inside the third Huffman call at frame 500. The timers stop at the frame boundary. Medians below cover nine fresh boots per build with the same BIOS, software drawing and no input. [Timing probes](../.zig-cache/bench/shrek-decoders/run.py) · [Stock timings](../.zig-cache/bench/shrek-decoders/routines.log) · [Updated timings](../.zig-cache/bench/shrek-decoders/retained-routines.log)

| Frames 2–500, CPU time inside decoder calls | Stock Zaza | Updated Zaza | mGBA alongside stock |
| --- | ---: | ---: | ---: |
| ARM Huffman | 33.02 ms | 23.93 ms | 16.44 ms |
| Thumb VRAM run-length | 8.08 ms | 8.42 ms | 2.34 ms |

A trial that batched immediate word loads from the BIOS stack increased median paired CPU time by 1.25% in the first window and 1.58% in the second. It was discarded. The retained change lets BIOS ARM arithmetic use the opcode handlers already used for mapped RAM. The interpreter selects an opcode table for the active register bank at batch entry. Instructions that change processor mode return to timed execution before the next batch selects its bank. [Stack-load trial](../.zig-cache/bench/shrek-decoders/stack.log) · [ARM implementation](../src/core/arm.zig)

The first arithmetic trial repeated the processor-mode check inside the shared table selector. Eight paired control runs measured 1.86% more CPU on Donkey Kong and 0.81% more on Famicom Mini Zelda. The retained version passes in the unbanked result the mapped RAM runner already uses. In a six-rotation comparison against the same stock executable it used 2.34% less CPU on Donkey Kong, 1.32% less on Famicom Mini Zelda and 14.93% less in Shrek's opening. [Initial control repeat](../.zig-cache/bench/shrek-decoders/recheck.log) · [Three-build comparison](../.zig-cache/bench/shrek-decoders/select.log)

| Shrek frames, uninstrumented | Stock Zaza | Updated Zaza | mGBA | Stock → updated throughput relative to mGBA |
| --- | ---: | ---: | ---: | ---: |
| 2–500 | 65.83 ms | 56.66 ms | 33.27 ms | 50.5% → 58.7% |
| 501–1,000 | 109.19 ms | 89.26 ms | 63.54 ms | 58.2% → 71.2% |

Nine rotating runs per build measured a 14.28% median paired CPU saving in the first window, 17.23% in the second and 5.08% across frames 2–3,000. Throughput ratios use the median time for each core. All 1,004 sampled framebuffers matched stock, including every frame of the first 1,000. The final replay BMP and full 3,000-frame WAV also matched. A differential test switches between the system, IRQ, FIQ and user banks and compares batched execution with timed stepping. All 231 tests passed. [Release timings](../.zig-cache/bench/shrek-decoders/retained.log) · [Output comparison](../.zig-cache/bench/shrek-decoders/retained-verify.log) · [Bank-switch test](../src/core/machine.zig)

Four alternating pairs per ROM measured a 1.19% reduction in the geometric mean of the paired CPU ratios across the 17 local games. Donkey Kong used 1.08% less CPU and Famicom Mini Zelda 1.60% less. Fire Emblem: The Sacred Stones had the largest increase, 2.66% in the sweep and 2.41% in an eight-pair repeat. Both ziggba controls improved, by 1.04% on interrupts and 0.80% on mode4fliplz. Shrek's settled menu remained near mGBA throughput (99.6–101.1%). [Library and controls](../.zig-cache/bench/shrek-decoders/retained-controls.log) · [Fire Emblem repeat](../.zig-cache/bench/shrek-decoders/fire-emblem.log)

The updated decoder timing still leaves about 6 ms in each of the two routines relative to mGBA in the same rotation. A next trial can use the existing mapped Thumb arithmetic and branch handling for the BIOS VRAM run-length loop. Its tests need to compare the protected BIOS fetch word with timed halfword fetches at branches and device deadlines. Keep Fire Emblem as a control.

#### Thumb run-length decoding into VRAM

The hot Thumb loop loads a saved run byte from the stack, shifts it into the low or high half of a packed pixel, and writes the result with STRH. Shrek's first 500 frames previously single-stepped 746,218 instructions in the range 0x0EDC–0x0F0F. BIOS Thumb execution now uses the mapped runner for arithmetic and branches. It also handles the loop's register shifts, ORR, padding, stack and literal loads, and halfword stores within the available device budget. At batch exit the last halfword fetch determines which aligned 32-bit BIOS word is visible to protected reads. [Loop disassembly](../.zig-cache/bench/shrek-rl/routine.asm) · [Thumb runner](../src/core/thumb.zig)

In nine rotating runs per build from a fresh Shrek boot, the two run-length calls in frames 2–500 took 8.06 ms of thread CPU on stock, 2.92 ms on the candidate and 2.31 ms on mGBA. This closed 5.14 ms of the 5.75 ms decoder gap. The ARM Huffman calls measured 22.67 ms, 22.68 ms and 16.29 ms respectively. Timers include device work during each call and stop at the frame boundary. [Per-decoder timings](../.zig-cache/bench/shrek-rl/routines.log)

| Shrek frames, median CPU time | Stock Zaza | Updated Zaza | mGBA | Stock → updated throughput relative to mGBA |
| --- | ---: | ---: | ---: | ---: |
| 2–500 | 54.44 ms | 48.27 ms | 32.37 ms | 59.5% → 67.1% |
| 501–1,000 | 86.42 ms | 79.84 ms | 59.72 ms | 69.1% → 74.8% |
| 2–3,000 | 447.14 ms | 432.92 ms | 402.15 ms | 89.9% → 92.9% |

These nine-run medians use uninstrumented ReleaseFast Zaza and Release mGBA with software drawing, idle detection, the same emibios and no input. Each process booted anew and timing began after frame 1. The full-window values are medians of per-run totals. The retained build reproduced 1,004 stock framebuffers including every frame of the first 1,000, the final replay BMP and the full WAV. A differential test decodes a mix of odd-length runs and literals through the BIOS SWI and compares the CPU, entire bus, elapsed cycles and output against timed stepping across a display edge. [Release timings](../.zig-cache/bench/shrek-rl/shrek.log) · [Capture check](../.zig-cache/bench/shrek-rl/verify.log) · [Differential test](../src/core/machine.zig)

Across four alternating pairs for each of the 17 local ROMs, the geometric mean of the per-ROM median paired CPU ratios fell 1.27%. Fire Emblem used 2.81% less CPU in the sweep and 2.12% less in a separate eight-pair comparison. The ziggba controls measured −0.35% for interrupts and +0.13% for mode4fliplz. All 232 tests passed. [Library and controls](../.zig-cache/bench/shrek-rl/controls.log) · [Fire Emblem repeat](../.zig-cache/bench/shrek-rl/fire.log)

Donkey Kong and Famicom Mini Zelda showed the largest slowdowns in the sweep. Eight further alternating pairs measured +1.87% CPU for Donkey Kong and +0.30% for Zelda. Shrek's opening still trails mGBA by 15.90 ms in the uninstrumented runs. The Huffman call accounts for an estimated 6.39 ms of excess CPU in the separate instrumented comparison. Its indexed byte load at 0x0D04 is the next handoff to measure. [Control repeats](../.zig-cache/bench/shrek-rl/recheck.log)

#### Huffman tree traversal in Shrek's opening

Starting from `cb38c4a`, all 59,505 scalar executions of `LDRB r10, [r10, r11]` at 0x0D04 in frames 2–500 read the Huffman tree in EWRAM, at 0x02003191–0x020031AB. Extending the BIOS batch to accept an unshifted register offset increased the time spent inside the three Huffman calls from 24.25 to 26.04 ms. mGBA took 17.16 ms in that nine-rotation comparison. [Effective addresses](../.zig-cache/bench/shrek-huff/counts.log) · [Decoder timings](../.zig-cache/bench/shrek-huff/indexed-routines.log)

Twelve fresh boots per build compared four alternatives with stock and mGBA. Build order rotated and reversed. All used the same emibios, software drawing and no input. Times are median process CPU milliseconds. The last column compares each build with stock within each rotation. [Release timings](../.zig-cache/bench/shrek-huff/matrix.log)

| BIOS ARM implementation | Frames 2–500 | Frames 501–1,000 | Frames 2–3,000 | Paired CPU change, frames 2–500 |
| --- | ---: | ---: | ---: | ---: |
| Stock | 51.43 | 85.00 | 455.78 | — |
| Batch the indexed byte load | 53.32 | 88.20 | 462.27 | +3.16% |
| Handle indexed loads and word transfers in the BIOS transfer helper | 50.97 | 83.45 | 453.49 | −0.63% |
| Use the mapped RAM handler for additional transfers | 51.63 | 84.26 | 457.25 | −0.13% |
| Check arithmetic instructions first | 50.12 | 83.19 | 456.07 | −2.02% |
| mGBA | 33.57 | 62.15 | 424.35 | — |

The decoder retired 4,784,530 guest instructions in both builds. Handling word and indexed transfers reduced scalar steps from 198,111 to 13,480 (93.2%). The indexed load at 0x0D04 went from 59,505 scalar steps to 471. The two byte reads at 0x0CD4 and 0x0CE4 already ran inside the stock batch on over 99% of visits. In a separate nine-rotation comparison the broader transfer helper took 24.11 ms inside Huffman, stock took 24.36 ms and mGBA took 17.24 ms. [Stock instruction counts](../.zig-cache/bench/shrek-huff/mix-stock.log) · [Broader transfer counts](../.zig-cache/bench/shrek-huff/mix-transfers.log) · [Decoder timings](../.zig-cache/bench/shrek-huff/transfers-routines.log)

A second 12-rotation comparison mixed Shrek, Donkey Kong and Fire Emblem. Checking arithmetic first went from a 2.02% saving to a 1.54% increase in Shrek's first window. The broader transfer helper used 0.10% less CPU in that window, 1.39% more in the second window and 0.79% more across 3,000 frames. It used 1.76% less CPU on Donkey Kong and 0.46% less on Fire Emblem over the full run. [Paired control repeat](../.zig-cache/bench/shrek-huff/repeat.log)

Coverage counters recorded zero uses of the added transfer path on Donkey Kong and nine on Fire Emblem in frames 2–3,000. The apparent Donkey Kong gain therefore has no direct explanation in BIOS transfer execution. All four variants stayed in the benchmark workspace. [Control coverage](../.zig-cache/bench/shrek-huff/coverage.log)

Stock reached 65.3% of mGBA throughput in Shrek's first window and 93.1% across the full run. A fresh opening profile attributed 130 of 889 Zaza host samples to indexed background and sprite composition with color effects. The next experiment can count which blend and brightness modes those rows use and time their composition in both cores. [Host profile](../.zig-cache/bench/shrek-huff/stock-profile.log) · [Inline sample sites](../.zig-cache/bench/shrek-huff/stock-sites.log)

#### Indexed brightness in Shrek's opening

In frames 2–500, Zaza's indexed compositor redrew 17,441 rows. Of the 4,185,840 pixels on those rows, 3,607,268 selected brightness increase and 172,440 selected alpha blending. BG0 supplied the only background on 15,040 rows with brightness enabled. OBJ was enabled on all of them, but sprite evaluation produced no visible pixels. Of those rows, 5,918 used one palette index across the entire width. All but one of the 17,441 rows had a uniform window mask. [Effect and pixel counts](../.zig-cache/bench/shrek-color/census.log) · [Single-background rows](../.zig-cache/bench/shrek-color/solid-count.log)

Eleven alternating fresh boots sampled one in 32 visible scanlines with the same rotating sample position in both cores. Estimated time in the visible HBlank renderer was 18.55 ms in Zaza and 9.01 ms in mGBA's software scanline renderer. Rows with brightness increase selected in BLDCNT accounted for 16.28 and 7.41 ms respectively, including cache hits and other drawing work on those rows. A disjoint sample in Zaza estimated 8.11 ms inside indexed effects composition. The estimates subtract each process's measured thread-clock read cost and scale to the full window. [Sampled timings](../.zig-cache/bench/shrek-color/clocks.log)

The retained path checks for a single enabled background selected as a brightness target. If the window mask is uniform and sprites contribute no visible pixels, the compositor can use the existing faded palette before building per-pixel masks. Transparent pixels use the backdrop's own target bit. Text and affine fetches, sprite evaluation and green swap keep their normal ordering. A separate twelve-run timing probe estimated that indexed composition fell from 7.86 to 4.59 ms. Total visible scanline rendering fell from 17.71 to 14.31 ms, with mGBA at 8.79 ms. [Renderer and differential test](../src/display/compositor.zig) · [Stage timings](../.zig-cache/bench/shrek-color/retained-clocks.log)

| Shrek frames | Stock CPU | Updated CPU | mGBA CPU | Stock → updated throughput relative to mGBA |
| --- | ---: | ---: | ---: | ---: |
| 2–500 | 49.44 ms | 46.32 ms | 33.00 ms | 66.8% → 71.2% |
| 501–1,000 | 81.29 ms | 79.66 ms | 61.08 ms | 75.1% → 76.7% |
| 2–3,000 | 443.32 ms | 438.79 ms | 410.64 ms | 92.6% → 93.6% |

These are medians of twelve rotating fresh boots per uninstrumented build. The updated first window used 6.20% less CPU in the paired comparison and sustained 10,772 FPS against mGBA's 15,119. All 1,004 sampled stock framebuffers, the final replay BMP and the 3,000-frame WAV matched. All 14 compositor and display dependency tests passed. [Release timings](../.zig-cache/bench/shrek-color/retained-shrek.log) · [Replay verification](../.zig-cache/bench/shrek-color/retained-verify.log)

Applying the fade before sprite evaluation improved the opening but cost 7.77% across frames 1,001–3,000 in the twelve-run comparison. A counter recorded zero calls to its helper in those later frames. Deferring the palette lookup until after the effects-row cache check saved little, while checking explicitly for solid rows saved less than the retained palette lookup. Extending the source-row cache to track fades separately increased first-window CPU by 4.81%. [Rotated comparisons](../.zig-cache/bench/shrek-color/rotation.log) · [Early-path coverage](../.zig-cache/bench/shrek-color/trial-windows.log) · [Source-cache trial](../.zig-cache/bench/shrek-color/source.log)

An initial palette path also handled multiple enabled backgrounds when the window hid all but one. Its 17-ROM geometric mean increased 1.09%, and Golden Sun took 3.30% more CPU in an eight-pair repeat. Checking for exactly one enabled background before calling the helper preserved the Shrek opening gain. Six further rotations measured 0.37% less CPU than stock on Golden Sun and 1.29% less on Donkey Kong with the narrower check. [Initial library sweep](../.zig-cache/bench/shrek-color/final-controls.log) · [Control repeat](../.zig-cache/bench/shrek-color/control-repeat.log) · [Dispatch comparison](../.zig-cache/bench/shrek-color/gate.log)

The retained build used 0.21% less CPU across the 17 local ROMs, taking the geometric mean of the four-run median paired ratios. The ziggba controls used 0.39% more CPU on interrupts and 0.81% more on mode4fliplz. Eight further alternating pairs measured −1.63% CPU on Donkey Kong, −0.10% on Fire Emblem and +0.04% on Digimon Racing, which had the largest increase in the sweep. The first Shrek window still ranked lowest among the 102 measured game windows at 71.5% of mGBA throughput, followed by The Minish Cap's opening at 73.3%. [Library and controls](../.zig-cache/bench/shrek-color/gated-controls.log) · [Control repeats](../.zig-cache/bench/shrek-color/retained-repeat.log) · [Lowest-throughput windows](../.zig-cache/bench/shrek-color/retained-floor.log)

A fresh profile of the retained Shrek opening placed 73 of 474 host samples directly in BIOS ARM batch execution. The Huffman tree walk executes consecutive right and left shifts at 0x0CDC–0x0CE0 to clear the low address bit, 227,853 times each. The next experiment is to retire this common shift pair together when the remaining cycle and instruction budgets cover both, then compare the register, pipeline and fetch latch with timed stepping at each boundary. [Updated sample sites](../.zig-cache/bench/shrek-color/retained-sites.log) · [Guest instruction counts](../.zig-cache/bench/shrek-huff/mix-stock.log)

#### Pairing opposite shifts in the BIOS Huffman loop

Starting from `44624d0`, three experiments combined an unconditional, flag-preserving `LSR` and `LSL` through the same destination register. One recognized a one-bit shift at the top of the BIOS loop. Another recognized any matching nonzero immediate shift distance during arithmetic dispatch. The third checked for the one-bit pair only after executing a register-controlled shift, which immediately precedes this pair in Huffman. All checked the instruction limit, device-cycle budget and mapped fetch range before retiring the pair. The general version combined 227,087 of the 227,853 visits in frames 2–500 (99.7%), all at 0x0CDC. The third combined 226,348. [General pair counts](../.zig-cache/bench/shrek-shifts/counts.log) · [Narrower check](../.zig-cache/bench/shrek-shifts/after-counts.log)

| BIOS shift check | Opening CPU change, frames 2–500 | CPU change, frames 2–3,000 | Huffman call time, stock → trial |
| --- | ---: | ---: | ---: |
| One bit, checked at loop entry | +2.89% | +1.75% | 22.62 → 23.29 ms |
| Any distance, checked during arithmetic dispatch | +2.92% | +1.58% | 22.62 → 23.36 ms |
| One bit, checked after a register-controlled shift | +0.23% | +0.65% | 22.44 → 22.46 ms |

Changes are median paired process CPU time over twelve rotating fresh boots per build. Each run used the same emibios, software drawing and no input. The last column uses separate thread-clock probes across the three Huffman calls up to frame 500. mGBA measured 16.05 ms in the first rotation and 15.93 ms in the second. The narrower check brought host instructions down from 1,203 million to 1,153 million in the opening, but host cycles rose from 168.78 million to 169.25 million. [First release comparison](../.zig-cache/bench/shrek-shifts/first.log) · [Narrower check and repeat](../.zig-cache/bench/shrek-shifts/repeat.log) · [Decoder timings](../.zig-cache/bench/shrek-shifts/routines.log) · [Narrower decoder timings](../.zig-cache/bench/shrek-shifts/after-routines.log) · [Host counters](../.zig-cache/bench/shrek-shifts/slices.log)

All three scratch builds passed a differential test against timed stepping, including FIQ registers, flag-setting and conditional instructions, single-instruction limits, HBlank deadlines and the last mapped BIOS fetch. The narrower version also reproduced all 1,004 sampled stock framebuffers, the final replay BMP and the full WAV. In six further rotations it used 0.57% more CPU on Shrek over 3,000 frames, 1.23% more on The Minish Cap, 2.01% more on Donkey Kong and 0.09% less on Fire Emblem. All three experiments stayed in the benchmark workspace. [Capture check](../.zig-cache/bench/shrek-shifts/verify.log) · [Control ROMs](../.zig-cache/bench/shrek-shifts/controls.log)

Ten more rotations measured the opening in 50-frame windows after the first frame. Frames 201–250 had the lowest relative throughput at 53.0% (1.011 ms stock, 0.536 ms mGBA). Zaza spent 99.87% of guest cycles in 22,800 HALT waits and reused all 8,000 visible rows. Frames 451–500 had the largest absolute deficit at 6.05 ms (20.61 ms stock, 14.56 ms mGBA), nearly half the opening gap. Sampling the latter window placed 126 of 403 Zaza host samples directly in the BIOS ARM loop. Switching mGBA idle detection off moved its total opening time by less than 0.1 ms. [Window timings](../.zig-cache/bench/shrek-shifts/slices.log) · [HALT and row counters](../.zig-cache/bench/shrek-shifts/phases.log) · [Late-window profile](../.zig-cache/bench/shrek-shifts/profile-450.log) · [Inline sample sites](../.zig-cache/bench/shrek-shifts/sites-450.log)

Before reusing those 8,000 rows, Zaza checked 80,000 groups of eight OAM entries for sprites that could cover the scanline. It found candidates on 3,200 rows and selected the plain row source on the other 4,800. The attributable share of the 0.475 ms gap still needs a timing comparison. The next experiment is to reuse the per-line sprite eligibility result while the latched OAM contents match, and compare frames 201–250 with rows where sprites move. [Eligibility counts](../.zig-cache/bench/shrek-shifts/eligibility.log) · [Sprite eligibility check](../src/display/compositor.zig)

#### Sharing the sprite coverage table in Shrek's opening

Starting from `44624d0`, the plain-row check and the composited-row cache now share the renderer's existing OAM snapshot. Each visible row already has a palette-bank mask built from the sprites' actual canvas heights, including affine doubling and vertical wrap. A zero mask rules out every sprite on that row. The first check after a new OAM latch compares its bytes with the snapshot. A mismatch falls back to the existing eight-sprite scan until the compositor refreshes the snapshot. [Sprite snapshot](../src/display/sprite_scanline.zig) · [Composited rows](../src/display/tiled_rows.zig)

| Shrek frames from boot | Stock CPU ms | Shared snapshot CPU ms | mGBA CPU ms | Zaza throughput vs mGBA, before → after |
| --- | ---: | ---: | ---: | ---: |
| 201–250 | 1.037 | 0.875 | 0.550 | 53.0% → 62.9% |
| 2–500 | 46.43 | 44.98 | 33.23 | 71.6% → 73.9% |
| 2–3,000 | 442.08 | 428.15 | 414.65 | 93.8% → 96.8% |

Times are median process CPU milliseconds, with the same emibios, software drawing and no input. Each process booted from scratch. The short window used 24 rotations and the longer windows used twelve. Median paired CPU time fell 16.0% in frames 201–250 and 3.19% over frames 2–3,000. [50-frame windows](../.zig-cache/bench/shrek-sprites/final-slices.log) · [Longer windows](../.zig-cache/bench/shrek-sprites/coverage-Shrek.json)

Across the 8,000 visible rows in frames 201–250, the renderer made 50 OAM content comparisons and zero eight-sprite probes. Stock made 80,000 probes and conservatively flagged 3,200 rows. The shared mask flagged 400 and routed the other 7,600 through the indexed plain-row path. A separate cache of conservative per-row answers also removed the probes, but cost 0.96% CPU across the 17-ROM library. Deferring that cache's maintenance narrowed its penalty on Donkey Kong and Golden Sun. Sharing the existing exact coverage table produced the best overall result. [Stock counters](../.zig-cache/bench/shrek-shifts/eligibility.log) · [Shared table counters](../.zig-cache/bench/shrek-sprites/coverage-row-types.log) · [Separate cache controls](../.zig-cache/bench/shrek-sprites/controls.log) · [Invalidation variants](../.zig-cache/bench/shrek-sprites/variants.log)

Across four fresh boots per build for each of the 17 local ROMs, the geometric mean of the per-ROM median paired CPU ratios fell 1.10%. The ziggba controls used 0.43% less CPU for interrupts and 1.65% less for mode4fliplz. Fire Emblem was the largest regression, up 0.97% in the sweep (84.5% → 83.5% of mGBA throughput) and 2.24% across eight further pairs. The same repeats measured −0.08% for Donkey Kong, −0.02% for Golden Sun and −1.53% for Famicom Mini Zelda. [Library and controls](../.zig-cache/bench/shrek-sprites/coverage-controls.log) · [Control repeats](../.zig-cache/bench/shrek-sprites/final-repeat.log)

All 234 tests passed, including moving a sprite during visible drawing and toggling OBJ around a wrapped affine sprite. Stock and the retained build produced identical results for 1,004 Shrek framebuffer captures, 60 Donkey Kong captures, and both games' final BMP and complete 3,000-frame WAV. The next measurement in Shrek frames 201–250 is the cost of checking the 512-byte background palette on the 7,600 indexed plain rows. [HBlank tests](../src/core/machine.zig) · [Shrek captures](../.zig-cache/bench/shrek-sprites/coverage-verify.log) · [Donkey Kong captures](../.zig-cache/bench/shrek-sprites/coverage-moving-verify.log) · [Palette check](../src/display/scanline_cache.zig)

#### Cost of the indexed-row palette check in Shrek

At `d395341`, all 7,600 comparisons of the 512-byte background palette in frames 201–250 found identical contents. A diagnostic switch bypassed that comparison only in those frames. All 50 framebuffer captures matched the unmodified release executable. [Comparison counts and capture check](../.zig-cache/bench/shrek-palette/check.log)

Forty fresh boots per condition used the same emibios, software drawing and no input. Build order rotated and reversed. In the same ReleaseFast probe executable, median CPU time was 0.872 ms with the check and 0.788 ms with it bypassed. Bypassing saved time in all 40 pairs, with a median paired saving of 0.084 ms (9.7%, about 11 ns per row). The first and second halves saved 0.085 and 0.084 ms respectively. Stock measured 0.840 ms and mGBA 0.532 ms. The probe itself affected timing, so the paired difference estimates the cost in this window. A production implementation would also pay to track changes. [Window timings](../.zig-cache/bench/shrek-palette/timings.log) · [Paired results](../.zig-cache/bench/shrek-palette/report.log)

The next trial is to compare the background palette on the first indexed row after frame entry or a CPU or DMA background-palette write. Include a mid-frame palette change in the correctness check and Fire Emblem in the timing controls.

#### Tracking background palette writes in Shrek

From `a2fd9f3`, the frame runner checks the 512-byte background palette on the first indexed row and after a CPU or DMA write to its half of palette RAM. An identical write triggers a comparison and keeps the cached RGB rows valid. Returning control to the host requests a fresh check, including when the host directly edits palette bytes between frames. The tiled compositor still checks its own full palette snapshot. [Bus writes](../src/core/bus.zig) · [Indexed row reuse](../src/display/scanline_cache.zig)

| Implementation | Stock → trial CPU ms, Shrek frames 201–250 | Median paired CPU change | 17-ROM CPU change, frames 2–3,000 |
| --- | ---: | ---: | ---: |
| Three tracking states on the bus | 0.896 → 0.840 | −6.31% | +0.63% |
| Separate function for the palette comparison | 0.883 → 0.805 | −9.29% | +0.70% |
| Background write flag on the bus | 0.883 → 0.819 | −7.08% | +0.56% |

Each short-window result used 24 rotating fresh boots per build, software drawing, the same emibios and no input. In the write-flag rotation, mGBA used 0.553 ms, moving Zaza from 62.7% to 67.5% of its throughput. Counters in the first and retained implementations both recorded 50 comparisons across the 7,600 indexed rows. Library figures are the geometric mean of per-ROM median paired CPU ratios across three rotations. The write flag reduced CPU time for the ziggba mode4fliplz control by 8.12% and increased it for interrupts by 0.61%. [First implementation](../.zig-cache/bench/palette-writes/slices.log) · [Separate comparison](../.zig-cache/bench/palette-writes/cold-slices.log) · [Write flag](../.zig-cache/bench/palette-writes/flags-slices.log) · [Comparison counts](../.zig-cache/bench/palette-writes/selected-count.log) · [ROM sweep](../.zig-cache/bench/palette-writes/flags-controls.log)

All 236 tests passed. A frame-runner test checks a direct host palette edit followed by a mirrored HBlank DMA write. Line zero keeps the host color and line one uses the DMA color. A bus test covers register-block transfers across the background/object palette boundary. The write-flag binary matched 1,004 sampled Shrek framebuffers, the final BMP and the full 3,000-frame WAV. [Capture checks](../.zig-cache/bench/palette-writes/selected-verify.log)

Eight further alternating pairs over 3,000 frames measured −0.68% CPU for Shrek, −0.84% for Fire Emblem, +0.72% for Famicom Mini Zelda, +1.56% for Donkey Kong, +1.92% for Golden Sun and +1.30% for SpongeBob. The retained write flag improves Shrek's lowest-throughput window with a small aggregate regression in the library sweep. The next measurement is to separate device advancement and scanline rendering costs within the 22,800 HALT waits previously counted in frames 201–250. [Control repeats](../.zig-cache/bench/palette-writes/selected-repeat.log) · [HALT counts](../.zig-cache/bench/shrek-shifts/phases.log)

#### Van Helsing's HBlank interrupt path

At `ddcae23`, five fresh boots per condition split the no-input opening into 100-frame windows, excluding frame one. Across frames 2–3,000 Zaza used 1,016 ms of process CPU and mGBA used 467 ms. Disabling mGBA idle-loop detection gave 463 ms. The lowest ratio was 43.3% in frames 2,701–2,800 (33.90 vs 14.67 ms). Framebuffers agreed at GBA color precision at frames 500, 1,500, 2,700, 2,750, 2,800 and 3,000. [Window medians](../.zig-cache/bench/van-helsing/windows.log)

Across 16 sampled boots per core in frames 2,601–3,000, 272 of 927 Zaza host samples landed in CPU-related code with a guest PC in the two 256-byte pages containing the IWRAM IRQ dispatcher. mGBA recorded 207 of 704 there. The dispatcher checks IE/IF at 0x03001240, calls through a handler table, and restores the interrupt state through 0x03001370. Its HBlank slot calls Thumb code at 0x08000938, which increments the word at 0x030014B0. That counter advanced by exactly 227 per frame across five consecutive mGBA frame intervals ending at frame 2,704. Zaza's most frequent host symbols were stepInstruction (106/927) and runThumbBatch (95/927). Measure batch exits and single-step fallbacks by guest PC across the BIOS → IWRAM → ROM interrupt path before choosing a fast path. [Host and guest samples](../.zig-cache/bench/van-helsing/updated.log) · [Dispatcher disassembly](../.zig-cache/bench/van-helsing/dump/iwram.log)

#### Compile-time ARM block in Van Helsing's IRQ dispatcher

A scratch build specialized the three ARM instructions at 0x03001314–0x0300131C (MOV, BIC, AND) with the existing Zig ALU implementation and compile-time opcode operands. The guard checked the two queued words and the third word in live IWRAM, ARM state with IRQ masked, and sufficient instruction and cycle budget before the next device event. The surrounding interrupt-register writes still ran through the interpreter.

In frames 2,701–2,800 the block ran 22,900 times. Across twelve order-rotated fresh boots per condition, median whole-window CPU time was 30.813 ms for stock, 31.089 ms with the probe bypassed, and 30.340 ms with it enabled. The enabled block saved a median paired 1.28% against stock (11/12 pairs) and 2.26% against the same binary with the block bypassed (12/12). A separate verifier compared all 638,774 block exits through frame 2,800 against three ordinary ARM steps, including CPU state, pipeline, cycles, fetch state and pending IRQ fields. All 100 framebuffers in the timing window matched stock. [Timings](../.zig-cache/bench/van-helsing/scheduler-ab.log) · [Exit checks](../.zig-cache/bench/van-helsing/verify-exits.log)

The prototype stays in the benchmark cache. Test whether the longer IRQ dispatch prefix in interrupts.gba can recover more time per guard while preserving exact MMIO and exception boundaries before adding a production specialization.

#### Twelve-instruction IRQ prefix in interrupts.gba

At `ddcae23`, a scratch build specialized the 12 ARM instructions at 0x08000100–0x0800012C in the unmodified ziggba interrupts ROM. The prefix acknowledges IF, updates the BIOS interrupt flags, and writes IME and IE. Each instruction checked its queued word and retained ordinary timed fetches, data accesses and device deadline handling. Across the first 750,000 counted entries on the keypad route it retired 8,999,444 of a possible 9,000,000 instructions. Five serialized state checkpoints through frame 3,300 and the final framebuffer matched the bypassed build byte for byte. [State check](../.zig-cache/bench/irq-prefix/check.log)

For frames 301–3,300 with no input, eight order-rotated fresh boots per condition measured median CPU times of 907.98 ms stock, 883.31 ms enabled, and 928.61 ms bypassed. Median paired savings were 1.91% against stock and 3.84% against bypass. Five separate phase-aligned mGBA runs measured 633.32 ms, giving 69.7% of mGBA throughput for stock and 71.7% for the prototype. A longer prefix reached essentially every instruction but retained most of the CPU gap. Keep this as a diagnostic. Before extending the wrapper further, measure timed Game Pak instruction fetches inside this prefix separately from IRQ register synchronization. [Paired timings](../.zig-cache/bench/irq-prefix/ab.log) · [mGBA timings](../.zig-cache/bench/irq-prefix/mgba.log)

#### Atomic HBlank service from BIOS wait

At `ddcae23`, a scratch runner recorded ordinary HBlank-only service from the BIOS IRQ vector through return to the BIOS wait loop. For a matching register context, it replayed the resulting CPU, stack and fetch effects, updated the live callback data, acknowledged HBlank and advanced devices once for the recorded guest cycles. Recognition was limited to three selected ROM images and 16 recorded contexts per process. A second mode fell back before a display edge, timer overflow, serial completion or pending peripheral event. Window timing used six order-rotated fresh boots per Zaza condition and five mGBA reference boots with the same emibios.

| ROM and frame window | Stock CPU ms | Atomic CPU ms | Guarded CPU ms | mGBA CPU ms | Atomic throughput gain, paired median |
| --- | ---: | ---: | ---: | ---: | ---: |
| Empty callback, redraw disabled, 301–3,300 | 547.46 | 141.84 | 577.26 | 272.15 | +284.8% |
| Original interrupts.gba, 301–3,300 | 946.47 | 921.59 | 969.72 | 671.50 | +5.2% |
| Van Helsing, 2,701–2,800 | 35.20 | 12.15 | 35.88 | 14.90 | +182.1% |

In the first two windows the control and both variants observed 683,974 HBlank-only IRQ vector entries each. Atomic service covered 683,971 and 80,830 respectively. Van Helsing observed 22,700 entries, its guest callback counter advanced by 22,700 in all three conditions, and 21,500 used atomic service. All six endpoint framebuffers matched the bypass control. Every atomic end state differed. Van Helsing diverged in CPU PC and status, pipeline, timers, PSG state and display phase. The guarded build matched all six serialized checkpoints but serviced only 13, 3 and 0 IRQs atomically in the respective windows.

Every one of Van Helsing's 21,500 eligible spans crossed the next display edge and 3,000 also crossed a timer deadline. The next experiment is to split the recognized service at that display edge, execute the ordinary edge at the correct guest instruction and resume only if IRQ and DMA state permit. Compare against stock at the edge and at IRQ return, including audio state. [Timings](../.zig-cache/bench/irq-atomic/timing.log) · [mGBA references](../.zig-cache/bench/irq-atomic/reference.log) · [Counts and captures](../.zig-cache/bench/irq-atomic/checks.log) · [Deadline and state breakdown](../.zig-cache/bench/irq-atomic/diagnosis.log)

#### Splitting Van Helsing HBlank service before the BIOS return

In the sampled BIOS wait context the next line began 222 cycles after IRQ vector entry. The game wrapper returned to BIOS PC 0x138 at cycle 217. The register pop there finished at cycle 225, followed by the exception return at 0x13C at cycle 228. A scratch runner accelerated the prefix up to 0x138 only when the recorded cycles fit strictly before the next display, timer and serial deadlines. The ordinary runner handled the final two instructions and their device events. [Instruction timing](../.zig-cache/bench/irq-split/layout)

Twelve rotating fresh boots per condition over frames 2,701–2,800 measured 31.484 ms stock, 15.003 ms split, and 33.200 ms with the probe disabled. Median paired throughput increased 110.5% over stock (2.05–2.16× across the twelve comparisons). Twelve separate mGBA reference boots measured 14.197 ms, putting the split build at 94.6% of mGBA throughput for this window. [Zaza timings](../.zig-cache/bench/irq-split/timing.log) · [mGBA reference](../.zig-cache/bench/irq-split/reference.log)

The split handled 18,300 of 22,700 HBlank callbacks; the guest counter agreed with the control. Serialized states matched byte for byte at frame 2,700 and after each of the next 100 frames. A separate verifier replayed sampled prefix entries with ordinary ARM/Thumb stepping and compared CPU state, pipeline, work RAM, device clocks, interrupt, DMA and audio state at the handoff, across the edge and through exception return. It completed over 100 edge-crossing checks with no divergence. [State checks](../.zig-cache/bench/irq-split/frames.log) · [Counts](../.zig-cache/bench/irq-split/check.log) · [Single-step audit](../.zig-cache/bench/irq-split/audit.log)

The experiment used a process-local table of observed entry contexts and the known callback's memory effects. A production implementation needs cartridge-scoped recognition, live handler-code and input validation, and cache invalidation on edits and state restoration. Its first comparison should repeat this window with those costs included.

#### Van Helsing production profile

This cartridge-specific implementation was retired in favor of investigating shared optimizations. The trial selected the USA revision by cartridge size, header and SHA-256. The runner checks the BIOS trampoline and hashes the ROM dispatcher source, Thumb callback and literals on first use within a frame. Before each shortcut it compares the writable dispatcher against the verified ROM bytes and checks the live queue, callback pointer, stack locations, IRQ flags, WAITCNT and device deadline. It builds the stack and register effects directly from live values, including the counter increment. The profile retains no learned machine state between frames. [Archived handler and guards](../.zig-cache/bench/shared-irq/retired-van-helsing.zig)

| Frames from boot | Stock CPU ms | Production CPU ms | mGBA CPU ms | Production throughput vs mGBA |
| --- | ---: | ---: | ---: | ---: |
| 2,701–2,800 | 30.89 | 14.66 | 14.85 | 101.3% |
| 2–3,000 | 938.29 | 495.06 | 451.72 | 91.2% |

Twelve alternating stock/production pairs used the same emibios and no input. Median paired throughput rose 2.11× in the worst previously measured window and 1.90× across frames 2–3,000. mGBA used twelve separate fresh boots. A separate verifier compared a sample of accelerated prefixes with 76 ordinary timed steps. All 101 serialized states from frames 2,700–2,800 matched the standard runner. Restoring its frame-2,700 state reproduced all 100 subsequent states. The final BMP and complete 3,000-frame WAV also matched stock. The regression test covers a live dispatcher edit, an insufficient instruction budget and a device event on the last cycle. All 237 tests passed. [Release timings](../.zig-cache/bench/van-production/final-timing.log) · [mGBA reference](../.zig-cache/bench/van-production/reference.log) · [State comparison and restore](../.zig-cache/bench/van-production/final-check.log) · [Audio and framebuffer](../.zig-cache/bench/van-production/audio.log)

#### Shared IRQ entry and masked ARM dispatch

Starting from `ddcae23`, the scheduler takes an asserted, unmasked IRQ with an ordinary timed step and chooses a runner again at vector entry. While ARM masks an asserted IRQ, BIOS and IWRAM can use the same direct dispatch as cartridge ROM. BIOS data visibility follows the executing instruction. Unmasking ends the batch before another instruction retires. This applies to every cartridge and interprets the live handler, including its MMIO accesses.

Twelve alternating fresh-boot pairs on Van Helsing measured 32.48 → 29.74 CPU ms in frames 2,701–2,800 (+8.7% paired throughput) and 984.86 → 905.68 ms in frames 2–3,000 (+8.0%). In the initial six-pair sweep, paired CPU time changed by −0.11% on interrupts.gba, −0.47% on Classic NES Donkey Kong and +0.97% on Fire Emblem: The Sacred Stones. Extending masked dispatch to IWRAM alone saved 1.7% CPU in the Van Helsing window. A variant allowing direct dispatch in every mapped ARM region and reselecting immediately on acknowledgement saved 2.6%. The core keeps the BIOS/IWRAM variant. [Confirmation](../.zig-cache/bench/shared-irq/confirm.log) · [Control sweep](../.zig-cache/bench/shared-irq/vector.log) · [IWRAM trial](../.zig-cache/bench/shared-irq/dispatch.log) · [Reselection trial](../.zig-cache/bench/shared-irq/reselect.log)

All 120 serialized checkpoints across the four ROMs matched the baseline. The full suite passed 236 tests, and the expanded masked-IRQ test checks BIOS read protection and exception timing against single stepping from BIOS, IWRAM and cartridge ROM. [State comparisons](../.zig-cache/bench/shared-irq/state-check.log)

#### The Ant Bully polls a word in external work RAM

At `57ac305`, five fresh boots per condition ran the USA release with no input, the bundled emibios and software rendering. The table gives median process CPU milliseconds. The last column divides mGBA's idle-detection time by Zaza's time for the same frames. Frame one is excluded. [All 100-frame windows](../.zig-cache/bench/ant-profile/windows.log)

| Frames from boot | Zaza CPU ms | mGBA detect CPU ms | mGBA ignore CPU ms | Zaza throughput vs mGBA detect |
| --- | ---: | ---: | ---: | ---: |
| 2–100 | 39.07 | 23.26 | 37.14 | 59.5% |
| 101–200 | 21.19 | 11.40 | 36.35 | 53.8% |
| 1,401–1,500 | 49.19 | 34.15 | 54.29 | 69.4% |
| 2–3,000 | 1,110.38 | 769.94 | 1,410.33 | 69.3% |

mGBA identified the same Thumb loop at frames 100, 200, 1,500 and 3,000. At `0x08044088` the game loads the word at `0x0201146C`, masks off all but the low two bits, and branches back until those bits equal one. In the slowest relative window (101–200), 36 of 169 Zaza host samples landed in `runThumbBatch`. Later, in frames 1,401–1,500, indexed-effects composition accounted for 80 of 505 Zaza samples and Thumb batching for 58. mGBA's Mode 0 background renderer took 53 of 207 samples there. [Detected loop and registers](../.zig-cache/bench/ant-profile/loop.log) · [Early host profiles](../.zig-cache/bench/ant-profile/worst.log) · [Later host profiles](../.zig-cache/bench/ant-profile/later.log)

Zaza already skips settled loop iterations up to the next device deadline. Its Thumb polling cache can reuse the verified loop on the next interval when it watches a word in internal work RAM. A scratch build extended that check to external work RAM, re-reading the live aligned word on each cache hit and retaining the existing deadline. Across ten alternating boot pairs this saved a median 9.8% CPU in frames 101–200 (21.47 to 19.30 ms), 2.1% in frames 1,401–1,500, and 4.3% over frames 2–3,000. Every pair improved in the early window and over the full opening. [Polling implementation](../src/core/thumb.zig) · [Paired timings](../.zig-cache/bench/ant-profile/pair.json)

Stock and scratch Zaza framebuffers matched at all 30 checkpoints spaced 100 frames apart. Stock Zaza and mGBA matched at GBA color precision at 29 of those checkpoints. Frame 1,600 differed at 7,049 of 38,400 pixels. The cause is open. Before adopting the cache change, compare serialized machine state through writes to the watched word, including DMA and interrupt-handler writes, and measure other titles with and without sustained polling. [Scratch comparison](../.zig-cache/bench/ant-profile/pixels.log) · [Cross-core captures](../.zig-cache/bench/ant-profile/captures.log)

#### Shared Thumb idle-loop detection in cartridge ROM

The runner executes a complete read-only iteration and compares the live registers, flags, instruction queue and fetch timing at the back edge. A verified iteration can watch up to two aligned work RAM words or LCD registers in any combination. Loads can use immediate or low-register offsets, including signed byte and halfword loads. A third independent operand leaves the loop eligible for repetition only within the current device interval. Stores and other device reads return to ordinary execution. The cache accounts for the guest instructions and cycles it repeats and stops before the next device event. [Detector](../src/core/thumb.zig) · [Live operand reads](../src/core/bus.zig)

Checking the entire DISPSTAT/VCOUNT word on reuse produced zero display cache hits in 3,000 frames of ziggba's objAffine and keydemo. HBlank changes DISPSTAT while the line number stays constant. Watching the register the guest reads let cached iterations cover 97.7 million guest cycles in objAffine and 96.6 million in keydemo. The Ant Bully reused external work RAM polls for 538.6 million cycles. WarioWare and Yu-Gi-Oh! reused internal work RAM polls for 491.9 million and 782.1 million. These counters cover cache hits across batches. The interpreter also collapses stable iterations within a batch. [Commercial counters](../.zig-cache/bench/shared-poll/filtered-hits.log) · [Homebrew counters](../.zig-cache/bench/shared-poll/filtered-hits-demos.log)

All 237 tests passed. Differential tests compared the batched CPU, bus and elapsed cycles with timed single stepping across HBlank DMA, display edges and an IRQ handler writing to a mirrored external RAM address. Ten serialized state checkpoints per ROM matched the baseline byte for byte across the ten commercial openings and three ziggba demos. The state checks used a diagnostic CLI build. A session command to export a state would make this comparison possible with release binaries. [Machine tests](../src/core/machine.zig) · [Commercial checkpoints](../.zig-cache/bench/shared-poll/filtered-states.log) · [Homebrew checkpoints](../.zig-cache/bench/shared-poll/filtered-demos-states.log)

Six alternating pairs of fresh no-input boots per title compared ReleaseFast builds against `57ac305` using the same emibios. Each entry is the median paired change in process CPU time. Negative values are faster. Both builds ran the same frame counts. The cache checks opcode eligibility before collecting a loop's register and timing snapshots. [Commercial timings](../.zig-cache/bench/shared-poll/filtered.log) · [Homebrew timings](../.zig-cache/bench/shared-poll/filtered-demos.log)

| ROM | Frames 2–3,000 | Frames 101–200 |
| --- | ---: | ---: |
| Bratz - The Movie | +1.4% | +1.1% |
| WarioWare, Inc. - Mega Microgame$! | +0.5% | +0.9% |
| Dora the Explorer - Dora's World Adventure! | +1.0% | +0.9% |
| Bubble Bobble - Old & New | +0.0% | +1.9% |
| Disney Sports - Motocross | +1.0% | -0.8% |
| Crash Bandicoot - The Huge Adventure | +0.1% | +1.5% |
| Cartoon Network Speedway | +0.8% | +1.5% |
| Ant Bully, The | -3.7% | -10.0% |
| Van Helsing | +1.6% | +0.9% |
| Yu-Gi-Oh! - Dungeon Dice Monsters | +1.0% | -1.1% |
| objAffine | -0.1% | -5.2% |
| keydemo | -5.8% | -5.7% |
| interrupts | +4.1% | -0.1% |

Nine additional fresh boots per condition rotated stock Zaza, the new build and mGBA with idle detection. The Ant Bully used 10.6% less CPU in frames 101–200 and 2.7% less across frames 2–3,000. Those windows reached 58.6% and 70.7% of mGBA throughput respectively (median paired ratios). The interrupts demo used 1.9% more CPU over the opening and recorded zero polling-cache hits. Measure the cost of unsuccessful loop recognition on that control before extending the detector to ARM or additional device registers. [Interleaved confirmation](../.zig-cache/bench/shared-poll/confirm.log)

#### How much idle-loop handling saves on The Ant Bully

At `074ae9f`, 15 order-rotated fresh boots per condition measured process CPU time in frames 101–200 with no input and the same emibios. A single scratch Zaza binary switched modes after frame 100. Bypassing the polling runner sent every iteration through ordinary Thumb dispatch. The halt trial entered Zaza's HALT path on a verified single-word external RAM loop with enabled interrupts, allowing devices to advance until wakeup. mGBA used its own detect and ignore modes. [Timing and endpoint checks](../.zig-cache/bench/idle-ab/result.log)

| Core | Ordinary loop execution | Current idle-loop handling | Experimental halt on a verified loop |
| --- | ---: | ---: | ---: |
| Zaza | 41.19 ms | 20.34 ms | 18.02 ms |
| mGBA | 37.29 ms | 11.86 ms | |

Zaza's full polling runner saved 50.6% CPU in paired runs, compared with 68.0% for mGBA's detector. The previously reported 10.6% measured the incremental benefit over Zaza's earlier runner, which already skipped iterations. Halting saved a further 11.7% over current Zaza and still left about 6.2 ms per 100 frames versus mGBA. Zaza entered HALT 200 times. All three Zaza framebuffers matched at frame 200. Ordinary execution and the current runner produced byte-identical serialized state, while the halt trial diverged. Profile time in the waiting loop, IRQ handlers and devices separately before attributing the remaining gap to wakeups.

#### Portable cached ARM blocks for the redraw-disabled IRQ demo

At `074ae9f`, a scratch ReleaseFast CLI decoded immutable BIOS and cartridge ARM instructions into a 512-slot session-local cache. Each entry held up to 12 instructions and two lookahead words. The runner checked the live pipeline at entry, read banked registers and data at execution time, and exited on a redirect, instruction-set change, visible IRQ or device deadline. Its first version charged consecutive predictable ALU fetches together and combined the IWRAM data beats of eligible register saves and restores. The second also decoded immediate-offset word, byte and halfword transfers at cache fill, then used their live addresses and exact bus timing. Neither version selected cartridges or handler addresses. [First runner](../.zig-cache/bench/arm-cached-block/src/core/cached_arm.zig) · [Mixed transfers](../.zig-cache/bench/arm-cached-block/mixed/src/core/cached_arm.zig)

Twelve order-rotated fresh-boot triplets per ROM and build measured stock, enabled and same-binary bypass with the same emibios and no input in frames 301–3,300. The target was 20% higher throughput than stock on the redraw-disabled interrupt demo. Zeleste served as the unrelated control. Timing runs omitted counters and state exports. In separate counter runs the IRQ workload had 6,880,433 cache hits and 12,036 fills. The blocks retired 12.48 million BIOS and 24.15 million cartridge instructions. The initial ALU groups averaged 1.40 instructions, and 4.17 million stack operations transferred 16.61 million words. The second version handled 12.42 million immediate-offset transfers with cached operands. [IRQ counters](../.zig-cache/bench/arm-cached-block/mixed/IRQ-count.log) · [Zeleste counters](../.zig-cache/bench/arm-cached-block/mixed/Zeleste-count.log)

A third version carried the fetch latch, sequential/nonsequential state, pipeline and bus counters locally across mixed arithmetic, work RAM transfers and eligible interrupt-register reads. It stopped before IRQ-register writes, other device accesses and instructions too close to the deadline, and used the timed path when Game Pak prefetch was active. This grouped 13.83 million instructions, including 4.14 million data transfers, into 6.23 million spans on the IRQ workload. Each span averaged 2.22 instructions. [Mixed fetch schedule](../.zig-cache/bench/arm-cached-block/schedule/src/core/cached_arm.zig) · [Counts](../.zig-cache/bench/arm-cached-block/schedule/IRQ-count.log) · [Reproducible patch](../.zig-cache/bench/arm-cached-block/schedule/prototype.patch)

For each version, serialized states matched the stock core at 12 checkpoints per ROM from boot through frame 3,300. A separate diagnostic replayed 2,482 sampled exits of the third runner with ordinary timed single steps, including 241 that crossed a display edge. CPU state, bus state, clock, pending DMA cycles, next display edge and framebuffer matched at every sampled exit. [Checkpoint comparisons](../.zig-cache/bench/arm-cached-block/schedule/checks.log) · [Single-step audit](../.zig-cache/bench/arm-cached-block/audit/audit.log)

| Variant | IRQ stock → enabled CPU ms | IRQ throughput vs stock | IRQ throughput vs bypass | Zeleste throughput vs stock |
| --- | ---: | ---: | ---: | ---: |
| Cached handlers, ALU groups and stack transfers | 627.74 → 638.02 | −1.80% | +1.12% | −1.24% |
| Also predecode immediate-offset transfers | 623.39 → 603.29 | +3.33% | +3.87% | −0.03% |
| Group fetch accounting across mixed operations | 616.11 → 645.58 | −4.55% | −3.65% | −0.31% |

Timings are process CPU medians. Throughput changes are medians of within-triplet ratios. The second version beat stock on the IRQ demo in all 12 comparisons. It fell short of the 20% target, so all three versions stayed in the benchmark cache. The large number of cache hits and short execution spans favor testing a guarded trace across basic-block boundaries before expanding this interpreter to writable code. [Cached handlers](../.zig-cache/bench/arm-cached-block/timing.log) · [Immediate-offset transfers](../.zig-cache/bench/arm-cached-block/mixed/timing.log) · [Mixed fetch accounting](../.zig-cache/bench/arm-cached-block/schedule/timing.log)

#### Guarded traces across IRQ branches and ARM/Thumb exchanges

At `074ae9f`, a scratch ReleaseFast CLI learned the sequence of branches taken through immutable BIOS and cartridge code at runtime. Each trace began in ARM state and could link up to 12 segments of 12 instructions each. At segment entry it checked the live PC, instruction set and both queued instructions. It executed guest operations on live registers and memory, took a side exit when a branch went elsewhere and returned to the scheduler at a device deadline. A single-segment mode in the same binary isolated the effect of linking. [Prototype patch](../.zig-cache/bench/guarded-trace/prototype.patch)

In frames 301–3,300 of the redraw-disabled IRQ demo, 1.39 million trace entries retired 61.97 million instructions, averaging 44.7 instructions per entry. They followed 6.87 million learned nonsequential transfers, including 1.38 million ARM/Thumb exchanges. Only 3,403 entries exited on an unexpected successor. The first version used ordinary Thumb handlers for the 25.34 million Thumb instructions inside the trace. A second version reused the cartridge Thumb runner to accumulate fetch and bus timing until a branch, unsupported instruction or device deadline. [IRQ counts](../.zig-cache/bench/guarded-trace/IRQ-count.log) · [Streaming prototype patch](../.zig-cache/bench/guarded-trace/stream/prototype.patch)

Both versions matched the stock serialized state at 12 checkpoints on each ROM from boot through frame 3,300. In a separate run of each version, ordinary timed single steps reproduced all 797 sampled batch exits, including 367 that crossed a display edge and 410 that switched between ARM and Thumb on a learned edge. The audit compared CPU and bus state, elapsed cycles, pending DMA cycles, next display edge and framebuffer. Both versions followed the same paths in the counter runs. [First checkpoints](../.zig-cache/bench/guarded-trace/checks.log) · [Streaming checkpoints](../.zig-cache/bench/guarded-trace/stream/checks.log) · [First audit](../.zig-cache/bench/guarded-trace/audit/audit.log) · [Streaming audit](../.zig-cache/bench/guarded-trace/stream/audit/audit.log)

Twelve fresh-boot sets per ROM and variant rotated stock, linked, single-segment and bypassed execution through all four positions. Each measured process CPU time with the same emibios and no input in frames 301–3,300. Timing builds ran with counters and state exports disabled. Throughput changes are medians of paired ratios.

| Thumb execution inside the trace | IRQ stock → linked CPU ms | IRQ throughput vs stock | IRQ throughput vs single segment | Zeleste throughput vs stock |
| --- | ---: | ---: | ---: | ---: |
| Ordinary handlers | 591.87 → 695.29 | −15.13% | −13.58% | −1.19% |
| Cartridge Thumb streaming | 590.52 → 579.30 | +2.83% | +3.54% | −0.88% |

The streaming trace beat stock in 11 of 12 IRQ runs and 2 of 12 Zeleste runs. It fell short of the 20% target, so both prototypes stayed in the benchmark cache. The trace already followed nearly all observed branches on the IRQ demo. Before building another runner, measure how many instructions occur in repeated spans with identical live inputs between device accesses or deadlines. Comparing input registers, memory reads and fetch timing on both the IRQ demo and a retail ROM would establish how much guest execution a shared shortcut could actually skip. [Ordinary-handler timings](../.zig-cache/bench/guarded-trace/timing.log) · [Streaming timings](../.zig-cache/bench/guarded-trace/stream/timing.log)

#### Repeated inputs during HBlank service

At `074ae9f`, a scratch CLI single-stepped from the BIOS vector until the interrupted PC and status were restored. It selected entries where HBlank was the sole enabled pending source, including calls that switched CPU mode or instruction set. It split the handler at device accesses, instructions reaching a display, timer or serial deadline, and pending device work. Only work-RAM data transfers and backed cartridge data reads were eligible. Neither workload nested an IRQ inside a recorded service. Each measured window ended during one service, whose retired instructions are included. [Instrumentation patch](../.zig-cache/bench/irq-span-inputs/probe.patch) · [Boot windows, ROM hashes and state checks](../.zig-cache/bench/irq-span-inputs/checks.log)

A shadow cache kept the last four observations per starting PC. To count a repeat it compared fingerprints of instruction addresses and queued words, entry fetch state, instruction timing, observed register operands and status, and ordered data addresses, widths and values, including stores. All comparisons happened after execution. Winning spans identify candidates for a future entry guard. Coverage is the fraction of **all instructions in the observed HBlank handlers**, including instructions excluded at device boundaries. [Coverage and dominant spans](../.zig-cache/bench/irq-span-inputs/coverage.log)

| No-input window | HBlank entries | Matching instructions in spans ≥4 | Matching instructions in spans ≥8 | Spans ≥8 with full register bank match |
| --- | ---: | ---: | ---: | ---: |
| Redraw-disabled interrupts, frames 301–400 | 22,798 | 76.78% | 61.59% | 61.59% |
| Van Helsing, frames 2,701–2,800 | 22,700 | 48.29% | 39.88% | 27.45% |

Two independent 100-frame IRQ-demo windows starting after frames 1,700 and 3,200 also gave 61.59% coverage at eight instructions. The largest recurring demo span began at 0x0800015C and ran 39 instructions. Van Helsing reached 65.84% coverage using just control flow and per-instruction timing at the eight-instruction threshold. Checking fetch state and data accesses reduced that to 40.47%. Checking the observed register operands reduced it to 39.88%. Its largest repeatable spans started in both IWRAM and cartridge ROM. The instrumented and stock builds produced byte-identical serialized states at all 20 checkpoints across the four windows.

A separate ReleaseFast CLI sampled host CPU time during ordinary batched execution. Six processes per ROM each restored the warm checkpoint for 50 runs of the same 100 frames. The sampler collected 3,134 host samples on the demo and 7,124 on Van Helsing. For CPU and bus samples, each live guest PC was weighted by the fraction of its visits in matching spans across the entire window. Assigning PCs at instruction entry and at instruction exit gives the two estimates below. Addresses shared by expensive and cheap instructions make this approximate. Device, rendering and unclassified samples contribute zero to the attribution and remain in the denominator. [Sampler patch](../.zig-cache/bench/irq-span-inputs/host/probe.patch) · [Four-instruction threshold](../.zig-cache/bench/irq-span-inputs/host/share-four.log) · [Eight-instruction threshold](../.zig-cache/bench/irq-span-inputs/host/share.log)

| Share of total host samples attributed to matching spans | ≥4 instructions, entry / exit | ≥8 instructions, entry / exit |
| --- | ---: | ---: |
| Redraw-disabled interrupts | 44.45% / 46.11% | 31.45% / 33.06% |
| Van Helsing | 24.62% / 23.82% | 18.61% / 17.95% |

A 20% throughput gain requires removing 16.67% of total CPU time. With a four-instruction minimum, a shared runner would have to save about 36–38% of the attributed work on the demo and 68–70% on Van Helsing, including guard and replay costs. The eight-instruction minimum leaves very little margin on Van Helsing. The next timed experiment is to learn the registers and RAM bytes read before their first write, validate them and writable instruction bytes at entry, then replay the ordered RAM writes and CPU/fetch effects up to the next device boundary. Use the same implementation on both ROMs and compare its exits to ordinary stepping.

#### Replaying a verified IRQ prefix in the frame runner

Starting from `074ae9f`, the production frame runner learns at the ARM IRQ vector when successive interrupts return to the same address. Four frame-local entries hold up to 96 instructions each. Training executes ordinary timed instructions through a bus that records work RAM data accesses and instruction fetches. It merges mirrored addresses and byte lanes, records which bytes were read before being written, and retains the final writes. IE, IF and IME can change inside the prefix. Other device accesses and instructions that reach a device deadline terminate it. The cache checks the full register banks, pipeline, interrupt state, fetch state, WAITCNT, RAM dependencies, remaining instruction budget and time before the next event. Frames with RTC or Matrix cartridges use the ordinary runners. [Replay and cycle accounting](../src/core/irq_replay.zig) · [Recording bus and RAM effects](../src/core/irq_memory.zig)

The first implementation filled its four entries with the first IRQ contexts of each frame. On Van Helsing, the early interrupts landed on different instructions in foreground code. Once the game settled into BIOS wait, the table was full. Over frames 2,701–2,800 that version replayed zero entries. Waiting for a repeated return address before learning left room for the BIOS wait context. When a changing RAM value prevents reuse, the next recording can end just before the read. Van Helsing then replayed 20,600 prefixes and 932,300 instructions in the same 100 frames. Over 3,000 frames, the redraw-disabled demo replayed 680,895 prefixes and the original demo replayed 78,666. Zeleste recorded no entries. [Initial pilot](../.zig-cache/bench/irq-replay/pilot-v1.log) · [Admission pilot](../.zig-cache/bench/irq-replay/pilot-v2.log) · [Van Helsing counts](../.zig-cache/bench/irq-replay/audit/Van.log)

On the two interrupt demos, Van Helsing and Zeleste, the candidate matched stock at 404 serialized frame checkpoints with alternating keypad input and checkpoint restore. The final BMP and complete 3,000-frame WAV also matched stock byte for byte on Van Helsing and the original demo. [Audio and video comparisons](../.zig-cache/bench/irq-replay/captures.log)

A separate build replayed sampled cache hits with ordinary timed single steps from the same entry state. All 4,437 sampled exits matched CPU, bus, pending DMA, next display edge, elapsed cycles and framebuffer from boot through the end of the benchmark windows. The machine-level test exercises mutable handler code, changed input RAM and registers, unrelated bytes beside a partial store, absolute cycle counters, instruction and device budgets, and a display-register write after a replayable prefix. [State comparisons](../.zig-cache/bench/irq-replay/input.log) · [IRQ demo audit](../.zig-cache/bench/irq-replay/audit/IRQ.log) · [Original demo audit](../.zig-cache/bench/irq-replay/audit/IRQ-original.log)

Fresh-boot comparisons used uninstrumented ReleaseFast CLIs from stock and the candidate, the same emibios and no input. Twelve interleaved triplets included an aligned mGBA reference on each target window. Eight alternating pairs covered the longer Van Helsing opening and three controls. CPU times are medians in milliseconds. Throughput changes and mGBA percentages are medians of ratios within each set. [Release comparison](../.zig-cache/bench/irq-replay/release.log)

| Workload and frames from boot | Stock CPU ms | Replay CPU ms | Throughput change | Throughput vs mGBA, stock → replay |
| --- | ---: | ---: | ---: | ---: |
| Redraw-disabled interrupts, 301–3,300 | 580.69 | 398.83 | +45.37% | 58.2% → 85.1% |
| Van Helsing, 2,701–2,800 | 29.15 | 22.48 | +29.51% | 47.8% → 62.3% |
| Original interrupts, 301–3,300 | 871.67 | 862.31 | +1.44% | 73.4% → 74.3% |
| Van Helsing, 2–3,000 | 891.59 | 704.74 | +27.41% | |
| Zeleste, 301–3,300 | 922.80 | 930.61 | −0.50% | |
| Classic NES Donkey Kong, 2–3,000 | 1,919.18 | 1,893.90 | +1.28% | |
| Fire Emblem: The Sacred Stones, 2–3,000 | 226.27 | 228.70 | −0.31% | |

Keep the shared runner. Both target windows beat stock in every triplet and cleared the 20% throughput goal. The much smaller gain on the original interrupt demo is consistent with its less repetitive foreground context. The next target is the code after Van Helsing's changing RAM read. The cache reused an average of 45.3 instructions per accepted entry in its slow window. Measure the remaining callback and return costs there before extending replay.

#### Van Helsing after shared IRQ replay

Ten alternating fresh boots per core ran the USA ROM (SHA-256 `183bcd7ba276d457fd7d315957008daf19475006546d9823609864056859918f`) through frame 3,000 with emibios and no input. Zaza used the current ReleaseFast frame runner with IRQ replay. mGBA used idle detection. The first frame was excluded. Times are median process CPU milliseconds and throughput is the ratio of those medians. [All 30 windows](../.zig-cache/bench/van-after-replay/windows.log)

| Frames from boot | Zaza CPU ms | mGBA CPU ms | Zaza throughput vs mGBA |
| --- | ---: | ---: | ---: |
| 2–3,000 | 701.23 | 439.31 | 62.6% |
| 701–800, lowest ratio | 27.13 | 16.36 | 60.3% |
| 2,701–2,800, previous target | 22.49 | 14.09 | 62.6% |

A separate statistical profile used six processes per core and 50 repetitions of each 100-frame window per process, restoring the warm checkpoint before each repetition. Samples recorded host stack addresses and the live guest PC. Replay, display, audio and device service were attributed separately from ordinary guest execution. Sample shares multiplied by the uninstrumented times estimate the cost below. Zaza/mGBA sample counts were 2,321/1,332 in the early window and 4,298/2,081 in the late window. PC attribution around instruction boundaries is approximate. [Samples, top symbols and per-process ranges](../.zig-cache/bench/van-after-replay/profile.log)

| Selected work | Zaza / mGBA ms, 701–800 | Zaza / mGBA ms, 2,701–2,800 |
| --- | ---: | ---: |
| IWRAM handler return, 0x0300134C–0x03001370 | 3.61 / 1.14 | 3.49 / 1.02 |
| Thumb HBlank callback, 0x08000938–0x08000968 | 3.33 / 2.15 | 3.64 / 2.42 |
| IWRAM dispatch before the callback | 0.70 / 3.23 | 0.76 / 3.26 |
| Zaza replay checks, learning and application | 2.57 / — | 2.06 / — |
| BIOS wait code | 2.68 / 1.28 | 2.46 / 1.27 |
| Display rendering | 4.18 / 2.33 | 0.05 / 0.07 |

The ARM return restores the register banks and interrupt enables before returning to BIOS. It accounts for an estimated 2.47 ms of excess CPU time per 100 frames in both windows. Rendering also costs more in the early window, where the emulators differ visually at native GBA color precision on frames 701–763. Frames 764–800 matched, as did both late-window endpoints. Zaza's pre-replay and current builds produced identical BMPs at all 202 checkpoints in the two windows. The early rendering figures therefore include a pre-existing output difference. [Pixel comparison](../.zig-cache/bench/van-after-replay/alignment.log) · [Late endpoints](../.zig-cache/bench/van-after-replay/screens.log) · [Pre-replay control](../.zig-cache/bench/van-after-replay/stock-screens.log)

In the late window, 19,600 of 20,600 replay hits handed control to the load at 0x08000942. It reads 0x030014B0, then the next two Thumb instructions increment the counter and store it. On 18,000 hits a longer recorded prefix fit before the next deadline and the counter was its only mismatching RAM input. In the early window that was true on 19,491 of 20,814 hits. Replaying the old result there would overwrite the live increment. [Handoff counts and input checks](../.zig-cache/bench/van-after-replay/counts.log)

A diagnostic on a private machine copy stepped past that store and tested selected re-entry PCs with the production CPU, fetch, RAM and deadline guards. At 0x08000948 the old or incremented counter was still in registers and neither window had a match. At 0x08000954 the callback had overwritten those registers. Guards matched on 18,660 of 19,260 visits in the early window and 18,200 of 18,800 in the late window. Those matches covered 390,160 and 380,700 additional instructions respectively, about 21 per hit. Most ended at the BIOS register pop at 0x00000138. All four native endpoint states matched the ordinary runner. [Re-entry probe](../.zig-cache/bench/van-after-replay/suffix.log)

Test a general continuation that executes the changing operation normally and can rejoin a recorded path after its live inputs match again. The fixed addresses above measure the opportunity in this ROM. End-to-end timing must include the cost of finding and checking a continuation.

### Default ARM64 IWRAM JIT

Four alternating fresh-process pairs on Apple Silicon compared ReleaseFast builds of
the interpreter at `fb64128` and the default JIT. Each ran 3,000 frames from boot
with emibios and no input. FPS is frames per process CPU second including startup.
The mGBA column uses four separate fresh runs with idle detection. Zaza framebuffer
captures matched the interpreter at frames 800 and 3,000 on all four workloads.

| ROM | Interpreter FPS | JIT FPS | mGBA FPS | JIT vs interpreter |
| --- | ---: | ---: | ---: | ---: |
| Advance Wars 2 | 3,770 | 4,041 | 4,425 | +7.2% |
| Pokémon LeafGreen | 3,132 | 3,307 | 3,326 | +5.6% |
| Van Helsing | 3,978 | 3,897 | 6,375 | −2.0% |
| ziggba interrupts | 3,204 | 3,177 | 4,529 | −0.8% |

The backend translates unbanked ARM code in IWRAM. IRQ-mode ARM, BIOS, cartridge
code and Thumb still use the existing execution paths. For broader coverage,
measure the cost and hit rate of native blocks in immutable ARM code in BIOS
and cartridge ROM on the interrupt workloads. [Benchmark harness](../.zig-cache/bench/jit-default/bench.py) · [Raw paired timings](../.zig-cache/bench/jit-default/results.log)

### Translating cartridge code on the stock ziggba interrupt demo

At `dc1b236`, the stock ROM (SHA-256
`5ad10cf351d9d2e9a1b8560faff3cb1bf8f28493a08f568b3683cc78846e3b88`)
spent all ten sampled frames, 701–710, executing from BIOS and cartridge ROM.
An instrumented mGBA counted 358,389 Thumb and 99,622 ARM instructions. The
cartridge IRQ wrapper ran 2,301 times. The Thumb redraw loop at
0x08000AFC–0x08000B28 alone accounted for 110,526 guest instructions.
These are execution counts. The time attributed to an instruction can differ
between the two emulators. [Guest PC census](../.zig-cache/bench/irq-jit-rom/hot-pcs.log)

A scratch ARM64 JIT discovered straight-line Thumb code in cartridge ROM.
It generated native arithmetic, shifts, flag updates and checked IWRAM stack
loads. Each block used the live registers and returned before its device
deadline. Over 3,000 frames, a separate counter build recorded 33.83 million
lookup attempts, 6.50 million native calls and 35.42 million guest instructions
retired in those calls, including 8.72 million stack loads. Every accepted
block ran with Game Pak prefetch disabled. [Counters](../.zig-cache/bench/irq-jit-rom/counts.log)

Eight order-rotated fresh boots per build ran 3,000 rendered frames with
emibios and no input. FPS uses median process CPU time including startup.
Percent changes use the median of within-round throughput ratios. In the
first series stock ran at 3,067 FPS and mGBA at 4,199 FPS.

| First comparison | FPS | Throughput change from stock |
| --- | ---: | ---: |
| Individually specialize 53 hot BIOS and cartridge ARM instructions offline | 3,054 | −0.1% |
| Also compile 69 Thumb blocks offline, including branches and memory transfers | 3,278 | +6.1% |
| Discover and compile Thumb arithmetic and stack loads at runtime | 2,820 | −8.9% |

The offline builds used the measured instruction addresses and omitted runtime
compilation costs. They are diagnostic controls. The runtime build discovered
code from live ROM bytes. Charging predictable fetch costs as a group still
gave −8.5%. Inlining lookup, reserving the exact cost with prefetch off and
handling a terminal conditional branch reduced the loss to −2.2%.
[First comparison](../.zig-cache/bench/irq-jit-rom/trials.log) ·
[Grouped timing](../.zig-cache/bench/irq-jit-rom/fast.log) ·
[Branch exits](../.zig-cache/bench/irq-jit-rom/linked.log)

A final series compared stock (3,237 FPS), the runtime JIT with frame-local
validation (3,033), a mixed offline build (3,535) and mGBA (4,391). The mixed
build also grouped stack transfers, status changes and IRQ-register accesses in
eight ARM blocks covering 41 instructions. It retained bus timing and checked for
a device deadline after each instruction. It gained 8.98% against stock, winning
all eight rounds and reaching 80.5% of mGBA. The frame-local runtime variant lost
6.37% against stock. In a separate three-way test of the same binary, enabling
lookup and compilation while continuing to interpret lost 11.61% against
bypassing the experiment. Enabling native execution recovered that loss to
within 0.1% in the median paired comparison. Lookup-only execution visits a
different sequence of potential block starts, so subtraction does not isolate
the cost of a single lookup. [Mixed blocks](../.zig-cache/bench/irq-jit-rom/final.log) ·
[Same-binary controls](../.zig-cache/bench/irq-jit-rom/ablation.log)

Keep these prototypes in the benchmark cache. The next on-demand design to
measure is direct linking between hot Thumb blocks in the redraw loop, with
generated code for aligned stack loads and the tile-data halfword read/write.
Measure returns to the interpreter per pixel along with full-ROM throughput.
The current conditional-branch variant still performs another lookup after a
taken branch. [On-demand emitter](../.zig-cache/bench/irq-jit-rom/frame/src/core/jit/thumb_rom.zig) ·
[Mixed offline execution](../.zig-cache/bench/irq-jit-rom/mixed/src/core/machine.zig)

Both final candidates matched stock at seven framebuffer checkpoints and
102 serialized state checkpoints, including keypad changes and restoring a
warm checkpoint. CLI feature idea: a session command to hash the serialized
guest state would remove the need for private state-export builds in these
comparisons. [State comparisons](../.zig-cache/bench/irq-jit-rom/state.log)

### Interpreting mixed ARM code across BIOS and cartridge ROM

The machine now keeps ordinary ARM instructions in one timed interpreter across
ROM and BIOS branches. Instruction retirement is shared with the Thumb fallback.
The BIOS arithmetic span must be retried after scalar memory operations for
decompression-heavy software. Trying it only on entry cost Shrek video 11%.

Median frames per process CPU second over 3,000 frames from boot, alternating
release binaries, with eight runs per engine for interrupts and four elsewhere:

| ROM | Stock | Shared interpreter | mGBA |
| --- | ---: | ---: | ---: |
| interrupts.gba | 3364 | 3336 | 4529 |
| Van Helsing | 3911 | 3959 | |
| Advance Wars 2 | 4202 | 4117 | |
| Golden Sun | 3588 | 3568 | |
| Shrek video | 6424 | 6460 | |

Removing mapping handoffs alone left the interrupt throughput gap intact.
The next interpreter experiment should target the Thumb redraw loop and measure
the cost of fetch, decode and retirement per guest iteration. [IRQ runs](../.zig-cache/bench/arm-interpreter/irq-release.log)

### Five interpreter experiments on the original interrupt demo

At `eb5d101`, six rounds rotated independent ReleaseFast builds and mGBA
through 3,000 rendered frames from boot with emibios and no input. FPS is
frames per process CPU second. Changes are median within-round throughput
ratios. All five prototypes matched the baseline BMPs at frames 300, 700 and
3,000, including a checkpoint restore after the input segment.

| Build | Median FPS | Paired change |
| --- | ---: | ---: |
| Current interpreter | 3,438 | |
| Direct BIOS word fetch before the cartridge and RAM checks | 3,423 | +1.01% |
| Select a Thumb loop specialized for the prefetch setting at entry | 3,452 | +0.64% |
| Stream cartridge Thumb while an asserted IRQ is masked | 3,402 | +0.39% |
| Bypass IRQ prefix replay | 3,326 | −2.55% |
| Replace indirect Thumb handler calls with an inlined opcode-family switch | 2,423 | −29.57% |
| mGBA | 4,597 | |

Eight more rounds narrowed the BIOS fetch result to +0.28% (five wins)
and the Thumb prefetch result to −0.17% (four wins). Keep all five builds
as experiments. [Screening runs](../.zig-cache/bench/arm-interpreter/multi-irq.log) · [Confirmation](../.zig-cache/bench/arm-interpreter/multi-confirm.log)

A separate counter build classified every call to the bus's scalar
`fetch32` entry point. All 22,406,204 cartridge calls took the existing
direct read. The remaining 4,861,978 calls fetched BIOS words through the
fallback. Paired branch refills and streamed instructions have separate
entry points. These counts describe call coverage rather than time.
[Fetch counters](../.zig-cache/bench/arm-interpreter/fetchcounts.log)

### A shared device deadline across ARM and Thumb

Starting from `eb5d101`, standard BIOS and cartridge execution can change
instruction set and instruction mapping within one scheduler interval. The
ARM loop selects its IRQ sampling rule at entry. A register write that makes
an IRQ visible, an unmask with a pending IRQ, and device deadlines still
end execution before the next guest instruction. The regression test keeps
an IRQ asserted across an ARM BIOS vector, a cartridge Thumb callback and
an ARM exception return, then checks re-entry before foreground execution.

Eight rotated ReleaseFast runs per build measured the full interrupt ROM
with emibios, no input and 3,000 rendered frames from boot. Controls used
four pairs each. Rates are median frames per process CPU second.

| ROM | Previous | Shared interval | Shared interval without IRQ replay | mGBA |
| --- | ---: | ---: | ---: | ---: |
| interrupts.gba | 3,458 | 3,494 | 3,436 | 4,716 |
| Van Helsing | 4,358 | 4,237 | | |
| Shrek video | 6,582 | 6,586 | | |

The shared interval gained 0.96% in the median paired IRQ comparison and
won seven of eight rounds. Disabling IRQ replay exercised the full guest
handler through ordinary execution and was within 0.02% of the previous
production build in the paired comparison. An earlier version rechecked the
mapping and used a runtime pending-IRQ flag inside ARM execution. It lost
3.4% to the previous build. [Final IRQ runs](../.zig-cache/bench/arm-interpreter/interval-final-irq.log) · [First version](../.zig-cache/bench/arm-interpreter/code-interval.log)

All 243 tests passed. The production build matched 65 serialized reference
states across five ROMs. The ordinary-only IRQ build also matched the
previous and production framebuffers at frames 300, 700 and 3,000 with a
checkpoint restore. [State comparisons](../.zig-cache/bench/arm-interpreter/interval-final-states.log)

### Host CPU time by active guest routine on the original interrupt demo

Twelve fresh 3,000-frame boots per emulator sampled the host and guest PCs
together with a process CPU timer. The ROM matches the local symbolized
ELF build's accompanying GBA file by SHA-256. The probes used ordinary frame
execution, including redraw, with six sampling intervals and alternating
emulator order. There were 3,213 Zaza samples and 2,323 mGBA samples.
Times below multiply each emulator's sample fractions by its uninstrumented
median CPU time. They include device work while a guest PC is current.
Pipeline conventions can also place a sample beside the executing instruction.
Interpret the estimates at routine granularity.

| Active guest code | Zaza ms | mGBA ms | Difference ms |
| --- | ---: | ---: | ---: |
| Cartridge ARM IRQ wrapper | 268 | 162 | +106 |
| BIOS | 102 | 42 | +60 |
| Thumb IRQ callback | 104 | 84 | +20 |
| Label drawing | 341 | 310 | +31 |
| Glyph layout | 51 | 40 | +11 |
| Main and other | 0 | 14 | −14 |

The ARM wrapper and BIOS together account for about 166 ms of the 213 ms
difference. The redraw inner loop is a subset of label drawing. Its estimated
147 vs 102 ms does not explain most of the full-ROM difference. The wrapper
samples include ARM dispatch, register-list transfers, bus reads and writes.
[Guest and host attribution](../.zig-cache/bench/arm-interpreter/guesttime/attribution.log)

One prototype used an absolute bus-plus-internal cycle deadline during
ordinary ARM execution, publishing elapsed and deferred cycles on exits and
synchronized bus accesses. Nine rounds produced 3,469 FPS on the current
build, 3,460 on the prototype and 4,602 on mGBA. Median paired throughput
changed by +0.05%. Another prototype charged a multi-register IWRAM stack
transfer once, including sparse lists with banked LR. Both passed all 243
tests. [Clock experiment](../.zig-cache/bench/arm-interpreter/scalarclock.log) ·
[Stack transfer timings](../.zig-cache/bench/arm-interpreter/armstack.log)

The retained ARM implementation uses the existing contiguous-register path
first. For remaining eligible SP-based transfers in IWRAM it selects the bank
once and charges all data beats together. The register list still reads or
writes the active CPU bank, including IRQ and FIQ registers. Transfers across
a physical mirror boundary or with pending DMA use individual accesses.

| Original ROM, 3,000 frames from boot | Before FPS | After FPS | Median paired throughput change | Faster rounds |
| --- | ---: | ---: | ---: | ---: |
| ziggba interrupts | 3,480 | 3,591 | +3.27% | 10/10 |
| Van Helsing | 3,941 | 4,203 | +5.01% | 5/5 |
| Golden Sun | 3,655 | 3,671 | +1.01% | 4/5 |

mGBA ran the interrupt demo at 4,664 FPS in the same rotation. All 244 tests
passed, including a per-beat comparison across IRQ, FIQ and system banks and
IWRAM mirrors. All 65 serialized reference states matched on five ROMs.
[IRQ timings](../.zig-cache/bench/arm-interpreter/stack-ordered-irq.log) ·
[Van Helsing](../.zig-cache/bench/arm-interpreter/stack-ordered-van.log) ·
[Golden Sun](../.zig-cache/bench/arm-interpreter/stack-ordered-gold.log) ·
[State comparisons](../.zig-cache/bench/arm-interpreter/armstack-ordered-states.log)

### Parameterized IRQ execution across changing foreground contexts

At `7e15cdd`, an exact IRQ prefix depended on the incoming registers and
return address, even when the handler only saved those values to the stack.
The new frame-local cache learns up to two parameterized prefixes from live
execution when the interrupted PC changes. Its training pass follows supported
unconditional ARM instructions in immutable BIOS and cartridge code, tracking
which incoming registers are overwritten and which are saved. Replay writes
the interrupted program's actual registers into the saved stack slots, leaves
untouched registers and flags live, and applies the verified results for the
rest. A read or overwrite of a parameterized RAM slot ends the prefix. The
cache guards the pipeline, IRQ SP, bus inputs, RAM dependencies and remaining
time before the next device event. The exact-context cache continues to serve
recurring waits.

On the original 3,000-frame interrupt demo the new path replayed 595,333
prefixes covering 10,120,641 guest instructions. An instrumented build
executed 1,879 sampled hits from the same entry state with ordinary timed
instructions. Every comparison matched CPU, bus, elapsed time, next display
edge, pending DMA cycles and framebuffer. Separately, all 246 tests passed
and 65 serialized reference checkpoints matched across five ROMs with input
and restore. [Exit audit](../.zig-cache/bench/arm-interpreter/param-audit.log) ·
[Frame checkpoints](../.zig-cache/bench/arm-interpreter/param-final-states.log)

Fresh release processes rendered 3,000 frames from boot. The original IRQ
demo used ten order-rotated rounds with mGBA at 4,633 FPS. Zaza reached
86.6% of mGBA and closed about 46% of the previous CPU-time gap.
Other titles used five paired rounds.

| ROM | Previous FPS | Parameterized IRQ FPS | Median paired change |
| --- | ---: | ---: | ---: |
| Original interrupts | 3,594 | 4,012 | +11.45% |
| Van Helsing | 4,047 | 3,975 | −3.12% |
| Advance Wars 2 | 4,324 | 4,215 | +0.63% |
| Golden Sun | 3,709 | 3,715 | +0.15% |
| Shrek video | 6,535 | 6,520 | −0.61% |

The IRQ demo improved in all ten rounds. Van Helsing had zero parameterized
hits in its first 3,000 frames. An eight-pair repeat measured −0.94% there.
The original IRQ demo reused 17 instructions per hit; the next guest
instruction reads SPSR. Extending parameter tracking to saved status and
bank changes would carry the execution model farther into this handler.
[IRQ timings](../.zig-cache/bench/arm-interpreter/param-final-irq.log) ·
[Van Helsing repeat](../.zig-cache/bench/arm-interpreter/param-confirm-van.log)

### Linked native blocks in BIOS and cartridge ROM

At `b6e919a`, an opt-in AArch64 backend discovers ARM and Thumb blocks from
live code. Each compiled block can tail-jump to two learned successors,
including targets in the other ISA. Entry validates the prefetched words,
and the first visit each frame checks the backing bytes. The native arithmetic
prefix keeps guest registers in host registers. Thumb SP-relative loads
require aligned, backed IWRAM. An ordinary trailing instruction uses its
existing timed handler. Grouped cartridge fetches currently require Game Pak
prefetch to be off. [Block compilation and links](../src/core/jit/blocks.zig) ·
[Lowering and timing](../src/core/jit/groups.zig)

The original ziggba interrupt ROM ran from boot for 3,000 software-rendered
frames with emibios and no input. FPS is frames per second of whole-process
CPU time. An unrestricted prototype calling a predecoded handler for every
instruction reached 2,131 FPS, and directly lowering arithmetic prefixes
raised that to 2,428. Stock ran at 3,890 and mGBA at 4,559 in the same
three-round pilot. A mixed-block counter run through frame 2,999 recorded
27.60 million direct successor hits, 29.10 million directly lowered guest
instructions and 89.51 million guest instructions in timed helpers. The
links worked, but three quarters of the instructions in those blocks still
called the interpreter. [Pilot timings](../.zig-cache/bench/arm-interpreter/block-pilot.log)

Selective entry compiles arithmetic prefixes and uses branches to connect
them. Keeping branch-only loops with the interpreter recovered the bulk of
the first candidate's regression on ziggba swiDemo, from 3,411 to 49,147 FPS
in separate sweeps. On the IRQ ROM this policy ran only 6,467 instructions
in native arithmetic groups and followed 21 direct successors through frame
2,999. A scratch variant also tried entering on the first taken backward
branch inside the Thumb stream after idle detection. It ran 957,593 native
arithmetic instructions and followed 48,203 direct successors. In six rotated
rounds stock reached 3,980 FPS, the selective backend 4,024, the back-edge
variant 3,885, and mGBA 4,528. [Back-edge timings](../.zig-cache/bench/arm-interpreter/block-edge-irq.log)

Giving the Thumb idle detector the first pass before probing backward branches
recovered most of a large helloWorld regression. In seven fresh
rotations, stock reached 12,251 FPS, JIT-first entry 5,977, and polling-first
entry 11,916. The retained polling-first backend retired 953,404 guest
instructions in native groups on the original IRQ ROM through frame 2,999.
It invoked 311,834 trailing instruction handlers and followed 47,203 direct
successors. [Idle-loop comparison](../.zig-cache/bench/arm-interpreter/block-ordered-hello.log) ·
[Retained backend counters](../.zig-cache/bench/arm-interpreter/block-retained-counts.log)

The backend stays opt-in. The IRQ comparison below used nine
order-rotated runs per engine. The five commercial controls used five
runs each. All used separate temporary cartridge copies and the same
3,000-frame budget.

| ROM | Default Zaza FPS | Linked blocks FPS | mGBA FPS |
| --- | ---: | ---: | ---: |
| ziggba interrupts | 3,925 | 3,924 | 4,592 |
| Van Helsing | 4,326 | 4,340 | 6,752 |
| Advance Wars 2 | 4,481 | 4,492 | 4,789 |
| Golden Sun | 3,769 | 3,753 | 3,933 |
| Shrek video | 6,697 | 6,655 | 6,271 |
| LeafGreen | 3,561 | 3,574 | 3,538 |

Across all 32 local ziggba ROMs (three rounds per title), the default build
beat mGBA on 25 and the linked build on 24. The median per-title throughput
change against default was -1.1%. The largest loss was hello, from
53,090 to 49,012 FPS. Some commercial profiles bypass the optional backend.
[IRQ comparison](../.zig-cache/bench/arm-interpreter/block-retained-irq.log) ·
[All ziggba results](../.zig-cache/bench/arm-interpreter/block-retained-corpus.log) ·
[Commercial controls](../.zig-cache/bench/arm-interpreter/block-retained-games.log)

All 65 serialized reference states matched across interrupts, Van Helsing,
Advance Wars 2, Golden Sun and Shrek, including keypad input and restoring a
checkpoint. Differential tests also exercise device boundaries, stale pipeline
words, cartridge replacement and ARM BIOS to Thumb ROM exchanges. The Linux
ARM64 backend and x86-64 interpreter fallback both cross-compiled. Execution and throughput tests used macOS ARM64.
[Frame comparisons](../.zig-cache/bench/arm-interpreter/block-ordered-states.log)

A region compiler could keep guest registers and flags in host registers
across both arms of a branch. Today's block exit writes them back before
checking the successor and the next group reloads them. The redraw loop
provides a concrete first region for that experiment. Compare complete-loop
and full-ROM throughput against the default build before expanding coverage.

### Compiling Thumb loops and replaying live IRQ status

Starting from `d26036c`, an ARM64 region compiler kept guest registers and
flags in host registers across a conditional backward branch. It learned
arithmetic loops from their instructions and charged each exit its guest
cycles. On the redraw-enabled interrupts ROM, 502,380 native calls executed
5,958,812 guest instructions but took only 576,497 backward branches.
Sampled exits agreed with ordinary execution on registers, flags, successor
and cycles. Looking for a region once per execution interval gave the best
full-ROM result, 3,875 FPS against 3,950 for the default build and 4,673 for
mGBA over ten rounds. The compiler remains a local experiment. A future
attempt should measure how many times the proposed region actually repeats
per native call before implementing its backend.
[Region timings](../.zig-cache/bench/arm-interpreter/region-final-irq.log)

Two independent changes helped the same workload in ordinary execution.
The shared ARM/Thumb arithmetic helper on ARM64 obtains the guest flags
from host NZCV. Other hosts use the existing wide addition. The IRQ replay
cache now evaluates reads of CPSR and SPSR and immediate masks against the
current interrupt. Stack saves retain the expression that was live at the
push, even if the guest later overwrites that register. The recorded memory
effects omit stack words that replay already supplies. Neither change
depends on the installed ROM or a guest address.
[Arithmetic](../src/core/cpu.zig) · [IRQ parameter tracking](../src/core/irq_parameters.zig)

Median FPS below uses 3,000 frames from boot on macOS ARM64 with software
video, no input, and whole-process CPU time. Run order rotated across engines.
The interrupt comparison used eleven rounds and the commercial games used five.

| ROM | Previous default | Updated default | mGBA |
| --- | ---: | ---: | ---: |
| ziggba interrupts | 3,935 | 4,152 | 4,607 |
| Van Helsing | 4,202 | 4,230 | 6,608 |
| Advance Wars 2 | 4,373 | 4,350 | 4,681 |
| Golden Sun | 3,688 | 3,678 | 3,828 |
| Shrek video | 6,521 | 6,551 | 6,081 |
| LeafGreen | 3,473 | 3,477 | 3,451 |

The updated build won ten of eleven paired interrupt runs. Each commercial
control moved less than 1%. All 65 serialized state comparisons matched,
including keypad input and restoring checkpoints. The x86-64 Linux CLI
cross-compiled with the portable arithmetic path.
[Interrupt timings](../.zig-cache/bench/arm-interpreter/region-retained-irq.log) ·
[Commercial controls](../.zig-cache/bench/arm-interpreter/region-retained-games.log) ·
[State comparisons](../.zig-cache/bench/arm-interpreter/region-retained-states.log)

Across the 32 ziggba programs, the median per-title change was −1.2% in the
three-round sweep. The previous build beat mGBA on 25 and the updated build
on 24. The title that crossed below mGBA, soundDemo, was back above it on a
nine-round repeat (6,659 → 6,643 FPS, mGBA 6,558). The charBlock slowdown
repeated (18,680 → 18,007 FPS, −3.6%). A separate nine-round test measured
18,292 FPS for stock, 18,136 with host flags alone, 18,530 with IRQ changes
alone and 17,593 with both. Those results establish a tradeoff for the
combined build. They do not isolate a single operation as its cause.
[Corpus](../.zig-cache/bench/arm-interpreter/region-retained-corpus.log) ·
[charBlock repeat](../.zig-cache/bench/arm-interpreter/region-check-charBlock.log) ·
[charBlock variants](../.zig-cache/bench/arm-interpreter/region-check-charBlock-split.log) ·
[soundDemo repeat](../.zig-cache/bench/arm-interpreter/region-check-soundDemo.log)

### Carrying a live RAM update through IRQ replay

At `901a040`, Van Helsing frequently interrupted the BIOS wait loop with the
same return address and CPU state. Its Thumb HBlank callback incremented a RAM
word. The changed word invalidated the exact replay entry, so the interpreter
ran the callback and ARM return again. Earlier sampling identified where the
two paths converged. [Earlier handoff measurements](#van-helsing-after-shared-irq-replay)

The IRQ recorder now recognizes an aligned full-word load, immediate addition
and store to the same physical RAM word in Thumb cartridge code. It checks that
the loaded and added values are overwritten before either can influence another
store, address or branch. Any other access to the word disqualifies the update,
including code fetches and mirrored addresses. Replay reads the live word and
checks all four arithmetic flags before applying any effect. A change in flags,
an imminent device event or a failed dependency check returns control to the
existing execution paths. The code has no cartridge identifiers or guest PC
constants. [Live-word analysis](../src/core/irq_word_update.zig) ·
[Replay admission](../src/core/irq_replay.zig)

In frames 2,701–2,800, 18,100 accepted live updates each covered 76 guest
instructions, or 1,375,600 instructions in 100 frames. The first prototype
raised fresh-boot throughput from 4,245 to 6,442 FPS in nine rotated runs,
against 6,621 for mGBA. Compiling work RAM locations to offsets within the
current machine also removed repeated address-region checks on replay. The
offsets retain mirror aliasing and remain valid when a machine is copied.
[Counter run](../.zig-cache/bench/arm-interpreter/live-audit.log) ·
[First timing](../.zig-cache/bench/arm-interpreter/live-word-van.log) ·
[Offset experiment](../.zig-cache/bench/arm-interpreter/live-offset-van.log)

A separate seven-round run measured 100-frame windows with process CPU
counters. In frames 701–800, the previous default, live-word build with
offsets and mGBA took 28.25, 18.24 and 16.74 ms. In frames 2,701–2,800 the
same builds took 23.77, 14.58 and 14.48 ms. Four host profiles per core and
window attributed about 3.94 ms to Zaza display rendering versus 2.13 ms
to mGBA in the early window. Late-window display costs were below 0.1 ms in
both. The previously observed pixel differences on frames 701–763 matter
when comparing early rendering work. In both windows, Zaza's BIOS wait code
still cost about 1 ms more per 100 frames than mGBA's.
[All 30 windows](../.zig-cache/bench/arm-interpreter/live-windows.log) ·
[Host samples](../.zig-cache/bench/arm-interpreter/live-profile/profile.log)

For the final fresh-boot comparison, each engine ran 3,000 frames with the
same emibios, software video and no input. Twelve rounds rotated the order
of the previous default, updated default, an experimental contiguous-memory
guard and mGBA. Median whole-process CPU throughput was 4,278, 6,667, 6,694
and 6,674 FPS respectively. The updated default beat the previous default in
all twelve rounds (+55.7% median paired throughput) and beat mGBA in seven.
The grouped guard added only 0.3% in the paired comparison and remains a
local experiment. [Fresh-boot timings](../.zig-cache/bench/arm-interpreter/live-final-van.log)

All 65 full-state comparisons with the reference runner matched across five
ROMs. A separate comparison against the preceding default checked every
command boundary around frames 701–800 and 2,701–2,800, including keypad
changes and replay after a restore. All 236 checks matched. The machine-level
test also compares CPU state, bus state and elapsed cycles with ordinary
execution at signed overflow, unsigned wraparound, unaligned loads,
mirrored writes and uses of a changing register.
[Five-ROM comparison](../.zig-cache/bench/arm-interpreter/live-final-states.log) ·
[Van Helsing windows and restores](../.zig-cache/bench/arm-interpreter/live-verify.log)

A five-round repeat during the commercial controls measured 4,265 → 6,678 FPS
on Van Helsing, with mGBA at 6,581. Advance Wars 2, Golden Sun, Shrek video
and LeafGreen all moved less than 0.3% relative to the previous default.
The seven-round ziggba interrupts control measured 4,069 → 4,068 FPS,
with mGBA at 4,512. The next Van Helsing investigation is the early display
difference. Compare the first differing scanline and the compositor path
that produces it in frames 701–763.
[Commercial controls](../.zig-cache/bench/arm-interpreter/live-controls.log) ·
[Interrupt control](../.zig-cache/bench/arm-interpreter/live-control-interrupts.log)

A CLI feature for future profiling would be a session command that exports
the current native state. It would let a stock executable supply the same
per-command evidence as the local diagnostic build.

### ziggba corpus after live-word IRQ replay

At `abc446b`, the default ARM64 build beat mGBA on 25 of 32 ROMs over
3,000 frames from boot. None used the live-word IRQ update. The two busiest
JIT workloads, audio and soundDemo, averaged 1.00 and 1.25 guest instructions
per generated call. Five static demos ran at 71.6–72.5% of mGBA. In the last
frame of imageAsset, Zaza re-entered its Thumb instruction stream for 455
branches crossing a device edge while the guest remained at the same PC.
Measure whether retiring that last branch inside the idle-loop path improves
the group while preserving device timing. [Full corpus, controls and host profiles](./ziggba-profile-abc446b.md)

### Retiring Thumb idle branches across quiet scanlines

On five static ziggba demos the detector already recognized a cartridge Thumb
branch back to itself. On `imageAsset`, retiring the branch that crosses each
device deadline inside the polling runner raised throughput from 55,236 to
67,234 FPS in a six-round pilot. The larger gain came from advancing the
clock once across quiet scanlines. The CPU still pays for each branch fetch,
and the renderer still visits each line. The scheduler can resume on the
same instruction boundary for an IRQ or DMA transfer. Loops that read RAM or
display status continue to recheck their operands.
[Four-way pilot](../.zig-cache/bench/ziggba-abc446b/quiet-pilot.jsonl)

Six order-rotated runs per ROM compared the default ReleaseFast ARM64 build
at `abc446b`, the change, and mGBA with idle detection enabled. Each ran
3,000 frames from boot with software rendering, no input and the same BIOS.
Figures are median whole-process CPU FPS. Zaza went from beating mGBA on
25 of 32 ROMs to beating it on 31. All 32 reached at least 90%.
Summing median CPU time for the same 96,000 frames gave 5.185 seconds before,
4.880 after and 10.949 for mGBA. [All 32 ROMs](../.zig-cache/bench/ziggba-abc446b/idle-corpus.jsonl)

| ROM | Zaza before | Zaza after | mGBA |
| --- | ---: | ---: | ---: |
| first | 55,814 | 222,982 | 77,248 |
| hello | 55,206 | 218,667 | 77,938 |
| debugPrint | 55,412 | 218,214 | 77,044 |
| imageAsset | 55,431 | 216,357 | 77,105 |
| swiDemo | 53,966 | 199,534 | 75,391 |
| audioSmoke | 36,106 | 56,542 | 43,373 |
| interrupts | 4,255 | 4,418 | 4,724 |

Across all 32 ROMs, serialized state matched the prior build byte for byte at
frames 1, 10, 17, 100 and 3,000, including a button press and checkpoint
restore. A separate 180-frame replay of imageAsset, audioSmoke and interrupts
produced identical framebuffer and stereo WAV files. Timing tests compare a
conditional self-branch across quiet scanlines and timer IRQ entry against
individual instructions, and an unconditional self-branch across HBlank DMA
and IRQ entry with two cartridge wait configurations.
[State comparisons](../.zig-cache/bench/ziggba-abc446b/idle-states.log) ·
[Framebuffer and audio hashes](../.zig-cache/bench/ziggba-abc446b/idle-outputs.log)

In six paired runs per commercial ROM, median throughput changes were
within about 0.1%. Van Helsing reached 6,732 FPS against mGBA's 6,745, Golden Sun
3,765 against 3,904, and The Ant Bully 2,790 against 3,929. The Ant Bully
waits on a word in external work RAM. For its frames 101–200, count how
many display boundaries return to the polling runner while the watched word
is unchanged, and how many actually run DMA or deliver an IRQ. That measures
how many scheduler returns a similar optimization could remove.
[Commercial controls](../.zig-cache/bench/ziggba-abc446b/idle-controls.jsonl)

### The Ant Bully after quiet-scanline idle batching

At `b2d2919`, the USA ROM (SHA-256
`4f52192abda8957a85cac09e6c94d359a58b620959a7f31e6002f57662aaa274`)
booted with emibios and no input. Twelve runs per configuration rotated the
default ARM64 CLI, a scratch RAM-polling build, a build with the IWRAM JIT
compiled out, and mGBA Release with idle detection. Both cores rendered in
software. Each value is the median process CPU time in milliseconds for the
specified window. The 2–3,000 total excludes startup and frame one.
[Per-run timings](../.zig-cache/bench/ant-b2d2919/trial-slices.json) ·
[All 100-frame windows](../.zig-cache/bench/ant-b2d2919/paired.log)

| Frames from boot | Zaza default | Batch RAM polls | IWRAM JIT off | mGBA |
| --- | ---: | ---: | ---: | ---: |
| 101–200 | 19.40 | 18.72 | 18.55 | 11.19 |
| 501–600 | 20.56 | 19.62 | 19.39 | 11.53 |
| 1,401–1,500 | 49.89 | 49.25 | 47.41 | 33.90 |
| 2–3,000 | 1,098.07 | 1,074.84 | 1,051.02 | 754.90 |

**The RAM polling opportunity.** In frames 101–200, 37,155 scheduler batches
started in the four-instruction loop at `0x08044088–0x0804408E` and crossed a
display edge. The word at `0x0201146C` stayed unchanged across all of them.
None ran DMA. Of those batches, 114 ended with an unmasked IRQ ready for the
CPU, and 37,041 ended back in the loop with no ready IRQ, DMA, timer overflow,
serial completion or word change. Across the entire window the CPU entered
an IRQ from this loop 200 times, and the watched word changed across 200
batches elsewhere. The ordinary polling cache already accounted for 4.74
million guest instructions across 56,389 hits. [Per-window device and loop counts](../.zig-cache/bench/ant-b2d2919/counts.log)

The scratch runner extended verified RAM-only iterations up to the next
enabled display interrupt, timer, serial, capture or frame boundary, subject
to the instruction budget and DMA guards. In all twelve pairs it saved CPU
time in frames 101–200 and across the full opening. It recovered about
0.67 ms of the early 8.21 ms gap, with a median paired throughput gain of
3.7% early and 2.0% overall. All 82 native-state checkpoints matched the
default, including every second frame from 102 through 200. Cross-core
framebuffers matched at GBA color precision at frames 200 and 1,500. The
previously recorded frame-1,600 mismatch persisted at 7,049 pixels.
[State comparison](../.zig-cache/bench/ant-b2d2919/states.log) ·
[Cross-core pixels at 30 checkpoints](../.zig-cache/bench/ant-b2d2919/pixels.log)

**Writable ARM code.** Batches starting at `0x03006400–0x030067FF` took
an estimated 7.85 ms in frames 101–200, versus 4.17 ms for batches starting
in the wait loop. These wall-clock estimates sample one in sixteen batches
and include device and rendering work within the batch. In the same window
eight nearby entry points accounted for 688 JIT publications. At each entry
the guest alternated the condition on an ARM branch between MI and PL,
producing two distinct instruction sequences, each published 43 times. Four
entries never completed a JIT block and four completed about 13,600 each.
All JIT discovery and publication combined took 0.12 ms in this window and
0.43 ms in frames 1,401–1,500, measured directly in five diagnostic runs.
Signal-based host samples frequently landed inside discovery or its copy
routine and overrepresented their cost. [JIT counts](../.zig-cache/bench/ant-b2d2919/jit-summary.log) ·
[Guest instruction variants and timing buckets](../.zig-cache/bench/ant-b2d2919/clock-1.log) ·
[Host stacks in both cores](../.zig-cache/bench/ant-b2d2919/stacks.log)

Eight order-rotated runs used a single diagnostic executable with selectable
JIT entry points. Bypassing the four entries that never completed a block
saved a median paired 0.65 ms early. Bypassing all eight saved 0.89 ms
early and 1.91 ms in frames 1,401–1,500. Bypassing the whole IWRAM JIT in
that executable saved 0.86 and 2.21 ms respectively. The cost of attempting
and executing these short blocks matters more here than compiling the two
versions of each block. [Same-binary timings](../.zig-cache/bench/ant-b2d2919/select-slices.json)

A separate six-run comparison disabled pixel drawing in each core. In
frames 1,401–1,500 drawing cost 12.98 ms in Zaza and 13.08 ms in mGBA
(median paired differences). With drawing disabled the gap was 15.61 ms,
versus 15.49 ms with it enabled. The larger absolute gap persists in CPU
and device execution. The scratch Zaza control retains scanline timing and
OAM latching. mGBA used its headless perf runner's `-N` option.
[Drawing controls](../.zig-cache/bench/ant-b2d2919/draw-slices.json)

The four unproductive blocks start with `LDRB Rd, [r1, r4, ASR #11]`. Their
native load helper declined 54,216 attempts in frames 101–200 and 122,816
in frames 1,401–1,500. Every declined address was in Game Pak region
`0x08`. The interpreter's existing unsigned ROM-byte shortcut accepts an
immediate offset. The next experiment is a shared path for register-offset
byte loads from backed cartridge ROM during IWRAM execution. Reuse the
existing Game Pak timing and mapping checks, then compare interpreter-only
and JIT-enabled builds on the same two windows. The current measurements
establish the fallback frequency and the cost of probing blocks. The
throughput gain from supporting the loads is still open.
[Load refusals by PC and memory region](../.zig-cache/bench/ant-b2d2919/rejects.log) ·
[Mapped ROM byte loads](../src/core/arm.zig)

### Shifted cartridge byte reads in The Ant Bully

Starting from `b2d2919`, the mapped ARM interpreter and IWRAM JIT can
complete a pre-indexed unsigned byte load from backed Game Pak ROM using
a shifted register offset. Both use the existing transfer decoder, mapping
checks and wait-state cost. The four translated entries that previously
failed at their leading load completed 53,524 times in frames 101–200 and
121,260 times in frames 1,401–1,500. [ARM byte loads](../src/core/arm.zig) ·
[Block completions](../.zig-cache/bench/ant-offset/jit.log)

Twelve order-rotated fresh boots per build used the same ROM, BIOS,
no-input session and software rendering as the preceding profile. Times
are median process CPU milliseconds. The interpreter-change column keeps
the default IWRAM JIT enabled with its original load helper.

| Frames | Previous default | Interpreter change | Both changes | mGBA |
| --- | ---: | ---: | ---: | ---: |
| 2–100 | 37.31 | 36.31 | 35.48 | 22.28 |
| 101–200 | 19.01 | 17.03 | 16.14 | 11.03 |
| 1,401–1,500 | 48.85 | 46.01 | 44.50 | 33.52 |
| 2–3,000 | 1,071.00 | 1,003.29 | 967.88 | 744.57 |

The combined change improved throughput in all twelve pairs in the two
profiled windows and across the opening. Median paired gains were 18.2%,
9.9% and 10.6%, respectively. With the JIT compiled out in both builds,
the interpreter change alone gained 9.6%, 5.5% and 5.8%. Across frames
2–3,000 the retained change closed 32% of the CPU-time gap to mGBA. The
largest remaining difference was in frames 2–100 at 13.19 ms, where Zaza
reached 62.8% of mGBA. Compare guest routines and device work during that
startup window before extending the load path further.
[Raw paired timings](../.zig-cache/bench/ant-offset/timings.json)

Both the JIT and interpreter-only variants matched the old default at all
82 serialized state checkpoints. Eight paired 3,000-frame controls measured
throughput changes of −0.7% on Van Helsing, −0.6% on Golden Sun, −0.1% on
The Minish Cap, +1.4% on ziggba audio and +0.3% on ziggba interrupts.
[State comparisons](../.zig-cache/bench/ant-offset/states.log) ·
[Control timings](../.zig-cache/bench/ant-offset/controls.jsonl)

### The Ant Bully initializes EEPROM in frames 10–40

With the shifted cartridge-byte change above, frames 10–40 accounted for
10.56 ms of the 13.42 ms CPU-time gap over frames 2–100 (79%). Twenty
order-rotated fresh boots per condition used the USA ROM, emibios, empty
save memory, software video and no input. Both cores recorded process CPU
time at frame boundaries inside the runner. Each row is a window median.
Frame one and process startup are excluded. [Per-frame timings](../.zig-cache/bench/ant-boot/timings.json) ·
[Window summary](../.zig-cache/bench/ant-boot/summary.log)

| Frames from boot | Zaza CPU ms | mGBA CPU ms | Gap ms |
| --- | ---: | ---: | ---: |
| 2–9 | 3.15 | 2.94 | 0.22 |
| 10–40 | 19.59 | 9.04 | 10.56 |
| 41–100 | 13.63 | 10.90 | 2.73 |
| 2–100 | 36.37 | 22.95 | 13.42 |

In frames 10–40 both cores ran a Thumb save routine in cartridge ROM.
It reads VCOUNT at `0x08058140`, saves the halfword on the guest stack,
compares it to the previous line, and tests the EEPROM ready bit at
`0x080581C4`. Across 45 separately sampled boots the `0x08058100` page
accounted for 3,801 of 3,850 Zaza CPU/bus samples and 1,848 of 1,881 in
mGBA. Disabling pixel drawing left a 10.48 ms gap in these frames. mGBA
with idle detection disabled took 8.88 ms. The two framebuffers agreed at
GBA color precision on every frame from 10 through 100. Frames 1–9
differed and the cause is open. [Guest disassembly](../.zig-cache/bench/ant-boot/routine.asm) ·
[Host stacks and guest PCs](../.zig-cache/bench/ant-boot/stacks.log) ·
[Per-frame pixel comparisons](../.zig-cache/bench/ant-boot/pixels.log)

Zaza completed 50 EEPROM writes during frames 10–40. The VCOUNT instruction
fell back to timed execution 124,445 times and the ready-bit instruction
68,075 times. Both reads cleared the CPU batch deadline on each fallback
with time still left before the scheduled device event. mGBA executed the
same two loads 128,189 and 74,791 times. With the same initialized 512-byte
save copied into both cores, Zaza performed zero EEPROM writes in this
window, and the two cores took 8.00 and 6.81 ms. Initializing the save
changes what the game executes on the next boot.
[Access and write counts](../.zig-cache/bench/ant-boot/counts.log) ·
[Initialized-save control](../.zig-cache/bench/ant-boot/controls.json)

A scratch Zaza executable kept the existing CPU deadline after selected
timed CPU halfword reads. It still flushed deferred device time and sampled
the live register or cartridge state. In 24 order-rotated runs with blank
save memory, frames 10–40 took 19.38 ms with the ordinary behavior, 17.63 ms
when preserving the deadline for VCOUNT, 17.32 ms for EEPROM ready reads,
and 15.55 ms for both. The combined option improved all 24 pairs. Median
paired throughput rose 24.7% in those frames and 12.0% over frames 2–100.
Each option matched the current build's serialized machine state at all 100
frame boundaries. The experiment stayed in the benchmark cache. The next
change to test in the shared scheduler is retaining the deadline for these
two reads, with instruction-level checks at a VCOUNT transition, EEPROM
write completion, pending DMA and IRQ entry. EEPROM serial transfers through
DMA need their existing bit-shift behavior. [Timing controls](../.zig-cache/bench/ant-boot/controls.json) ·
[State comparisons](../.zig-cache/bench/ant-boot/states.log)

### Keep the CPU deadline across VCOUNT and EEPROM ready reads

The shared bus now advances deferred device time before a timed CPU halfword
read of VCOUNT or the cartridge's EEPROM ready bit. Both reads sample live
state. Instruction retirement checks the existing device deadline, so a
read that crosses HBlank still yields to DMA and IRQ delivery. An observed
read still ends the batch. The RTC minute interrupt also keeps the original
batch boundary because the CPU deadline does not include that alarm.
[Bus synchronization](../src/core/bus.zig) · [Instruction tests](../src/core/machine.zig)

Twelve order-rotated fresh boots on ARM64 macOS compared default ReleaseFast
builds before and after the bus change with mGBA using idle detection. Each
ran The Ant Bully (USA) with emibios, blank save memory, software video and
no input. Times are median process CPU milliseconds. Zaza was measured at
session step boundaries. mGBA was measured inside the frame loop.

| Frames from boot | Previous Zaza | New Zaza | mGBA | Paired Zaza throughput change |
| --- | ---: | ---: | ---: | ---: |
| 10–40 | 19.08 | 15.53 | 8.89 | +23.0% |
| 2–100 | 35.45 | 31.75 | 22.45 | +11.7% |
| 1,401–1,500 | 44.44 | 44.49 | 33.30 | −0.2% |

All twelve pairs improved in frames 10–40 and 2–100. Across frames 2–3,000
Zaza went from 970.36 to 966.70 ms (+0.4% paired throughput). Serialized
states matched the previous build at every frame through 100 and every
hundredth frame thereafter through 3,000, for 129 comparisons. The largest
remaining 100-frame gap was 11.19 ms in frames 1,401–1,500. The next profile
should identify which guest routines account for that gap now that shifted
cartridge byte loads can complete in the JIT.
[Window timings](../.zig-cache/bench/ant-deadline/windows.log) ·
[State comparisons](../.zig-cache/bench/ant-deadline/states.log)

Eight alternating-order pairs per control measured process CPU time for
3,000 frames from boot, including startup. Median paired throughput changed
by +0.4% for Van Helsing, −0.1% for Golden Sun, +0.7% for The Minish Cap,
+0.5% for ziggba interrupts and +0.1% for ziggba audio.
[Control timings](../.zig-cache/bench/ant-deadline/controls.json)

### Guest audio mixing and Thumb execution in The Ant Bully, frames 1,401–1,500

At `d128d54`, Zaza took 44.42 ms and mGBA took 33.37 ms for these 100
frames. The deficit ran from 1.01 to 1.22 ms per ten-frame window. Both cores
produced identical pixels at GBA color precision on all 100 frames. Twelve
order-rotated fresh boots per condition used the USA ROM, emibios, empty
save memory and no input on ARM64 macOS. Timings are median process CPU
milliseconds with sampling disabled. With pixel drawing disabled, Zaza took
31.37 ms and mGBA 20.23 ms. This left an 11.14 ms gap against 11.05 ms
with software drawing enabled. [Frame timings](../.zig-cache/bench/ant-late/deciles.log) ·
[Framebuffer comparisons](../.zig-cache/bench/ant-late/pixels.log)

Both cores called the game's ARM sample mixer at `0x03006658` 516 times.
It reads four cartridge bytes per inner iteration, scales them, adds them
to the output buffer and writes two words back. Separate diagnostic builds
timed the guest's entry stack save through its final stack restore. All
entries had matching exits. Times below are inclusive wall milliseconds
summed over the window, then medianed across twelve runs.

| Guest routine | Calls per core | Zaza ms | mGBA ms | Difference ms |
| --- | ---: | ---: | ---: | ---: |
| Sample mixing at `0x03006658` | 516 | 5.19 | 3.00 | 2.19 |
| Output conversion at `0x030064C4` | 100 | 0.79 | 0.63 | 0.16 |

The adjacent routine at `0x030065E4` received zero calls. Disabling drawing
changed the inner mixer's timing by less than 0.01 ms in each core.
[Routine timings and call counts](../.zig-cache/bench/ant-late/span-results.log) ·
[Guest disassembly](../.zig-cache/bench/ant-late/mixer.asm)

Thumb code in internal work RAM had the largest sampled CPU/bus difference.
Across 32 separately sampled boots per core it accounted for 1,117 of
7,001 Zaza samples and 555 of 5,290 mGBA samples. Weighting those fractions
by each core's unsampled window time gives approximately 7.09 and 3.50 ms.
Zaza's mapped Thumb runner handed 339,687 instructions to timed execution.
Of those, 200,493 occurred in one guest function at
`0x03002EB8–0x0300311E`. Its inner paths repeatedly load words and
halfwords, access stack slots, and combine register values.
[Host stacks and guest PCs](../.zig-cache/bench/ant-late/areas.log) ·
[Thumb disassembly](../.zig-cache/bench/ant-late/thumb.asm) ·
[Handoffs by instruction family](../.zig-cache/bench/ant-late/exits-0.log)

A scratch build selected two changes at frame 1,401. The first lets the
IWRAM Thumb runner complete word, halfword, register-offset and stack
transfers backed by work RAM. The second lets it complete register ALU
operations and high-register arithmetic, comparisons and moves with ordinary
register operands. Both respect the remaining cycle budget. Sixteen
order-rotated fresh boots per setting used the same executable.

| IWRAM Thumb operations added | Timed fallbacks | Window CPU ms | Paired throughput gain |
| --- | ---: | ---: | ---: |
| Control | 339,687 | 45.00 | — |
| Work RAM transfers | 210,913 | 43.60 | +3.2% |
| Register operations | 228,480 | 43.86 | +2.6% |
| Both | 99,706 | 42.63 | +5.6% |

The combined setting saved a median paired 2.38 ms and improved all 16
pairs. All four settings matched the current build's serialized state at
frame 1,400 and every frame through 1,500. The next implementation should
reuse the existing transfer and ALU logic in the shared mapped Thumb runner,
check writable-code fetches and instruction timing at device boundaries,
then measure a production build on other ROMs. The ARM mixer is a separate
target for the remaining gap. [Paired timings](../.zig-cache/bench/ant-late/alu-time.log) ·
[State comparisons](../.zig-cache/bench/ant-late/alu-states.log)

### Work RAM transfers and register operations in the shared IWRAM Thumb runner

The production interpreter now uses the transfer decoder and register ALU
from ordinary Thumb execution when running from internal work RAM. It uses
the stream's current PC for literal loads and fetches lookahead before a
store can overwrite an upcoming instruction. Each shift, multiply and
memory operation must fit in the remaining cycle budget. High-register
operations that use PC return to timed execution. [Thumb runner](../src/core/thumb.zig)

Twelve order-rotated fresh boots per executable compared the default ARM64
macOS ReleaseFast build against `d128d54` and mGBA with idle detection.
The Ant Bully (USA) used emibios, empty save memory, software rendering
and no input. Times are median process CPU milliseconds. The throughput
column gives the median paired change between Zaza builds.

| Frames from boot | Previous Zaza | New Zaza | mGBA | Zaza throughput change |
| --- | ---: | ---: | ---: | ---: |
| 10–40 | 15.53 | 15.65 | 8.87 | −0.4% |
| 1,401–1,500 | 44.93 | 42.72 | 33.35 | +5.1% |
| 2–3,000 | 968.69 | 934.19 | 742.81 | +3.9% |

Both the target window and the full opening improved in all twelve pairs.
The change saved a median paired 2.17 ms in frames 1,401–1,500 and
36.69 ms in frames 2–3,000. All 228 serialized checkpoints matched the
previous build, including each frame through 100 and each frame from 1,400
through 1,500. An instruction-level regression test moves HBlank DMA across
41 cycle positions while guest code patches a prefetched instruction and
uses banked registers, a PC-relative literal, stack slots and an unaligned
signed load. All 257 tests passed with linked blocks enabled.
[Window timings](../.zig-cache/bench/ant-iwram-thumb/windows.log) ·
[State comparisons](../.zig-cache/bench/ant-iwram-thumb/states.log) ·
[Instruction test](../src/core/machine.zig)

Eight alternating pairs per control measured 3,000 frames from boot,
including process startup. Median paired throughput changed by +0.16% for
Van Helsing, +0.10% for Golden Sun, +0.36% for The Minish Cap, −0.13% for
Donkey Kong Country, +0.16% for ziggba interrupts and −0.04% for ziggba
audio. In the target scene, the next experiment is to count taken and
untaken conditional branches in the ARM mixer and measure the cost of
returning from a native block at each one. The IWRAM JIT ends a block at
either outcome. [Control timings](../.zig-cache/bench/ant-iwram-thumb/controls.json) ·
[Block discovery and execution](../src/core/jit/cache.zig)

### Where The Ant Bully spends the remaining opening gap

At `87541e0`, four conditional calls in the IWRAM sample mixer fell through
123,258 times and were taken 40 times in frames 1,401–1,500. A scratch JIT
continued directly into the next compiled block on fallthrough, including
its usual code and timing validation. Twelve alternating fresh boots using
the same executable gave a median paired throughput gain of 0.47% in that
window and 0.26% across frames 2–3,000. This measures the cost of returning
to the dispatcher between validated blocks. [Branch counts](../.zig-cache/bench/ant-branches/count.log) ·
[Paired timings](../.zig-cache/bench/ant-branches/chain.log)

Across the full opening, both emulators entered and returned from each
of the three guest mixer routines the same number of times. Eight fresh
boots per emulator timed the guest's entry stack save through its final
stack restore, with sampling disabled. These are inclusive wall milliseconds
for frames 2–3,000 on ARM64 macOS, with software rendering, emibios, a blank
save and no input. Zaza used the EEPROM-gated diagnostic build.

| Guest entry | Calls per core | Zaza ms | mGBA ms | Difference ms |
| --- | ---: | ---: | ---: | ---: |
| `0x030064C4` | 2,956 | 22.96 | 18.45 | 4.51 |
| `0x030065E4` | 2,312 | 21.11 | 13.51 | 7.60 |
| `0x03006658` | 9,908 | 98.44 | 57.65 | 40.79 |

The middle routine received no calls in the earlier 100-frame profile.
The largest individual mixer cost across the opening remains the inner
routine at `0x03006658`. [Direct routine timings](../.zig-cache/bench/ant-branches/spans.log)

A separate ten sampled boots per core recorded 46,846 Zaza and 37,337
mGBA host stacks in frames 2–3,000. The four-instruction guest RAM wait
loop accounted for 3,093 Zaza CPU/bus samples and 12 mGBA samples.
Scaling by independently measured opening times gives roughly 61 ms and
0.2 ms. This category excludes recognized renderer, audio, DMA and clock
stacks even when the guest PC still points into the wait loop. The first
pass counted 92 mGBA timer/IRQ samples in that bucket. In the
same samples, drawing accounted for roughly 194 ms in Zaza and 217 ms in
mGBA. These estimates depend on stack classification. [Host stacks and guest PCs](../.zig-cache/bench/ant-branches/opening-profile.log) ·
[Wait-loop stack breakdown](../.zig-cache/bench/ant-branches/wait-profile.log)

Switching mGBA from `idleOptimization=detect` to `ignore` in the same binary
raised its median CPU time from 744.96 to 1,332.73 ms over frames 2–3,000.
In frames 101–200 it rose from 11.13 to 34.16 ms. Frames 10–40 took 8.86
and 8.74 ms respectively. Eight alternating runs per setting used fresh
boots. mGBA calls `GBAHalt` on a repeated visit to its detected loop. The
588 ms measures mGBA's own cost of interpreting waits. Zaza already skips
complete iterations. [mGBA on/off timings](../.zig-cache/bench/ant-branches/idle-cost.log) ·
[mGBA idle-loop handling](https://github.com/mgba-emu/mgba/blob/feeea8f5c2f53f3fc10e534b54c1b4f7366a42f2/src/gba/memory.c#L252-L260)

A scratch Zaza build also recorded the CPU, pipeline and cycle deltas after
each instruction of a verified RAM-only loop up to four instructions long.
A cache hit restored the precise instruction boundary where the next event
became due. This removes a return to the cartridge interpreter for a partial
iteration. Twelve alternating pairs using the same executable took 16.23
to 15.50 ms in frames 101–200 (+4.67%) and 931.80 to 913.11 ms over
frames 2–3,000 (+2.02%). All twelve full-opening pairs improved and all 228
serialized checkpoints matched stock. Six pairs on each of the six controls
ranged from −0.91% on Golden Sun to +1.37% on Van Helsing. This prototype
remains in the benchmark cache. [Paired timings](../.zig-cache/bench/ant-branches/phase.log) ·
[State checks](../.zig-cache/bench/ant-branches/phase-states.log) ·
[Control timings](../.zig-cache/bench/ant-branches/phase-controls.log)

To isolate the cost of continuing to execute the wait, a second diagnostic
put Zaza into its existing HALT path only on a verified RAM-poll hit at
`0x08044088–0x0804408E` with interrupts enabled. Eight alternating pairs
in the same binary took 16.00 to 13.84 ms in frames 101–200 (+15.58%) and
922.30 to 867.40 ms across frames 2–3,000 (+6.29%). All 33 sampled
framebuffers and all 1,645,711 captured stereo samples matched. Machine
state differed at 30 checkpoints. At frame 100 the normal CPU was at
`0x0804408A` and the sleeping version was at `0x08044088`. The address
filter and artificial HALT are diagnostic only. The next experiment is
to let devices advance while a verified RAM-only loop waits, then reconstruct
its registers, fetch pipeline and cycle counters at the exact instruction
where DMA, an interrupt or a frontend stop first requires them.
[Sleep timings](../.zig-cache/bench/ant-branches/sleep.log) ·
[State and pixel comparisons](../.zig-cache/bench/ant-branches/sleep-check.log) ·
[PCM comparison](../.zig-cache/bench/ant-branches/sleep-audio.log)

### Keeping an EEPROM status read in the cartridge Thumb stream

A fresh save exercises a different path. A wider polling detector admitted
ROM literals, stack addressing and stores that repeat the current value. It
gave −0.45% paired throughput in frames 10–40. A scratch interpreter that
completed VCOUNT and EEPROM halfword reads inside its ordinary cartridge
stream gained 20.75% there. An always-on release version lost 1.28% across
the opening and 8–9% on the two ziggba controls. Selecting a separate loop
at every stream entry recovered most of that cost, but ziggba audio still
lost 2.09%. [Early trials](../.zig-cache/bench/ant-branches/early.log) ·
[Always-on controls](../.zig-cache/bench/ant-branches/controls.log) ·
[Entry-selected controls](../.zig-cache/bench/ant-status-stream/controls.log)

The retained version enters the status-aware stream only after ordinary
cartridge execution hands an instruction back while a write is pending.
It samples EEPROM readiness at the guest instruction's start, using the
unretired cycles, and charges the cartridge's own wait-state window.
Observed reads, an enabled RTC minute alarm and reads close to a device
edge keep the timed path. [Interpreter](../src/core/thumb.zig) ·
[Scheduler and boundary test](../src/core/machine.zig)

Twelve order-rotated fresh boots per executable measured process CPU
milliseconds on ARM64 macOS. Each run used software video and a blank save.

| Frames from boot | Previous Zaza | New Zaza | mGBA | Paired Zaza throughput change |
| --- | ---: | ---: | ---: | ---: |
| 10–40 | 15.57 | 13.66 | 8.93 | +13.86% |
| 2–100 | 31.99 | 30.12 | 22.60 | +6.56% |
| 1,401–1,500 | 42.89 | 42.63 | 33.35 | +0.41% |
| 2–3,000 | 932.92 | 925.96 | 741.64 | +0.79% |

Frames 10–40 improved in all twelve pairs and the full opening in eleven.
All 258 tests passed with linked blocks enabled, and all 228 serialized
checkpoints matched the previous release build. Eight paired runs per
3,000-frame control measured Van Helsing −1.23%, Golden Sun +0.44%,
The Minish Cap −0.02%, Donkey Kong Country +0.51%, ziggba interrupts
+0.71% and ziggba audio −0.55%. Twelve further pairs on Van Helsing and
audio gave −0.43% and −0.42% respectively. [Window timings](../.zig-cache/bench/ant-status-cold/windows.log) ·
[State checks](../.zig-cache/bench/ant-status-cold/states.log) ·
[Control runs](../.zig-cache/bench/ant-status-cold/controls.log) ·
[Control recheck](../.zig-cache/bench/ant-status-cold/recheck.log)

### Translating ARM memory loops in IWRAM

The Ant Bully changes the condition on four calls in its sample mixer and
usually falls through all four. Keeping the byte reads, arithmetic and
condition checks in one AArch64 function lets guest registers stay in host
registers. Each ROM read checks its live address against the backed
cartridge window. If a conditional call is taken or a read leaves ROM,
the function discards that iteration’s register changes. The CPU can
resume at the start of the iteration with earlier iterations committed.

A loop can also contain a load-multiple, arithmetic, a store-multiple and
a branch back to its entry. The input and output spans must fit in work RAM.
The scheduler's budget must cover a complete iteration, including the
longest possible multiply and a taken branch refill. Each completed
iteration charges its actual cycles. The dispatcher checks the live queue
and writable instruction bytes, rejects an output span that aliases the
code or its lookahead, and refetches the first two instructions on a
backedge from a stale queue. The cache can hold two versions of patched
code. Trace discovery has its own emitter buffer so ordinary arithmetic
blocks keep their smaller stack frame. Selection uses the ARM instructions
and live mappings across ROMs. If a trace executes no instructions on 32
consecutive attempts, the dispatcher compiles an ordinary block for that PC.
Any successful entry resets that count.
[Memory traces](../src/core/jit/memory_trace.zig) ·
[AArch64 arithmetic](../src/core/jit/aarch64.zig) ·
[Differential tests](../src/core/jit/tests.zig)

Twelve order-rotated fresh boots per executable compared the default
ARM64 macOS ReleaseFast build with `b366c31` and mGBA with idle detection,
emibios, software rendering, blank saves and no input. Times are median
process CPU milliseconds. The last column is the median paired throughput
change. The final comparison ran with compilation idle.

| Frames from boot | Previous Zaza | Updated Zaza | mGBA | Throughput change |
| --- | ---: | ---: | ---: | ---: |
| 10–40 | 13.62 | 13.75 | 8.88 | −0.4% |
| 101–200 | 16.10 | 13.36 | 11.05 | +21.1% |
| 501–600 | 16.71 | 13.56 | 11.40 | +22.4% |
| 1,401–1,500 | 42.54 | 38.48 | 33.35 | +10.4% |
| 2–3,000 | 926.33 | 830.25 | 741.57 | +11.6% |

All twelve full-opening pairs improved. The median paired saving was
96.38 ms. Relative throughput went from 80.1% to 89.3% of mGBA.
An earlier build with the larger emitter on the discovery path measured
+11.3% in twelve pairs. Six-pair trials of translating
the ROM reads alone and extending through the in-place output update
gave +5.4% and +6.7% respectively. Predicated arithmetic also lets a
second mixer variant run with its conditional subtracts intact.
[Final windows](../.zig-cache/bench/ant-adaptive-loops/windows.log) ·
[First release run](../.zig-cache/bench/ant-native/windows-first.log) ·
[Partial implementations](../.zig-cache/bench/ant-native/loop-trial.log) ·
[Predicated loop trial](../.zig-cache/bench/ant-native/pred-trial.log)

Eight alternating diagnostic boots per core measured inclusive wall time
inside the three guest routines across frames 2–3,000. Each core executed
2,956 output conversions, 2,312 calls to the subtract-based mixer and
9,908 calls to the mixer with conditional subroutine calls. Every entry had
a matching exit. The updated Zaza timings were 6.21, 6.75 and 32.86 ms,
respectively. mGBA took 18.33, 13.49 and 57.59 ms in the same trial.
[Routine timings and counts](../.zig-cache/bench/ant-adaptive-loops/spans.log)

Before adding the fallback, Bratz and Dora lost 5.06% and 5.24% in four
paired release runs. Toggling memory traces in the same diagnostic executable
reproduced losses of 3.38% and 4.25%. In both games six different blocks
each reached 131,072 attempts without executing one instruction. The
same probe measured +9.88% in Ant Bully. Its busiest 24-instruction block
completed 387,904 iterations in 131,072 attempts. Cartoon Network Speedway
never compiled a memory trace. [Same-executable toggle](../.zig-cache/bench/ant-memory-loops/toggle.log) ·
[Attempts and executed iterations](../.zig-cache/bench/ant-memory-loops/counts.log)

With the fallback, Bratz measured −0.74% and Dora −1.91%. Cartoon Network
Speedway remained the largest retail regression at −4.07%. The other five
sampled games ranged from −2.09% to +0.14% in four paired runs each.
Eight paired control runs gave +0.75% on Van Helsing, −0.43% on Golden
Sun, −1.18% on Minish Cap and −1.19% on Donkey Kong Country. The ziggba
interrupts and audio ROMs measured −2.35% and −0.65%. Each run started
with a fresh boot and rendered 3,000 frames.
[Retail timings](../.zig-cache/bench/ant-adaptive-loops/sample.log) ·
[Control timings](../.zig-cache/bench/ant-adaptive-loops/controls.log) ·
[Retail timings before fallback](../.zig-cache/bench/ant-memory-loops/sample.log)

All 228 Ant Bully state checkpoints matched the reference, as did ten
checkpoints apiece in the other nine previously sampled commercial ROMs.
The final framebuffer and all 1,645,711 stereo samples matched the previous
build. The linked-block configuration passed all 260 tests, and the
expanded randomized arithmetic test passed with conditional register
writes and reverse subtracts. [Ant Bully checkpoints](../.zig-cache/bench/ant-adaptive-loops/states.log) ·
[Other retail checkpoints](../.zig-cache/bench/ant-adaptive-loops/retail-states.log) ·
[AV comparison](../.zig-cache/bench/ant-adaptive-loops/outputs.log) ·
[Test results](../.zig-cache/bench/ant-adaptive-loops/tests.log) ·
[Randomized arithmetic](../.zig-cache/bench/ant-native/predicate-test.log)

### Following RAM record updates in Cartoon Network Speedway

In eight fresh boots, Speedway reproduced the throughput loss from the Ant
Bully change. Across 3,000 frames, `b366c31` used 314.47 ms of process CPU
time, `f305ab3` used 327.27 ms and mGBA used 230.94 ms. The largest host
sample cluster in Zaza was the mapped ARM interpreter. JIT counters showed
one discovery per hot PC, zero code mismatches at those sites and zero
arena flushes. The counters rule out repeated compilation as the cause
of the slowdown. They do not isolate the cause of the original 3.8% loss.
[Reproduction](../.zig-cache/bench/speedway-opening/reproduce.log) ·
[Host samples](../.zig-cache/bench/speedway-opening/profile.log) ·
[JIT counters](../.zig-cache/bench/speedway-opening/counts.log)

The mixer traverses a list of pointers in work RAM. At `0x03000058` it
loads five words from one record, reads a signed cartridge sample through
one of those words, multiplies and accumulates it, and writes updated
fields. The old JIT saw 2,235,949 dispatch attempts at the load-multiple.
Seven sites in the nine-instruction body each saw over two million attempts
without compiling a block. The two instructions starting at `0x0300006C`
ran together, then returned to the interpreter for the conditional store.

The AArch64 backend now recognizes a load-multiple followed by a signed or
unsigned byte load through a register from the list. It checks the RAM
extent and cartridge pointer before running arithmetic and storing fields
in the same record. A branch back to a pointer load and null check can
continue directly to the next record. Each iteration checks the instruction
and device budgets. The null check can retire separately at the end of the
list. Stores that could alias the trace through mirrored IWRAM leave it
to the interpreter. Discovery reads guest instructions and uses live
mappings, so relocated code and different register lists are eligible.
[Translation and guards](../src/core/jit/field_trace.zig) ·
[Differential tests](../src/core/jit/tests.zig)

In an eight-run comparison, compiling the record update alone took 242.57 ms.
Following the list branch brought that to 205.64 ms. Stock Zaza took 320.05 ms
and mGBA took 224.94 ms in the same rotation.
[Separate trials](../.zig-cache/bench/speedway-opening/list.log)

The final comparison used fresh ARM64 macOS processes, default JIT settings,
blank saves, emibios, software rendering and no input. Each run advanced
3,000 frames from boot. FPS below uses median whole-process CPU time,
including startup and shutdown. The Zaza change uses the median of the
paired throughput changes. Twelve rotations covered Speedway and six
covered each control. The mGBA runner used idle detection.

| Opening | Stock Zaza FPS | Updated FPS | mGBA FPS | Zaza change | Updated / mGBA |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cartoon Network Speedway | 9,398 | 14,573 | 13,263 | +54.8% | 109.9% |
| Bratz | 14,245 | 14,200 | 17,583 | -0.1% | 80.8% |
| WarioWare | 3,020 | 3,020 | 3,600 | +0.1% | 83.9% |
| Dora | 16,340 | 16,005 | 20,329 | -0.6% | 78.7% |
| Bubble Bobble | 8,356 | 8,180 | 8,600 | -1.5% | 95.1% |
| Disney Sports Motocross | 2,331 | 2,310 | 2,388 | -0.1% | 96.8% |
| Crash Bandicoot | 2,527 | 2,544 | 3,377 | +0.5% | 75.3% |
| The Ant Bully | 3,516 | 3,519 | 3,849 | +0.1% | 91.4% |
| Van Helsing | 6,637 | 6,676 | 6,641 | +0.6% | 100.5% |
| Yu-Gi-Oh! | 17,207 | 17,209 | 25,818 | +0.7% | 66.7% |
| ziggba interrupts | 4,169 | 4,254 | 4,504 | +1.2% | 94.4% |
| ziggba audio | 5,436 | 5,439 | 3,993 | +0.2% | 136.2% |
| Golden Sun | 3,739 | 3,746 | 3,910 | +0.1% | 95.8% |
| Donkey Kong Country | 3,803 | 3,761 | 3,176 | -1.3% | 118.4% |

Speedway beat mGBA in all twelve CPU-time comparisons. The repository's
wall-clock benchmark also put Zaza ahead, at 14,037 versus 13,009 FPS in
three alternating pairs. Among the other nine randomly sampled games,
the largest remaining CPU-time gap was Crash Bandicoot at 291 ms per
3,000 frames. Yu-Gi-Oh! had the lowest relative throughput at 66.7%.
[CPU timings](../.zig-cache/bench/speedway-opening/comparison.json) ·
[Wall timings](../.zig-cache/bench/speedway-opening/wall.log)

All 262 tests passed with linked blocks enabled. For both Speedway and The
Ant Bully, 14 serialized checkpoints, the final framebuffer and all
1,645,711 stereo samples matched the preceding Zaza build. Comparing
Speedway against mGBA at 5 bits per channel, 27 of 30 sampled frames
matched. Frames 300, 400 and 500 differed, with the same pixel mismatch
counts in the preceding Zaza build.
[State and AV checks](../.zig-cache/bench/speedway-opening/checks.log) ·
[mGBA frame comparison](../.zig-cache/bench/speedway-opening/pixels.log) ·
[Previous build comparison](../.zig-cache/bench/speedway-opening/stock-pixels.log)

Restricting the timing to frames 601–3,000, after the three differing
captures, gave 215.22 ms for stock Zaza, 123.67 ms for the update and
156.86 ms for mGBA. Zaza led mGBA in all nine rotations in this window.
[Window timings](../.zig-cache/bench/speedway-opening/late.json)

### Batching work RAM polls in Yu-Gi-Oh! Dungeon Dice Monsters

At `83d8491`, the USA/Europe opening used 168.56 ms of process CPU time for
3,000 frames versus 114.20 ms for mGBA in eight alternating fresh boots.
The ROM SHA-256 was `298bb77f816272c4e0bb7ab2c75f31f7270621b07e43db2d5198357a4c7b2cb0`.
Of 796 Zaza host samples, 256 landed in the Thumb interval runner and 113 in
the machine clock. The guest loop at `0x0802CC66` loads a byte from internal
work RAM, compares it to zero and branches back while it stays zero. Across
the three instruction addresses, counters recorded 1,290,720 polling cache
hits. The ordinary stream still visited each of those addresses about 1.18
million times as it retired instructions near device boundaries.
[Baseline](../.zig-cache/bench/dungeon-dice/baseline.log) ·
[Host samples](../.zig-cache/bench/dungeon-dice/profile.log) ·
[Guest counters](../.zig-cache/bench/dungeon-dice/census.log)

The earlier Ant Bully experiment batched a verified RAM poll across quiet
scanlines and gained 2% on that opening. Repeating that experiment on
Yu-Gi-Oh! raised whole-process throughput by 63% in the pilot. The timer
had no scheduled overflow at any of six sampled frame boundaries in this
opening, and VBlank was the only enabled display interrupt at those samples.
[Previous RAM-poll experiment](#the-ant-bully-after-quiet-scanline-idle-batching) ·
[Pilot](../.zig-cache/bench/dungeon-dice/pilot.log)

On a cache hit, the scheduler can reuse complete iterations while both
watched RAM operands are stable. It charges the recorded internal, bus,
cartridge fetch and IWRAM data cycles and renders the crossed scanlines
in order. It stops before the next VBlank, enabled VCOUNT interrupt,
timer overflow, serial completion or captured audio sample. HBlank IRQs,
immediate or HBlank DMA, a pending sound DMA request, deferred clock
updates and RTC cartridges keep the ordinary schedule. A loop that reads
DISPSTAT or VCOUNT still samples at the normal display edges. Selection
uses the live CPU and device state on every host.
[Poll cache](../src/core/thumb.zig) · [Scheduler and tests](../src/core/machine.zig)

Fourteen native-state checkpoints per game matched stock Zaza across all
ten randomly sampled commercial openings. Yu-Gi-Oh! and The Ant Bully
also matched their stock final framebuffers and all 1,645,711 stereo
samples apiece. Against mGBA at GBA color precision, Yu-Gi-Oh! matched at
27 of 30 checkpoints. Frames 100, 200 and 300 differed by 37,052, 7,844 and
38,400 pixels. The previous Zaza release showed the same mismatch counts.
[State and AV comparisons](../.zig-cache/bench/dungeon-dice/checks.log) ·
[mGBA pixels](../.zig-cache/bench/dungeon-dice/pixels.log) ·
[Previous release pixels](../.zig-cache/bench/dungeon-dice/stock-pixels.log)

A first implementation returned a pointer to the cached loop. In a separate
eight-run rotation it gained 66.1% on Yu-Gi-Oh! and lost 3.9% apiece on
ziggba interrupts and audio. Returning the cache slot within the existing
result size and keeping the longer scheduling path out of line gave
+57.1%, +3.9% and +3.5% respectively. The final build uses the slot.
[Implementation comparison](../.zig-cache/bench/dungeon-dice/variants.log)

The final ARM64 macOS ReleaseFast build was compared with stock Zaza
and mGBA `feeea8f5c` with idle detection enabled, emibios, software
rendering, no input and fresh saves. Each process ran 3,000 frames from
boot. FPS uses median whole-process CPU time. The Zaza change is the
median paired throughput change across twelve rotations for Yu-Gi-Oh!
and six for each control.

| Opening | Stock Zaza FPS | Updated FPS | mGBA FPS | Zaza change | Updated / mGBA |
| --- | ---: | ---: | ---: | ---: | ---: |
| Yu-Gi-Oh! | 17,679 | 29,153 | 25,868 | +64.4% | 112.7% |
| Bratz | 14,143 | 14,252 | 17,238 | +0.7% | 82.7% |
| WarioWare | 2,937 | 2,999 | 3,438 | +2.2% | 87.2% |
| Dora | 15,854 | 15,933 | 19,853 | +0.2% | 80.3% |
| Bubble Bobble | 8,392 | 8,451 | 8,558 | +0.2% | 98.8% |
| Disney Sports Motocross | 2,327 | 2,337 | 2,413 | +0.4% | 96.9% |
| Crash Bandicoot | 2,594 | 2,586 | 3,418 | -0.5% | 75.7% |
| Cartoon Network Speedway | 14,533 | 14,491 | 13,267 | +0.1% | 109.2% |
| The Ant Bully | 3,601 | 3,695 | 3,931 | +2.7% | 94.0% |
| Van Helsing | 6,791 | 6,842 | 6,755 | +1.2% | 101.3% |
| ziggba interrupts | 4,424 | 4,581 | 4,712 | +3.3% | 97.2% |
| ziggba audio | 5,459 | 5,642 | 4,010 | +3.0% | 140.7% |
| Golden Sun | 3,748 | 3,804 | 3,910 | +1.1% | 97.3% |
| Donkey Kong Country | 4,051 | 4,079 | 3,238 | +0.7% | 126.0% |

Yu-Gi-Oh! beat mGBA in all twelve whole-process comparisons. The wall-clock
benchmark also favored Zaza at 28,280 versus 25,253 FPS over three alternating
pairs. To measure emulation after startup, nine separate rotations timed
frames 2–3,000 in each running process. Stock Zaza took 164.13 ms, updated
Zaza took 96.78 ms, and mGBA took 92.37 ms. That leaves Zaza at 95.4% of
mGBA throughput once both cores have booted. For frames 401–3,000, after
the three differing screenshots, the corresponding times were 134.89,
76.25 and 71.60 ms. [Whole-process results](../.zig-cache/bench/dungeon-dice/comparison.json) ·
[Wall-clock check](../.zig-cache/bench/dungeon-dice/wall.log) ·
[Frames 2–3,000](../.zig-cache/bench/dungeon-dice/frames2-3000.json) ·
[Frame windows](../.zig-cache/bench/dungeon-dice/windows.json)

All 263 tests passed with linked blocks enabled. A differential test spans
several scanlines and compares CPU, bus, clock, DMA stalls and pixels with
timed stepping through a VCOUNT IRQ or VBlank DMA that changes the polled
byte. Existing HBlank DMA and IRQ-handler tests now exercise the frame
scheduler's longer polling budget too. Crash Bandicoot has the lowest
remaining full-opening ratio in the measured sample at 75.7%.

### Crash Bandicoot opening on 9595203

The Huge Adventure (USA), ARM64 macOS, emibios, fresh saves, software video and no input. Five rotated runs measured process CPU time from the end of frame 1 in 100-frame windows. Medians in milliseconds:

| Frames | Zaza | mGBA detect | mGBA ignore |
| --- | ---: | ---: | ---: |
| 2–1,000 | 469.33 | 419.48 | 416.29 |
| 1,001–3,000 | 683.63 | 429.67 | 429.38 |
| 2–3,000 | 1,152.77 | 849.12 | 845.51 |

A separate nine-pair run measured 669.88 vs 428.38 ms over the late window. All 20 late framebuffer samples matched at five bits per channel. Frames 200 through 1,000 differed at each 100-frame checkpoint.

Six sampled runs per core restricted to the late window placed 772/1,807 Zaza leaf samples in runMappedArmLoop and 344/1,052 mGBA samples in ARMRunLoop. Zaza’s most frequent instruction addresses mapped to the pipeline fetch and branch classification (227 samples combined) and ALU dispatch (80). Signed loads and multiply appeared on both cores. The samples do not identify a guest routine or establish the gains from changing dispatch. Capture guest PCs and native-block coverage before modifying the interpreter. [Window data](../.zig-cache/bench/crash-opening/flags-slices.json) · [Profiles](../.zig-cache/bench/crash-opening/profile.log)

A separate counter build from the same revision counted mapped ARM loop entries by guest PC, live opcode, eligibility and successful native entry during frames 1,001–3,000. All 90,600,098 visits were in IRQ-mode IWRAM and zero passed the native eligibility guard. These are dispatch visits rather than total guest instructions or host time.

| Guest PC range | Dispatch visits | Work |
| --- | ---: | --- |
| `03002028–03002054` | 72,039,441 | Index a signed byte sample, multiply and shift it, add to a halfword accumulator, store, advance and check two bounds |
| `03001730–03001754` | 8,907,253 | Scale a signed halfword, clamp to signed byte range and store |
| `03001FF0–03002014` | 8,871,566 | Read and scale a signed byte sample, store a halfword and check bounds |

The leading loop uses r0–r9. IRQ shares those registers with system mode. The JIT currently requires user or system mode before consulting the cache, and generated code addresses the ordinary register array. Trial IRQ admission with a per-block proof covering implicit operands too (including the link-register write on BL). Verify banked SP/LR, flags, memory and exits at device deadlines against timed stepping. Then measure coverage again: signed indexed loads, halfword accumulation and two loop exits may still split the translated body. [Guest counters](../.zig-cache/bench/crash-opening/census/counts.log)

A scratch ARM64 JIT admitted ordinary IWRAM blocks in IRQ mode after checking all possible register fields for shared r0–r12 and excluding branch-with-link. Memory traces retained their existing mode restriction. In frames 1,001–3,000 the trial retired 61,759,132 guest instructions in 27,450,783 native entries. The main loop entered four fragments per iteration, averaging two or three guest instructions each. Across five rotated ReleaseFast runs with the build jobs finished, median CPU time in that window was 679.31 ms stock, 691.70 ms trial and 427.05 ms mGBA. The trial took longer in every pair. Frames 2–3,000 measured 1,148.83, 1,155.88 and 843.85 ms respectively. All 264 ReleaseSafe tests passed, including an IRQ load and arithmetic comparison against timed stepping at a device budget boundary. Crash’s frame 3,000 BMP and full WAV matched stock byte for byte. Parked the trial. Revisit IRQ admission alongside a trace that can span the indexed sample load, accumulator store and both branch exits. [Trial patch](../.zig-cache/bench/crash-opening/ordinary-irq.patch) · [Timings](../.zig-cache/bench/crash-opening/irq-windows.json) · [Native entry counts](../.zig-cache/bench/crash-opening/census/irq-counts.log)

### Compiling the full IRQ sample-mixing iteration

On ARM64, the JIT can now translate the IWRAM loop that reads a signed cartridge sample, multiplies and shifts it, and adds it to a halfword accumulator in work RAM. The matcher checks the instruction sequence and register dependencies. It accepts different register assignments, shift amounts and buffer exit offsets. Every guest register it uses is shared with IRQ mode. Each iteration checks both memory addresses and the remaining device budget before writing. Short budgets, odd halfwords, code aliases and unsupported mappings fall back to ordinary execution. [Translation and guards](../src/core/jit/sample_loop.zig)

In Crash Bandicoot frames 1,001–3,000, a separate counter build recorded 66,271,486 guest instructions retired across 448,513 successful trace entries at `0x03002028`. Each entry can run several iterations before returning to the ARM dispatcher. There were no other native hits in the mapped ARM census for this window. [Guest counters](../.zig-cache/bench/crash-opening/census/full-counts.log)

All 264 ReleaseSafe tests passed with linked blocks enabled. The new differential test covers both guest exits, deadline and instruction limits, mirrored code overlap, unaligned output, out-of-range samples and a stale prefetched instruction. CPU state, cycles, IWRAM data time and memory matched timed stepping. All 140 serialized checkpoints across ten games matched stock. Crash and The Ant Bully each produced the same final framebuffer and 1,645,711 stereo samples as stock. [Replay checks](../.zig-cache/bench/crash-opening/full-checks.log)

Five rotated comparisons from the end of frame 1, in median host CPU milliseconds:

| Crash frames | Stock | Full iteration | mGBA |
| --- | ---: | ---: | ---: |
| 2–1,000 | 470.63 | 471.76 | 417.29 |
| 1,001–3,000 | 679.03 | 339.87 | 428.09 |
| 2–3,000 | 1,149.85 | 811.49 | 845.92 |

Six fresh-process comparisons over all 3,000 frames on ARM64 macOS took Crash from 2,594 to 3,664 CPU FPS against mGBA’s 3,444. The new build beat mGBA in all six runs. Inputs were empty, software video was enabled, and both cores used the bundled BIOS. [Window timings](../.zig-cache/bench/crash-opening/full-windows.json) · [Boot timings](../.zig-cache/bench/crash-opening/full-boot.json)

| Control, 3,000 frames | Stock CPU FPS | Full iteration CPU FPS | mGBA CPU FPS | Paired change |
| --- | ---: | ---: | ---: | ---: |
| interrupts | 4,607 | 4,600 | 4,764 | -0.2% |
| audio | 5,650 | 5,536 | 4,020 | -2.1% |
| Ant | 3,695 | 3,649 | 3,937 | -1.2% |
| Speedway | 14,569 | 14,309 | 13,338 | -2.0% |
| Yu-Gi-Oh | 29,156 | 27,579 | 26,050 | -4.8% |
| Van Helsing | 6,888 | 6,774 | 6,781 | -1.8% |
| Dora the Explorer - Dora's World Adventure! | 16,406 | 15,707 | 20,432 | -4.2% |
| Bratz - The Movie (USA) | 14,259 | 13,968 | 17,589 | -2.2% |

### Dora’s World Adventure after the Crash mixer change

At `498c365` on ARM64 macOS, twelve rotated 3,000-frame boot comparisons on the USA cartridge measured 16,542 CPU FPS for Zaza and 21,172 for mGBA. The parent build reached 16,601. The earlier 4.2% regression varied across runs. A scratch build disabling IRQ admission while retaining the sample translator reached 16,292 FPS and beat current in only three pairs. Every build used an empty save, no input, the bundled BIOS and software rendering. All 30 framebuffers sampled at 100-frame intervals matched mGBA at GBA color depth. [Boot timings](../.zig-cache/bench/dora-opening/comparison.json) · [Screens](../.zig-cache/bench/dora-opening/pixels.log)

Five separate rotations measured process CPU time inside the running cores:

| Frames | Parent ms | Current ms | mGBA ms |
| --- | ---: | ---: | ---: |
| 2–100 | 10.09 | 10.98 | 7.07 |
| 101–1,000 | 49.75 | 54.60 | 36.75 |
| 1,001–3,000 | 110.56 | 115.42 | 85.80 |
| 2–3,000 | 170.36 | 181.00 | 129.34 |

Across 3,000 frames, only 39,908 of 5,955,826 mapped ARM dispatch visits were in IRQ-mode IWRAM and zero matched the two-word sample-loop signature. Most of the gap persisted in the parent build. During frames 101–3,000 the largest Zaza leaf symbols were the mapped ARM runner (241 of 1,386 samples in its hottest specialization) and clock advancement (217). mGBA’s ARMRunLoop had 85 of 501 samples. [Window timings](../.zig-cache/bench/dora-opening/full-windows.json) · [Host profiles](../.zig-cache/bench/dora-opening/profile.log) · [Admission counts](../.zig-cache/bench/dora-opening/census/counts.log)

The system-mode IWRAM loop at `0x03002478–0x03002500` accounted for 1,936,944 of 3,986,310 mapped ARM dispatch visits during frames 1,001–3,000. Its 953,353 native entries retired 3,801,222 instructions, about four per entry. It loads four packed words, performs eight indexed byte lookups, packs the results, stores two output words through separate pointers and decrements a loop counter. The dispatch counts establish frequency. They do not measure the loop’s share of host time. [Guest PCs](../.zig-cache/bench/dora-opening/guest.log)


At three sampled loop entries, r0 pointed into IWRAM, both output pointers pointed into EWRAM, and r12 held the lookup base `0x02000CB2`. All 819,024 observed effective addresses at the four r10-indexed lookup sites were in EWRAM. The existing multi-read trace guards its byte reads against cartridge ROM. The next experiment is a guarded work-RAM lookup loop that preserves read/write order and both output streams. [Live addresses](../.zig-cache/bench/dora-opening/census/regions.log)

### Translating work-RAM lookup loops in Dora and Bratz

Starting from `498c365`, the ARM64 JIT recognizes a counted IWRAM loop that loads a list of words, looks up bytes in EWRAM using signed shifted indices, and writes two output streams. The compiler follows the guest instructions and their register dependencies. Each iteration checks its RAM mappings and device budget. It defers both word stores until the byte lookups succeed, then commits them in guest order. A byte lookup that would read the first deferred store yields to ordinary execution before any guest state changes. [Compiler and guards](../src/core/jit/lookup_loop.zig)

A diagnostic build recorded 5,585,930 guest instructions in 41,956 trace entries across Dora’s 3,000-frame opening and 5,595,835 in 40,028 entries for Bratz. The other eight retail controls recorded zero entries. The new differential test compares CPU, memory and cycles with timed stepping at loop exit, across a deadline, with overlapping and mirrored pointers, and after prefetched code changes. All 265 ReleaseSafe tests passed with linked blocks enabled. Fourteen serialized checkpoints per game across ten games matched stock. Dora and The Ant Bully also matched stock on the final framebuffer and all 1,645,711 stereo samples. [Replay checks and counts](../.zig-cache/bench/dora-opening/lookup-checks.log)

Twelve rotated 3,000-frame boot comparisons on ARM64 macOS, using empty saves, no input, software video and the shared BIOS, measured 15,468 CPU FPS for stock, 17,831 for the lookup build and 20,056 for mGBA. Dora gained throughput in all twelve pairs (median paired gain 15.6%) and reached 88.9% of mGBA. Five separate rotations in running cores gave these median CPU times:

| Dora frames | Stock ms | Lookup ms | mGBA ms |
| --- | ---: | ---: | ---: |
| 2–100 | 10.80 | 10.02 | 7.52 |
| 101–1,000 | 55.96 | 47.40 | 39.69 |
| 1,001–3,000 | 123.20 | 105.30 | 87.79 |
| 2–3,000 | 189.96 | 162.69 | 134.83 |

Across frames 2–3,000 the change closed about half the gap in CPU time. In a separate frames 101–3,000 profile the most sampled Zaza leaf symbol was clock advancement (145/848), followed by the mapped ARM runner’s busiest specialization (111/848). [Boot timings](../.zig-cache/bench/dora-opening/lookup-boot.json) · [Window timings](../.zig-cache/bench/dora-opening/lookup-windows.json) · [Host profile](../.zig-cache/bench/dora-opening/lookup-profile.log)

Six rotated comparisons per control, in whole-process CPU FPS. [Raw timings](../.zig-cache/bench/dora-opening/lookup-controls.json)

| Opening | Stock | Lookup | mGBA | Median paired change |
| --- | ---: | ---: | ---: | ---: |
| Crash | 3,616 | 3,606 | 3,384 | -0.3% |
| Ant Bully | 3,581 | 3,573 | 3,865 | -0.3% |
| Yu-Gi-Oh! | 27,186 | 26,996 | 25,392 | -0.7% |
| Bratz | 13,826 | 15,590 | 17,214 | +13.2% |
| WarioWare | 2,953 | 2,967 | 3,528 | +0.1% |
| interrupts | 4,402 | 4,413 | 4,570 | +0.3% |
| audio | 5,423 | 5,447 | 3,935 | +0.5% |

### WarioWare’s interpolating mixer in frames 1,701–1,800

Stock `a287ca8`, ARM64 macOS ReleaseFast, USA cartridge (SHA-256 `c09be39a09b37f6a84849dee0a6f4ce2bd0f2bc06cfe3a64ca8e7834eebb2724`), bundled BIOS, empty saves, software video and no input. The previous fresh-process comparison measured 2,967 CPU FPS against 3,528 for mGBA. Five rotations of 100-frame windows put the largest absolute difference in frames 1,701–1,800. At GBA color depth, the frames sampled every 100 frames through 2,900 matched exactly, including both ends of the profiled window. Frame 3,000 differed at 309 of 38,400 pixels. [Window scan](../.zig-cache/bench/wario-opening/timing.log) · [Framebuffer comparison](../.zig-cache/bench/wario-opening/pixels.log)

Eight further rotations compared normal drawing with a diagnostic that skips Zaza’s pixel work while retaining display edges and OAM latching, and with mGBA’s no-video option. Median host CPU times:

| Frames | Zaza ms | mGBA ms | Zaza without drawing ms | mGBA without drawing ms |
| --- | ---: | ---: | ---: | ---: |
| 1,701–1,800 | 49.30 | 39.20 | 36.79 | 25.32 |
| 1,501–1,800 | 127.85 | 102.77 | 92.83 | 65.73 |
| 2–3,000 | 1,004.52 | 824.05 | 813.65 | 580.07 |

Omitting drawing widened the 100-frame gap from 10.10 to 11.47 ms. Separately, mGBA’s idle detection saved 12.38 ms in that window (38.97 vs 51.35 ms). It recognized the halfword RAM poll at `0x08000F62`. Earlier Zaza counters already observed 491.9 million guest cycles skipped on WarioWare RAM polls over 3,000 frames. Charging all host time sampled at the waiting guest PC to poll detection would also charge scanline rendering there. [Drawing control](../.zig-cache/bench/wario-opening/video.log) · [mGBA idle loop](../.zig-cache/bench/wario-opening/idle.log)

The system-mode ARM mixer at `0x03006C30–0x03006CF4` reads adjacent signed cartridge samples, interpolates between them and uses paired MLA instructions to mix into IWRAM accumulators. In the measured window, 1,006,823 of 1,539,697 mapped ARM dispatch visits fell in this loop. Its 249,730 native entries retired 809,350 guest instructions (3.24 per entry). All 249,260 observed signed sample loads addressed cartridge window 0x08, and all 61,948 observed block stores addressed IWRAM. The ordinary JIT supports MUL while MLA lowering already exists in the field trace. [Guest instructions and addresses](../.zig-cache/bench/wario-opening/guest/regions.log)

Across 32 profiling replays per core, 98/555 Zaza samples and 51/410 mGBA samples were in the loop with an active ARM execution stack. Scaling those fractions by the uninstrumented window times estimates 8.7 vs 4.9 ms. Attribution uses sampled guest PCs, so these are approximate costs. First try a native segment spanning the two signed byte loads, interpolation and paired MLA updates. Check it against timed stepping at ROM bounds and device deadlines, and measure the 100-frame and whole-opening gains separately. [Sample attribution](../.zig-cache/bench/wario-opening/attribution.log)

### Translating signed ROM reads and MLA in WarioWare

Starting from `a287ca8`, ARM64 IWRAM traces accept unconditional immediate-offset signed byte reads from backed cartridge ROM, including post-increment, and non-flag-setting MLA with ordinary register operands. Both reads use the trace’s ROM bounds guard. Register writes remain local to the native call until the guards pass. Each MLA charges the ARM7’s operand-dependent multiply latency and one accumulation cycle. The existing interpreter handles a failed guard or a short device budget. [ROM trace](../src/core/jit/memory_trace.zig) · [MLA emission](../src/core/jit/aarch64.zig)

In frames 1,701–1,800, a counter build recorded 1,106,156 guest instructions in 64,724 successful entries to memory traces containing MLA (17.1 instructions per entry). The corresponding counter was zero for the other nine games in the retail sample over the same window. All 266 ReleaseSafe tests passed with linked blocks enabled, including a differential test of signed interpolation, the second read failing at the ROM boundary after a post-increment, a short deadline and modified IWRAM code. All 140 serialized checkpoints across ten games matched stock. WarioWare and The Ant Bully each matched stock at the final framebuffer and all 1,645,711 stereo samples. [Counters and output checks](../.zig-cache/bench/wario-opening/mixer-checks.log)

Nine rotations in already-running cores used the USA cartridge, bundled BIOS, no input and software video. Times are median process CPU milliseconds on ARM64 macOS:

| WarioWare frames | Stock | Signed-read and MLA trace | mGBA |
| --- | ---: | ---: | ---: |
| 2–100 | 27.40 | 27.42 | 21.10 |
| 1,501–1,800 | 127.93 | 113.01 | 102.73 |
| 1,701–1,800 | 49.29 | 43.84 | 39.19 |
| 2–3,000 | 1,009.25 | 890.50 | 823.46 |

The build closed 54% of the targeted 100-frame gap and 64% of the frames 2–3,000 gap. Frames 2–100 were flat and now have the largest absolute difference among the measured windows. [Frame-window timings](../.zig-cache/bench/wario-opening/mixer-windows.json)

Twelve fresh-process comparisons over 3,000 frames measured 2,933 CPU FPS for stock, 3,328 for the updated build and 3,518 for mGBA. All twelve pairs favored the update, with a median paired throughput gain of 13.2%. [Boot timings](../.zig-cache/bench/wario-opening/mixer-boot.json)

Six rotated runs per control, in whole-process CPU FPS. [Control timings](../.zig-cache/bench/wario-opening/mixer-controls.json)

| Opening | Stock | Updated | mGBA | Paired throughput change |
| --- | ---: | ---: | ---: | ---: |
| Crash | 3,545 | 3,556 | 3,363 | +0.3% |
| Ant Bully | 3,512 | 3,513 | 3,849 | -0.4% |
| Yu-Gi-Oh! | 27,010 | 27,005 | 25,243 | -0.2% |
| Bratz | 15,492 | 15,376 | 17,098 | -1.6% |
| Dora | 17,815 | 17,793 | 19,860 | -0.3% |
| interrupts | 4,463 | 4,442 | 4,592 | +1.1% |
| audio | 5,352 | 5,347 | 3,805 | -0.3% |

### WarioWare idle detection during frames 2–100

Twelve rotated runs on ARM64 macOS at `3acd2e4` measured median process CPU time after frame 1. WarioWare (USA) ran without input. Zaza took 26.81 ms, mGBA with idle detection took 20.51 ms, and mGBA with idle detection disabled took 35.96 ms. The 15.45 ms difference measures the effect within mGBA. It does not estimate how much Zaza can recover.

| Frames | Zaza ms | mGBA detect ms | mGBA ignore ms |
| --- | ---: | ---: | ---: |
| 2–10 | 1.802 | 2.119 | 3.271 |
| 11–20 | 1.986 | 1.320 | 3.078 |
| 21–30 | 1.964 | 1.340 | 3.082 |
| 31–40 | 1.798 | 1.238 | 3.029 |
| 41–50 | 2.926 | 1.876 | 3.389 |
| 51–60 | 1.241 | 0.930 | 2.901 |
| 61–70 | 2.731 | 2.099 | 3.657 |
| 71–80 | 4.301 | 3.351 | 4.585 |
| 81–90 | 4.304 | 3.356 | 4.584 |
| 91–100 | 3.689 | 2.933 | 4.369 |

At frame 100 mGBA had identified the Thumb loop at `0x08000F62`, which reads a halfword at `0x03000000` and branches back while it is zero. Zaza's host profile had 113 of 919 samples directly in Thumb interval dispatch, 19 in Thumb poll learning and 56 in ordinary JIT trace discovery. These samples cover the whole window and do not attribute those functions to this guest PC. Count Zaza's poll hits, completed iterations per hit and wake reasons at this address in frames 11–50 before changing the scheduler.

### Second random commercial opening sample

Seed 20261205 sampled ten distinct paths from 952 eligible unpacked ROMs. ARM64 macOS, Zaza `3acd2e4`, shared emibios, software video, no input or save, 3,000 frames from boot. FPS uses median process CPU time across three alternating pairs. Compilation carts measure the unattended opening. Positive gap means more CPU time on Zaza.

| ROM | Zaza FPS | mGBA FPS | Relative | Gap ms | SHA-256 |
| --- | ---: | ---: | ---: | ---: | --- |
| Power Rangers - Time Force (USA, Europe) | 3,204 | 4,714 | 68.0% | +300 | `34de738b4486d7a539548048592e1f75b5577b18163a31ddba3e7667e33d1e0d` |
| Three-in-One Pack - Risk + Battleship + Clue (USA) (Rev 1) | 2,416 | 3,433 | 70.4% | +368 | `5b7d27e6fa58fc84bd3a448a014dd9b1b243fac9225b27bca16d47a18ddb4868` |
| Island Xtreme Stunts (USA, Europe) (En,Fr,De,Es,It,Nl,Sv,Da) | 8,412 | 10,835 | 77.6% | +80 | `194cb107f1355292c86b56b76c937fd853ba8eb81cc2637aa56c3a2e47bcf4d1` |
| 2 Games in One! - Dr. Mario + Puzzle League (USA) | 10,907 | 13,600 | 80.2% | +54 | `aa5326dd9110b3309e5e19408e2c4d5cbb15899292d502d4976bbe56f12ede07` |
| R-Type III - The Third Lightning (USA) | 8,294 | 9,087 | 91.3% | +32 | `0acbd966e7009e80320a517d11184bba8d7703ed1d194b6f23d223828d5ca10c` |
| Justice League Heroes - The Flash (USA) | 8,704 | 9,061 | 96.1% | +14 | `88c2b9dba992542566e5ece5ec80ae88a7985c5378b27df1ff0cbe244e2a6a78` |
| 2 Games in 1 - Scooby-Doo! - Mystery Mayhem + Scooby-Doo and the Cyber Chase (USA) (En,Fr,De+En) | 8,262 | 6,124 | 134.9% | -127 | `c1b8c1ba5ab376563a91829ac4e8801382219854919e96208070a1ff5dbb0ada` |
| Sonic Advance 3 (USA) (En,Ja,Fr,De,Es,It) | 4,778 | 3,231 | 147.9% | -301 | `f937fa93b97b14b9fb9fce98844c534f936222d21d1fdb5f1af42292bad32c85` |
| 2 Games in One! - Spy Hunter + Super Sprint (USA) | 7,833 | 3,094 | 253.1% | -587 | `6e1eec252d093ccb1c94bac0b97296b1d410d3ab1157e9ee9b3630f376ca839c` |
| Legends of Wrestling II (USA, Europe) | failed | 1,892 | — | — | `07ebf45c939725cbbc89d446c1a0a95f1456f305fb7b7e2de9ecd9b8d40d88aa` |

Legends of Wrestling II first returned `UnsupportedInstruction` during frame 3 in fresh-process bisection. mGBA completed three runs. No cross-emulator output verification was performed.

### Power Rangers Time Force opening

At `52fb4fd` on ARM64 macOS, six rotated runs of the USA/Europe ROM from the second random sample used emibios, software video, no input and no save. Median process CPU time excludes launch and frame 1.

| Frames | Zaza ms | mGBA ms | Zaza throughput relative to mGBA |
| --- | ---: | ---: | ---: |
| 2–3,000 | 966.2 | 632.6 | 65.5% |
| 101–200 | 37.0 | 20.0 | 54.2% |
| 2,501–2,600 | 37.1 | 19.7 | 52.9% |
| 2,501–2,800 | 105.8 | 56.8 | 53.7% |

Disabling mGBA idle detection raised its total to 638.1 ms. Guest-PC samples and host stacks placed both emulators in the IWRAM sample mixer at `0x03003D84–0x03003DFC`. The hot loop at `0x03003DC0` reads a signed byte using a fixed-point phase, multiplies by gain, adds the scaled result to a signed halfword destination and stores it back. Two comparisons check the destination and source bounds. Across frames 2,501–2,800, 88/259 Zaza and 54/152 mGBA samples had both a mixer PC and a CPU execution stack. Scaling by elapsed CPU time gives approximately 36 ms versus 20 ms. A separate Zaza host profile put 169/831 samples directly in scanline rendering.

Of 30 framebuffer comparisons at 100-frame intervals, 19 matched at GBA color depth. Six more matched the preceding Zaza frame. Frames 500, 1,100, 1,600, 2,700 and 2,900 had no exact match within three frames. Compare mixer iteration counts and output samples before attributing its entire timing gap to execution overhead.

### Translating bidirectional indexed audio mixing

Against `52fb4fd` on ARM64 macOS, six rotated 3,000-frame boots used the shared emibios, software video, fresh saves and no input. FPS uses median process CPU time including startup. All six pairs improved for each game.

| Opening | Stock Zaza FPS | Indexed mixer FPS | mGBA FPS |
| --- | ---: | ---: | ---: |
| Power Rangers: Time Force | 3,022 | 4,183 | 4,601 |
| Crash Bandicoot: The Huge Adventure | 3,599 | 4,107 | 3,355 |

Power Rangers patches the IWRAM mixer between voices. The forward loop adds the sample stride and branches on signed less-than. The reverse loop subtracts the stride and branches on signed greater-than. The destination advances through a separate byte offset. Recognizing only the forward form produced no gain. Retaining an IRQ mixer after short budgets alone also left the opening flat. The final translator accepts both directions, validates live code and guards each iteration.

| Power Rangers frames | Stock Zaza CPU ms | Updated CPU ms | mGBA CPU ms |
| --- | ---: | ---: | ---: |
| 2–3,000 | 964.00 | 701.06 | 623.67 |
| 1,001–2,000 | 376.94 | 261.88 | 260.14 |
| 2,501–2,800 | 103.58 | 74.38 | 56.54 |

In separate instruction-stepped diagnostics both cores executed the accumulator store at `0x03003DD8` 443,896 times across frames 2,501–2,800. For each game the old and updated Zaza replay produced byte-identical WAV files (1,645,711 stereo frames) and final framebuffer captures. The targeted differential test covers both exits, forward and reverse playback, guarded fallback, repeated short deadlines, cycle accounting and register state. Compare Mode 4 rendering costs next in the late Power Rangers interval, accounting for the previously observed frame alignment differences.

### Uniform Mode 4 fades in Power Rangers Time Force

On ARM64 macOS at `dd49346`, ten rotated runs used emibios, no input, fresh saves and the indexed audio mixer. The Zaza profiling binary could bypass Mode 4 pixel composition while continuing display edges and OAM latching. mGBA's diagnostic control disabled software video. All 47,999 rows inspected before the last visible line of frames 2,501–2,800 were Mode 4.

| Median process CPU time | Frames 2,501–2,800 | Frames 2–3,000 |
| --- | ---: | ---: |
| Zaza, existing renderer | 74.57 ms | 705.38 ms |
| Zaza, bypass Mode 4 drawing | 50.19 ms | 615.57 ms |
| mGBA, software video | 56.82 ms | 634.00 ms |
| mGBA, video disabled | 50.98 ms | 528.25 ms |
| Zaza, experimental uniform Mode 4 fade | 55.73 ms | 637.20 ms |

Of the 47,999 rows, 31,840 qualified for the plain indexed row path. Another 15,199 rows used general composition with an active fade. The sampled control was 0x1444, and every general row had BLDCNT 0x00FF, zero sprite candidates, no windows and no per-pixel background mask. The existing uniform brightness path restricted active fades to Mode 1. Admitting Mode 4 under the same layer-target and blending guards saved a median paired 19.39 ms in the late interval and 70.96 ms across the opening. Both intervals improved in all ten pairs.

The experimental renderer matched the current Zaza framebuffer byte for byte on all 300 consecutive frames in the late window (49 distinct images). This compares renderers at the same guest state. The earlier mGBA frame-alignment differences remain relevant for cross-emulator comparisons. The production renderer now enables this path for Mode 4. A scalar differential test covers transparent BG2 pixels, backdrop selection, semitransparent OBJ with a second blend target, full and partial windows, green swap, and all 17 brightness levels. The production CLI reproduced all 300 baseline captures. Across six rotated 3,000-frame boots, median process CPU throughput rose from 4,274 to 4,720 FPS against mGBA’s 4,702. All six Zaza pairs improved. The 0.4% lead over mGBA is too small to establish a repeatable advantage.

### ARM cartridge polling and pixel copies in the board-game compilation

At `6911941` the USA Rev 1 Risk + Battleship + Clue ROM from the second sample reached the shared title screen without input. Captures at frames 1,500 and 3,000 showed the compilation artwork. All 30 hundred-frame checkpoints matched mGBA at GBA color depth. These measurements cover the unattended opening. Six alternating 3,000-frame fresh boots including startup gave 2,158 CPU FPS for Zaza and 3,361 for mGBA.

| Median process CPU ms, six rotated runs on ARM64 macOS | Default Zaza | Optional linked blocks | mGBA |
| --- | ---: | ---: | ---: |
| Frames 2–3,000 | 1,402.81 | 1,394.51 | 888.39 |
| Frames 1,201–1,300 | 56.55 | 55.51 | 26.70 |
| Frames 1,501–1,900 | 194.60 | 191.39 | 110.05 |
| Frames 1,301–3,000 | 820.01 | 818.90 | 467.45 |

In a separate six-run control, mGBA took 894.10 ms with idle detection and 901.69 ms with it disabled. The reported idle-loop address remained unset at four checkpoints. Default and linked Zaza matched on the final framebuffer and the entire 3,000-frame WAV.

In mGBA instruction stepping over frames 1,501–1,504, 81,036 of 169,710 instruction steps belonged to the ARM cartridge loop at `0x08015A68–0x08015A70`. It loads a word from IWRAM at `0x030019C0`, compares it with zero and branches back on equality. A store just before the loop clears the word, and a store at `0x0801941C` incremented it during the observation. The second hot loop at `0x0801433C–0x0801438C` processed 4,219 source halfwords. Sampled source addresses were in EWRAM and destination addresses in VRAM. Its conditional stores preserve destination pixels for zero source bytes.

Guest-PC and host-stack samples from frames 1,501–1,900 placed 147/372 Zaza samples in the poll and 132/372 in the pixel loop. For mGBA the corresponding counts were 145/701 and 117/701. These are sampled time shares. The largest individual Zaza host symbol in a separate profile was bus fetch (553/2,446 samples). Test generic deadline-bounded ARM cartridge RAM polling against the default build here, then measure the pixel loop independently.

### Batching ARM RAM polls and streaming cartridge pixel-copy instructions

On ARM64 macOS, eight rotated runs compared `6911941`, the RAM-poll change alone, both changes, and mGBA on the USA Rev 1 board-game compilation. All used emibios, software video, empty save memory and no input. The interval CPU timings exclude launch and frame 1.

| Frames | Stock ms | ARM poll ms | Poll and instruction stream ms | mGBA ms |
| --- | ---: | ---: | ---: | ---: |
| 2–3,000 | 1,384.60 | 903.44 | 819.75 | 875.97 |
| 1,501–1,900 | 190.06 | 132.45 | 118.36 | 108.90 |

The poll path verifies a cartridge LDR from work RAM, an immediate CMP of the loaded register and a conditional branch back. It times a full iteration, checks that the branch returned and fetch timing repeated, and charges whole additional iterations up to the next device deadline or instruction limit. The pixel loop benefits from backed ARM word fetches at the cartridge's configured wait states and from restarting sequential arithmetic spans after intervening instructions. Loads, conditional VRAM stores and branch refills keep their ordinary semantics.

An isolated 600-frame run of the cartridge's pixel-copy inner loop used a repeating mixture of zero and nonzero source bytes. At the game's WAITCNT of 0x4014 the poll-only build took 454.60 ms and the combined build took 387.97 ms. At WAITCNT zero the same comparison was 231.19 versus 237.46 ms. Each result is the median of eight alternating runs. The synthetic workload measures the copy loop at a fixed guest frame budget.

Six-run fresh boots including startup for three controls gave stock and combined FPS of 4,727 and 4,713 in Power Rangers, 3,403 and 3,402 in WarioWare, and 4,715 and 4,700 in Sonic Advance 3. On all four ROMs, the two builds produced identical final framebuffer and WAV files across 3,000 frames (1,645,711 stereo frames per ROM). The machine differential test checks CPU and bus state, clock and destination pixels against timed stepping across multiple wait states and a change to the polled RAM word.

Final production check with six alternating 3,000-frame boots including startup: 2,214 FPS before, 3,740 FPS after, and 3,424 FPS for mGBA. All six Zaza pairs improved. The final board-game replay matched the baseline WAV and framebuffer, and all 269 ReleaseFast tests passed.

### Island Xtreme Stunts opening

Measured bd8a45e on ARM64 macOS with shared BIOS, software rendering, no input and six rotated runs from boot. Frame 200 shows the LEGO and EA publisher screen. Frames 1,500 and 3,000 show the English language selector. CPU times exclude frame 1.

| Frames | Zaza ms | mGBA ms | mGBA with idle detection disabled ms |
| --- | ---: | ---: | ---: |
| 2–100 | 48.24 | 28.57 | 28.77 |
| 101–200 | 18.42 | 12.10 | 12.31 |
| 201–300 | 33.87 | 19.59 | 19.49 |
| 301–400 | 70.12 | 41.95 | 42.05 |
| 401–500 | 21.31 | 11.45 | 11.54 |
| 2–3,000 | 354.84 | 253.09 | 253.10 |

During frames 301–400, Zaza's Thumb interval runner held 175 of 690 host samples. mGBA's ARMRunLoop held 108 of 435. Single-stepping mGBA every tenth frame starting at frame index 305 counted 275,926 of 781,155 guest instructions between 0x08008100 and 0x080082FF. The loop at 0x08008298 accumulates bits from a source byte, shifts a memory-backed mask, and increments the source pointer when the mask reaches zero. Measure time spent in this region on both emulators before extending Thumb translation. Guest instruction share alone cannot establish its share of the host-time gap.

Framebuffers matched at GBA color depth at 29 of 30 checkpoints spaced 100 frames apart. At frame 400, 6,998 of 38,400 pixels differed. The mGBA image had no exact Zaza match within three frames in either direction. The cause remains open.

A follow-up sampled the live guest PC during 32 runs per emulator across frames 301–400. Scaling sample shares by the uninstrumented CPU medians gives 28.6 ms for Zaza and 16.8 ms for mGBA in 0x08008100–0x080082FF. The bit loop at 0x08008298–0x080082CE accounted for only 3.5 and 2.5 ms respectively. These estimates include host work while the guest PC remains in range, including device calls. Zaza had 69 unresolved samples out of 2,160, retained in the denominator.

The hottest 32-byte block, 0x08008240–0x0800825F, accounted for roughly 6.8 versus 3.9 ms. At 0x08008256 all 3,113 executions traced across the ten sampled frames had r2 = 0x040000D4 and r12 = 0x80000001. The following stores program DMA3 source, destination and control for one immediate halfword transfer, then read the control register. Measure transfer setup and execution separately from Thumb dispatch before choosing an optimization.

Splitting the same 32-run samples by host stack yielded 211 Zaza and 131 mGBA samples in the DMA setup block. Estimated milliseconds for Zaza / mGBA were 2.69 / 1.04 in Thumb execution, 0.81 / 1.01 in generic bus reads and writes, 0.58 / 1.21 programming DMA, 0.36 / 0.27 servicing DMA, 1.04 / 0.24 advancing clock and devices, and 1.36 / 0.12 elsewhere. Transfer service takes precedence over register programming in stack attribution. The figures apply only while the guest PC is in the block. Asynchronous work can fall outside it. Only 11 and 9 samples landed in transfer service, respectively.

Of the 48 Zaza samples in runThumbInterval, inline symbols placed 24 directly in streamRomThumb. Other samples included timed single steps, instruction fetches and deferred bus flushes. Count stream exits, fallback instructions and retired instructions per stream by guest PC to test whether repeated handoffs around MMIO explain this excess.

Counted device updates directly in diagnostic builds of both emulators across frames 301–400 from boot with the same BIOS and no input. Zaza counts nonzero calls to advanceTimers. mGBA counts mTimingTick calls and cycles passed to its event scheduler. These measure how frequently the two implementations account for elapsed time at those entry points. Individual calls perform different work.

| ROM | Zaza updates | mGBA ticks | Guest cycles per update, Zaza / mGBA | Zaza updates of 16 cycles or fewer | mGBA ticks of 16 cycles or fewer |
| --- | ---: | ---: | ---: | ---: | ---: |
| Island Xtreme Stunts | 1,154,296 | 463,457 | 24 / 61 | 938,367 | 214,173 |
| ziggba interrupts | 156,877 | 164,651 | 179 / 171 | 87,801 | 22,609 |
| Yu-Gi-Oh! Dungeon Dice Monsters | 11,663 | 99,121 | 2,408 / 283 | 8,158 | 27,284 |

Island spent 1,134,923 of its updates on the before-overflow fast path (98.3%). It flushed previously deferred cycles 451,838 times. mGBA dispatched 401,210 event callbacks. Both accounted for exactly 28,089,600 cycles in Island. The two controls agreed on elapsed guest cycles within seven cycles. The excess update frequency is workload-dependent.

The retained change writes the source and destination registers of disabled DMA channels without flushing deferred device cycles or ending the CPU batch. Bus arbitration and access charges precede the write. Count/control and enabled-channel accesses follow the existing synchronization path. Ten alternating stock/candidate pairs on frames 301–400 measured 69.35 / 65.13 ms on Island (all ten faster), 24.07 / 23.92 ms on interrupts and 3.98 / 3.95 ms on Yu-Gi-Oh. Frame 400 matched stock for each ROM. Island's 3,000-frame replay matched the stock framebuffer and WAV with 1,645,711 stereo samples.

Recounting after the change confirmed 850,189 timer updates and 351,586 deferred flushes on Island, with the same 28,089,600 guest cycles. Interrupts kept exactly the same counts. Yu-Gi-Oh removed 400 timer updates. All 269 unit tests passed.

### What still flushes the clock in Island Xtreme Stunts

At d4c5eb8, counters attributed all 351,586 nonempty deferred-clock flushes during frames 301–400. Of these, 108,753 occurred on return from the CPU batch, 46,906 when a streamed instruction reached the deadline, 23,456 when a timed instruction ended its interval, and 172,471 at peripheral accesses. Every batch-return flush happened while guest time was still below the current deadline.

DMA3 count/control (0x040000DC) caused 102,543 flushes. Separate read and write counters recorded 102,240 writes and only 303 reads. Other frequent register offsets were IE at 0x200 (23,332), WIN0H at 0x040 (22,595) and VCOUNT at 0x006 (19,878). A diagnostic variant allowed passive count/control reads on disabled DMA channels with no pending or active immediate transfer and no read observer. It matched Island’s stock 3,000-frame WAV and final framebuffer. In ten alternating pairs the median on frames 301–400 was 68.12 ms stock and 67.92 ms with the variant, with only five pairs improving. Dropped the variant.

Exit PCs identify 85,484 of 108,753 early flushes (78.6%) in Island’s IRQ wrapper and BIOS return. IWRAM 0x03005000 (wrapper entry) accounted for 19,600, 0x030050F4 (after switching CPU mode) for 19,910, 0x0300510C (return from the callback) for 23,010, and BIOS 0x00000138 for 22,964. The frame-351 IWRAM dump confirms the mode switch and callback branch. These are counts of host batch boundaries, not host-time measurements. The next experiment is to retain the existing absolute deadline across those runner transitions and measure the whole interval, checking IRQ delivery and checkpoint parity against stock.

### Comparing Island Xtreme directly with mGBA after the DMA change

On d4c5eb8, six rotated no-input openings with the same BIOS and software video gave 336.63 ms Zaza versus 252.73 ms mGBA across frames 2–3,000. Frames 2–500 took 179.47 versus 114.79 ms. Frames 301–400 had the largest absolute gap, 65.10 versus 42.61 ms. mGBA with idle detection disabled took 42.07 ms there.

Across 192 sampling runs per emulator in that interval, scaling host leaf-symbol shares by those uninstrumented times put CPU dispatch and instruction handlers at about 42.8 versus 22.3 ms, clock/audio at 4.1 versus 2.6 ms and DMA at 3.8 versus 3.2 ms. Inlining and differences in function boundaries limit this host comparison.

For comparable guest regions, restricting to runs with a valid guest PC in at least 95% of samples left 101 Zaza runs (2,428 samples) and 173 mGBA runs (1,699 samples). The IRQ wrapper at 0x03005000–0x03005137 plus BIOS 0x128–0x140 took an estimated 13.8 versus 5.0 ms. The cartridge decoder region at 0x08008100–0x080082FF took 23.5 versus 15.2 ms. Unfiltered runs left 31% of Zaza PCs and 4% of mGBA PCs unattributed, so treat the two regions as comparable leads. Neither comparison isolates the cost of a clock flush or a runner switch.

### Streaming disabled DMA address writes in Island Xtreme Stunts

The cartridge routine repeatedly programs DMA source and destination addresses with word stores. At d4c5eb8 these writes already avoided a clock flush, but they still caused the CPU instruction stream to hand off to the full bus path. The stream now handles a word write when the addressed channel is disabled, the data beat fits the budget and no immediate DMA is pending. The enable write still uses the timed bus. Aligned DMA word writes update the whole register, sharing channel masks and enable latching with narrower stores.

In 12 rotated three-way runs of frames 301–400, stock took 65.03 ms, whole-register word writes took 64.29 ms, and keeping the address writes in the stream as well took 61.24 ms. The combined change beat stock in all 12 pairs. The same interval took 24.06 / 23.81 ms on ziggba interrupts and 4.01 / 3.97 ms on Yu-Gi-Oh (stock / combined). Island, Power Rangers, WarioWare and Sonic Advance 3 each matched stock on their final framebuffer and all 1,645,711 stereo samples from a 3,000-frame replay. All 270 tests passed, including comparing DMA setup, enable and readback across HBlank against single stepping with cartridge prefetch on and off.

In a separate nine-run rotated comparison including mGBA, frames 301–400 took 66.64 / 62.39 / 43.22 ms and frames 2–3,000 took 343.95 / 335.69 / 255.71 ms (stock / combined / mGBA). The peak interval closed 18% of the CPU-time gap.

### Replaying IRQ selection in Island Xtreme’s internal work RAM

Starting at 56924cd, Zaza attempted IRQ-vector replay 23,015 times during frames 301–400. mGBA reached the vector 22,994 times in the same interval. Zaza’s old replay returned zero steps on 19,626 entries. A changing foreground return address selected a parameterized recording that stopped when the BIOS jumped into writable handler code.

The recorder now guards IWRAM instruction fetches using its RAM dependencies. It tracks the flags that ANDS immediate overwrites, follows EQ/NE branches with a known Z, and preserves incoming C or V when a status read or the final CPU state needs them. MOV can overwrite a register holding an interrupted status word. This let 15,703 entries reach the mode-switch instruction at 0x030050F0 after 31 guest instructions. The zero-step count fell to 4,300. A separate Thumb change maintains the sequential fetch address in a local variable and takes branch redirects from the handler.

In 12 rotated comparisons on ARM64 macOS, the Island interval took 62.62 ms stock, 58.09 ms with IRQ replay alone and 56.99 ms with both changes. Every pair improved. Ziggba interrupts took 24.29 versus 23.76 ms with both changes, and Yu-Gi-Oh took 4.07 versus 3.93 ms. The initial longer-replay trial rejected previously supported writeback forms and regressed on interrupts; the retained version preserves those forms.

| Island frames, nine rotated no-input openings | Stock Zaza CPU ms | New Zaza CPU ms | mGBA CPU ms |
| --- | ---: | ---: | ---: |
| 301–400 | 61.53 | 55.89 | 42.52 |
| 2–3,000 | 328.61 | 316.03 | 252.23 |

Sharing the device deadline across runner transitions took 62.50 versus 62.51 ms stock. Streaming masked IWRAM ARM instructions, wider direct Thumb dispatch, and enabling existing short native Thumb groups with cartridge prefetch also failed to improve Island. Comparing adjacent replay dependencies as a contiguous span added no benefit. The game used WAITCNT 0x4314 in the profiled scene.

All 271 tests passed. A differential test covers a writable handler, a changed instruction that reverses a branch, all 16 incoming flag combinations, saved status and elapsed cycles. Serialized machine state matched stock at 144 checkpoints over eight ROMs. Island, Van Helsing, WarioWare and Power Rangers each matched the stock final framebuffer and all 1,645,711 stereo samples over 3,000 frames.

Across 30 further runs per build over frames 301–400, the largest host symbol in Zaza was runThumbInterval (310/1,131 samples stock, 273/1,105 after). The largest in mGBA was ARMRunLoop (158/824). These functions have different boundaries. Attribute the samples inside runThumbInterval to individual host instructions and guest blocks before choosing another optimization. The profiler did not resolve guest PCs in this run.

A host-instruction profile of the updated build across 100 no-input openings placed 451 of 555 runThumbInterval samples in the ROM Thumb interpreter's inner loop during frames 301–400. Of those, 151 landed around the loop bounds and deadline checks, 146 around opcode fetch and handler dispatch, and 143 after dispatch in flow and fetch timing code. The handler-table load alone collected 88 samples. These are sampled PC locations, not independent latency measurements. In a second 100 openings, reading the live guest cursor from ARM64 register w22 only at verified dispatch PCs placed 84 of 235 samples in 0x08008100–0x080082FF. The busiest individual 32-byte block was 0x08007DE0 (17 samples). The overhead spans multiple guest blocks. Test amortizing the per-instruction checks across straight-line Thumb sequences with predictable timing and a fallback near device deadlines. Compare the complete window against stock with prefetch enabled.

### Earthworm Jim 2 dispatches a null VBlank callback on direct cartridge startup

On ARM64 macOS at `bf25f38`, Earthworm Jim 2 (USA), SHA-256
`548f4dc97231e3c4ccf844600eecdb6a119cf85df82f7eaf99357c3288cf38d4`,
reached 1,144 FPS to mGBA’s 5,766 in the standard 3,000-frame benchmark.
Zaza showed solid white at frame 3,000 while mGBA rendered the game. The
direct-start comparison measures different guest execution.

Frames 101–200 took 86.56 ms of CPU on Zaza, 4.23 ms on mGBA with idle
detection and 4.24 ms with it disabled (three runs). In that window, 295 of
641 Zaza host samples landed in `runArmInterval`. A single-instruction trace
identified the repeated work. At emulated cycle 777,303 the guest IRQ
dispatcher executed `bx r0` at `0x080001E8` with a zero target from VBlank
callback slot `0x030067E8`. The next eleven observed calls to address zero
were 68 cycles apart. In the normal batched build, the CPU was still in the
bundled BIOS delay loop at the boundaries of frames 150 and 300.

Starting both emulators at BIOS reset instead gave 3,729 FPS on Zaza and
5,032 on mGBA (three paired whole-process runs). Seven of twelve sampled
framebuffers matched at GBA color precision. Five differed, including 14,139
of 38,400 pixels at frame 500 and 312 at frame 3,000. Keep this separate from
a verified same-workload speed comparison.

A scratch direct-start build advanced the device clock to scanline 126,
117 cycles before HBlank, before executing cartridge code. This mirrors the
LCD phase chosen by mGBA’s GBASkipBIOS. That single change let the game start.
Its frame 500 matched mGBA’s direct-start image pixel for pixel at GBA color
precision. At frame 3,000, 569 pixels still differed. The direct-start path now uses this phase for all cartridges. In the
first level, branching from a checkpoint at frame 2,416 and holding Right
for 60 frames moved Jim and scrolled the camera compared with an idle branch.

Across the other nine ROMs in the same sample, all reached frame 3,000. The
pixel difference counts against mGBA at frames 500 and 3,000 held steady in
eight. Tekken Advance still matched at frame 500, while its frame 3,000
difference grew from 16,806 to 18,850 pixels. Searching mGBA frames 2,970–3,030 put the closest match at
frame 3,002 before the change (6,554 differing pixels) and frame 3,003 after
(6,524 differing pixels). A timing offset explains part of the discrepancy.

### Deal or No Deal spends its opening in a BIOS copy and a RAM poll

At `407ffb9` on ARM64 macOS, Deal or No Deal (USA) reached 7,669 FPS against
mGBA’s 9,745 over 3,000 frames from direct cartridge startup (three paired
whole-process runs, no input). All twelve sampled frames matched at GBA color
precision. ROM SHA-256: `325d8ed603759f5c5d566bb6d10b7f8493daef1b132c4144391367df75d719c6`.

Across frames 2–3,000, median process CPU time was 366.5 ms on Zaza and
277.5 ms on mGBA. Turning off mGBA idle detection raised its time to
812.6 ms. Its detected loop at `0x08000332` polls a signed halfword at
`0x03000590` until it becomes nonzero. Both the CPU-time gap and the poll
persist well beyond startup.

In frames 1,001–2,000, 265 of 495 resolved Zaza guest-PC samples fell in
the bundled BIOS copy loop at `0x448–0x454`. Another 161 fell in the RAM
poll. These are sampled guest locations and can include device work while
the guest PC is stationary. Independent host samples placed 321 of 1,795
directly in ARM block-transfer dispatch or the register-word transfer helper.
The BIOS ARM runner exits to generic dispatch for the conditional eight-word
LDM/STM pair. Test keeping those transfers in the BIOS runner when the
memory mapping and remaining device budget permit. Measure the poll separately.

The BIOS ARM runner now reuses the mapped block-transfer implementation for
LDM and STM. Unsupported transfers or insufficient cycle budgets fall back
before changing guest state. In nine rotating runs with the same settings,
the median went from 7,493 to 8,152 FPS against mGBA’s 9,441. All nine pairs
improved. The 3,000-frame wall-time gap fell from 82.6 to 50.3 ms.

All 303 unit tests passed, including a conditional eight-word EWRAM-to-VRAM
copy compared with single stepping at the exact cycle budgets and one cycle
short. The final framebuffer and full WAV matched stock byte for byte.
Across ten commercial ROMs the pixel difference counts against mGBA at
frames 500 and 3,000 were unchanged. The next target is the signed-halfword
poll at `0x08000332`.

### Deal or No Deal’s RAM poll and the Direct Sound refill deadline

The four-instruction Thumb loop at `0x08000332` polls a signed halfword at
`0x03000590`. The game increments it at `0x080007C4`. In frames 1,001–2,000,
Zaza entered the poll at its four PCs 439,546 times. It reused a cached RAM
loop on 230,280 entries and extended it across a display edge 178,516 times.
Returning a newly learned loop to the scheduler immediately gained only 1.1%
over the full opening, so that trial was dropped.

Timer 0 drives Direct Sound without raising an interrupt. A verified RAM poll
now runs across quiet timer ticks up to the earliest possible FIFO refill.
Audio still consumes every sample through the normal device clock. An enabled
timer IRQ or cascaded timer retains the next-overflow deadline. Serial,
display, DMA and frame boundaries still bound the run.

The timing suite compares a poll against single stepping through FIFO clocks
and a VBlank DMA wake. A separate test checks the predicted refill against
the FIFO implementation for all queue depths and output-stage positions. All
304 tests passed. Across the ten commercial ROMs in the sample, the final
framebuffer and all 3,000 frames of PCM matched the prior executable byte for byte.

Nine rotating whole-process runs of the 3,000-frame opening on ARM64 macOS
gave median throughput of 8,229 FPS before, 9,966 after, and 9,434 for mGBA.
The updated release executable beat both references in eight of nine rounds.
Its first run took 474 ms, and the remaining eight took 298–309 ms.

### CodeBreaker waits for scanline 159 with a Thumb ROM literal load

At `ff40b0b`, the unlicensed USA CodeBreaker image (SHA-256
`25f233be580c705f32f98772b58d9955feee1458183b364e2f8e4ceee0fe800c`)
reached its game list in both cores. Nine of twelve sampled frames matched
at GBA color precision. Frame 1 differed completely, frame 1,500 differed
at 93 pixels and frame 3,000 at 95 of 38,400 pixels. The benchmark uses no
attached game or input. Across frames 2–3,000 Zaza used 1,698 ms CPU, mGBA
846 ms with idle detection, and mGBA 820 ms with detection disabled.

In a separate mGBA single-instruction trace starting after frame 2,800,
390,811 of 400,000 instructions were in the six-instruction Thumb loop at
`0x08001B92–0x08001B9C`. Each iteration loads the VCOUNT register address
from a ROM literal, reads the scanline, masks it to eight bits and branches
until it equals 159. A second loop waits for the line to change. In frames
2,801–3,000 Zaza had 286/833 host samples in the Thumb interval runner and
98/833 in a bus read. mGBA also spent host time executing the loop. Zaza’s
poll learner accepts a stable VCOUNT read but rejects the preceding
PC-relative word load, so it cannot learn a complete iteration.

A scratch build admitted PC-relative loads from backed, ordinary ROM into
the read-only Thumb poll learner. It used the existing bus access and the
existing LCD deadlines. All twelve CodeBreaker frame captures and the
complete 3,000-frame WAV matched the stock executable byte for byte.

Seven rotating 3,000-frame runs per emulator on ARM64 macOS gave median FPS
of 1,818 stock, 6,733 in the trial and 3,679 for mGBA. Across the other nine
ROMs in the draw (three pairs each), the median per-ROM change was -0.7%,
ranging from -4.3% to +3.2%. Before enabling this generally, check
full CPU, fetch and bus state against single stepping at every loop phase
and measure unsuccessful poll-learning attempts on the slower controls.

The default Thumb poll learner now admits literal loads from backed cartridge
ROM. It also checks the next sequential ROM data address when learning or
reusing a loop, preserving that state even when a batch starts immediately
after the literal load. The regression test starts at all six loop phases
with Game Pak prefetch enabled and disabled, comparing CPU state, bus state
and elapsed cycles against single stepping through the VCOUNT change.

Seven rotating runs of the final release CLI gave 1,784 FPS before, 6,673
after and 3,616 on mGBA. All twelve CodeBreaker frame captures and the full
3,000-frame PCM recording matched stock.

### Yu-Gi-Oh! Ultimate Masters waits on an IWRAM flag

At `39f778c`, the USA ROM ran its first 3,000 display frames without
input at 2,204 FPS on Zaza and 3,026 FPS on mGBA (ARM64 macOS, software
video, median of three paired whole-process runs). In a separate CPU-time
profile of frames 2–3,000, Zaza took 1,287 ms, mGBA took 849 ms, and
mGBA with idle detection disabled took 1,291 ms.

mGBA identified the Thumb loop at `0x080F4BB6`. It reads a halfword at
`0x03000184`, copies the mask from r3 with `adds r0,r3,#0`, tests bit
zero with AND and CMP, and branches back while clear. Trace the flag's
writers and count Zaza's loop iterations and skipped cycles before
changing the recognizer. Active execution also spends time in the IWRAM
sample mixer. The mGBA toggle measures the benefit of its idle detection
across the run and does not isolate the cost of this individual loop.

Both cores reached the New Game screen. At frame 500, all 4,556 differing
pixels fell into four color pairs, each within one RGB555 level per
channel. Samples at frames 10, 50, 100, 200 and 300 matched exactly.

Tracing the title sequence showed the guest clearing bit zero at
`0x080F4BA6` and setting it again at `0x080F4A2C`. Over 3,000 frames,
1,333,434 of 1,388,308 interval entries inside the loop returned a cached
RAM poll. None extended across scanlines. DISPSTAT requested HBlank on
every visit, but the title's IE snapshot (0x2601) masked that source.
Allowing a RAM-only wait to span masked HBlanks preserves the IF latch
and retains the existing DMA, timer and IRQ boundaries. Five rotated
whole-process runs gave 2,216 FPS stock, 2,368 with the change, and
3,071 on mGBA. All twelve sampled framebuffers matched stock.

At frame 500 the differences concentrate in the title and copyright
shadows. The display registers sampled at the frame boundary showed
alpha blending with equal weights (BLDCNT 0x1842, BLDALPHA 0x0808).

### Ultimate Masters mixer after the masked-HBlank change

At `7a3f30f`, seven alternating ARM64 macOS runs timed frames 501–1,000
from boot with software video and no input. Both cores returned from the
guest mixer 11,000 times. The probes bracketed the entry push at
`0x03004C0C` and the return pop at `0x03004DDC`. Zaza's block-transfer
hooks missed 1,373 entries. Comparing the other 9,627 calls by return
ordinal gave median elapsed times of 124.4 ms on Zaza and 72.6 ms on
mGBA. The whole instrumented window took 223.2 and 156.5 ms respectively.
These are inclusive timings, including device work during each call.

A separate 400,000-instruction mGBA trace at frame 700 contained 3,706
signed sample loads at `0x03004E20` with a cartridge base, and 7,195
right-channel accumulator loads at `0x03004E44` with an IWRAM base.
Unlike WarioWare's paired MLA interpolation, the voice loop computes two
gains using flag-setting multiplies and conditionally corrects their signs.
Its inner loop at `0x03004E3C–0x03004E64` updates two signed halfwords
and can reuse the sample until the phase crosses a boundary. A bounded
native translation of that inner loop is a smaller first experiment than
translating the whole mixer. Verify the early count exit, phase exit, RAM
writeback and device deadline against timed execution.

### Shared stereo PCM mixing

The output mixer evaluates each routed PSG generator once per sample for
both speakers and the optional pre-mute channel meter. In a synthetic
12-million-sample capture with all six channels routed, seven alternating
ARM64 ReleaseFast runs took 183 → 83 ms of median process CPU time without
meters and 569 → 90 ms with meters. Five paired 1,000-frame WAV captures
each of Ultimate Masters, Power Rangers: Time Force and WarioWare, Inc.
produced byte-identical WAV and final BMP files. These measurements cover
the emulator's output stage. The ARM routines games use to prepare FIFO
data execute separately and retain their original cost.

### Register jumps inside guest ARM mixers

At `f3d82c6`, routing immediate signed halfword loads through the existing
mapped halfword fast path left Ultimate Masters flat across seven paired
1,000-frame captures. Dropped the change. Instead, the mapped ARM runner
now follows an unshifted MOV to PC when both refill words are in its mapping
and the three fetches fit before the deadline. Ultimate Masters uses a
conditional form to revisit the source-sample loop. A matched synthetic
ROM from the Famicom Zelda experiments fell from 157.5 to 66.3 host
instructions per guest instruction, and from 20.0 to 8.4 host cycles.

On ARM64 macOS, seven rotated 3,000-frame boots of Ultimate Masters gave
2,192 FPS stock, 2,250 candidate and 2,911 mGBA (median elapsed time).
All seven candidate boots beat stock. Across seven 1,000-frame WAV captures,
median process CPU time changed by 432.5 → 421.7 ms on Ultimate Masters,
197.5 → 198.3 ms on Power Rangers: Time Force, and 364.7 → 371.4 ms on
WarioWare, Inc. WAV and final BMP matched stock for all three games.
The differential test checks both outcomes of a conditional MOV to an
odd address, including rejection one cycle short of a full ARM refill.

### Ultimate Masters after the register-jump change

At `6423437`, five interleaved ARM64 macOS CPU-time runs from fresh boot
with no input and software video measured 1,149.6 ms on Zaza and 835.6 ms
on mGBA for frames 2–3,000. Frames 501–1,000 took 202.1 and 147.8 ms.
Forty separate sampling runs per core attributed approximately 46.7 vs
27.5 ms to the voice loop at `0x03004E20–0x03004E70` and 25.4 vs 14.6 ms
to the output loop at `0x03004D00–0x03004D5C`. These estimates use the
sampled guest PC with an active ARM execution or transfer host function,
scaled by uninstrumented process CPU time. Device and rendering work
at the same guest PCs is excluded.

Separate counters found 2,300,519 successful native entries in 5,357,404
JIT probes in the voice loop, retiring 5,389,485 guest instructions.
In the output loop, 693,264 of 3,502,165 probes succeeded and retired
1,386,528 instructions. All observed visits had a live JIT cache. The
guest ran in system mode at all attributed mixer samples.

Two independent sets of twelve rotated runs suppressed native block entries
by their starting guest PC only during frames 501–1,000. Suppressing voice
entries changed median paired window time by +0.02 and −0.41 ms. Suppressing
the output-loop entries saved 1.81 and 1.28 ms. Suppressing all mixer entries
saved 4.17 and 3.05 ms. End-frame BMPs matched within both sets.
This control includes the diagnostic range check in every configuration.

Inside the voice loop, the stereo accumulator loads, additions and stores
at `0x03004E44–0x03004E58` accounted for about 20.5 vs 10.9 ms under the
same sampling method. A general JIT experiment should keep a work-RAM
load, arithmetic and store within one native block. Measure block length,
the accumulator span and the whole window, with deadline and code-alias
checks, before extending the approach.

### Compiling work-RAM halfword arithmetic across loads and stores

Against `6423437`, the ARM64 JIT compiles straight-line ARM blocks that
load signed or unsigned halfwords, do register arithmetic, and store
halfwords relative to a common base. It checks the whole work-RAM span,
instruction limit and device budget before writing. IWRAM mirrors that
overlap the code or either prefetched successor fall back. No ROM identity
or guest address participates in production dispatch.

In seven rotated 3,000-frame Ultimate Masters boots, stock reached 2,391
FPS, the candidate 2,604 and mGBA 3,058. All seven paired boots improved.
In twelve alternating measurements of frames 501–1,000, median process CPU
time fell from 227.2 to 203.0 ms and retired host instructions from 4.69
to 4.29 billion. Counters recorded 503,225 entries retiring 3,002,844
guest instructions in the new traces, all starting in the stereo
accumulator sequence. A standalone checked ROM repeating the six
accumulator instructions plus pointer reset and loop control fell from
141.9 to 54.2 retired host instructions per guest instruction.

Across seven paired 1,000-frame WAV captures, median process CPU time
changed by 393.2 → 370.3 ms on Ultimate Masters, 191.5 → 189.7 ms on
Power Rangers: Time Force, and 356.2 → 362.3 ms on WarioWare, Inc.
Across 3,000 frames each, the full WAV and final BMP matched stock for
these three games, Crash Bandicoot: The Huge Adventure and Golden Sun.

A same-binary control suppressed only new trace compilation at accumulator
entry PCs. Enabling those entries saved a median paired 21.1 ms in twelve
alternating 500-frame windows and reproduced the same final framebuffer.

### Keeping the signed scale and shift together in the mixed-output loop

Against `0e95e9c`, Yu-Gi-Oh! Ultimate Masters's loop at
`0x03004D00–0x03004D5C` reads signed bytes in EWRAM, scales them,
adds IWRAM accumulators and writes bytes and halfwords. Both lanes use
MULS followed by ADDMI and ASRS. The ordinary ARM64 JIT now tracks which
NZCV bits the block produced. MULS can supply N/Z to ADDMI, and a shifted
MOVS supplies N/Z/C while preserving incoming V. A predicate that needs
an unavailable bit uses the existing fallback. No cartridge identity or
guest address participates in production dispatch.

A checked benchmark cartridge ran the original 24-instruction loop at
the same RAM addresses with positive and negative input. Including loop
setup, median host cycles per guest instruction across seven rotations
were 24.26 stock, 18.13 candidate and 13.70 mGBA. In twelve alternating
500-frame windows, a same-binary control enabling new translations only
at the mixed-output loop relative to otherwise identical code saved
5.85 ms of paired CPU time. The complete change saved 15.29 ms over
frames 501–1,000 against stock and reduced retired host instructions
from 4.29 to 3.89 billion.

Seven rotated 3,000-frame boots on ARM64 macOS gave 2,656 FPS stock,
2,872 candidate and 3,120 mGBA. Seven paired 1,000-frame capture runs
gave 366.7 → 338.1 ms on Ultimate Masters, 196.7 → 195.1 ms on Power
Rangers: Time Force and 353.0 → 349.0 ms on WarioWare, Inc. The native
differential test covers aliased multiply/shift destinations, all incoming
NZCV combinations, each immediate shift kind, and conditional consumers
of both freshly produced and preserved flags.
All fourteen tests in the native-filtered run passed. The full WAV and
final BMP matched stock after 3,000 frames each of Ultimate Masters,
Power Rangers: Time Force, WarioWare, Inc., Crash Bandicoot: The Huge
Adventure and Golden Sun.

### Cubix scanline callback and unsuccessful Thumb poll discovery

At `047d9ea`, frames 1,001–2,600 of the original USA ROM used software video, the same BIOS, and no input. A probe counted 359,520 executions of the callback's final BX on Zaza. mGBA executed it 358,215 times. The executed direct branches in the routine all went forward. Its VCOUNT halfword load at `0x080298FE` accounted for all 168,289 rejected instructions in Zaza’s ordinary ROM Thumb stream in this address range. Zaza's read-only poll learner completed 1,865,758 guest instructions here, excluding its arithmetic-span shortcut. These counts overlap some scalar instruction counters.

Over 40 profiled runs per emulator, 4,672 of 15,185 Zaza samples and 3,134 of 12,685 mGBA samples had the guest PC in `0x080298F4–0x08029AA2`. Scaled to the uninstrumented CPU medians, the routine accounted for about 145 versus 90 ms. This includes device work while the guest PC was in range. Zaza's Thumb interval runner accounted for about 55 ms there and mGBA's ARMRunLoop about 23 ms. Compiler inlining affects the boundaries of those symbols. [Samples by host function and guest PC](../.zig-cache/bench/cubix/attribution-summary.txt)

Each isolation test used one diagnostic executable with its switch off and on, in 16 alternating pairs. All switches preserved the final framebuffer and complete stereo output through frame 2,600. The ROM was unchanged. Costs below are median paired differences for frames 1,001–2,600.

| Diagnostic enabled inside the callback | CPU ms change | Host instructions change | Faster pairs |
| --- | ---: | ---: | ---: |
| Skip new read-only poll searches, retaining cache hits | −17.13 | −289 million | 14/16 |
| Complete the VCOUNT load in the normal Thumb stream when safely before the next event | −4.05 | −111 million | 10/16 |
| Execute a predecoded handler selected by guest PC for each instruction | +22.42 | +622 million | 1/16 |
| Group up to eight adjacent instructions with their exact fetch timing | −27.66 | −669 million | 16/16 |

The grouped version also increased the cost of the disabled interpreter. In a separate 12-run comparison against the production executable, the enabled version took 485.28 ms versus 483.78 ms for production and 377.13 ms for mGBA. [Poll control](../.zig-cache/bench/cubix/poll-ab.log) · [VCOUNT control](../.zig-cache/bench/cubix/vcount-ab.log) · [Block versus production](../.zig-cache/bench/cubix/block-production.log)

Selecting the compiled stream only on entry to the callback range gave 461.95 ms versus production's 469.04 ms and mGBA's 359.08 ms. The fixed-PC diagnostics serve only to isolate costs. [Entry-selected block comparison](../.zig-cache/bench/cubix/block-entry-production.log)

A ROM-independent trial retained successful poll-cache hits and skipped seven subsequent searches at a PC after discovery stopped before completing one loop. Cubix took 462.10 ms versus 481.19 ms stock and 369.71 ms for mGBA (ten of twelve paired runs improved). CodeBreaker used 3.15% more CPU across frames 2–3,000 in six paired controls. A narrower cache admitting only straight-line paths observed to reach an unsupported instruction was essentially flat in Cubix (476.59 versus 478.21 ms, six of twelve pairs improved). Both trials matched production's final frame and audio through frame 2,600. Keep the normal interpreter and test triggering discovery at observed backward branches while retaining existing hits. [Generic trial](../.zig-cache/bench/cubix/generic-poll.log) · [Controls](../.zig-cache/bench/cubix/generic-controls.log) · [Straight-line trial](../.zig-cache/bench/cubix/linear-production.log)

Six alternating pairs per ROM compared four discovery changes with the same production binary. Times below are median host CPU milliseconds. Each row has its own stock measurement.

| Discovery change | Cubix frames 1,001–2,600, stock → trial | CodeBreaker frames 2–3,000, stock → trial |
| --- | ---: | ---: |
| Track the most recent backward branch in the Thumb stream, allowing first-visit loads and self-branches | 478.11 → 499.98 | 458.47 → 465.79 |
| Remember forward paths that ended on an unsupported opcode for the rest of the frame | 472.37 → 466.12 | 452.20 → 470.80 |
| Start new searches only at scheduling boundaries, allowing existing hits after mid-interval transfers | 472.23 → 485.35 | 451.30 → 454.04 |
| Copy the initial register and fetch state after the first complete loop | 502.88 → 513.20 | 468.79 → 533.62 |

Deferring the snapshot forces a second real iteration before a newly discovered loop can repeat. The stricter branch-tracking prototype also missed first-visit cache opportunities in the mirrored RAM, display status and self-branch tests. [Forward-path controls](../.zig-cache/bench/cubix/forward-hint.log) · [Scheduling boundary controls](../.zig-cache/bench/cubix/interval-entry.log) · [Snapshot controls](../.zig-cache/bench/cubix/defer-snapshot.log)

The rejected scanline heuristic remembers the last scanline where each of 16 tagged PCs requested discovery while HBlank IRQ generation and delivery in IE were enabled. A visit on the next scanline defers a fresh search. A second visit on the same line can immediately start one. Existing poll-cache entries are checked first. The heuristic never skips guest instructions.

Six rotated runs on ARM64 macOS gave 470.08 → 460.73 ms in Cubix frames 1,001–2,600 (all six pairs improved, mGBA 361.54 ms). Across frames 2–3,000 Cubix took 731.46 → 719.84 ms and CodeBreaker took 445.89 → 449.41 ms. Six additional alternating pairs showed median paired CPU-time increases of 0.4% for WarioWare, 0.95% for The Ant Bully and 3.7% for ziggba interrupts (all six interrupt runs slowed). Both Cubix and CodeBreaker final framebuffers and complete WAV captures through frame 3,000 matched production byte for byte. [Timings](../.zig-cache/bench/cubix/scanline-final.log) · [Additional controls](../.zig-cache/bench/cubix/scanline-controls.log)

### Cubix callback replay with IRQs masked

On ARM64 macOS, a scratch cartridge called Cubix's original Thumb routine at its cartridge address 131,072 times in system mode. IRQs were masked, the display was forced blank and the driver used the default wait states. A synthetic state selected the common forward path through the effect table. A final checksum verified the tag accumulated across all calls. The fixed-input version replaced the VCOUNT literal with a pointer to IWRAM containing 24. The VCOUNT version read the live LCD register, so it also varied an internal arithmetic branch. Each core ran each fixture six times with alternating core order. Process counters between guest RUN and PASS markers include device advancement and driver overhead. Stock Zaza used the direct-bank release binary, whose CPU source matches the rollback.

| Host instructions per completed call, median | Zaza | mGBA |
| --- | ---: | ---: |
| Empty function returning the expected tag | 667 | 483 |
| Fixed-input routine | 7,631 | 4,899 |
| Live VCOUNT routine | 8,117 | 4,905 |

The fixed-input gap after subtracting each core's empty call was about 2,548 instructions per call. In a separate same-binary diagnostic, disabling new searches inside the routine reduced its count from 7,634 to 7,338. The stack-only cut measured 2,119 versus 1,606 instructions, and successive cuts through the fixed-input body measured 4,418 versus 3,040 and 6,669 versus 4,382. Cuts share a result-setting stub. These measurements isolate CPU work from IRQ delivery but still include device timing. [Replay measurements](../.zig-cache/bench/cubix/replay/results.json) · [Discovery control](../.zig-cache/bench/cubix/replay/poll-results.json)

A second series used an identical accumulator and sixty-four repetitions of either MOVS #24, LDRB from IWRAM, or LDRB from cartridge ROM. Each produced a checked result. Host instruction counts per call were 9,838 / 6,403, 22,347 / 10,602 and 16,337 / 10,387 respectively (Zaza / mGBA). Suppressing new searches in the IWRAM kernel reduced the diagnostic Zaza count from 22,353 to 14,049. The same switch made the arithmetic kernel more expensive. Treat these kernels as differential probes, not estimates of the mixed game's speedup. [Matched kernels](../.zig-cache/bench/cubix/replay/matched.json) · [Matched discovery controls](../.zig-cache/bench/cubix/replay/matched-poll.json)

### Separating the RAM operand from the instruction fetch

An isolated ReleaseFast binary had two independent switches in read-only Thumb execution. The first routed already-validated RAM loads through the work-RAM accessor with normal DMA arbitration and timing. The second fetched the queued halfword directly for backed instructions in the first Game Pak window with prefetch disabled, using the standard wait-state and bus-latch updates. Six rotated runs per setting gave these median retired host instructions per call.

| Checked fixture | Both switches off | RAM operand only | Instruction fetch only | Both |
| --- | ---: | ---: | ---: | ---: |
| 64 IWRAM byte loads with accumulation | 22,683 | 21,538 | 21,315 | 20,895 |
| Mixed callback, fixed input | 7,637 | 7,630 | 7,621 | 7,618 |
| Mixed callback, live VCOUNT | 8,124 | 8,118 | 8,106 | 8,105 |

On the original Cubix cartridge, frames 1,001–2,600 took 475.94, 475.91, 478.16 and 476.50 ms respectively. Each alternative won three of six pairs against both switches off. All four settings matched stock's final framebuffer and full audio through frame 3,000. Dropped both changes. The synthetic IWRAM loop substantially overstates their contribution to Cubix. [Checked kernels](../.zig-cache/bench/cubix/replay/load-cost.json) · [Original-ROM controls](../.zig-cache/bench/cubix/load-cost-game.json)

Three independent release binaries replaced the ordinary ROM Thumb stream's indirect handler call with an in-loop switch. The first grouped full instruction words by opcode family. The second switched on the ten decode bits. The third also preserved stock’s compile-time immediate shift amounts. Five rotated runs after all builds stopped measured these median CPU times for Cubix frames 1,001–2,600.

| Stock Zaza | Full-word family switch | Ten-bit family switch | Ten-bit switch with specialized shifts | mGBA |
| ---: | ---: | ---: | ---: | ---: |
| 467.62 ms | 695.89 ms | 572.28 ms | 551.72 ms | 361.69 ms |

All three switches also retired more host instructions in the fixed-input callback across six runs. A fourth implementation expanded every one of the 1,024 decode entries separately. Compilation was stopped after 13 minutes without a release executable, so it has no timing result. Keep stock dispatch. [Game timings](../.zig-cache/bench/cubix/compact-clean-game.json) · [Checked replays](../.zig-cache/bench/cubix/replay/compact-layout.json)

### Cubix callback condition flags and cartridge wait states

A diagnostic used the same ROM and executable in both modes. At 27 Thumb instruction addresses in the scanline routine, the guest overwrites the condition flags before using them in ordinary control flow. The experimental mode computed only the register result at those addresses. The address list was a measurement aid. An interrupt between a producer and its overwriter can expose the intermediate flags, so this implementation is unsuitable for general emulation.

In nine rotated checked replays of 131,072 calls, the fixed-input callback retired 8,389 host instructions per call with normal flags and 8,181 with omission. Stock took 7,632. On the real game, frames 1,001–2,600 retired 11.295 versus 11.223 billion instructions. All twelve pairs retired fewer instructions, but only five used less CPU time (median paired time increased 1.26%). Both modes reproduced stock's final framebuffer and all 1,645,956 stereo samples through frame 3,000. [Checked replay](../.zig-cache/bench/cubix/replay/flag-results.json) · [Game pairs](../.zig-cache/bench/cubix/flag-cost-game.json)

A separate fixture-only build removed flag generation for the relevant shifts, three-operand arithmetic, MOV/ADD immediate and AND without any guest-address check. The IRQ-masked checksum driver and fixed callback still used the normal compare and loop-subtract flags. Twelve rotated measurements, subtracting the empty call within each round, gave 6,966 → 6,633 host instructions per fixed call versus 4,418 for mGBA. Median host cycles increased from 1,028 to 1,075. This control also changes generated code layout. It gives no throughput case for deferred flags in Cubix. [Fixture-only control](../.zig-cache/bench/cubix/replay/flag-unchecked-pc.json)

With prefetch off, changing only cartridge window 0's wait states on the fixed-input replay moved the completion marker from frame 247 (9/3 clocks for first/sequential halfwords) to frame 125 (3/2). After subtracting empty calls, Zaza retired 7,248 versus 6,815 host instructions per call and mGBA retired 4,525 versus 4,312. The guest executed the same fixed path and completed the same number of calls. Almost halving the number of elapsed frames left most of the instruction gap intact. [Six wait-state settings](../.zig-cache/bench/cubix/replay/wait-cost.json)

Cubix wrote WAITCNT 0x4014 in frame 2 and 0x4314 in frame 1,022. Both select 4/2 clocks and enable cartridge prefetch in the callback's ROM window. Twelve rotated runs per emulator compared 0x4314 with 0x0314 on checked fixtures. The table shows median retired host instructions above an empty call, subtracted within each round.

| Guest body | Zaza prefetch off → on | mGBA prefetch off → on |
| --- | ---: | ---: |
| Fixed Cubix callback | 6,783 → 7,832 | 4,340 → 4,590 |
| 64 immediate moves with accumulation | 9,377 → 11,181 | 5,800 → 5,800 |
| 64 IWRAM byte loads with accumulation | 20,252 → 18,157 | 10,000 → 11,303 |
| 64 cartridge byte loads with accumulation | 15,310 → 17,666 | 9,725 → 9,725 |

The fixed replay completed in frame 140 with prefetch off and frame 123 with it on. Including the driver, its median host cycles per call were 1,069 → 1,199 on Zaza and 921 → 934 on mGBA. The switch changes guest fetch timing and where device boundaries land, as well as the host work for FIFO accounting. [Game register writes](../.zig-cache/bench/cubix/wait-register.log) · [Matched prefetch pairs](../.zig-cache/bench/cubix/replay/game-prefetch.json)

Census runs were separate from timing. On the arithmetic fixture the ROM stream retired 13,355,851 instructions with prefetch off and 13,355,804 with it on. The batched ALU span retired 4,065,127 and 4,065,177 respectively. Of the enabled stream's instructions, 12,967,907 continued an empty FIFO with no branch, data transfer to the cartridge, or extra cycles. In Cubix's actual callback, 8,734,487 of 19,854,596 streamed instructions met the same conditions (44.0%). The IWRAM kernel behaved differently: enabling prefetch moved about 2.3 million instructions into the ordinary ROM stream. Use the arithmetic fixture to test charging a sequence of empty-FIFO fetches together, with the game as the transfer test. An early exit added to every individual FIFO advance already regressed Fusion. [Execution-path counts](../.zig-cache/bench/cubix/wait-visits.json)

### Running the IWRAM ARM JIT in IRQ mode

All 1,283 guest-PC samples inside F1 2002’s main mixer loop during frames
501–2,000 had IRQ mode set. At `239ebad`, IRQ dispatch only tried native
execution when the entry queue matched the signed-sample loop recognizer.
F1's unsigned indexed loads and accumulator transfers already had native
implementations. Making the ordinary block and memory-trace paths available
in IRQ mode let them translate the loop. Generated code sees the IRQ stack
and link registers during each call. Interpreted loads, arithmetic tails and
BL use the active bank directly.

Median wall-clock FPS, six runs per binary in alternating order, ARM64 macOS,
3,000 frames from boot with software rendering, shared BIOS and no input:

| Opening | Stock Zaza | IRQ JIT | mGBA |
| --- | ---: | ---: | ---: |
| F1 2002 | 4,981 | 8,728 | 7,389 |
| WarioWare, Inc. | 3,572 | 3,579 | 3,530 |
| Yu-Gi-Oh! Ultimate Masters | 2,934 | 2,995 | 3,161 |
| Power Rangers: Time Force | 4,691 | 5,355 | 4,608 |
| Crash Bandicoot: The Huge Adventure | 4,157 | 4,561 | 3,373 |
| The Ant Bully | 3,584 | 3,575 | 3,859 |
| ziggba interrupts | 4,056 | 4,067 | 4,609 |

A separate counter build counted guest instructions retired by the IWRAM JIT
in IRQ mode during those openings. F1 ran 45.0 million, including 31.1 million
in blocks entered at `0x030013C8`. Power Rangers ran 81.0 million and Crash
116.1 million, including their previously supported loops. WarioWare retired
16 and Ultimate Masters 22. IRQ compilation explains little of those two
workloads. All six commercial openings matched stock byte for byte on their
full WAV and final framebuffer. Differential tests cover IRQ and system register
blocks, banked memory-trace operands, short budgets, failed guards and a
banked load followed by arithmetic and BL.

### Streaming Thumb sample reads and accumulator transfers

Animal Snap mixes signed samples in Thumb cartridge code at `0x080008F0`.
The default ROM runner handed off its single-register STMIA on every loop
iteration. Thumb code in IWRAM also handed off register-list transfers and
ordinary cartridge loads. The shared RAM transfer path now handles nonempty
LDMIA and STMIA lists within one backed work RAM span. The IWRAM Thumb runner
also uses the same guarded Game Pak read logic as mapped ARM byte loads,
with width, alignment, sign extension and wait-state timing supplied by the
decoded operation. Instructions that touch special mappings return to the bus.

A checked cartridge called Animal Snap’s original Thumb mixer 32,768 times
with 64 samples per call. The driver verified the accumulated output and
ran the same instructions from either cartridge ROM or IWRAM. Median retired
host instructions per call over six runs on ARM64 macOS:

| Code placement | Stock | Register transfers only | Shared transfers and cartridge reads | mGBA |
| --- | ---: | ---: | ---: | ---: |
| IWRAM | 140,235 | 119,925 | 97,290 | 64,099 |
| Cartridge ROM | 119,960 | 97,714 | 97,709 | 67,488 |

Median wall-clock FPS in six alternating runs, 3,000 frames from boot,
fresh save, shared BIOS, software rendering and no input. Stock is `fbe7a35`.

| Opening | Stock Zaza | Updated Zaza | mGBA |
| --- | ---: | ---: | ---: |
| Animal Snap | 8,627 | 9,244 | 12,115 |
| F1 2002 | 8,735 | 8,581 | 7,361 |
| WarioWare, Inc. | 3,598 | 3,543 | 3,511 |
| Yu-Gi-Oh! Ultimate Masters | 3,024 | 3,003 | 3,154 |
| Power Rangers: Time Force | 5,359 | 5,340 | 4,597 |
| Crash Bandicoot: The Huge Adventure | 4,558 | 4,518 | 3,377 |
| The Ant Bully | 3,603 | 3,606 | 3,868 |
| ziggba interrupts | 4,094 | 4,091 | 4,647 |

Animal Snap improved 7.5% in the median paired comparison. F1 and WarioWare
lost 1.8% each. A second build restored the narrower first-window address
and timing checks for ARM reads. It still lost 1.8% and 1.7% respectively,
so the shared implementation retains the full backed-window check.

All 311 tests passed. Differential coverage includes base-in-list writeback,
misaligned addresses, a RAM mirror boundary, cartridge wait-state windows
and the data bus state immediately after each signed or unsigned load. All
seven retail openings matched stock on the entire audio capture and final
framebuffer. Animal Snap’s four-byte ARM copy loop at `0x08000328` was the
second hotspot in the original profile and should be remeasured on this build.

### Separating ARM cartridge execution from OAM upload cost

At `32be6f9`, Animal Snap frames 1,001–2,400 took 165.6 ms of CPU time
on Zaza and 118.4 ms on mGBA (eight runs each). Guest-PC samples placed
19.8 and 7.3 ms respectively in the ARM word-copy routine at `0x08000324`.
All 56 mGBA operand samples in the loop body copied IWRAM to OAM. In a
scratch ROM, relocating the loop gave a 47.5 ms gap. Unrolling the same
ordered loads and stores eightfold reduced the gap to 44.0 ms. Both
modified ROMs matched the original final Zaza framebuffer, but guest
timing changed and their WAV hashes differed.

A checked cartridge copied 1 KiB 8,192 times using the original seven
ARM instructions. The source was always IWRAM. The driver verified all
256 destination words. Median host cycles per copy over eight runs:

| Code | Destination | Zaza | mGBA |
| --- | --- | ---: | ---: |
| Cartridge ROM | OAM | 50,722 | 18,807 |
| Cartridge ROM | IWRAM | 40,545 | 18,578 |
| IWRAM | OAM | 38,473 | 15,931 |
| IWRAM | IWRAM | 14,965 | 15,714 |

With code in ROM the gap persists even with ordinary RAM writes. With
code in IWRAM, OAM stores are the expensive case. These effects interact.
Use both controls when testing a general cartridge ARM load/store execution
path. Preserve OAM visibility at display edges. [Fixture results](../.zig-cache/bench/animal-current/kernel.log)

### Streaming ARM cartridge transfers and OAM writes

ARM immediate word transfers can now stay in the cartridge pipeline across arithmetic and local branches. The work/video RAM path writes OAM through the bus's existing sprite-change latch. The checked 1 KiB copy fixture gave these median host cycles per copy over eight runs on ARM64 macOS.

| Code | Destination | Stock | Updated | mGBA |
| --- | --- | ---: | ---: | ---: |
| Cartridge ROM | OAM | 51,727 | 22,749 | 18,810 |
| Cartridge ROM | IWRAM | 40,700 | 21,319 | 18,600 |
| IWRAM | OAM | 39,195 | 15,910 | 16,014 |
| IWRAM | IWRAM | 15,041 | 15,679 | 15,703 |

Animal Snap reached 9,765 CPU FPS over 3,000 frames from boot against 9,086 stock and 11,477 for mGBA. Median paired throughput gained 6.8% over six alternating runs. Paired controls were F1 2002 +1.7%, Nancy Drew −0.3%, The Ant Bully +0.1% and ziggba interrupts −1.7%. Stock and updated final framebuffers and WAVs matched on all four commercial titles. All 312 tests passed.

Frames 1,001–2,400 took 163.60 ms stock, 151.81 ms updated and 116.93 ms on mGBA, closing 25% of the CPU-time gap. Profile the remaining 34.88 ms in this window before extending the transfer path.

### Animal Snap after streaming cartridge transfers

Across six runs per configuration in frames 1,001–2,400, the unmodified ROM took 158.95 ms on Zaza and 121.49 ms on mGBA. Returning immediately from the Thumb mixer at `0x080008E0` in a scratch ROM reduced these to 110.88 and 80.70 ms. Bypassing it removed 7.28 ms of the 37.46 ms gap. This changes guest timing and audio, so the difference measures the effect of bypassing the call, including downstream work.

Two independent host profiles of the unmodified ROM, each sampling 16 runs per emulator, attributed 10.3–10.5 ms to named Zaza display stacks and 2.3–3.0 ms to named mGBA software-renderer stacks, normalized to the prior uninstrumented window times. In the second profile, 77 of 119 Zaza display samples landed in `Display.frontRow` and 36 in `fetchTextLine`. The former can test 16 groups of eight sprites for semitransparency per scanline. Measure how often this test runs against identical OAM and whether reusing its result survives the game's frequent OAM uploads. These symbol-based estimates can miss inlined renderer work.

### Compiling counted Thumb loops and reusing Mode 0 rows in Animal Snap

The AArch64 backend now compiles taken Thumb loops ending in a compare against zero and a backward BNE. It decodes the live arithmetic and register choices around a ROM byte read, a multiply and a word accumulator in work RAM. Each native iteration guards the addresses before committing the store and registers. Timing is tabulated from the decoded bus accesses for both RAM banks and all four multiply latencies. The interpreter handles the final untaken exit, deadline tails and failed guards.

ARM copies with post-indexed word loads and stores can batch aligned, disjoint spans within a single device interval, including transfers to OAM. The display reuses a validated Mode 0 row and its outgoing VRAM latch before repeating sprite checks or text fetches. The early lookup applies when sprites are enabled. Background-only scenes keep their earlier lookup order. A separate semitransparent-sprite flag per OAM latch was flat and was dropped.

The IRQ replay cache now retains verified prefixes across frames and refreshes its training slots every 16 frames. In an eight-run comparison on the same renderer and CPU changes, this reduced Animal Snap frames 2–3,000 from 231.10 to 214.71 ms of CPU time (mGBA 224.46 ms). Frames 1,001–2,400 went from 115.51 to 107.57 ms (mGBA 117.16 ms).

Final ReleaseFast build on ARM64 macOS, same BIOS, fresh save, no input, software rendering and mGBA idle detection enabled. Wall FPS includes process startup and exit. The two CPU windows exclude startup. Stock is `d3c8d6a`.

| Measurement | Stock Zaza | Updated Zaza | mGBA |
| --- | ---: | ---: | ---: |
| 3,000 frames from boot, wall FPS | 10,152 | 13,694 | 12,405 |
| Frames 2–3,000, CPU ms | 290.12 | 214.42 | 224.70 |
| Frames 1,001–2,400, CPU ms | 151.74 | 107.49 | 117.33 |
| Checked 64-sample Thumb mixer call, host cycles | 13,899 | 6,091 | 10,929 |
| Checked 1 KiB ARM copy from IWRAM to OAM, host cycles | 22,495 | 8,172 | 18,739 |

Zaza beat mGBA in all 12 alternating full-opening comparisons. CPU window medians use eight runs per binary. The checked mixer and copy fixtures use six and eight runs respectively. Final framebuffers and complete PCM captures matched stock on Animal Snap, F1 2002, Nancy Drew and The Ant Bully. All 120 intermediate and final framebuffer comparisons across eight commercial ROMs matched. All 313 tests passed.

Six paired control runs per title showed wall-throughput regressions against stock. F1 2002 lost 5.7%, Nancy Drew lost 1.7%, The Ant Bully lost 1.8% and ziggba interrupts lost 14.0%. A separate rotating-order CPU-throughput comparison localized the largest interrupts drop to the first native Thumb-loop build (4,138 to 3,760 FPS). The subsequent bulk-copy and early-row builds measured 3,736 and 3,747 FPS. The final build measured 3,558 FPS. Check rejected loop probes and host instruction counts in that workload before extending the compiler.

### Native Thumb loop handoff in the interrupt demo

Over 3,000 frames, an instrumented build of `1e4fbbc` counted zero entries to native Thumb loop discovery or execution for ziggba interrupts. Animal Snap entered the probe 167,973 times, compiled one loop and ran 1,082,368 native iterations. The interrupt regression came from extra work in ordinary Thumb dispatch. Merely outlining the native function left interrupts at 20.07 billion retired host instructions, versus 20.51 billion on that commit. Moving candidate identification into the taken BNE handler and returning a fully retired branch to the outer runner reduced the final count to 17.97 billion over frames 2–3,000. The build before native Thumb loops used 17.82 billion. The six-run CPU window medians were 897.11 ms on the regressed build, 778.43 ms after the fix and 779.40 ms before native loops.

ReleaseFast on ARM64 macOS. Median wall FPS for 3,000 frames from boot, same BIOS, software rendering and no input. Ten rotated runs per build on interrupts and Animal Snap, five on the controls.

| ROM | Before native loops | Previous Zaza | Updated Zaza | mGBA |
| --- | ---: | ---: | ---: | ---: |
| ziggba interrupts | 3,845 | 3,293 | 3,824 | 4,453 |
| Animal Snap | 9,221 | 12,862 | 14,053 | 11,426 |
| F1 2002 | | 7,634 | 8,230 | 6,929 |
| Nancy Drew | | 5,815 | 6,003 | 5,335 |
| The Ant Bully | | 3,441 | 3,444 | 3,658 |

Both primary ROMs improved over the previous build in every paired run. All five final framebuffers and complete stereo captures matched the previous release, and all 313 tests passed. A separate regular/native stream prototype retained more dispatch overhead (19.70 billion instructions on interrupts). For the residual gap to mGBA, compare the now-restored ordinary Thumb execution on the demo with its HBlank callback and text redraw measured separately.

### Jurassic Park III: The DNA Factor opening

On ARM64 macOS at `395f2ab`, three rotated runs per configuration used the shared BIOS, software video, no input and 3,000 frames from boot. Median process CPU milliseconds for each window:

| Frames | Zaza | mGBA | mGBA with idle detection off |
| --- | ---: | ---: | ---: |
| 2–3,000 | 1,560.53 | 743.06 | 985.75 |
| 101–1,100 | 294.74 | 138.87 | 249.30 |
| 2,501–2,700 | 202.13 | 76.26 | 82.20 |

Early in the opening, the sampled Thumb loop at `0x08000468–0x08000470` polls bit zero of a halfword at `0x03000000`. The idle-setting control removes 71% of the early gap and only 5% of the late gap. It measures the effect of mGBA’s setting across the window.

Sixteen profiles per emulator in frames 2,501–2,700 attribute about 83.8 ms on Zaza and 28.6 ms on mGBA to CPU execution in the BIOS CpuSet halfword copy at `0x346–0x360`, including its setup NOPs. All 133 separate mGBA operand samples in the loop showed EWRAM sources and VRAM destinations: 113 at a count of 2,048 halfwords and 20 at 1,024. The BIOS Thumb runner hands off the high-register CMP and register-offset LDRH/STRH. The prior ARM word-copy optimization does not cover these operations.

The ARM stereo mixer at `0x03000880–0x030008C4` accounted for a further estimated 49.2 ms versus 11.6 ms. It loads a signed byte sample, scales it with two gains, then updates adjacent halfword accumulators. Identifiable renderer stacks took about 14.3 ms versus 6.5 ms. These are sampling estimates. Nine of twelve cross-emulator framebuffer checkpoints matched at native color precision, including frame 2,500. Frames 1, 2,000 and 3,000 differed; see the checkpoint log for the full list. Test the BIOS Thumb transfer path first with checked 2 KiB and 4 KiB EWRAM-to-VRAM copies and DMA/display deadlines inside the loop.

The BIOS Thumb runner now executes high-register CMP and register-offset LDRH and STRH directly. Each halfword still goes through the mapped bus access with its own cycle budget. Across four rotated ReleaseFast runs on ARM64 macOS, median process CPU time for frames 2,501–2,700 fell from 194.81 to 149.76 ms (mGBA 79.69 ms). Across six rotated 3,000-frame boots with fresh saves, median wall throughput rose from 1,929 to 2,055 FPS (mGBA 3,995). The updated build won every pair in both comparisons.

Seven framebuffer captures, including six from frames 2,500–2,700, and all 1,645,956 stereo frames matched the previous build byte for byte.

At `072fb4a`, samples in the stereo mixer showed ordinary ARM instruction dispatch while the CPU masked a pending IRQ. Extending the ARM64 halfword translator alone left frames 2,501–2,700 at 141.84 ms in both builds. Letting the existing IWRAM ARM runner execute up to the device deadline made that translation reachable. CPSR writes and exception returns still return control to the scheduler for IRQ sampling. The translator can now read a signed cartridge byte and follow successive halfword stores through one checked work-RAM range. Both paths use the live instructions and memory mapping.

Six fresh runs per configuration on ARM64 macOS gave the following median process CPU times with the same BIOS, software video and no input.

| Frames | Previous Zaza | Mapped ARM with masked IRQ | Mapped ARM and extended JIT | mGBA |
| --- | ---: | ---: | ---: | ---: |
| 101–1,100 | 275.66 ms | 259.49 ms | 257.02 ms | 130.27 ms |
| 2,501–2,700 | 142.05 ms | 106.58 ms | 100.07 ms | 73.76 ms |
| 2–3,000 | 1,376.83 ms | 1,059.42 ms | 999.33 ms | 701.35 ms |

Median wall throughput over six 3,000-frame boots rose from 2,168 to 2,969 FPS, against 4,104 on mGBA. All six pairs improved. Across four pairs per control, Van Helsing went from 6,731 to 6,690 FPS, Island Xtreme from 9,092 to 9,102, F1 2002 from 8,672 to 8,670, and Animal Snap from 14,839 to 14,860. Seven framebuffer captures per game and each complete stereo recording matched the previous release. The machine timing test covers HBlank DMA partway through masked IWRAM execution and IRQ entry immediately after exception return. The native execution test compares register state, memory and cycle counts against timed steps and checks that failed ROM, RAM, live-code and deadline guards leave the block untouched.

### Rechecking the Jurassic Park III opening after mixed-width ARM JIT loops

The reported 2,149 FPS against 3,649 FPS did not reproduce with a fresh
`ReleaseFast` build at `36b55b1`. The standard 3,000-frame comparison with
the shared emibios gave 3,287 FPS against 4,087 FPS. Both local copies of
the USA ROM were byte-identical.

Five rotating runs timed separate sections of the same 3,000-frame
opening. The most pronounced slowdown against the original BIOS copy
optimization was before frame 1,100. The copy-heavy window improved.

| Build | Frames 101–1,100 | Frames 2,501–2,700 | Whole run |
| --- | ---: | ---: | ---: |
| BIOS copy optimization (`08234a8`) | 237.83 ms | 67.52 ms | 3,340 FPS |
| Before the mixed-width ARM JIT (`832d1f1`) | 251.94 ms | 60.51 ms | 3,292 FPS |
| Mixed-width ARM JIT (`36b55b1`) | 250.66 ms | 60.64 ms | 3,285 FPS |

In the first 1,100 frames the two recent revisions each retired 6.34
billion host instructions, up from 6.10 billion on the older build. The
current early profile shows time in the mapped ARM and cartridge Thumb
runners, including the IRQ path and the Thumb wait at `0x08000468`.
The remaining early slowdown predates the mixed-width JIT. The profile
alone does not identify its introducing commit.

[Window timings](../.zig-cache/bench/dna-regression/windows.log) ·
[mGBA comparison](../.zig-cache/bench/dna-regression/clean-mgba.log) ·
[Retired instructions](../.zig-cache/bench/dna-regression/retired.log) ·
[Current profile](../.zig-cache/bench/dna-regression/profile-current.log)

### Batching the fractional stereo mixer in Jurassic Park III

The IWRAM mixer at `0x03000880` reads a signed cartridge sample and
adds two gain-scaled values to adjacent halfword accumulators. It
advances the sample pointer only when the phase crosses a whole sample.
The mapped runner checks the live loop and batches complete iterations
before native block dispatch. Each iteration charges the actual
multiplier, memory and taken-branch cycles. The usual runner handles
sample-end and count exits, aliases into the live loop instructions,
and partial iterations.

Checking only at a mapped backedge measured flat. Checking at loop
entry reduced retired host instructions from 20.18 to 18.96 billion
over the 3,000-frame boot. The first 1,100 frames still used 6.34
billion. Five rotated runs per build put the change at 3,523 FPS
against 3,321 FPS for stock, a 6.1% gain. In the separate standard
mGBA comparison it ran at 3,444 FPS against 4,029 FPS. The optional
linked cartridge and BIOS JIT with the mixer batch reached 3,411 FPS
in the rotating set, so the default configuration stays faster for
this opening. In three paired control runs, Metroid – Zero Mission
lost 0.4% and Sword of Mana lost 0.7%.

Over the first 1,100 frames mGBA went from 6,212 to 3,837 FPS when
idle detection was disabled. Zaza ran between 3,598 and 3,904 FPS in
those same sets. The remaining measurement target is the cost of
resuming the verified Thumb wait and servicing HBlank between
polls with idle detection enabled.

The focused test matched timed steps on both phase paths, in IWRAM
and EWRAM, and with two cartridge wait-state settings. All 30
framebuffer checkpoints, final BMP and full WAV matched stock Zaza
on Jurassic Park III, Metroid – Zero Mission and Sword of Mana.

[Before-and-after windows](../.zig-cache/bench/dna-regression/phased-entry-windows.log) ·
[Three Zaza configurations](../.zig-cache/bench/dna-regression/final-windows.log) ·
[Retired instructions](../.zig-cache/bench/dna-regression/phased-entry-instructions.log) ·
[mGBA comparison](../.zig-cache/bench/dna-regression/phased-entry-mgba.log) ·
[mGBA idle detection control](../.zig-cache/bench/dna-regression/mgba-idle-control.log) ·
[Output checks](../.zig-cache/bench/dna-regression/phased-entry-verify.log)

### Bypassing idle-loop discovery in the Jurassic Park III HBlank callback

In frames 101–1,100 at `bf01e6f`, Zaza already skipped 7,165,648 iterations (193,472,496 guest cycles) of the foreground wait at `0x08000468–0x08000470`. The VBlank callback writes 1 to the watched halfword at `0x03000000`. HBlank also interrupts the wait every scanline to run a separate callback at `0x080002C0`. A trial that extended the foreground wait up to the next HBlank increased median CPU time from 272.08 to 275.72 ms across six runs. Dropped it.

Sixteen profiles of the same window put 135 host samples in the Thumb poll learner with the guest PC in the HBlank callback’s 64-byte region. The callback reads a pointer, conditionally updates the palette and acknowledges HBlank. Its branches all go forward. The poll learner was executing these instructions and fetching them through the bus on each invocation.

Cartridge Thumb code starting with a PC-relative literal load now gets a bounded check of at most 32 instructions. If every read-only path reaches an instruction that ends poll discovery before any backward branch, the normal ROM interpreter executes the code directly. A forward branch can jump over a store or return, so the check continues to its target. Inconclusive scans still use the existing learner. The cache lasts one frame.

Six rotated ReleaseFast runs per build on ARM64 macOS used the same BIOS, software video and fresh saves with no input. Median process CPU milliseconds:

| Frames | Zaza at `bf01e6f` | Cache proven paths only | Cache both scan outcomes | mGBA |
| --- | ---: | ---: | ---: | ---: |
| 101–1,100 | 278.56 | 247.27 | 240.41 | 139.13 |
| 2,501–2,700 | 108.76 | 102.26 | 101.10 | 76.87 |
| 2–3,000 | 1,083.21 | 979.07 | 981.78 | 747.22 |

Kept the version that caches both outcomes so inconclusive paths can avoid rescanning. It improved on the baseline in all six pairs for each window. Six separate 3,000-frame boots gave 2,761 → 2,984 median wall FPS, with mGBA at 3,849. Four pairs per control gave Deal or No Deal 10,304 → 10,288 FPS, WarioWare, Inc. 3,365 → 3,346, The Ant Bully 3,476 → 3,433, CodeBreaker 6,610 → 6,576 and Cubix 3,861 → 3,899.

All 317 tests passed. A machine test compares CPU, bus and clock state against timed steps for a forward branch that skips a store and leads to either another store or a genuine loop. On all six ROMs, seven framebuffer captures per game and the full stereo recording through frame 3,000 matched the baseline byte for byte.

### Batching BIOS halfword copies to video RAM

The late Jurassic Park III: The DNA Factor opening repeatedly uploads 2 KiB and 4 KiB from EWRAM to VRAM with BIOS CpuSet. At `3d1e2f4` the mapped interpreter handled the individual Thumb instructions. Each halfword still needed six instruction dispatches, two branch refill fetches, an address check for each transfer and a video revision update.

The BIOS Thumb runner now verifies the six live instructions following a taken back edge and decodes their register operands. When the complete source and destination spans are contiguous work RAM and VRAM, it copies whole iterations up to the next device event or instruction limit. The copy charges the individual fetch, load, store and internal cycles and advances the BG and OBJ revisions by their respective write counts. The ordinary interpreter handles the loop exit and any partial iteration. This applies to firmware using that instruction sequence across cartridges.

A separate twelve-profile comparison in frames 1,501–1,700 on the initial batching build put visible-line rendering at roughly 8 ms on each emulator. The cartridge decoder around `0x08003984` copies bytes from earlier in its output and updates a halfword index in IWRAM. Its 256-byte code region accounted for about 5.0 ms on Zaza and 3.5 ms on mGBA in a guest-PC sampling run. This was a small part of the roughly 19 ms difference in that window.

Six rotated runs per build on ARM64 macOS used the same BIOS, software renderer and no input. Median process CPU time:

| Frames | Zaza at `3d1e2f4` | Batched copies | mGBA |
| --- | ---: | ---: | ---: |
| 101–1,100 | 243.86 ms | 244.77 ms | 132.70 ms |
| 1,501–1,700 | 70.74 ms | 73.08 ms | 54.78 ms |
| 2,501–2,700 | 103.38 ms | 70.42 ms | 74.33 ms |
| 2–3,000 | 987.57 ms | 927.57 ms | 709.62 ms |

The transfer-heavy window beat both the baseline and mGBA in every run. Six separate fresh 3,000-frame boots raised median wall throughput from 2,914 to 3,155 FPS, against 3,824 for mGBA.

Four paired control boots per game gave Deal or No Deal 10,153 → 10,551 FPS, WarioWare, Inc. 3,406 → 3,536, The Ant Bully 3,432 → 3,476, CodeBreaker 6,405 → 6,291 and Cubix 4,054 → 4,157. CodeBreaker split its four pairs evenly.

All 318 tests passed, including copies interrupted by DMA and copies crossing the VRAM mirror in tile and bitmap modes. Nine framebuffer checkpoints per ROM and the complete stereo recordings through frame 3,000 matched the previous build byte for byte on Jurassic Park III and all five controls.

### Jurassic Park III jungle gameplay

A fixed input replay starts a new game, selects Mark, moves the island-map cursor onto the first mission, then enters the jungle. The player jumps near the rocks before running right past the log toward the pit. Both emulators reach these landmarks. Framebuffer comparisons between emulators differ at several checkpoints, including during movement. Use this route for workload timing and compare rendering changes against the previous Zaza build at the same frames.

To reproduce the route with a fresh save and the shared emibios, start with no buttons held. All numbers below are zero-based input frames. Each new mask replaces the previous one.

- From 100 through 1,550, pulse Start at multiples of 100 and A halfway between, holding each for four frames.
- From 1,600, pulse A for six frames every 24 frames through the last pulse at 4,384. At 4,400 hold Left for ten frames, then Down for eight and A for five. At 4,503 press Start for eight frames.
- From 4,600 through 5,980, pulse A for five frames every 30 frames. From 6,000 through 8,399, hold Right and repeat an 80-frame cycle, adding A on offsets 30–41 and B on offsets 42–51.

Five host profiles per emulator in frames 4,801–6,000 found Zaza spending time on the final palette lookup and conversion to packed RGB. The baseline's inner loop expanded all three five-bit channels and issued three byte stores per pixel. In a diagnostic build, 39,671 of 192,000 visible rows failed the frame's sprite snapshot check with matching palette and VRAM. A single changed sprite descriptor or affine matrix could rule out the entire OAM snapshot for the rest of the frame.

The indexed compositor expands eight BGR555 colors at a time. The OAM snapshot records the exact sprite IDs covering each row alongside its existing palette-bank mask. Drawing visits those IDs in OAM order, including offscreen sprites that consume the line's cycle budget. A changed sprite or affine matrix invalidates its affected rows. Other rows can still use the snapshot.

Mode 0 can also keep the composited text pixels before OBJ drawing and palette lookup. The text and effects paths share storage for each scanline. A hit restores the outgoing text-fetch latch. Eligibility requires a verified background VRAM snapshot, matching text controls, scroll and mosaic settings, window visibility and the incoming latch. Mid-frame VRAM writes suspend reuse. A host edit between frame calls can change VRAM without incrementing the guest write counter, so the frame runner also compares the snapshot bytes.

In six paired runs, the sprite and color changes alone took frames 4,801–6,600 from 767.58 to 737.73 ms, against mGBA's 695.21 ms. Testing the additional text cache with batched input commands, median retired host instructions during frames 4,801–6,000 fell from 10.09 to 9.76 billion. During frames 6,001–6,600 they fell from 5.28 to 5.24 billion.

Two alternatives were slower. Keeping a second palette snapshot for mid-frame changes raised median CPU time from 791.7 to 799.4 ms over frames 4,801–6,600 in four pairs. Six further pairs found that preconverting ordinary palette entries to padded four-byte colors and packing them on output took 282.1 ms over frames 6,001–6,600, against 268.3 ms on the baseline.

Seven rotated runs per build on ARM64 macOS used the same BIOS, inputs and software renderer. Median process CPU time follows.

| Frames | Zaza at `08234a8` | Updated Zaza | mGBA |
| --- | ---: | ---: | ---: |
| 4,601–4,800 | 76.21 ms | 74.02 ms | 57.02 ms |
| 4,801–6,000 | 522.05 ms | 484.04 ms | 449.54 ms |
| 6,001–6,600 | 272.83 ms | 262.04 ms | 259.61 ms |
| 4,801–6,600 | 798.25 ms | 744.57 ms | 711.66 ms |
| 201–8,400 | 3,038.85 ms | 2,924.49 ms | 2,386.85 ms |

Six 3,000-frame fresh boots with no input gave median wall throughput of 3,267 → 3,299 FPS on Jurassic Park III, with mGBA at 3,903. Four alternating control pairs per title gave Advance Wars 2 4,211 → 4,396 FPS, WarioWare 3,471 → 3,661, The Ant Bully 3,457 → 3,686 and bgAffine 26,779 → 27,669. Animal Snap split its four pairs evenly at 13,487 → 13,593 median FPS.

All seven paired runs improved in the active section. All 321 tests passed. The 42 framebuffer checkpoints and the full 8,400-frame replay audio (4,608,531 stereo sample frames) matched the previous Zaza build byte for byte.

### Jurassic Park III record scan at 0x0801EE4A

On the first-mission replay at `10ddbb7`, the Thumb loop walks 12-byte records at `0x020000E0`. It reads byte flags and compares halfword coordinates. On frame 5,001 it visited all 68 records. Sixty-four took the same branch at `0x0801EE62`. Neither the nested call nor the store clearing a record flag executed. Both emulators executed the same number of instructions at every PC from the loop head through its exit on that frame.

| Gameplay frames | Zaza scans | mGBA scans | Zaza records | mGBA records |
| --- | ---: | ---: | ---: | ---: |
| 4,801–6,000 | 1,182 | 1,200 | 80,376 | 81,600 |
| 6,001–6,600 | 599 | 599 | 40,732 | 40,732 |

The first scan occurred on frame 4,789 on mGBA and 4,819 on Zaza. From 4,819 through 6,000 both called the routine at `0x0801EFF4` once per frame and completed one scan. Zaza did not enter that caller during the preceding 18 frames of the measured window. Entry, loop-tail and exit counters agreed in the normal CPU runners. Independent instruction stepping confirmed the counts for frames 4,801–6,000. Each counter build matched all 33 framebuffer checkpoints through frame 6,600 against its own uninstrumented build.

To compare equal work, a local fixture restores the registers, work RAM and WAITCNT captured at the first record on frame 5,001. It repeats the original cartridge instructions with the display blank and gameplay IRQs disabled. Both cores reproduced the live scan's per-PC counts, including 3,228 Thumb instructions before the exit. Nine alternating ReleaseFast and mGBA runs on ARM64 macOS measured process CPU time over 1,000 display frames after 100 frames of warmup. The denominator is the completed scan count on each emulator. The timing includes the register reload and loop driver.

| Median per completed scan | Zaza | mGBA |
| --- | ---: | ---: |
| CPU time per 68 records | 14.89 µs | 11.86 µs |
| CPU time per record | 219 ns | 174 ns |
| Retired host instructions per scan | 341,472 | 220,815 |

Seven alternating runs of the uninstrumented builds isolated frames 4,819–6,000, when both performed exactly 1,182 scans. Median process CPU time was 460.28 ms on Zaza and 428.51 ms on mGBA. Matching mGBA's isolated cost per scan would recover about 3.6 ms of this 31.8 ms gap, assuming the fixture's advantage carries into gameplay. Samples taken with the guest PC inside the loop also included rendering and device service.

Three input controls each produced the same first-scan frames. One removed the A press at input frame 4,780, another removed the press at 4,810, and a third added a five-frame press at 4,795. The source of the earlier mission-entry divergence remains open.

CLI feature idea: allow a replay to count visits to selected guest instruction addresses over a specified frame range. This investigation needed private counter builds to distinguish execution cost from visit frequency.

### Jurassic Park III briefing input and mission entry

At `10ddbb7`, both emulators accepted the island-map selection on display frame 4,450, started loading the briefing on 4,523 and first updated it on 4,546. The first missed briefing update on Zaza was frame 4,565. The game draws its text incrementally and checks for a **new** A press only after the page is ready. The page became ready on mGBA on frame 4,601, when A was first pressed, and on Zaza on 4,602, when A was already held. Zaza accepted the next press on 4,631.

| First jungle milestone, original replay | Zaza display frame | mGBA display frame |
| --- | ---: | ---: |
| Level initialization at `0x0800F59C` | 4,739 | 4,709 |
| Final initialization at `0x0800F648` | 4,801 | 4,771 |
| Gameplay update at `0x0800FACC` and first record scan | 4,819 | 4,789 |

The one-frame difference is visible in guest cycles. During the briefing update on frame 4,564, Zaza entered the game's Timer 1 audio callback twice, consuming 35,209 guest cycles between callback entry and return. mGBA entered it once for 17,535 cycles. Both then requested the same 2 KiB BIOS CpuSet transfer from `0x02000000` to VRAM at `0x0600D800`. Zaza started the copy about 8,600 cycles before the VBlank callback set the game's flag. mGBA started about 23,900 cycles before it. After the copy, the main loop clears the flag at `0x08000464` and waits for it to be set again. mGBA cleared it about 6,900 cycles **before** the callback, and Zaza about 33,600 cycles **after** it. Zaza consequently waited one more VBlank. These timings establish the order of guest events. Which timer phase matches hardware is unverified.

Two fresh-save controls changed only the five-frame A press at zero-based input frame 4,600. Moving it to 4,603 made both cores enter gameplay on display frame 4,789. Removing it made both enter on 4,819. All three schedules took 80 frames from the start of level initialization to the first gameplay update on both cores. The original instrumented runs matched their respective uninstrumented framebuffer checkpoints every 200 frames through 4,800.

Use the press at 4,603 for new cross-emulator jungle benchmarks. On that schedule both cores visited the gameplay update and record-scan caller on every frame from 4,789 through 6,000. Seven alternating runs per emulator on ARM64 macOS measured median process CPU time of 471.72 ms on Zaza and 437.69 ms on mGBA over frames 4,801–6,000. That leaves a 34.03 ms gap over 1,200 aligned updates.

### Battle Network 3 White sprite list and interrupt callbacks

The USA White cartridge (SHA-256 `a161aa80e9ee7e07e85bda5d1c93ad3d1415e35aee88380fe117997ebaf6c1c2`) ran for 3,000 no-input frames from cartridge entry on ARM64 macOS with emibios and software video. The baseline was `e9c61f7`, which already batched the BIOS CpuSet word fills and the 256-word OAM and 128-word palette copies.

At `0x0300683C–0x03006846` the game walks backward through sprite indices until it reaches a bound or finds a byte different from `0xFF`. Across nine sampled openings per core, host CPU execution attributed to the sprite-list routine at `0x03006824–0x030068CC` fell from about 94 ms to 31 ms with byte-scan batching alone, versus 55 ms for mGBA. These are sample shares scaled by uninstrumented CPU medians. The batch checks the live Thumb instructions, works in either direction, and leaves the first byte or bound that exits the loop for the interpreter.

The HBlank dispatcher’s ARM call at `0x03005EFC` frequently targets a single Thumb `BX lr` at `0x03005F2C`. The IWRAM runner can follow both branch exchanges when both refills fit before the next device event. The dispatcher also restores IE and IME at `0x03005F18` and `0x03005F1C`. IWRAM execution now uses the same IRQ register deadline as cartridge ARM execution. An ARM halfword store can continue in the runner when its result leaves the IRQ line clear. A store that exposes an interrupt goes through timed execution.

Across twelve rotated runs per executable, the median wall-clock result was 2,777 FPS for baseline Zaza, 3,165 before admitting the halfword stores, 3,212 with all changes, and 3,183 for mGBA. The complete change beat baseline in all twelve rounds and mGBA in eleven. Four alternating pairs per control showed +3.9% on ziggba interrupts, +2.6% on Animal Snap, +2.1% on Jurassic Park III: The DNA Factor, −1.7% on Super Bubble Pop and −2.1% on Ozzy & Drix. Twelve BN3 framebuffer captures and all 1,645,407 stereo frames matched baseline byte for byte.

In a separate six-run comparison excluding startup and the first frame, frames 2–3,000 consumed 927.2 ms of process CPU time on Zaza and 913.7 ms on mGBA. Frames 2–200 accounted for 52.0 vs 42.0 ms. This is the next window to profile.

Two wait-loop trials at `0x08000362` were dropped. Replaying partial iterations added 2.2% in an earlier eight-run comparison and required a second cache of CPU and bus state. Allowing whole iterations to cross quiet line starts or timer ticks up to the next HBlank IRQ or DMA was slower than byte-scan batching alone in all eight paired runs (2,920 vs 2,956 FPS).

### Mighty Beanz sample reads from external work RAM

Mighty Beanz – Pocket Puzzles (USA), ROM SHA-256 `004d2bf5b7cecb6d3722367410e9ae4208814e777a69c3d82855401122e18cf9`. Benchmarked 3,000 frames from a fresh boot on ARM64 macOS with no input, software video and no frameskip. Zaza baseline was `98388cf`. mGBA was `feeea8f5c`.

The gap opens around frame 200. Across frames 2–3,000, stock Zaza took 493.6 ms of process CPU time, mGBA took 337.1 ms, and mGBA with idle detection disabled took 335.5 ms. Across nine sampling runs per emulator, the guest PC was in the EWRAM mixer at `0x02003504–0x0200362F` in 1,259 of 2,475 Zaza samples and 564 of 2,235 mGBA samples. The mixer reads four cartridge bytes per iteration using a signed, shifted sample index. One version reverses direction by patching its own conditional branch instructions.

Zaza's mapped ARM runner could batch unsigned cartridge byte reads from IWRAM. From EWRAM, those same loads fell back to timed single-instruction execution. Extending the existing load path to EWRAM alone raised boot throughput from 5,966 to 7,204 FPS. Decoding the effective address once also avoids trying a RAM transfer and repeating the shift for cartridge data.

Across eight runs per build with the order rotated, median wall throughput was 5,943 FPS for stock, 7,654 for the shared ARM byte-load path and 8,349 for mGBA. Every pair improved. In a separate six-run comparison, frames 2–3,000 took 499.6, 383.9 and 339.7 ms of process CPU time respectively. Twelve framebuffers and the full 1,645,956-frame stereo recording matched stock Zaza byte for byte. Eight of those twelve framebuffers also matched mGBA at the same frame, including frame 3,000. The differences at frames 500 and 2,500 disappeared at a neighboring Zaza frame. Frames 1 and 300 still differed in the checked nearby frames.

Four alternating pairs per control gave Super Bubble Pop +2.3%, Mega Man Battle Network 3 White −0.2%, Animal Snap −0.2%, Dragon Ball Z – Taiketsu −0.3%, Wade Hixton −0.9% and ziggba interrupts −2.0%.

In a separate ten-run comparison, the interpreter prototype reached 7,632 FPS. Copying contiguous register lists in bulk reached 7,605, extending sequential ARM dispatch reached 7,736, and enabling ordinary ARM64 JIT blocks in EWRAM reached 7,777. Omitted those additions. For a further mixer pass, compare the cost per four output samples in the direction-reversing routine at `0x02003588`, including its conditional branches and accumulator updates at `0x020035D0`.

### Register-indexed ARM poll in Babar to the Rescue

Babar to the Rescue (USA), ROM SHA-256 `4939b00cfc6476f499a6dd6e020d0e298b796b18c55baba69b71ee3d2b9d7f96`. From boot, the cartridge spins at `0x08015F4C` on `LDR r3,[r5,r1]`, `CMP r2,r3` and `BEQ`. It waits for the work RAM word at `0x030013CC` to differ from the saved value in r2. These three instructions accounted for 6,474 of 8,000 host samples on stock Zaza. In a three-run timing control, frames 2–3,000 took 1,553 ms of CPU time on stock Zaza, 756 ms on mGBA with idle detection enabled and 757 ms with it disabled.

The ARM poll detector now accepts a stable register offset and a register comparison in either operand order. It executes one live iteration, checks the returning pipeline and fetch timing, and repeats whole iterations within the existing instruction and device deadlines. Loads that overwrite the address registers or use carry for the address still execute normally. The DMA regression test changes the watched word at HBlank and compares the CPU, bus and elapsed cycles against single stepping.

Six rotated 3,000-frame runs per emulator, from fresh boot without input on ARM64 macOS, gave median wall throughput of 1,886 FPS for stock Zaza (`b3f6804`), 5,351 for the change and 3,729 for mGBA (`feeea8f5c`). The change won all six pairs against each. All 12 framebuffer checkpoints and the complete 1,645,407-frame stereo recording matched stock Zaza byte for byte. Against mGBA, the first frame differed and the other eleven matched.

Four alternating pairs per control gave Nancy Drew +3.2%, ziggba interrupts +1.7%, Drome Racers +0.5%, Mighty Beanz −0.3%, Power Rangers – Wild Force −0.9% and Super Bubble Pop −2.0%.

### Thumb sprite-index scan in Power Rangers – Wild Force

Power Rangers – Wild Force (USA, Europe), SHA-256 `cdf1ab3b4732b54297370e7f59b844035c9c07772ad0ddc2451e371c4e1bebb9`. Starting from `55cdccd`, six rotated runs per build measured 3,000 frames from fresh boot without input, using software video on ARM64 macOS. Median wall throughput was 2,038 FPS for stock Zaza, 2,502 for the change and 3,656 for mGBA `feeea8f5c`. Every pair improved over stock.

At `0x08003516` the game walks 272 one-byte sprite indices in IWRAM. It tests each index for `0xFF` before reading the record and potentially calling its update routine. The Thumb idle-loop detector repeatedly interpreted this scan even as its cursor advanced. Turning off idle detection in mGBA moved process CPU time for frames 2–3,000 from 754.4 to 753.5 ms. Handing off when Zaza exhausted its two watched RAM words gave only 2,064 FPS against 2,056 for stock in a separate trial. Compiling the scan without a handoff also measured flat.

The ARM64 JIT reads the live table pointer and bound from the cartridge and translates the taken path through a byte read, comparison, forward skip, increment and ordered backedge. It checks the memory bank and branch outcome before committing registers. The interpreter takes over at the first active record, the loop exit or a device deadline. The normal batch entry matched timed execution across IWRAM and EWRAM mirrors, a VRAM fallback, different instruction budgets and three wait-state settings. All 52 Thumb tests passed. All twelve framebuffer captures and all 1,645,956 stereo frames matched stock Zaza byte for byte. Against mGBA, ten captures matched. Frame 1 differed across the full image and frame 3,000 differed at 142 pixels before and after the change.

A separate six-run measurement excluding startup put frames 2–3,000 at 1,378.3 ms of CPU time for stock, 1,124.9 ms for the change and 757.7 ms for mGBA. That closes 40.8% of the original CPU-time gap. Across four alternating pairs per control, wall throughput changed by +0.4% on Animal Snap, −0.4% on Drome Racers, −0.5% on Babar, −0.6% on Battle Network 3 White, −0.7% on ziggba interrupts and −1.5% on Quad Desert Fury.

Across seven profiles per build, scaling resolved guest-PC sample shares to the uninstrumented CPU totals puts the sprite scans at roughly 350 ms before, 114 ms after and 136 ms on mGBA. The game’s interrupt dispatcher at `0x03003310–0x03003410` accounted for roughly 345 ms on the changed build and 156 ms on mGBA. Device work can be sampled while the guest PC remains in one of these ranges.

In frames 2,401–2,500, interrupt entries with HBlank as the lowest pending enabled bit numbered 22,082 on Zaza and 22,157 on mGBA. Counts were taken at Zaza’s IRQ entry and from the latched IE/IF mask in mGBA’s guest dispatcher. The remaining target is the cost per call through the game’s IWRAM dispatcher, particularly the mode switches and stack saves around its indirect callback at `0x030033D0–0x03003410`.

### Refreshing interrupt recordings in Wild Force

Starting from `9aa7876` with the sprite scan already compiled, six rotated 3,000-frame boots per build measured 2,730 FPS for Zaza, 3,452 FPS with the IRQ cache change and 3,931 FPS for mGBA `feeea8f5c`. Each run used the USA/Europe ROM identified above, emibios, software video, no input and a fresh save directory on ARM64 macOS. Throughput improved in all six pairs.

Across 734,682 eligible vectors, stock Zaza reused an exact recording 3,277 times. Its other recordings can take foreground register values as inputs. The IRQ cache considered those recordings only when the interrupted program returned to a different PC. For 362,799 entries at a repeated return address, an existing recording already passed the CPU, memory and deadline checks for parameterized replay.

When an exact lookup misses at a repeated return address, Zaza can now reuse a verified prefix with the current foreground registers. The cache still gets its initial opportunities to record a longer exact match. Once the four exact slots are full, each miss counts toward a trial recording and each hit cancels one accumulated miss. At 32 outstanding misses the cache tries replacing one slot in round-robin order. A device deadline that ends the trial too early leaves the previous entry available.

In an eight-run comparison, enabling only the parameterized fallback raised throughput from 2,642 to 2,891 FPS. Replacing a slot every 32 misses reached 3,142 FPS against mGBA’s 3,863. Requiring an identical interrupted CPU state on two misses, or varying the retry interval, measured slightly slower. Unconditional periodic replacement also slowed Island Xtreme Stunts. It replayed fewer guest instructions there because short recordings displaced longer ones. In four rotated boots per build, prioritizing longer recordings gave 3,314 FPS on Wild Force and 9,386 on Island. Letting hits cancel misses gave 3,441 and 9,448 FPS respectively, against the starting build’s 2,713 and 9,442. The hit-based rule also recovered the losses on Animal Snap and Quad Desert Fury in that comparison.

With 347 replacement trials, the final build recorded 309,311 exact replays and 275,220 replays using live foreground registers. Together they retired 26.94 million guest instructions, up from 6.75 million. Of the 275,220 replays using live registers, 243,725 stopped at the guest’s `MSR CPSR_fc,r3` at `0x030033D0`, immediately before the switch from IRQ mode to system mode for the indirect callback. This gives a specific boundary for measuring the remaining dispatcher cost per invocation.

All 36 IRQ tests passed, including replacement in a full cache and reusing a parameterized prefix across different registers with the same return address. Across eight ROMs, 248 emulated-state checkpoints matched stock, including input and restore branches. The comparison excluded the IRQ recordings themselves. Both builds also resumed a full Wild Force save from the other build at frame 2,400 and reached identical emulated state at frame 2,500. Twelve Wild Force framebuffers and the full 1,645,956-frame stereo recording matched stock byte for byte.

In six separate runs per emulator, frames 2–3,000 took 1,093.7 ms of process CPU before, 863.3 ms after and 743.9 ms on mGBA, closing 65.9% of the CPU-time gap. Over frames 101–600, the changed build took 74.53 ms against mGBA’s 82.86 ms. Frames 2,401–2,500 still took 27.60 ms against 21.77 ms.

Four alternating pairs per control gave Animal Snap +0.2%, Babar to the Rescue +0.0%, Cubix +2.9%, Island Xtreme Stunts +0.2%, Battle Network 3 White +0.6%, Quad Desert Fury +0.2%, Van Helsing +3.1% and ziggba interrupts +1.9%.

### Interpreter coverage across instruction widths and work RAM banks

A review of 85 commits from `7e15cdd` through `faf05fd` found two recurring splits in interpreter coverage. ARM work RAM polling gained word, halfword, byte and register-indexed loads in four separate changes (`bd8a45e`, `239ebad`, `e896b5e`, `55cdccd`). Thumb register operations, RAM transfers and Game Pak reads gained coverage in IWRAM while equivalent EWRAM code still left the mapped runner (`87541e0`, `32be6f9`). The cartridge ARM transfer loop in `d3c8d6a` likewise streamed only immediate word transfers.

The portable interpreter now handles signed byte and halfword polls and the ARM flag tests CMP, CMN, TST and TEQ. A live iteration supplies the internal-cycle count, including a register-specified shift. The poll still requires an invariant RAM address, a taken backedge and enough time before the next device event. The cartridge ARM runner shares the timed decoder for indexed, signed and narrow transfers, and Thumb code in either work RAM bank can use the same register and memory operations. Each bank retains its own fetch cost and bus latch.

The five fixed workloads allow an instruction-family claim to be retested without finding a game that happens to exercise it. The two Thumb cartridges copy the same instructions into different banks, read the cartridge, and write IWRAM. The two transfer cartridges compare the newly covered widths with the old immediate word path. A fifth polls signed RAM with a bit test. [Source and build commands](profiling.md#compare-instruction-families-across-memory-regions)

ARM64 macOS, ReleaseFast, stock Zaza `faf05fd` and mGBA `feeea8f5c`. Each number is median whole-process FPS over six rotated runs per build, starting at cartridge entry with emibios, software video, no input and a fresh save directory. The fixtures ran for 1,500 frames each. The commercial openings ran for 3,000.

| Workload | Stock FPS | Changed FPS | mGBA FPS | Zaza change |
| --- | ---: | ---: | ---: | ---: |
| Signed halfword ARM poll with TST | 3,431 | 17,857 | 9,031 | +420.4% |
| Indexed ARM byte, signed halfword and halfword transfers | 2,996 | 5,095 | 8,717 | +70.0% |
| Thumb cartridge reads and arithmetic in EWRAM | 2,108 | 4,676 | 6,029 | +121.8% |
| Immediate ARM word transfers (control) | 8,571 | 8,379 | 10,013 | -2.2% |
| Same Thumb loop in IWRAM (control) | 2,541 | 2,493 | 3,220 | -1.9% |

The commercial panel reused an earlier random draw of ten from 928 ROMs (seed `117414731166302`). The combined rate divides 30,000 frames by the sum of the ten median run times.

| Workload | Stock FPS | Changed FPS | mGBA FPS | Zaza change |
| --- | ---: | ---: | ---: | ---: |
| Mike Tyson Boxing | 18,616 | 18,170 | 16,848 | -2.4% |
| David Beckham Soccer | 5,840 | 5,769 | 8,673 | -1.2% |
| Rugrats – Castle Capers | 7,210 | 7,198 | 7,482 | -0.2% |
| Konami Arcade Advanced | 6,150 | 6,119 | 5,512 | -0.5% |
| Madagascar – Operation Penguin | 6,015 | 5,922 | 5,050 | -1.5% |
| Power Rangers – Ninja Storm | 6,308 | 6,267 | 6,157 | -0.6% |
| SpongeBob two-game compilation | 1,853 | 1,865 | 2,178 | +0.6% |
| Juka and the Monophonic Menace | 8,744 | 8,730 | 2,856 | -0.2% |
| Nancy Drew – Message in a Haunted Mansion | 6,761 | 6,880 | 5,630 | +1.8% |
| Dungeons & Dragons – Eye of the Beholder | 6,278 | 6,280 | 5,950 | +0.0% |
| Combined | 5,518 | 5,512 | 4,987 | -0.1% |

Three separate controls cover games that motivated earlier interpreter changes.

| Workload | Stock FPS | Changed FPS | mGBA FPS | Zaza change |
| --- | ---: | ---: | ---: | ---: |
| Babar to the Rescue | 5,832 | 5,926 | 4,005 | +1.6% |
| Mighty Beanz | 7,838 | 7,679 | 8,522 | -2.0% |
| Power Rangers – Wild Force | 3,456 | 3,449 | 3,940 | -0.2% |

Routing every cartridge transfer through one general decoder cost 10.7% on the existing word control in a short 300-frame trial. In a separate 1,500-frame comparison, putting both transfer decoders inline brought the word control within 1.7% of stock, but Madagascar lost 2.6% and David Beckham lost 3.7%. The retained version keeps immediate word transfers and local branches first and calls the general decoder for other transfers. The ten-game result is flat in aggregate. The large gains apply to programs that spend time in the newly covered instruction sequences.

Differential tests compare registers, pipeline, bus state and elapsed cycles against timed steps across HBlank DMA, banked registers, writeback, cartridge data sequencing, and self-modifying Thumb code. Across the ten-game panel, framebuffers at frames 100, 1,000, 2,000 and 3,000 and the entire stereo recording through frame 3,000 matched stock Zaza byte for byte.

### Batching the indexed bitmap blit in the Scooby-Doo two-pack

In the USA two-pack of Scooby-Doo and Scooby-Doo 2 – Monsters Unleashed, the no-input benchmark stays on the game selector after boot. The IWRAM ARM loop at `0x0300077C` reads four palette indices from EWRAM at signed fixed-point offsets, preserves destination bytes for transparent indices, and stores one VRAM word. Host and guest PC samples put the loop at about 0.82 s of Zaza CPU time and 0.57 s on mGBA. Bypassing Mode 4 drawing saved 0.55 s on Zaza, while disabling software video saved 0.32 s on mGBA. Disabling mGBA’s idle detection changed its CPU time by less than 0.2%. [Profiles](../.zig-cache/bench/scooby-pair/attribute.log) · [Drawing controls](../.zig-cache/bench/scooby-pair/render-control.log)

The first experiment checked the backedge in the interpreter. It batched 292,403 word writes in 3,000 frames and left throughput flat. Checking the live queue at the loop entry also reaches backedges taken by the IWRAM JIT. The batch validates the live instructions, checks the EWRAM and VRAM mappings, and charges each load, store and taken branch against the current device deadline. [Implementation](../src/core/arm_bitmap_blit.zig) · [Backedge counts](../.zig-cache/bench/scooby-pair/blit-probe.log)

Six rotated 3,000-frame runs on ARM64 macOS used fresh saves, emibios, and software video. Stock Zaza at `0c91ee1` reached 1,542 FPS, the loop-entry batch reached 2,278 FPS, and mGBA reached 2,209 FPS. The batch improved median Zaza throughput by 47.7% and led mGBA in every pair. All 30 framebuffer checkpoints and the complete 3,000-frame stereo capture matched stock Zaza byte for byte. The differential test compares the batch and timed instructions across an EWRAM mirror and a VRAM revision boundary with both positive and negative strides. [Timings](../.zig-cache/bench/scooby-pair/blit-entry-wall.log) · [Output comparison](../.zig-cache/bench/scooby-pair/blit-entry-frames.log)

Median paired throughput changes in the controls were +1.42% in Mazes of Fate, −0.28% in Namco Museum – 50th Anniversary, and −0.23% in Power Rangers – Time Force. [Control runs](../.zig-cache/bench/scooby-pair/blit-entry-controls.log)

### Same-value VRAM stores in Piglet’s Big Game

The USA cartridge reaches the same title screen on both emulators by frame 600 in the no-input benchmark. mGBA halts on the Thumb poll at `0x0800021A`. Disabling idle detection raised its 3,000-frame CPU time from 281 ms to 538 ms. A census showed Zaza already batching the same EWRAM poll across about 165 million guest cycles. The IWRAM audio mixer below `0x030000B4` accounted for an estimated 144 ms of Zaza CPU time and 72 ms on mGBA. [CPU timings](../.zig-cache/bench/piglet/profile.log) · [Samples](../.zig-cache/bench/piglet/attribute.log)

During frames 601–3,000, Zaza invalidated the scanline cache on 91,176 stores that left VRAM bytes unchanged. Suppressing those invalidations in a diagnostic build reduced title-screen redraws from 381,114 rows to 320. The production change checks the old value on single stores, DMA and batched copies and advances only the revision for the bank whose contents changed. Bus timing and byte-store rules still apply. [Census](../.zig-cache/bench/piglet/idempotent-frames.log) · [VRAM stores](../src/core/bus.zig)

Across six rotated 3,000-frame runs on ARM64 macOS, stock Zaza at `3f6c5ac` reached 6,720 FPS, the changed build reached 7,785 FPS, and mGBA reached 9,684 FPS. The changed build reached 0.80× mGBA, up from 0.69×. Piglet’s Big Game, the Scooby-Doo two-pack and ziggba’s `mode4fliplz` matched stock Zaza at 30 framebuffer checkpoints each and across the full 3,000-frame audio captures. [Timings](../.zig-cache/bench/piglet/production-wall.log) · [Piglet output](../.zig-cache/bench/piglet/production-frames.log) · [Scooby-Doo output](../.zig-cache/bench/piglet/production-scooby.log) · [mode4fliplz output](../.zig-cache/bench/piglet/production-mode4fliplz.log)

Median paired throughput changes were −0.76% on Scooby-Doo, +1.74% on Mazes of Fate, +0.78% on Power Rangers – Time Force, and −0.76% on `mode4fliplz`. [Control timings](../.zig-cache/bench/piglet/production-controls.log)

### IRQ channel mixing in Piglet’s Big Game

After the VRAM change, execution at the IWRAM mixer accounted for about 154 ms on Zaza and 78 ms on mGBA in the 3,000-frame boot. The hot paths at `0x0300004C` and `0x03000084` share seven instructions. They load a channel record from EWRAM, accumulate a signed cartridge sample, advance the sample position, and compare against the channel end. Operand samples captured both paths in IRQ mode. [Attribution](../.zig-cache/bench/piglet/mixer/attribution.log) · [Operand samples](../.zig-cache/bench/piglet/mixer/operands.log)

Checking the sequence before each mapped ARM instruction raised Piglet’s from 7,619 to 9,391 FPS. The same build cost 1.4–2.7% in three controls. Two alternatives moved recognition into the existing ARM block-transfer case or trace discovery. The block-transfer version kept the portable fast path and performed the match when reaching the load. It verifies the live instruction queue and code, the EWRAM record, the backed ROM read, and the cycle budget before changing guest state. [First trial](../.zig-cache/bench/piglet/mixer/prefix-wall.log) · [First controls](../.zig-cache/bench/piglet/mixer/prefix-controls.log) · [Retained implementation](../src/core/arm_channel_mix.zig)

Six rotated runs on ARM64 macOS started from fresh saves with emibios, no input, and software video. Stock Zaza at `d7079e6` reached 7,960 FPS on Piglet’s. The block-transfer version reached 9,700 FPS and the trace-discovery version 9,662 FPS against mGBA’s 9,866. Median paired throughput changes for the block-transfer version were +0.24% on Scooby-Doo, +0.55% on Mazes of Fate, and −0.05% on Power Rangers – Time Force. The trace-discovery version moved −0.12%, −0.02%, and +0.02% on the same controls. Both matched stock Zaza at all 30 frame checkpoints and across the full 3,000-frame audio capture. [Rotated timings](../.zig-cache/bench/piglet/mixer/routing.log) · [Block-transfer output checks](../.zig-cache/bench/piglet/mixer/block-frames.log) · [Trace-discovery output checks](../.zig-cache/bench/piglet/mixer/discovery-frames.log)

The production build reached 9,759 FPS on Piglet’s against stock Zaza’s 8,037 and mGBA’s 9,909 in another six rotated runs. Median paired changes were −0.21% on Scooby-Doo, +0.51% on Mazes of Fate, and −0.31% on Power Rangers – Time Force. The complete ReleaseFast suite passed 378 tests. The new differential test checks the registers, pipeline, bus state and cycle totals against timed execution, and checks that a modified opcode or insufficient budget rejects the prefix. [Production timings](../.zig-cache/bench/piglet/mixer/retained.log) · [Production output checks](../.zig-cache/bench/piglet/mixer/retained-frames.log)

### ARM VBlank polling in Atomic Betty

Atomic Betty’s 3,000-frame opening matched mGBA at all eight sampled framebuffer checkpoints. The Zaza guest-PC profile put 5,094 of 6,919 samples in ARM loops that reload a cartridge literal, read DISPSTAT, and branch while the VBlank bit has the expected value. Toggling mGBA’s idle detection left its CPU time near 0.47 s. [Frame comparison](../.zig-cache/bench/atomic-betty/captures.log) · [Guest samples](../.zig-cache/bench/atomic-betty/guest.log) · [Idle control](../.zig-cache/bench/atomic-betty/profile.log)

Preserving the scheduler deadline for the DISPSTAT halfword read raised the opening from 1,591 to 1,906 FPS in the scratch comparison. Repeating the validated four-instruction loop up to the next device or LCD edge reached 5,464 FPS against mGBA’s 6,060. The retained path measures one complete iteration and repeats it only if it returns to the same PC and cartridge fetch state. The differential test covers VBlank entry and exit, Game Pak prefetch, timer overflows and a visible HBlank DMA. [Scratch timings](../.zig-cache/bench/atomic-betty/experiment-wall.log) · [Poll implementation](../src/core/machine.zig)

Across six warmed, rotated 3,000-frame runs on ARM64 macOS, stock Zaza at `60e566d` reached 1,615 FPS, the production build reached 5,633 FPS, and mGBA reached 6,100 FPS. Median paired throughput changes were −0.17% on Moto Racer Advance, +0.03% on Kim Possible 2, and +0.61% on Piglet’s Big Game. Atomic Betty, Moto Racer Advance, and Kim Possible 2 each matched stock Zaza at 30 framebuffer checkpoints and across the full 3,000-frame stereo capture. The ReleaseFast suite passed all 379 tests. [Rotated timings](../.zig-cache/bench/atomic-betty/production-wall.log) · [Atomic Betty output](../.zig-cache/bench/atomic-betty/production-frames.log) · [Moto Racer output](../.zig-cache/bench/atomic-betty/production-moto-frames.log) · [Kim Possible output](../.zig-cache/bench/atomic-betty/production-kim-frames.log)

### IWRAM ARM scanline polls in Moto Racer Advance

The no-input USA opening runs a pair of ARM loops at `0x03000460` and `0x03000478`. Each reads VCOUNT, masks the low eight bits, and compares with 160. One loop waits while the line is above 160 and the other while it is at most 160. The loop region accounts for 2,451 of 3,472 attributable Zaza guest PC samples. CPU and bus execution account for 92% of host samples. mGBA also executes both loops and disabling its idle detection changes its process CPU time from 1.03 s to 1.04 s. The two cores reach the same final screen, with animation differences at two of eight sampled frames. [Guest profile](../.zig-cache/bench/moto-racer/guest.log) · [Host profile](../.zig-cache/bench/moto-racer/breakdown.log) · [Idle control](../.zig-cache/bench/moto-racer/profile.log) · [Frame comparison](../.zig-cache/bench/moto-racer/captures.log)

Recognizing the loop at a taken branch in the interpreter raised throughput from 1,326 to 1,447 FPS. Native IWRAM blocks can retire the comparison and branch before that check. The load-entry version recognizes the sequence when the work RAM transfer handler declines the I/O read. It checks the loaded address, register dependencies, and current code, then folds complete eight-cycle iterations while VCOUNT stays stable. The normal timed path handles the instruction that reaches a device edge. The differential test covers a timer overflow, the line 160-to-161 transition, the line 227-to-0 wrap and a rewrite of the already prefetched load. [Branch-entry timings](../.zig-cache/bench/moto-racer/vcount-wall.log) · [Implementation](../src/core/arm_vcount_poll.zig)

Six warmed, rotated 3,000-frame runs on ARM64 macOS gave 1,361 FPS for stock Zaza at `0f5030f`, 4,093 FPS for the load-entry version and 2,925 FPS for mGBA. Median paired throughput changes were −0.45% on Piglet’s Big Game, −0.11% on Atomic Betty, −0.32% on Kim Possible 2 and −0.74% on Power Rangers – Time Force. Moto Racer, Piglet and Atomic Betty each matched stock Zaza at 30 framebuffer checkpoints and across the full 3,000-frame stereo capture. All 380 ReleaseFast tests passed. [Rotated timings](../.zig-cache/bench/moto-racer/vcount-load-wall.log) · [Moto Racer output](../.zig-cache/bench/moto-racer/vcount-load-moto-frames.log) · [Piglet output](../.zig-cache/bench/moto-racer/vcount-load-piglet-frames.log) · [Atomic Betty output](../.zig-cache/bench/moto-racer/vcount-load-atomic-frames.log)

### Cascaded timer polling in Kim Possible 2

The USA opening repeatedly visits a Thumb self-branch at `0x080008A2`. Disabling mGBA’s idle detection added 228 ms of process CPU time, mostly before frame 601 and after frame 1,500. In those two windows combined, stock Zaza took 413 ms and mGBA with detection took 409 ms. Frames 601–1,500 took 799 ms on stock Zaza and 294 ms on mGBA, accounting for nearly the entire gap. The cores showed different images at several same-numbered opening frames, so the frame windows are throughput measurements. [Phase timings](../.zig-cache/bench/kim-possible2/phases.log) · [Framebuffer comparison](../.zig-cache/bench/kim-possible2/captures.log)

The middle window put 308 of 687 attributable Zaza guest PC samples in the ARM loop at `0x080378E4`. A separate instruction census counted 3,928,770 reads of timer 3 in that loop. It uses `LDRH`, `CMP`, and `BGT` to pace the opening animation. Timer 3 is cascaded from timer 2, so its value is constant until an upstream overflow. The cartridge ARM runner now verifies the loop and current timer mode and batches taken iterations strictly before the next device deadline. It steps the first and last iterations at their original bus timing to preserve Game Pak prefetch and lazy timer state. [Guest profile](../.zig-cache/bench/kim-possible2/active-guest.log) · [Instruction census](../.zig-cache/bench/kim-possible2/idle-census/census.log)

Six warmed, rotated 3,000-frame runs on ARM64 macOS gave 2,506 FPS for stock Zaza at `0a500f8`, 3,207 FPS for the changed build and 4,186 FPS for mGBA. In a separate CPU-time comparison, frames 601–1,500 went from 781 to 512 ms against mGBA’s 290 ms. Median paired throughput changes were −0.22% on Atomic Betty, −0.32% on Moto Racer, −0.60% on Piglet and −1.23% on Power Rangers – Time Force. Kim Possible 2, Atomic Betty and Moto Racer each matched stock Zaza at 30 framebuffer checkpoints and across the full stereo capture. All 381 ReleaseFast tests passed. [Rotated timings](../.zig-cache/bench/kim-possible2/cascade-wall.log) · [Phase timings](../.zig-cache/bench/kim-possible2/cascade-phases.log) · [Kim Possible 2 output](../.zig-cache/bench/kim-possible2/cascade-kim-frames.log) · [Atomic Betty output](../.zig-cache/bench/kim-possible2/cascade-atomic-frames.log) · [Moto Racer output](../.zig-cache/bench/kim-possible2/cascade-moto-frames.log)

The changed build’s most sampled guest code page in frames 601–1,500 was `0x08037E00`. It contains the animation’s pixel-copy helpers at `0x08037E34` and `0x08037E7C`, which write groups of pixels with a 480-byte row stride. The decoder around `0x08037100` was the next most sampled page. [Guest profile after batching](../.zig-cache/bench/kim-possible2/cascade-guest.log)

### Thumb VRAM copies in Yu-Gi-Oh! Worldwide Edition

The USA opening matched mGBA at all eight sampled framebuffers. Zaza at `3dc7b6a` used 665 ms of CPU time in frames 2–3,000. mGBA used 395 ms with idle detection and 992 ms with detection disabled. A direct wall-time comparison put Zaza at 4,346 FPS against 4,466 at `0a500f8`. The current build already batched about 307 million guest cycles in the Thumb loop at `0x0808978A`, which polls a flag in IWRAM. [Phase timing and idle control](../.zig-cache/bench/stairway/phases.log) · [Frame comparison](../.zig-cache/bench/stairway/captures.log) · [Previous build](../.zig-cache/bench/stairway/previous-release.log) · [Zaza census](../.zig-cache/bench/stairway/diag/census.log)

The title-screen copy at `0x08088C9E` loads two words from IWRAM and stores them to VRAM. A census counted 6,495,520 visits to the store. Zaza streamed the load but handed the store to the timed interpreter. Letting mapped Thumb register-list stores use contiguous VRAM through the existing per-word invalidation raised throughput from 4,402 to 6,454 FPS against mGBA’s 6,674 in six warmed rotations. Thirty framebuffer checkpoints and the full stereo capture matched stock Zaza. [Operands](../.zig-cache/bench/stairway/operands.log) · [Streamed-store timings](../.zig-cache/bench/stairway/vram-wall.log) · [Output comparison](../.zig-cache/bench/stairway/vram-yu-gi-oh-frames.log)

Matching and repeating the five-instruction copy inside the cartridge Thumb stream raised the opening from 4,270 to 8,304 FPS against mGBA’s 6,413 in eight warmed rotations. Piglet lost 2.84% and ziggba interrupts lost 6.89% in the same panel. The branch handler already has a handoff for recognized loops, so a second version tries the copy from that handoff. The matcher checks register dependencies and both spans, charges the recorded fetch and data timings, and keeps the final untaken iteration in the normal interpreter. [Inline batch timings](../.zig-cache/bench/stairway/batch-wall.log)

The retained branch-handler build reached 8,884 FPS against 4,572 stock, 6,741 with streamed stores alone and 6,860 in mGBA over eight warmed, rotated 3,000-frame runs. Each control used six rotations. Median paired changes were +0.22% on Piglet, +0.75% on Kim Possible 2, +0.26% on Power Rangers – Time Force and +0.81% on ziggba interrupts. Worldwide Edition, Piglet and interrupts matched stock Zaza at 30 framebuffer checkpoints and across the full stereo capture. All 383 ReleaseFast tests passed. The new timing tests cover VRAM boundaries, idempotent stores, base-register writeback, Game Pak prefetch and a copy crossing HBlank. [Retained timings](../.zig-cache/bench/stairway/routed-wall.log) · [Worldwide Edition output](../.zig-cache/bench/stairway/routed-yu-gi-oh-frames.log) · [Piglet output](../.zig-cache/bench/stairway/routed-piglet-frames.log) · [Interrupts output](../.zig-cache/bench/stairway/routed-interrupts-frames.log)

#### Kaiba duel from a fresh save

The [input file](replays/stairway-kaiba.input) starts the USA multilingual cartridge with emibios, chooses the center starter deck, duels Kaiba and reaches the loss screen at frame 12,719. The ROM SHA-256 is `c4c3ef5c8980996be049a3b6efd1c99b165e565405e040ea428801a14b8c8aa9`. Time frames 5,176–12,719 from the established duel board. Replay the whole route with `zaza-cli replay "$rom" 12719 kaiba.bmp --input-file agents/replays/stairway-kaiba.input`.

Twelve warmed alternating pairs ran the 7,544-frame window in 2.597 s on `3dc7b6a` and 1.823 s on `2f34560`, or 2,905 and 4,138 wall FPS respectively. The 42.4% throughput gain includes board actions, opponent turns and attack animations. The old build visited the Thumb copy store 14,483,261 times in frames 5,251–12,500 alone. The builds matched at 22 framebuffer checkpoints along the route. The final BMP and the full stereo WAV matched byte for byte. [Timings](../.zig-cache/bench/stairway/duel/zaza-duel-timing.log) · [Checkpoints](../.zig-cache/bench/stairway/duel/checkpoints.log) · [Copy counts](../.zig-cache/bench/stairway/duel/duel-census.log)

For mGBA, add one to the zero-based input frame numbers from 1,200 through 4,056 inclusive. That delays Start by one frame and removes one frame of waiting before the final confirmation in Kaiba’s dialogue. The unadjusted inputs visit a different opponent. With the adjustment, both cores play the same duel and reach the same loss screen. They match at 20 of 22 framebuffer checkpoints at GBA color precision. At frames 12,410 and 12,719 the attack and result banners differ slightly while the cards and life totals match. [Original checkpoints](../.zig-cache/bench/stairway/duel/checkpoints.log) · [Aligned checkpoints](../.zig-cache/bench/stairway/duel/duel-matched-checkpoints.log)

In six warmed, order-rotated runs of the aligned duel, stock Zaza took 2.740 s, the changed build took 1.913 s, and mGBA with idle detection took 2.393 s. This gives 2,753, 3,944, and 3,153 wall FPS respectively. The changed build was 43.3% faster than stock Zaza and 25.1% faster than mGBA. The independent process CPU-time comparison gave 43.1% and 25.1%. The timer started with the duel board already open and excluded startup, dialogue and screenshot writing. [Aligned duel timings](../.zig-cache/bench/stairway/duel/matched-duel-timing.log)

### Thumb timer pacing in Street Racing Syndicate

The USA ROM spent 3.834 s of Zaza process CPU time in frames 2–3,000. mGBA spent 1.379 s with idle detection and 1.376 s with detection disabled. It spent 1.326 s with video disabled. The cores matched at six of eight framebuffer checkpoints, including all four title-screen checks from frame 1,000 onward. The recorded SHA-256 is `7f04167ed84b6ab53e921bf4ffb7796a51fec83372e85037456db9f5833503b4`. [Phase timings](../.zig-cache/bench/street-racing/phases.log) · [Framebuffer comparison](../.zig-cache/bench/street-racing/captures.log)

The six-instruction Thumb loop at `0x0802832E` accounted for 5,083 of 5,390 attributable Zaza guest PC samples. It reads timer 2, subtracts the starting count, masks the result to 16 bits, divides it by eight and compares it with the target delay. The cartridge runner measures a timed iteration, uses the live prescaler to find the first read that could exit the loop and batches only taken iterations before the next device deadline. It executes the final iteration at the original bus timing to synchronize the timer and preserve the live registers and flags. [Guest PC profile](../.zig-cache/bench/street-racing/guest.log) · [Host profile](../.zig-cache/bench/street-racing/profile.log) · [Implementation](../src/core/machine.zig)

Six warmed, rotated 3,000-frame runs on ARM64 macOS gave 802 FPS for stock Zaza at `2f34560`, 3,708 FPS for the final build, and 2,181 FPS for mGBA. The final BMP and full stereo recording matched stock Zaza byte for byte. Median paired throughput changes across four pairs per control were −0.55% on Kim Possible 2, +0.75% on Moto Racer Advance, −1.97% on the Mode 4 flip demo, and −2.25% on the interrupts demo. [Opening and control timings](../.zig-cache/bench/street-racing/renderer-opening-timing.log)

#### Philadelphia City Circuit arcade race

The [input replay](replays/street-racing-city-circuit.input) starts from a fresh profile and enters an arcade race in the Enterprise STXS with automatic transmission. Run `zaza-cli replay "$rom" 4415 race.bmp --input-file agents/replays/street-racing-city-circuit.input`. The timed window covers 1,491 frames from 2,925 through 4,415, including the straight and the first turn. The two emulators followed the same route with the same inputs and reached 142 mph in Zaza and 141 mph in mGBA at the last checkpoint. The HUD clock and car position differed slightly. [Replay timing harness](../.zig-cache/bench/street-racing/race.py) · [Final checkpoint](../.zig-cache/bench/street-racing/compare-4415.png)

Timer batching by itself left race throughput near 1,140 FPS against mGBA's 1,471 FPS. The LCD renderer took about 25% of the host samples, with 383 of 1,712 in the per-pixel effects compositor. The game draws a horizontal, unit-step Mode 4 bitmap with OBJ windows and transparency. The new route sends that indexed bitmap row through the existing vector effects compositor. [Timer-only timings](../.zig-cache/bench/street-racing/race-timing.log) · [Race host and guest profiles](../.zig-cache/bench/street-racing/race-profile.log) · [Compositor implementation](../src/display/compositor.zig)

In six warmed, rotated runs, median wall throughput rose from 1,128 to 1,359 FPS, a 20.5% gain and 92.1% of mGBA's 1,476 FPS. This window excludes startup, menus, and capture writes. All 18 framebuffer checkpoints and the full stereo recording matched stock Zaza. The complete ReleaseFast suite passed all 384 tests. The new timer test compares CPU and bus state at counter wrap and prescaler thresholds with and without Game Pak prefetch. The Mode 4 test compares windowed blend and fade output against scalar sampling of the same texels. [Race timings](../.zig-cache/bench/street-racing/renderer-race-timing.log) · [Framebuffer comparison](../.zig-cache/bench/street-racing/renderer-race-pixels.log)

The LCD share fell from 25.2% to 9.3% of host samples. CPU and bus work accounted for 71% of the final profile, including 737 of 2,053 samples in the mapped ARM interpreter. The baseline guest profile concentrated its hottest race instructions in internal work RAM around `0x03040EF8` and `0x03041144`. [Final race profile](../.zig-cache/bench/street-racing/renderer-race-profile.log)

### IWRAM audio channel records in LarryBoy and the Bad Apple

The USA ROM (`9bb14a7ea8e89bf89a29989f655d30b81be532b0cc6d3bfbd593af28efc7284e`) took 552 ms of Zaza process CPU time in frames 2–3,000 against 374 ms in mGBA. Disabling mGBA idle detection changed its time to 375 ms. Frames 1,601–3,000 accounted for 109 ms of the 177 ms gap. Six of eight sampled framebuffers matched at GBA color precision, including every sampled frame from 1,000 onward. [Phase timings](../.zig-cache/bench/larryboy/phases.log) · [Framebuffer comparison](../.zig-cache/bench/larryboy/captures.log)

The ARM mixer page at `0x03000400` accounted for 499 of 694 attributable guest PC samples. Its looping and one-shot voice handlers share the signed sample and phase-update prefix already batched for Piglet's Big Game. LarryBoy keeps the voice table at `0x0300199C`, so the EWRAM guard rejected those calls. The mixer now also accepts IWRAM records, charges their access cycles, and rejects phase writes that alias the current instructions or their queued fetches. [Host and guest profile](../.zig-cache/bench/larryboy/profile.log) · [Mixer disassembly](../.zig-cache/bench/larryboy/iwram.asm) · [Implementation](../src/core/arm_channel_mix.zig)

Six warmed, order-rotated runs on ARM64 macOS measured 5,383 FPS for stock Zaza at `e8faa9c`, 7,060 FPS for the updated build, and 7,622 FPS for mGBA. The updated build gained 31.2% and reached 92.6% of mGBA. LarryBoy, Piglet's Big Game, and Street Racing Syndicate matched stock Zaza at 30 framebuffer checkpoints each and across their full 3,000-frame stereo recordings. The ReleaseFast suite passed all 384 tests, including timed comparisons for both record banks, two Game Pak wait-state settings, and a mirrored IWRAM write over the active code span. [Rotated timings](../.zig-cache/bench/larryboy/iwram-timing.log) · [Output comparisons](../.zig-cache/bench/larryboy/iwram-verify.log)

Median paired changes in four-pair controls were −0.54% on Piglet's Big Game, −0.17% on Street Racing Syndicate, −0.26% on Power Rangers – Time Force, and −0.27% on ziggba interrupts. The updated guest profile still samples the voice tail at `0x03000480–0x03000488`, where the mixer writes back the sample address and dispatches the next channel. That sequence is the next candidate for batching. [Control timings](../.zig-cache/bench/larryboy/iwram-timing.log) · [Updated profile](../.zig-cache/bench/larryboy/iwram-profile.log)

### Cartridge VCOUNT byte polls in Driv3r

The USA cartridge (`86dbaa89aaaad0aebf3c6d2a8d0f5f722905139ed43423d3bc5aa349fc9445e5`) spent 1,164 ms of Zaza process CPU time in frames 2–3,000 against 797 ms in mGBA. The logos and developer credits through frame 800 accounted for 352 ms of the 367 ms gap. Disabling mGBA idle detection or its software renderer had little effect. All eight sampled framebuffers matched at GBA color depth, including the file selection menu at frame 3,000. [Phase timings](../.zig-cache/bench/driv3r/phases.log) · [Framebuffer comparison](../.zig-cache/bench/driv3r/captures.log)

The opening uses cartridge ARM loops at `0x080004A8` and `0x080005DC` that reload the I/O base, read the low byte of VCOUNT, and branch while the line differs from 160. The loop bodies accounted for 908 of 1,384 attributable Zaza guest samples through frame 800. The cartridge LCD poll runner now recognizes the byte load and comparison. It measures a complete iteration, confirms the fetch state repeats, and folds taken iterations before the next display or device edge. [Guest profile](../.zig-cache/bench/driv3r/profile.log) · [Opening disassembly](../.zig-cache/bench/driv3r/boot.asm) · [LCD poll runner](../src/core/machine.zig)

Six warmed, order-rotated runs on ARM64 macOS measured 2,560 FPS for stock Zaza at `4af7b3c`, 3,384 FPS for the updated build, and 3,650 FPS for mGBA. The change gained 31.9% in paired runs and reached 92.7% of mGBA. Driv3r, Atomic Betty, and Moto Racer Advance each matched stock Zaza at 30 framebuffer checkpoints and across the full stereo recording. The 384 ReleaseFast tests include timed comparisons across VBlank entry and exit, VCOUNT wrap, timer overflows, visible HBlank DMA, and two Game Pak wait-state settings. [Rotated timings](../.zig-cache/bench/driv3r/lcd-timing.log) · [Output checks](../.zig-cache/bench/driv3r/lcd-verify.log)

In a separate phase comparison, frames 2–300 dropped from 225 to 102 ms of process CPU time against mGBA's 72 ms. Frames 301–800 dropped from 325 to 165 ms against mGBA's 129 ms. The two windows accounted for nearly all of the measured saving. [Updated phase timings](../.zig-cache/bench/driv3r/lcd-phases.log)

Median paired throughput changed by +0.37% on Atomic Betty and +0.13% on Moto Racer Advance. The first four-pair control measured −2.66% on Street Racing Syndicate and +6.22% on ziggba interrupts. Ten alternating pairs moved those estimates to −0.45% and +3.55%. The updated intro profile also samples two-instruction countdown loops immediately after the scanline waits, at `0x080004BC` and `0x080005F0`. Measuring their remaining cost would isolate how much of the intro gap they explain. [Repeated controls](../.zig-cache/bench/driv3r/lcd-controls-repeat.log) · [Updated profile](../.zig-cache/bench/driv3r/lcd-profile.log)

### Planar stereo mixing in Super Mario Advance 4

The USA ROM (`d99f8e5288b9ae17bdb3cc440cdc6870f5ea0fa99f6eb6c22a5a1197ad7f62d9`) took 1,006 ms of Zaza process CPU time in frames 2–3,000, against mGBA's 715 ms with idle detection and 1,168 ms with detection disabled. The timings used fresh saves. Both emulators showed save formatting in frames 300 and 500, followed by the same attract scenes at different scroll or animation positions. All eight mGBA checkpoints matched with idle detection on or off. [Phase timings](../.zig-cache/bench/sma4/phases.log) · [Cross-emulator checkpoints](../.zig-cache/bench/sma4/captures.log) · [Idle-disabled checkpoints](../.zig-cache/bench/sma4/ignore-captures.log)

mGBA halts at the Thumb RAM flag loop at `0x0800072A`. The 100-frame register samples show HBlank delivery enabled during most of the scrolling attract sequence. Letting the Zaza poll cache cross line start and stop before the next HBlank event gained 0.6% over six paired openings. Streaming synchronous flash byte accesses during fresh-save formatting lost 0.6%. Both trials stayed in the benchmark cache. [Idle state and IRQ registers](../.zig-cache/bench/sma4/ignore-scan-pc.log) · [HBlank trial](../.zig-cache/bench/sma4/hblank-timing.log) · [Flash trial](../.zig-cache/bench/sma4/flash-timing.log)

The mixer on the `0x03001500` page accounted for 618 of 3,819 attributable guest samples in a denser profile. It loads signed eight-bit cartridge samples, applies independent gains, and adds them to separate halfword buffers. All 79 operand samples in that loop showed IRQ mode, a ROM sample source and both destinations in IWRAM. A fast path entered from the interpreter's taken backedge was flat. The native ARM runner can retire that branch itself, so the next build recognizes the one-sample and four-sample loops before native dispatch. The batch verifies live code, checks that its stores cannot change fetched instructions, and charges the original ROM waits and load and multiply cycles. [Host and guest profile](../.zig-cache/bench/sma4/early-profile.log) · [Mixer disassembly](../.zig-cache/bench/sma4/iwram.asm) · [Backedge trial](../.zig-cache/bench/sma4/planar-timing.log)

Six warmed, order-rotated runs on ARM64 macOS measured 2,986 FPS for stock Zaza at `caec4e4`, 3,384 FPS for the loop-entry build, and 4,072 FPS for mGBA. The updated build gained 13.2% in paired runs and reached 83.1% of mGBA over 3,000 frames from a fresh save. [Rotated timings](../.zig-cache/bench/sma4/entry-timing.log) · [Mixer implementation](../src/core/arm_stereo_accumulate.zig)

All 385 ReleaseFast tests passed. The mixer test compares CPU and bus state with single stepping for both loop forms and two Game Pak wait settings. It exercises aliased output channels and verifies that a mirrored write into the instruction span rejects batching. Super Mario Advance 4, Piglet's Big Game, and Advance Wars 2 matched stock Zaza at 30 framebuffer checkpoints each and across the full stereo recordings. [Output comparisons](../.zig-cache/bench/sma4/entry-verify.log)

Median paired throughput changed by −0.98% on Advance Wars 2 and +2.14% on ziggba interrupts in four pairs per control. Piglet's Big Game measured −2.64% in four pairs and −1.66% in ten additional pairs. [Control timings](../.zig-cache/bench/sma4/entry-timing.log) · [Piglet repeat](../.zig-cache/bench/sma4/entry-controls-repeat.log)

Adding the two phase medians for frames 801–3,000 gives 660 ms of stock Zaza CPU time, 533 ms for the updated build, and 533 ms for mGBA. The cores scroll and animate differently at matching frame numbers in this range. The updated build took 368 ms in frames 2–800 against mGBA's 204 ms. Compare boots from a preformatted battery save to isolate the remaining setup cost. [Updated phase timings](../.zig-cache/bench/sma4/entry-phases.log)

### Reversing against a divider in NASCAR Heat 2002

The USA ROM at `e73d4e8` starts a fresh Arcade race as Steve Park, reverses across the first turn, and holds B and Right into a parking-lane divider from frames 6,373–7,272. Run `zaza-cli replay "$rom" 7272 reverse-wall.png --input-file agents/replays/nascar-reverse-wall.input` using the bundled BIOS. A control releases both buttons from the same state at frame 6,372. A free-reversing control measures the earlier frames 5,473–6,132. [Local input script](replays/nascar-reverse-wall.input) · [Wall checkpoint](../.zig-cache/bench/nascar-heat/reverse-wall-end.png)

Six rotated headless runs per condition gave median wall throughput of 1,791 FPS against the divider, 1,958 FPS after releasing the controls, and 1,903 FPS in free reverse. Timing one frame at a time against the divider gave a 0.86 ms 99th percentile and a 1.05 ms maximum, including the CLI round trip. The sampled host stacks put 89% of the wall segment in CPU and bus work and 5% in the LCD renderer. The cartridge Thumb runner was the largest leaf, with 314 of 1,066 samples. [Headless timings](../.zig-cache/bench/nascar-heat/wall-summary.log) · [Host and guest profiles](../.zig-cache/bench/nascar-heat/wall-profile.log)

On an M3 Pro, a temporary diagnostic build ran the normal desktop game loop with the same inputs and default player settings. It ran frames 1–6,100 before opening the window, then warmed through the approach. Both 900-frame windows produced and submitted every frame at 59.74 FPS, with zero yellow cues. At the wall, core time was 0.77 ms at the 99th percentile and 1.09 ms at maximum. Drawable acquisition through Metal submission took 0.25 ms at the 99th percentile. The longest gap between submissions was 25.2 ms in both runs. The reported drop into the 40s did not occur on this route. [Desktop stage timings](../.zig-cache/bench/nascar-heat/desktop-summary.log)

The next comparison is an export of the exact in-game slowdown from **File → Save Last 30 Seconds for Bug Report…**. A desktop option to play a frame-indexed input file and export producer and submission timings would make this comparison repeatable without a diagnostic build.

### Masked cartridge VCOUNT polls in World Tennis Stars

The USA ROM (`SHA-1 c668815a2ccf0bc6c3816d0947218661437449bc`) spent
1,046 of 2,117 Zaza profile samples at `0x080003E4–0x080003F0`. It reads
VCOUNT as a halfword, masks the low byte, and compares it with scanline 159.
A second loop with the opposite branch condition waits for line 159 to end.
mGBA took 645 ms of process CPU time in frames 2–3,000, or 651 ms with idle
detection off and 634 ms with video disabled. At native color precision, the
cores matched on five of eight framebuffer checkpoints, including all four
sampled from frames 1,500–3,000.
[Profile](../.zig-cache/bench/world-tennis/profile.log) ·
[Phase timings](../.zig-cache/bench/world-tennis/phases.log) ·
[mGBA idle and PC samples](../.zig-cache/bench/world-tennis/scan-pc.log) ·
[Cross-emulator checkpoints](../.zig-cache/bench/world-tennis/captures.log)

The cartridge LCD poll runner now recognizes this four-instruction loop when
the live address register points to VCOUNT. It measures an ordinary iteration
and charges the same bus and CPU cycles for repetitions before the next
scheduled event. The address and threshold registers must remain fixed.
[ARM LCD poll runner](../src/core/machine.zig#L662)

Six warmed, order-rotated 3,000-frame runs measured 2,958 FPS at
`e73d4e8`, 4,008 FPS with batching, and 4,393 FPS in mGBA. The median paired
gain was 35.2%. [Rotated timings](../.zig-cache/bench/world-tennis/timing.log)

Median paired control throughput changed by +0.24% in Driv3r, −1.03% in
Atomic Betty, and −0.48% in Advance Wars 2 over four pairs each.
[Control timings](../.zig-cache/bench/world-tennis/timing.log)

All 386 ReleaseFast tests passed. The LCD polling test compares CPU, bus, and
elapsed cycles with timed stepping across entry to and exit from scanline 159,
with timer overflows, HBlank DMA, and two wait-state settings. World Tennis
Stars, Driv3r, and Atomic Betty each matched stock Zaza at 30 framebuffer
checkpoints and produced byte-identical final BMPs and full WAV captures.
[Output comparisons](../.zig-cache/bench/world-tennis/verify.log)

The remaining CPU-time gap per frame is largest in frames 2–300, where
updated Zaza took 85.69 ms and mGBA took 69.10 ms. Match the opening scenes
before comparing the remaining per-instruction cost in that window.
[Updated phase timings](../.zig-cache/bench/world-tennis/lcd-phases.log)

### Thumb EWRAM halfword runs in FIFA Soccer 2004

The USA/Europe multilingual ROM (`SHA-1 031204fbbfd00a2ece04eae590596cdf676d9537`)
stays at the language picker without input. All eight framebuffer checkpoints
matched mGBA at native color precision. In frames 2–3,000, Zaza used 738 ms
of process CPU time. mGBA used 526 ms with idle detection, 523 ms with idle
detection disabled, and 498 ms with video disabled.
[Language picker](../.zig-cache/bench/fifa-2004/frame-3000.png) ·
[Phase timings](../.zig-cache/bench/fifa-2004/phases.log) ·
[Cross-emulator checkpoints](../.zig-cache/bench/fifa-2004/captures.log)

The ten-instruction Thumb loop at `0x080020D6` accounted for 1,270 of
4,221 Zaza samples. It expands a repeated halfword and advances a wrapping
8-bit count. All 226 sampled write addresses were aligned in EWRAM. A second
fill at `0x080032FA` accounted for 305 samples.
[Host and guest profile](../.zig-cache/bench/fifa-2004/profile.log) ·
[Loop disassembly](../.zig-cache/bench/fifa-2004/hot-20.asm) ·
[Write addresses](../.zig-cache/bench/fifa-2004/operands.log)

The cartridge Thumb runner now batches the repeating halfword stores after
the taken branch. The run must fit in one EWRAM span and finish before the
next device event. The fast path preserves the branch refill, wait states,
counter and flags. [Fill implementation](../src/core/thumb_halfword_fill.zig)

Six warmed, order-rotated 3,000-frame runs measured 3,929 FPS at
`54504d1`, 5,335 FPS with batching, and 5,448 FPS in mGBA. The median paired
gain was 36.2%. [Rotated timings](../.zig-cache/bench/fifa-2004/timing.log)

Median paired control throughput changed by −0.63% in Yu-Gi-Oh! Worldwide
Edition, −1.06% in Street Racing Syndicate, and +1.10% in World Tennis
Stars over six pairs each. [Control timings](../.zig-cache/bench/fifa-2004/controls.log)

In the updated phase runs, process CPU time for frames 2–3,000 dropped from
747 to 543 ms. mGBA used 512 ms. A scripted match after language selection
would measure a separate gameplay workload. [Updated phase timings](../.zig-cache/bench/fifa-2004/fill-phases.log)

All 387 ReleaseFast tests passed. The fill test compares CPU and bus state
with timed stepping across HBlank DMA and an EWRAM mirror boundary with
Game Pak prefetch enabled and disabled. FIFA, Yu-Gi-Oh! Worldwide Edition,
and Street Racing Syndicate each matched stock Zaza at 30 framebuffer
checkpoints and produced byte-identical final BMPs and full WAV recordings.
[Output comparisons](../.zig-cache/bench/fifa-2004/verify.log)

### Unmasked IWRAM VCOUNT polls in Scooby-Doo

The standalone USA ROM (`SHA-1 bc641955e8bea6b55cbb4fcac5c21031ce274188`)
used 1,441 ms of Zaza process CPU time in frames 2–3,000. mGBA used
892 ms with idle detection, 890 ms with detection disabled, and 856 ms
with video disabled. Six of eight framebuffer checkpoints matched at
native color precision.
[Phase timings](../.zig-cache/bench/scooby-usa/phases.log) ·
[Cross-emulator checkpoints](../.zig-cache/bench/scooby-usa/captures.log)

The IWRAM ARM loop at `0x03005B9C` loads VCOUNT as a halfword, compares
it with 159, and branches back on HI. Its load and compare accounted for
4,295 of 7,647 Zaza CPU samples. The existing IWRAM poll batch now also
accepts the sequence without the byte mask and charges seven cycles per
taken iteration. The timed runner handles the first read across the next
device edge.
[Host and guest profile](../.zig-cache/bench/scooby-usa/profile.log) ·
[Loop disassembly](../.zig-cache/bench/scooby-usa/iwram.asm) ·
[Poll implementation](../src/core/arm_vcount_poll.zig)

Six warmed, order-rotated 3,000-frame runs measured 1,743 FPS at
`cea6203`, 3,911 FPS with the extended poll batch, and 2,845 FPS in mGBA.
Zaza reached 1.37× mGBA, up from 0.61×.
[Rotated timings](../.zig-cache/bench/scooby-usa/timing.log)

The updated phase runs gave Zaza a CPU-time lead in all four windows.
Frames 2–3,000 used 766 ms with the change, 1,728 ms in stock Zaza, and
1,030 ms in mGBA. [Updated phase timings](../.zig-cache/bench/scooby-usa/vcount-phases.log)

Median paired control throughput changed by −1.22% in Moto Racer Advance,
−0.09% in the Scooby-Doo two-pack, and +1.57% in World Tennis Stars across
four pairs each. [Control timings](../.zig-cache/bench/scooby-usa/timing.log)

All 388 ReleaseFast tests passed. The IWRAM poll test covers both branch
conditions for both loop forms, timer overflow, scanline boundaries and
a rewrite of a prefetched load. Scooby-Doo, Moto Racer Advance and the
Scooby-Doo two-pack each matched stock Zaza at 30 framebuffer checkpoints
and produced byte-identical final BMPs and full WAV recordings.
[Output comparisons](../.zig-cache/bench/scooby-usa/verify.log)

### HBlank blending in The Bee Game and interpolation in Sunshine Stables

The USA openings stay close to the same display workload in stock Zaza and
mGBA. All five Sunshine Stables checkpoints matched at native color
precision. The Bee Game matched at frame 100 and differed by 323 pixels at
each of the other four checkpoints. mGBA's idle-detection switch left both
timings within 1.3%. Disabling its software renderer raised throughput by
6.9% in The Bee Game and 5.2% in Sunshine Stables.
[Reference captures](../.zig-cache/bench/bee-stables/reference.log) ·
[Baseline controls](../.zig-cache/bench/bee-stables/baseline.log)

The Bee Game USA ROM (`SHA-1 3a073625e7d0f844b940d0d8a71216cdce335a47`)
runs a HBlank callback at `0x08002CA0` that reads VCOUNT, writes BLDALPHA,
and varies the blend coefficient on lines 132–156. The callback accounted
for 360 of 1,954 Zaza samples. The ROM ARM runner now carries the existing
VCOUNT transfer span forward after arithmetic and admits halfword blend
writes strictly within the device interval.
The mapped IWRAM runner also keeps ordinary CPSR and SPSR reads in the
same span. The callback's mode changes still use the timed handler.
[Callback disassembly](../.zig-cache/bench/bee-stables/bee-rom.asm) ·
[ROM runner](../src/core/arm.zig) ·
[Device-interval handoff](../src/core/machine.zig)

Sunshine Stables USA (`SHA-1 29fa6cff3df328e45925343b8c73c1db2c3e16c7`)
spends 512 of 1,185 Zaza samples in the IRQ mixer at `0x0201949C–0x020194F0`.
All 262 operand samples use cartridge source pointers and EWRAM halfword
destinations. The batch interpolates adjacent signed cartridge bytes,
applies the gain, and updates the output and sample phase. It charges the
instruction fetches, loads, stores, multiply cycles, and refills for both
phase paths. The interpreter handles sample boundaries and the final
iteration.
[Stock samples](../.zig-cache/bench/bee-stables/profile.log) ·
[Mixer disassembly](../.zig-cache/bench/bee-stables/ride-ewram.asm) ·
[Operand samples](../.zig-cache/bench/bee-stables/operands.log) ·
[Mixer implementation](../src/core/arm_interpolated_mix.zig)

Six warmed, order-rotated 3,000-frame runs on ARM64 macOS compared stock
Zaza at `623c9d4`, the updated build, and mGBA.

| ROM | Stock Zaza FPS | Updated Zaza FPS | mGBA FPS | Median paired gain |
| --- | ---: | ---: | ---: | ---: |
| The Bee Game | 4,924 | 5,334 | 7,820 | +8.70% |
| Sunshine Stables | 8,087 | 9,997 | 12,224 | +22.96% |

The Bee Game reached 0.68× mGBA, and Sunshine Stables reached 0.82×.
The Bee Game's interrupt wrapper around the display callback is the next
area to compare.
[Rotated timings](../.zig-cache/bench/bee-stables/final-timing.log)

Median paired throughput changed by −0.16% in Scooby-Doo, −1.02% in Mighty
Beanz and −1.13% in World Tennis Stars across six pairs each.
[Control timings](../.zig-cache/bench/bee-stables/final-timing.log)

All 391 ReleaseFast tests passed. The differential cases cover cartridge
blend writes with two WAITCNT settings, conditional and banked status
reads, and both mixer phase paths. The Bee Game, Sunshine Stables,
Scooby-Doo and Mighty Beanz each matched stock Zaza at 30 framebuffer
checkpoints and produced byte-identical final BMP and WAV captures.
[Output comparisons](../.zig-cache/bench/bee-stables/final-verify.log)

### HBlank interrupt return and BIOS wait in The Bee Game

After the blend callback changes at `80c2f61`, 696 of 5,606 host samples
landed on the IWRAM epilogue page and 1,454 on the BIOS wait page. The
3,000-frame no-input benchmark stays at the health-and-safety screen.
Extending the IRQ recorder to replay the scanline-dependent blend callback
was flat across six pairs. The trial matched stock output and stayed in
the benchmark cache.
[Host and guest profile](../.zig-cache/bench/bee-irq/profile.log) ·
[Replay trial](../.zig-cache/bench/bee-irq/replay-timing.log)

The BIOS wait batch handles a wake that does not satisfy the software
interrupt mask. It checks the live queue and BIOS loop, keeps the flags
and IME effects, and retires through the HALT write before the next
device edge. The callback epilogue batch validates the IWRAM and BIOS
instructions, restores the system and IRQ stacks, and refills the
interrupted ARM BIOS pipeline. Both paths fall back when an enabled
interrupt is pending or the remaining deadline is too short.
[BIOS wait](../src/core/arm_bios_intrwait.zig) ·
[IRQ return](../src/core/arm_irq_return.zig) ·
[IWRAM wrapper disassembly](../.zig-cache/bench/bee-irq/wrapper.asm)

The BIOS wait alone improved median paired throughput by 9.9%. Adding
the callback epilogue brought the combined gain to 36.0% over
`80c2f61`, from 5,919 to 8,068 FPS against mGBA's 8,561 FPS in six
warmed rotations.
[Wait-only timings](../.zig-cache/bench/bee-irq/wait-timing.log) ·
[Combined timings](../.zig-cache/bench/bee-irq/tail-timing.log)

The final runner advances the HALT wake clock and enters an ARM BIOS
interrupt together when all three fetches fit before the next event.
Eight warmed rotations measured stock at 5,833 FPS, the wait and return
changes at 7,911 FPS, the final build at 8,100 FPS, and mGBA at 8,436 FPS.
The final build gained 38.4% in paired runs and reached 96.0% of mGBA.
Median paired controls moved +3.97% in Wild Force, −1.34% in Sunshine
Stables, and −0.58% in Scooby-Doo.
[Final timings and controls](../.zig-cache/bench/bee-irq/wake-timing.log)

All 394 ReleaseFast tests passed. The timed comparisons cover a matching
and nonmatching BIOS wait, IRQ-frame restoration from both work RAM
banks, and a HALT wake close to a device edge. The Bee Game, Wild Force,
and Sunshine Stables matched stock at 30 framebuffer checkpoints each
and produced byte-identical final BMP and WAV captures.
[Output comparisons](../.zig-cache/bench/bee-irq/wake-verify.log)

A scripted replay dismissed the warning, entered Easy Adventure as Maya,
and timed 3,000 frames from the first level after frame 2,680. Throughput
was 5,053 FPS at `80c2f61` and 5,102 FPS with the change, a 0.73% median
paired gain across six runs. The final framebuffer and full WAV matched
stock. The level is the next workload to profile separately.
[Local input route](replays/bee-game-adventure.input) ·
[Gameplay timings](../.zig-cache/bench/bee-irq/gameplay-timing.log)

### Stereo channel mixing in Spy Muppets and cartridge RAM polling in Tringo

The no-input Spy Muppets run ends at the start screen. At `651e722`,
1,125 of 2,721 host samples pointed to ARM code on the first IWRAM page.
The two hottest channel paths at `0x03000054` and `0x03000090` load a
voice record, read a signed cartridge sample and accumulate it into both
stereo channels. One path wraps the sample pointer. The other disables the
voice when it reaches the end. Both now run through the same ARM channel
handler as the mono path. It verifies the queued and remaining instructions,
preserves the banked link register and flags, and accounts for the
conditional memory accesses within the event deadline.
[Mixer implementation](../src/core/arm_channel_mix.zig) ·
[IWRAM disassembly](../.zig-cache/bench/muppets-tringo/spy.asm)

In Tringo, 2,902 of 4,995 host samples pointed to the four-instruction
cartridge loop at `0x08000998`. It reloads the EWRAM flag address from a
literal, reads the halfword into the same register, compares it to zero and
branches back. The VBlank handler increments the flag. Turning off mGBA's
idle detection had little effect on either ROM. The no-input Tringo run
cycles through its attract screens and ends on the high-score table.
[Host and guest profiles](../.zig-cache/bench/muppets-tringo/profile.log) ·
[mGBA idle controls](../.zig-cache/bench/muppets-tringo/baseline.log)

Extending the four-instruction poll recognizer raised Tringo from 2,012 to
2,306 FPS. The cartridge transfer runner can take the branch internally,
so the final path also checks for the poll when the runner hands back the
literal load. It measures a complete iteration and repeats only if the
branch is still taken and the prefetch state matches, stopping before the
next device event. The timed tests exercise DMA changing the flag in each
work RAM bank with cartridge prefetch on and off.
[Backedge-only trial](../.zig-cache/bench/muppets-tringo/combined.log) ·
[Poll implementation](../src/core/machine.zig)

Six warmed rotations per game measured 3,000 frames from boot on ARM64 macOS.

| Game | Zaza before (FPS) | Zaza after (FPS) | mGBA (FPS) | Zaza after / mGBA |
| --- | ---: | ---: | ---: | ---: |
| Spy Muppets | 3,323.7 | 6,023.9 | 5,271.0 | 114.3% |
| Tringo | 1,862.4 | 3,162.1 | 2,741.2 | 115.4% |

Median paired throughput rose 9.9% in Atomic Betty, 1.6% in World Tennis
Stars, 0.3% in LarryBoy and the Bad Apple, and 0.3% in The Bee Game.

All 395 ReleaseFast tests passed. The stereo test compares timed execution
across both work RAM banks, including the IRQ link register, sample wraps
and one-shot completion. Each game matched stock Zaza at 30 framebuffer
checkpoints and produced byte-identical final BMP and WAV captures.
[Timings and controls](../.zig-cache/bench/muppets-tringo/final-bench.log) ·
[Output comparisons](../.zig-cache/bench/muppets-tringo/final-verify.log)

### RAM polling and interrupt replay in Boktai 2

Boktai 2 – Solar Boy Django (USA), SHA-256
`b51b6c667f4ff78f2e1462f8280af2e96e55fe872efdc85ecfc152f7c34e2483`.
The 3,000-frame no-input run ends at the solar-sensor setup screen.
At `f21dd59`, 670 of 3,901 Zaza samples pointed to the Thumb loop at
`0x0822A79C`, which reads an IWRAM flag, compares it to zero and branches
back. Another 1,330 pointed to the two IWRAM pages containing the ARM
interrupt wrapper. In four warmed reference runs, disabling mGBA's idle
detector reduced throughput from 4,430 to 2,515 FPS. Disabling video
increased it to 4,520 FPS.
[Profiles](../.zig-cache/bench/boktai2/profile.log) ·
[Reference options](../.zig-cache/bench/boktai2/baseline.log)

The Thumb poll already repeated within a device interval. It can now
span quiet scanlines when the clock's minute interrupt is disabled.
The IRQ recorder already stops at GPIO reads and writes. It can therefore
replay prefixes on cartridges with GPIO while the clock's minute
interrupt is disabled. The CPU's device deadline omits that interrupt,
so enabling it still prevents both shortcuts.
[Poll implementation](../src/core/machine.zig) ·
[IRQ replay](../src/core/irq_replay.zig)

The clock eligibility change raised Zaza from 2,727 to 3,327 FPS
against mGBA's 4,228 in six warmed rotations. The IRQ entry range
`0x03002D00–0x03002E0F` accounted for 792 of 3,901 samples at baseline
and 257 of 2,971 after the change. The Thumb RAM poll and ARM return
remained visible in the profile.
[Timings and controls](../.zig-cache/bench/boktai2/rtc-bench.log) ·
[Follow-up profile](../.zig-cache/bench/boktai2/profile-rtc.log)

The ARM callback return at `0x03002E28` restores both IE and IME.
The epilogue batch checks that the restore cannot expose an IRQ, validates
both stack mappings, and refills the BIOS return queue. The same
instruction sequence is present in the first Boktai and Contra Advance.
Eight warmed rotations of the 3,000-frame Boktai 2 run measured 2,666 FPS
on stock, 3,399 FPS with the clock eligibility change, 3,637 FPS with
both changes, and 4,257 FPS on mGBA. The final build gained 35.9% in
paired runs and reached 85.4% of mGBA's throughput.
Across six paired control runs each, median throughput rose 2.4% in
Boktai, 7.3% in Contra Advance, and 9.1% in Pokémon Emerald. It fell 1.6%
in The Bee Game.
[Epilogue implementation](../src/core/arm_irq_return.zig) ·
[Final timings](../.zig-cache/bench/boktai2/tail-bench.log)

All 396 ReleaseFast tests passed. The timed tests exercise a clock
rollover, GPIO read handoff, and an epilogue that would expose a pending
IRQ. Boktai 2 matched stock at 30 framebuffer checkpoints and produced
byte-identical final BMP and WAV captures. Five additional checkpoints
matched on a scripted route that changed sunlight and completed the time
and region settings.
[No-input verification](../.zig-cache/bench/boktai2/tail-verify.log) ·
[Calibration verification](../.zig-cache/bench/boktai2/tail-calibration.log)

### Cascaded timer waits and byte audio mixing in Totally Spies!

Totally Spies! (USA), SHA-256
`86e3b9d899afad71e441865aededdc4a6ce0c894bf68678b4166961e48fb9e7d`.
The 3,000-frame run plays the opening animation and reaches the title
screen. At `2894d56`, 1,207 of 5,633 host samples pointed to the Thumb
loop at `0x0823F596`. It loads timer 3, compares it to a threshold and
branches back. Timer 3 is cascaded from timer 2 during the animation, so
its value is stable until an upstream overflow. Another 1,023 samples
pointed to the IWRAM mixer page, and 926 to the ARM drawing helpers
on the `0x0823FB00` page.
[Host and guest profile](../.zig-cache/bench/spies/profile.log) ·
[Timer controls](../.zig-cache/bench/spies/timer.log)

The Thumb timer loop shares the existing ARM batch for loads, compares
and taken branches. It executes the first and last iterations at their
original bus timing so the timer latch and cartridge prefetch stay in
sync. The poll change alone raised throughput from 1,910 to 2,555 FPS
against mGBA's 3,187 in six warmed rotations.
[Poll trial](../.zig-cache/bench/spies/poll-bench.log)

The IWRAM mixer at `0x03004BC0` scales signed cartridge PCM samples and
adds them to an existing byte buffer. The batch checks the instruction
sequence and the memory mapping, preserves the signed phase, and leaves
the sample-end and buffer-end branches to the mapped interpreter. The
same loop is present in Totally Spies! 2 and Driv3r.
[Mixer implementation](../src/core/arm_channel_mix.zig) ·
[Guest operands](../.zig-cache/bench/spies/operands.log)

The first mixer probe ran at the taken branch. The follow-up profile
still attributed 997 of 3,977 samples to the mixer loop, with none in the
batch. The ordinary JIT can consume the subtract and branch together,
so the batch now checks the live instruction pair at loop entry.
[Backedge trial profile](../.zig-cache/bench/spies/profile-final.log)

The cartridge drawing helpers copy words from EWRAM into rows 480 bytes
apart in VRAM or EWRAM. The ordinary cartridge ARM transfer span now
handles supported load- and store-multiple instructions through the
existing work RAM and VRAM transfer helper. It reserves the opcode fetch
and all data cycles before performing the transfer.
[Transfer implementation](../src/core/arm.zig) ·
[Guest drawing code](../.zig-cache/bench/spies/arm-rom.asm)

Keeping the block transfers in the span raised paired throughput by
4.0% over the initial mixer trial. Moving the mixer check to loop entry
raised paired throughput another 27.1% in the final comparison. Five
warmed rotations of the 3,000-frame opening measured 1,896 FPS on stock,
2,534 with the timer change, 2,677 with the block transfers and backedge
mixer check, 3,397 with the loop-entry check, and 3,161 on mGBA.
In six control pairs each, median paired throughput rose 3.0% in
Kim Possible 2, 0.5% in Totally Spies! 2, and 9.1% in Driv3r.
It fell 0.8% in LarryBoy and the Bad Apple.
[Block-transfer trial](../.zig-cache/bench/spies/final-bench.log) ·
[Final timings](../.zig-cache/bench/spies/mix-entry-bench.log)

The final profile put 243 of 3,292 samples on the IWRAM mixer page.
The cartridge drawing page became the largest remaining hotspot with
812 samples. It includes the halfword copy helper at `0x0823FB78`.
[Final profile](../.zig-cache/bench/spies/profile-mix-entry.log)

All 398 ReleaseFast tests passed. The tests cover cascade overflow
with and without cartridge prefetch, signed mixer phase and accumulator
state, and cartridge block transfers into EWRAM and VRAM. Totally Spies!,
Kim Possible 2, and Driv3r matched stock at 30 framebuffer checkpoints
per game and produced byte-identical final BMP and WAV captures.
[Output verification](../.zig-cache/bench/spies/mix-entry-verify.log)

### Thumb palette writes and reads in Backyard Baseball

Backyard Baseball (USA), SHA-256
`7c817528d9848c0390dba0fbd0ede3472833ab83a5cda76150ce8f3460dd899a`.
The 3,000-frame run plays the opening and reaches the title screen.
At `d262f8d`, 616 of 1,586 attributed guest PCs were in two Thumb
palette fade routines at `0x0803622A` and `0x08036418`. They adjust
individual RGB channels with halfword palette reads and writes. Turning
off mGBA's idle detector had no measurable cost. The BIOS HALT PCs also
accounted for a substantial share of the profile, which included
scanline rendering and audio advancement during the waits.
[Host and guest samples](../.zig-cache/bench/backyard/profile.log) ·
[Reference timings](../.zig-cache/bench/backyard/baseline.log)

The cartridge Thumb runner now handles halfword palette accesses inside
its existing device interval. Reads use the same alignment and load
rotation as timed stepping, and writes share the bus palette update
and background-cache invalidation. The new timing test compares both
palette halves through their mirrors on either side of HBlank, with
Game Pak prefetch on and off.
[Thumb runner](../src/core/thumb.zig) · [Palette writes](../src/core/bus.zig)

Six warmed rotations measured 8,846 FPS on stock, 10,525 FPS with the
change, and 10,918 FPS on mGBA. Paired throughput rose 19.5% and reached
96.4% of mGBA. In six paired runs per control, throughput rose 3.9% in
Backyard Baseball 2006, 1.2% in Totally Spies!, and 0.4% in FIFA Soccer
2004. It fell 0.6% in The Bee Game. All 399 ReleaseFast tests passed. The ROM matched stock
Zaza at 30 framebuffer checkpoints and produced byte-identical final
BMP and WAV captures.
[Timings](../.zig-cache/bench/backyard/final-bench.log) ·
[Verification](../.zig-cache/bench/backyard/palette-verify.log)

The follow-up profile still showed the IWRAM mixer around
`0x0300065C–0x030007BC` and scanline rendering during BIOS HALT. A
gameplay replay would show which cost persists after the title screen.
[Follow-up profile](../.zig-cache/bench/backyard/profile-palette.log)

### VCOUNT waits and quiet IRQ mixing in Barbie Groovy Games

Barbie Software – Groovy Games (USA), SHA-256
`6f1be00d689168a35c9a04f21dad9b26026423dd3bfa1225339ac4c2af1f99c8`.
The 3,000-frame no-input run reaches the animated title screen.
At `b709dba`, 3,998 of 14,386 host samples pointed to the cartridge ARM
page with the VCOUNT waits at `0x08024D4C` and `0x08024DA0`.
Another 6,299 pointed to the IWRAM mixer page. The busiest part was
the four-sample IRQ loop at `0x03001DA8`.
[Host and guest samples](../.zig-cache/bench/groovy/profile.log) ·
[VCOUNT disassembly](../.zig-cache/bench/groovy/rom.asm) ·
[Mixer disassembly](../.zig-cache/bench/groovy/ram.asm)

The cartridge ARM display runner now repeats taken VCOUNT polls that
rebuild the register address in the loop. It checks the instructions and
Game Pak prefetch state before charging copies of the iteration. The
display deadline bounds the batch.

Of 2,165 mixer register samples, 2,011 had zero gain and a stationary
phase. The four MLA instructions then leave the in-place accumulator
array unchanged. The batch preserves the last sample value, including
the instruction word exposed by an unmapped read, and updates the
registers, flags, instruction queue and bus timing for the corresponding
taken branches. The live interpreter handles other voices.
[Mixer operands](../.zig-cache/bench/groovy/operands.log)

Eight warmed rotations measured 1,345 FPS on stock, 1,668 with the
VCOUNT change, 2,777 with both changes, and 2,590 on mGBA. The combined
build gained 105.7% in paired runs and reached 107.2% of mGBA.
The mixer change added 66.5% over the VCOUNT-only build.
Six control pairs per ROM measured throughput losses of 1.4% in the
Barbie Superpack, 1.3% in World Tennis Stars, and 0.4% each in LarryBoy
and The Bee Game.
[VCOUNT-only trial](../.zig-cache/bench/groovy/poll-bench.log) ·
[Final timings](../.zig-cache/bench/groovy/final-bench.log)

All 401 ReleaseFast tests passed. The timed tests cover prefetch on and
off, ROM-backed and unmapped sample reads, both work RAM banks, and both
mixer branch refills. Groovy Games, the Barbie Superpack, and World
Tennis Stars matched stock at 30 framebuffer checkpoints per ROM and
produced byte-identical final BMP and WAV captures.
[Output verification](../.zig-cache/bench/groovy/final-verify.log)

The follow-up profile still puts the IWRAM mixer page first, with more
of its samples at the voice setup before the batched loop. The next
measurement is a gameplay replay with active voices.
[Follow-up profile](../.zig-cache/bench/groovy/profile-final.log)

### Grouping quiet HALT intervals in Monopoly

Monopoly (USA), SHA-256
`3a8e53c4076734e6d7e0654d6362fffeef0a0792114aca9eb7701beee5d3c7b0`.
The 3,000-frame run reaches the title screen. At `16c2421`, 633 of
1,066 attributed guest PCs were at the BIOS interrupt wait. Host
samples at that address include clock advancement and scanline
rendering. mGBA also spent the benchmark in the BIOS wait with no
detected cartridge idle loop. Timer 0 clocks audio and feeds a
cascaded timer 1 with a longer IRQ period.
[Host and guest profile](../.zig-cache/bench/monopoly/profile.log) ·
[Title screen device state](../.zig-cache/bench/monopoly/device-frames-0/reference.log)

The frame runner advances across quiet scanlines during actual HALT.
It still renders each line and stops at a device event that can change
RAM or deliver an interrupt, or at the frame boundary. A cascaded
timer deadline uses the number of upstream overflows needed for the
next IRQ or FIFO refill. HBlank DMA, pending interrupts and immediate
DMA retain their existing scheduling.
[HALT runner](../src/core/machine.zig) ·
[Timer deadlines](../src/hardware/timers.zig)

Twelve warmed rotations measured 19,644 FPS on stock, 24,283 FPS
with the change, and 24,496 FPS on mGBA. Paired throughput rose 23.9%.
The candidate reached 99.1% of mGBA. All 403 ReleaseFast tests passed.
Six control pairs per title measured +1.3% in the Shrek video, +0.3% in
Dungeon Dice Monsters, −0.5% in The Bee Game, and −0.8% in Boktai 2.
The timed tests cover cascaded IRQs, FIFO DMA, VBlank DMA, VCOUNT, and
HBlank DMA. Monopoly matched stock at 30 framebuffer checkpoints and
produced byte-identical final BMP and WAV captures.
[Timings](../.zig-cache/bench/monopoly/halt-bench.log) ·
[Output verification](../.zig-cache/bench/monopoly/halt-verify.log)

Clock advancement fell from 220 of 1,570 host samples to 60 of 1,395.
Row reuse and faded background drawing account for 296 samples in
the follow-up. A gameplay replay can show how much of that rendering
cost persists once the title screen is dismissed.
[Follow-up profile](../.zig-cache/bench/monopoly/profile-halt.log)

### Initializing the BIOS fetch latch for Jonny Moseley Mad Trix

Jonny Moseley Mad Trix (USA) (En,Fr,De,Es,It), SHA-256
`32fe927b16c18f7dbba68334c4c9edb2c4f5985168f2a10c1d6df983fc460c4d`.
At `8bf4f13`, fast boot with the bundled BIOS measured 1,143 FPS in
Zaza and 2,097 FPS in mGBA. Each emulator stayed on a blank screen.
Of 9,907 attributed Zaza samples, 8,138 landed in the first BIOS page
and 1,769 in the cartridge page near `0x0800ADCC`. The game was
repeatedly entering the BIOS reset vector from cartridge code in ARM state.
[Initial timings](../.zig-cache/bench/mad-trix/baseline.log) ·
[Profile](../.zig-cache/bench/mad-trix/profile.log)

The cartridge's Thumb code reads the protected BIOS address
`0x00000110` at `0x0800F676`. Skipping the firmware left the latch
at zero and took a different branch at `0x0800F67E`. The bundled
firmware leaves `0xE129F000` in the fetch latch when handing off
to the cartridge. Zaza now initializes that latch on fast boot.
Seeding the same word in a local mGBA build matched the first 1,400
instructions traced after a full BIOS boot.
[BIOS read protection](https://mgba-emu.github.io/gbatek/#reading-from-bios-memory-00000000-00003fff) ·
[Fast-boot trace](../.zig-cache/bench/mad-trix/trace-skip.log) ·
[Seeded trace](../.zig-cache/bench/mad-trix/trace-skip-latch.log)

Six warmed rotations measured 13,580 FPS for fixed Zaza and 12,019 FPS
for the latch-initialized mGBA over 3,000 frames. Disabling mGBA's idle
detection dropped it to 4,941 FPS. The largest attributed hotspot
in the working Zaza run was the existing cartridge RAM poll at
`0x080033C8`. The full firmware startup measured 5,383 FPS in fixed
Zaza and 8,548 FPS in unmodified mGBA. The two full-boot runs matched
every pixel at five sampled frames. The fast-boot runs matched 20 of
30 checkpoints, with visible differences in the title animation.
The stock comparison in `scripts/bench.py` still skips mGBA's BIOS
startup, so its result for this cartridge compares different workloads.
[Working timings](../.zig-cache/bench/mad-trix/real-bench.log) ·
[Working profile](../.zig-cache/bench/mad-trix/profile-fixed.log) ·
[Frame comparisons](../.zig-cache/bench/mad-trix/checkpoints.log)

Starting from Zaza fast boot, press Start on frame 1,601 and press A
on frames 1,692, 1,783, 1,874, and 1,995. Hold each input for one
frame and release all buttons between presses. This enters Training
and reaches active skiing by frame 2,175. The menu checkpoints
matched in both emulators through character selection. Align the
training descent before measuring gameplay throughput.
[Training capture](../.zig-cache/bench/mad-trix/play/play.png)

### ARM opcode dispatch and operand reads in NHL 2002

NHL 2002 (USA), SHA-256
`5767e661d887e07ccfeaf91f66f7845378e12070df4b19f86acc785894b22785`.
At `bae4858`, four warmed 3,000-frame openings measured 1,387 FPS in
Zaza and 2,013 FPS in mGBA. Turning off mGBA's idle detection gave
2,053 FPS and disabling video gave 2,173 FPS. Both boots reached the
title screen. The intro animation was at different points at frame
1,600.
[Baseline timings](../.zig-cache/bench/nhl-2002/baseline.log) ·
[Opening checkpoints](../.zig-cache/bench/nhl-2002/reference.log)

Of 13,280 attributed guest PC samples, 3,300 were on the IWRAM page
at `0x03005300`, 2,804 at `0x03000100`, and 1,890 at `0x03000A00`.
The dispatcher at `0x030053CC` reads a cartridge opcode byte and jumps
through a halfword table in IWRAM. Its handlers assemble two byte
operands around `0x03000A20` and consult word tables starting near
`0x03000100`. The mapped ARM runner now batches these sequences.
It checks the queued opcodes and live code and table entries, charges
both Game Pak wait states for the paired loads, and leaves partial
sequences to the existing timed paths.
[Profile](../.zig-cache/bench/nhl-2002/profile.log) ·
[Operand samples](../.zig-cache/bench/nhl-2002/profile-regs.log) ·
[ARM runner](../src/core/arm.zig)

The opcode lookup alone rose from 1,338 to 1,627 FPS in three warmed
rotations. Checking all three patterns in the shared runner reached
1,789 FPS against stock's 1,399 and mGBA's 2,034 in six warmed rotations.
Classic NES Donkey Kong lost 12.2% in paired runs. The narrower variant
selects the new runner for the rest of a device interval after seeing
the opcode-table jump.
[Opcode dispatch timings](../.zig-cache/bench/nhl-2002/dispatch-bench.log) ·
[Shared runner timings](../.zig-cache/bench/nhl-2002/combined-bench.log)

The selected runner measured 1,780 FPS against stock's 1,389 and mGBA's
2,047 in six warmed rotations. Median paired throughput increased 26.4%.
Six control pairs per title measured −0.2% in Classic NES Donkey Kong,
+1.9% in Barbie Groovy Games, −0.4% in Monopoly, and −1.2% in The Bee Game.
All 405 ReleaseFast tests passed. NHL 2002, Classic NES Donkey Kong,
and Barbie Groovy Games matched stock at all 30 opening frame
checkpoints and produced byte-identical final BMP and WAV captures.
[Selected runner timings](../.zig-cache/bench/nhl-2002/selected-bench.log) ·
[Regression checks](../.zig-cache/bench/nhl-2002/selected-verify.log)

To reach a game from a fresh boot, use 3,000 frames with no input,
then hold Start, A, Start, A, and Start for two frames each.
Release for 70, 70, 70, and 90 frames between those presses.
Play is underway at frame 4,200, where stock and the selected runner
produced byte-identical video and audio captures. Use this route to
align a gameplay-only comparison against mGBA.
[Gameplay replay](../.zig-cache/bench/nhl-2002/play.input) ·
[Gameplay hashes](../.zig-cache/bench/nhl-2002/selected-play-verify.log)

The most sampled guest instruction after the change is the byte load at
`0x03004AF0` in the relative-branch handler. The work RAM byte reads at
`0x0300012C` and `0x03000134` also remain prominent.
[Follow-up profile](../.zig-cache/bench/nhl-2002/profile-selected.log)

### Thumb software remainder in Mega Man Zero 3

Mega Man Zero 3 (USA), SHA-256
`067f420fbd4aabc1ccc11adce410ee10c89aae5b9a7473e29b9b45a4ef2b8b0d`.
At `6f6eade`, four warmed 3,000-frame openings measured 2,827 FPS
in Zaza and 3,600 FPS in mGBA. Dropping mGBA's idle detection reduced
throughput to 2,228 FPS. It detected the two-byte RAM wait at
`0x08001A02`. The game runs HBlank DMA during much of the opening,
which limits how far Zaza can batch this wait. The first two framebuffer
checkpoints matched across emulators. The title animation and story
scroll differed at later checkpoints.
[Baseline timings](../.zig-cache/bench/zero3/baseline.log) ·
[Device trace](../.zig-cache/bench/zero3/devices-run/trace) ·
[Frame comparisons](../.zig-cache/bench/zero3/reference.log)

The software remainder routine around `0x080FE508` accounted for
1,800 of 7,112 attributed guest samples. The cartridge runner now
executes complete four-bit iterations after verifying the immutable
Thumb code and current fetch state. The batch accounts for each taken
branch, register rotate, and cartridge wait state. It preserves the
scratch registers and condition flags used by the correction code
and leaves partial iterations to the normal runner.
[Profile](../.zig-cache/bench/zero3/profile.log) ·
[Remainder implementation](../src/core/thumb_remainder.zig)

Handing newly learned RAM polls directly to the scheduler gained
1.3% in three warmed pairs. Adding the linked-list scan at
`0x080E9B1C` brought the paired gain to 2.1%. Combining both with
remainder batching reached 3,318 FPS in Mega Man Zero 3 and slowed
Mega Man Zero 2 by 4.9%. Recognizing the remainder loop from its first
instruction alone still cost 4.0% in Zero 2. The control profile places
most guest samples in Zero 2's unrelated RAM wait at `0x08000652`.
[Poll trial](../.zig-cache/bench/zero3/poll-bench.log) ·
[List trial](../.zig-cache/bench/zero3/list-bench.log) ·
[Combined trial](../.zig-cache/bench/zero3/final-bench.log) ·
[First-instruction recognition](../.zig-cache/bench/zero3/isolated-bench.log) ·
[Zero 2 control profile](../.zig-cache/bench/zero3/profile-zero2-isolated.log)

Recognizing the loop only after a taken branch to its first instruction
raised paired throughput by 10.4% in Mega Man Zero 3. Across six warmed
rotations, stock reached 2,846 FPS, the selected build reached 3,140 FPS,
and mGBA reached 3,641 FPS. Four controls stayed within 0.8% of stock
by paired median throughput. All 406 ReleaseFast tests passed. Zero 2 and 3
matched stock at all 30 framebuffer checkpoints and produced
byte-identical final BMP and WAV captures.
[Selected timings](../.zig-cache/bench/zero3/branch-bench.log) ·
[Regression checks](../.zig-cache/bench/zero3/branch-verify.log)

The gameplay replay presses Start for two frames at input frame 1,600
and A for two at 1,672. From frame 1,674 it repeats 118 released frames
and two frames of A plus Start 100 times. It then repeats 58 released
frames and two frames of A 30 times. Zero can move in the snow stage
at frame 15,474. The replay holds Right plus B for 30 frames and
captures through 15,540 for a gameplay check. Use this route to align
and profile a window after the opening cutscenes.
[Input recording](../.zig-cache/bench/zero3/play.input) ·
[Gameplay hashes](../.zig-cache/bench/zero3/branch-play-verify.log)

### Cycle-accurate keypad polling in Advance Wars

Advance Wars (USA), SHA-256
`72f5ad9283aa709ee9c5f2cc277a281753a86cd73c920d93e7e0f656d1261cdb`.
At `9ba0969`, four warmed 3,000-frame openings measured 2,210 FPS in
Zaza and 4,433 FPS in mGBA. Setting mGBA's idle optimization to ignore
gave 2,429 FPS. The two mGBA settings produced identical captures at
the five sampled frames. Zaza and mGBA displayed the same attract
sequence with different timing in parts of the animation.
[Baseline timings](../.zig-cache/bench/advance-wars/baseline.log) ·
[Opening checkpoints](../.zig-cache/bench/advance-wars/reference.log)

mGBA's cartridge override identifies the idle point at `0x08038810`.
The enclosing loop at `0x080387DE` dispatches the busy callback at
`0x080383CC` and reads KEYINPUT each pass. Their three cartridge pages
accounted for 2,564 of 4,468 attributed Zaza guest samples.
The US revision now uses the same instruction-boundary replay as
Advance Wars 2 when the busy flag, callback, keys, stack and Game Pak
fetch state match. Its verified pass retires 29 instructions in 141
cycles and touches two stack words. The differential test places
HBlank DMA at every cycle, checks the stack writes visible to DMA,
and alternates between changing the busy flag and writing an adjacent
stack word the loop does not use.
[Stock profile](../.zig-cache/bench/advance-wars/profile.log) ·
[Replay implementation](../src/hardware/cartridge_profile.zig)

Six warmed rotations measured 2,228 FPS on stock, 3,753 FPS with
replay, and 4,455 FPS on mGBA. Median paired throughput increased 68.4%.
The paired control changes were −0.6% in Advance Wars 2, −0.7% in
Classic NES Donkey Kong, and +0.1% in Barbie Groovy Games.
All 407 ReleaseFast tests passed. Advance Wars and Advance Wars 2
matched stock at 30 framebuffer checkpoints and produced byte-identical
final BMP and WAV captures. The scripted Advance Wars run also matched
stock through the first Field Training map at frame 6,917.
[Timings and controls](../.zig-cache/bench/advance-wars/trace-bench.log) ·
[Opening verification](../.zig-cache/bench/advance-wars/trace-verify.log) ·
[Sequel verification](../.zig-cache/bench/advance-wars/sequel-verify.log) ·
[Field Training input](../.zig-cache/bench/advance-wars/play.input) ·
[Field Training hashes](../.zig-cache/bench/advance-wars/play-verify.log)

In the follow-up, the most sampled guest instruction was the signed
sample load at `0x03000C88` in the IWRAM mixer. The effects compositor
also remained prominent. Use the Field Training route to measure the
mixer and renderer on the same gameplay window in both emulators.
[Follow-up profile](../.zig-cache/bench/advance-wars/profile-trace.log)

### BIOS software interrupts in Wolfenstein 3D

Wolfenstein 3D (USA, Europe), SHA-256
`b7d5fdbffd307e7648ba602ccab580d1abcb5ee3b343b5b7c3df6cefd7dbf07a`.
At `197093c`, the 3,000-frame opening measured 1,749 FPS in Zaza and
2,544 FPS in mGBA. Disabling idle detection in mGBA gave 2,567 FPS.
The two emulators matched pixel for pixel at frames 100, 300, 800,
1,600 and 3,000.
[Baseline timings](../.zig-cache/bench/wolf3d/baseline.log) ·
[Opening checkpoints](../.zig-cache/bench/wolf3d/reference.log)

The cartridge routine at `0x08002CB0` repeatedly reads the timer at
`0x0400010C` and calls BIOS division through SWI 6 at `0x0801289C`.
The timer routine's page accounted for 1,414 of 5,001 attributed guest
samples. The BIOS software-interrupt wrapper's page accounted for 1,211
and the division routine's two pages accounted for another 553.
[Stock profile](../.zig-cache/bench/wolf3d/profile.log)

The ARM runner recognizes the live BIOS wrapper for Thumb Game Pak
calls, preserves both stack frames and the fetch latches, and finishes
each batch before the next device event. The division runner groups
complete taken iterations of the normalization and quotient loops.
Both paths check the executing BIOS instructions and are shared across
cartridges.

Six warmed rotations on ARM64 macOS measured 1,726 FPS on stock, 2,137
FPS with both batches, and 2,499 FPS on mGBA. Median paired throughput
increased 23.9%. A separate three-run trial of the wrapper alone gained
20.4%. Median paired throughput changed by +0.51% in Mega Man Zero 3,
+0.59% in Doom and +0.47% in Classic NES Donkey Kong. All 409 ReleaseFast
tests passed, including register, stack, fetch-latch and cycle
comparisons against single stepping. Wolfenstein, Mega Man Zero 3
and Doom matched stock at 30 framebuffer checkpoints each and
produced byte-identical final BMP and full WAV captures.
[Final timings and controls](../.zig-cache/bench/wolf3d/final-bench.log) ·
[Wrapper-only trial](../.zig-cache/bench/wolf3d/swi-bench.log) ·
[ReleaseFast test summary](../.zig-cache/bench/wolf3d/build-final.log) ·
[Opening verification](../.zig-cache/bench/wolf3d/final-verify.log)

The recorded input enters the first level and turns and moves through
its opening corridor. Stock and optimized Zaza match at frame 2,759
and across the full audio capture. Both emulators reach the corridor,
with different camera angles under the same input. Align the gameplay
starting view before measuring first-level throughput. The opening profile still
points to the cartridge Thumb timer routine, especially the timed
halfword read and the surrounding memory accesses.
[First-level input](../.zig-cache/bench/wolf3d/play.input) ·
[First-level verification](../.zig-cache/bench/wolf3d/final-play.log) ·
[Cross-emulator checkpoints](../.zig-cache/bench/wolf3d/play-reference.log)

### Affine DMA and two-channel sample mixing in David Beckham Soccer

David Beckham Soccer (USA) (En,Es), SHA-256
`506a3b9d2f5ed6af8ee3150172b8b467fee34389c1ba6bbff0e81bbab5b9adb4`.
At `269fea0` the 3,000-frame opening measured 5,412 FPS in Zaza and
8,466 FPS in mGBA. Disabling mGBA idle detection gave 4,601 FPS and
disabling software video gave 8,749 FPS. Both emulators reach the
language menu. mGBA detects the Thumb loop at `0x0800083A`, which
compares the byte at `0x02000006` with the previously read value.
[Baseline and idle control](../.zig-cache/bench/beckham/baseline.log)

HBlank DMA writes new affine origins, including BG2Y, from work RAM.
For example, it writes `0x5000` before visible line 80. The old renderer
added another 80 rows at the identity scale, so the lower half of the
bitmap disappeared. The renderer retains the live affine origin across
reference and increment writes and reloads the frame origin at VBlank.
It matches mGBA at frames 100, 800, 1,600 and 3,000. The fading logo at
frame 300 still differs.
[Scanline trace](../.zig-cache/bench/beckham/registers-detail.log) ·
[mGBA image comparison](../.zig-cache/bench/beckham/reference-affine.log) ·
[GBATEK affine reference registers](https://problemkaputt.de/gbatek.htm#lcdiobgrotationscaling)

The RAM wait accounted for 403 attributed guest samples at the three
loop instructions. The IWRAM mixer at `0x030031D0–0x03003214` was
the other main hotspot. It loads two signed samples from the cartridge,
mixes them to an output byte, and wraps each voice phase independently.
The ARM runner checks the live loop and batches taken iterations
within the device deadline. The batch preserves the phase, scratch
registers, output bytes, and bus and internal cycle counts.
[Stock sample profile](../.zig-cache/bench/beckham/stock-profile.log) ·
[Mixer disassembly](../.zig-cache/bench/beckham/mixer.asm)

A backedge-only entry measured flat. Checking at the loop entry before
native dispatch raised throughput, and the unrestricted build slowed
NHL 2002 by 2.5%. The retained check runs only in IRQ mode. Six warmed
3,000-frame openings per build measured 5,439 FPS
on stock, 5,492 with the graphics fix, 7,146 with both changes and
8,560 in mGBA. Median paired throughput increased 31.5% over stock
and 30.4% over the graphics fix alone. The paired control changes
were −1.0% in FIFA Soccer 2004, −1.5% in NHL 2002 and −0.3% in
Driv3r. All three controls matched stock at 30 framebuffer
checkpoints and across the complete audio recording.
[Backedge trial](../.zig-cache/bench/beckham/combined-bench.log) ·
[Unrestricted loop-entry timings](../.zig-cache/bench/beckham/entry-controls.log) ·
[Final timings and controls](../.zig-cache/bench/beckham/final-bench.log) ·
[Control verification](../.zig-cache/bench/beckham/final-control-verify.log)

The scripted friendly enters an Albania–Argentina match. Both
emulators matched pixel for pixel at four sampled match checkpoints.
The mixer change matched the graphics fix at 30 opening framebuffer
checkpoints and across the full audio recording. The match also
produced a byte-identical final screenshot and audio recording.
All 412 ReleaseFast tests passed. The follow-up profile still shows
the cartridge Thumb wait and its scanline handoffs as a remaining
target. HBlank DMA must still write the affine registers before
the following row.
[Match input](../.zig-cache/bench/beckham/play.input) ·
[mGBA match checkpoints](../.zig-cache/bench/beckham/play-reference.log) ·
[Opening verification](../.zig-cache/bench/beckham/final-verify.log) ·
[Match verification](../.zig-cache/bench/beckham/final-play.log) ·
[ReleaseFast suite](../.zig-cache/bench/beckham/build-irq-entry.log) ·
[Follow-up host profile](../.zig-cache/bench/beckham/entry-profile.log)

### Banked two-channel mixing in Hardcore Pinball

Hardcore Pinball (USA, Europe), SHA-256
`6a0c96543627c88005644e0ef73e0f5672136b638175f1fe4928f4f1b8e213c6`.
At `6f35a26` the no-input opening measured 6,749 FPS in Zaza and
10,540 FPS in mGBA. Turning off mGBA idle detection gave 10,603 FPS.
Both emulators matched pixel for pixel at frames 100, 300, 800, 1,600
and 3,000.
[Baseline timings](../.zig-cache/bench/hardcore/baseline.log) ·
[Opening checkpoints](../.zig-cache/bench/hardcore/reference.log)

The mixer at `0x030003EC–0x03000430` accounted for 704 of 1,364
attributed guest samples. It uses the same two phase accumulators as
the earlier IRQ mixer, with different PC-relative phase wrap literals.
The handler uses the Undefined mode stack and link registers as
scratch. Samples came from Game Pak ROM and IWRAM, and output went
to EWRAM. The shared mixer resolves both literal addresses from the
live code and charges each source bank's data timing. A stale queue,
overlapping work RAM or a device deadline leaves execution to the
ordinary runner.
[Guest profile](../.zig-cache/bench/hardcore/profile.log) ·
[IWRAM disassembly](../.zig-cache/bench/hardcore/hot.asm)

Six warmed 3,000-frame openings measured 7,074 FPS on stock, 13,244 FPS
with the mixer change, and 11,016 FPS in mGBA. Median paired throughput
increased 87.4%. All 412 ReleaseFast tests passed. The target and all
three controls matched stock at 30 opening framebuffer checkpoints
and produced byte-identical final BMP and WAV captures. Paired
throughput changed by −0.53% in David Beckham Soccer, +1.42% in
Pinball of the Dead and +1.54% in NHL 2002.
[Opening and control timings](../.zig-cache/bench/hardcore/final-bench.log) ·
[Opening output checks](../.zig-cache/bench/hardcore/final-verify.log) ·
[ReleaseFast suite](../.zig-cache/bench/hardcore/build-final.log)

The Station table input launches the ball and drives the flippers.
Frames 2,720, 2,840, 2,960 and 3,173 matched mGBA pixel for pixel.
Both Zaza builds produced the same final screenshot and audio recording.
Across frames 2,721–3,173, six warmed runs measured 2,794 FPS on stock,
3,472 FPS with the change and 2,496 FPS in mGBA. Timing begins with
the ball launch after the table loads. Median paired throughput
increased 24.2% over stock.
The next candidate in this title is the stride-64 signed-byte
accumulation at `0x03000238–0x0300026C`. Profile it during a
longer table run before changing it.
[Station input](../.zig-cache/bench/hardcore/play.input) ·
[Station checkpoints](../.zig-cache/bench/hardcore/play-reference.log) ·
[Station output checks](../.zig-cache/bench/hardcore/final-play.log) ·
[Station timings](../.zig-cache/bench/hardcore/final-play-timing.log)

### DMA transfers and IWRAM overlays in Cars Mater-National Championship

Cars – Mater-National Championship (USA) (En,Fr), SHA-256
`f59e26915074ce04580013e2781d85cb5c0634fa38159c52c86fc4b2ae34d0a6`.
At `ded9de3`, the 3,000-frame no-input run stayed on the language
selector and measured 5,973 FPS in Zaza and 8,411 FPS in mGBA. Turning
off mGBA idle detection gave 2,969 FPS. The opening matched mGBA
pixel for pixel at frames 100, 300, 800, 1,600 and 3,000.
[Baseline and idle control](../.zig-cache/bench/mater/baseline.log) ·
[Opening checkpoints](../.zig-cache/bench/mater/reference.log)

The foreground compares an IWRAM frame counter at `0x080219EE`.
Over 30 warmed frames, 15,939 of 16,219 scheduler entries at the
three poll instructions had a cached entry for that PC. The quiet
scanline extension ran 6,777 times. Audio FIFO refill boundaries
frequently ended the wait interval.
[Poll disassembly](../.zig-cache/bench/mater/idle.asm) ·
[Scheduler census](../.zig-cache/bench/mater/scheduler.log)

Menu frames upload Game Pak code overlays to IWRAM and object
attributes from IWRAM to OAM. Contiguous transfers now copy directly
between those memory banks, including destination mirrors. They
preserve the Game Pak wait states, open-bus latch, FIFO state and OAM
invalidation. The DMA-only trial raised opening throughput from 6,410
to 7,465 FPS against mGBA's 9,000, a 16.4% median paired gain. Paired
control changes were +1.73% in Cars, +1.08% in David Beckham Soccer,
+0.62% in Driv3r and −0.35% in NHL 2002. All 413 ReleaseFast tests
passed. A separate 64-frame census measured
1,317 ordinary JIT block invalidations and 1,103 executable code
publications with zero arena recycles.
[Stock host profile](../.zig-cache/bench/mater/host-profile.log) ·
[DMA-only trial](../.zig-cache/bench/mater/dma-bench.log) ·
[NHL control](../.zig-cache/bench/mater/dma-nhl-bench.log) ·
[ReleaseFast test summary](../.zig-cache/bench/mater/build-dma-wrap.log) ·
[JIT census](../.zig-cache/bench/mater/jit-census.log)

A trial kept a previous verified native block for each hot overlay PC.
It added 1.3% over DMA alone on the language selector and slowed NHL
2002 by 3.8% against stock. Dropped the extra cache. Revisit from a
profile that isolates the cost of checking overlay versions from
normal native block dispatch.
[Overlay trial](../.zig-cache/bench/mater/overlays-bench.log)

The scripted Radiator Springs race matches mGBA in the menus and at
the countdown on frame 6,836. The track and car line up after the start,
with pixel differences in the road and car shadow. Frame 7,516 differed
at 10,520 pixels and frame 8,116 at 176. The DMA change raised Zaza's
throughput in frames 7,007–8,116 from 1,348 to 1,388 FPS, a 2.8%
median paired gain. The final screenshot and full stereo capture
matched stock. All four opening controls also matched stock video
and audio. Use the replay to isolate the rendering differences
and profile the running race.
[Race input](../.zig-cache/bench/mater/play.input) ·
[Cross-emulator race checkpoints](../.zig-cache/bench/mater/play-reference.log) ·
[Race timings](../.zig-cache/bench/mater/dma-race-timing.log) ·
[Race output check](../.zig-cache/bench/mater/dma-play.log) ·
[Opening output checks](../.zig-cache/bench/mater/dma-verify.log) ·
[NHL output check](../.zig-cache/bench/mater/dma-nhl-verify.log)

### Thumb NOP in the Dreamer VBlank wait

Let's Ride! – Dreamer (USA), SHA-256
`7d672aa96b1a4aee2029d5161eaf444ee6b8a2f95e947ec07260df2b14148f21`.
At `428d428` the 3,000-frame no-input opening measured 2,378 FPS in
Zaza and 3,597 FPS in mGBA. With idle detection disabled, mGBA ran at
2,702 FPS. Both emulators reached the main menu on the sampled frame
3,000. Frames 100 and 800 also matched pixel for pixel. The publisher
logo differed in brightness at frame 300 and the story sequence had
different text positions at frame 1,600.
[Baseline timing](../.zig-cache/bench/dreamer/baseline.log) ·
[Opening checkpoints](../.zig-cache/bench/dreamer/reference.log)

The Thumb loop at `0x0800138C` polls the EWRAM VBlank flag at
`0x02002C28`. It accounted for 52 of 305 attributed guest samples.
Its `MOV r8, r8` stopped the poll learner on each iteration. The same
instruction now goes through the timed Thumb interpreter during
learning and the shared cache can repeat the verified loop up to a
device event. The HBlank DMA regression test compares the loop with
single-stepping across the flag write with two Game Pak wait states.
[Guest profile](../.zig-cache/bench/dreamer/guest-profile.log) ·
[Poll disassembly](../.zig-cache/bench/dreamer/rom-0x1350.asm)

Six warmed, rotated 3,000-frame runs measured 2,220 FPS on stock,
2,952 FPS with the NOP change and 3,344 FPS in mGBA. Median paired
throughput increased 36.0%. All 413 ReleaseFast tests passed.
Dreamer and the three controls matched stock at 30 framebuffer
checkpoints and produced byte-identical final BMP and WAV captures.
Median paired throughput changed by −0.76% in Sunshine Stables,
−0.11% in Advance Wars and +0.18% in Wolfenstein 3D.
[Opening and control timings](../.zig-cache/bench/dreamer/bench-nop.log) ·
[Opening output checks](../.zig-cache/bench/dreamer/verify-nop.log) ·
[ReleaseFast suite](../.zig-cache/bench/dreamer/build-nop.log)

The Adventure replay creates a profile, advances the opening dialogue
and walks around the stables. Both Zaza builds matched at all eight
checkpoints and produced identical final video and full stereo captures.
The same input reached the stables in mGBA with differences in animation
and camera position. Across frames 8,588–9,067, six warmed pairs
measured 2,422 FPS on stock and 3,965 FPS with the change, a 64.2%
median paired gain.
[Adventure input](../.zig-cache/bench/dreamer/play.input) ·
[Adventure checkpoints and timings](../.zig-cache/bench/dreamer/play-check.log)

Reprofile the Thumb software division routine at `0x08012080` during
an aligned riding segment to see how much of the remaining gap it
accounts for.
[Division disassembly](../.zig-cache/bench/dreamer/rom-0x12080.asm)

### Two-branch ARM polling in I Spy Challenger

I Spy Challenger! (USA), SHA-256
`24c222bb1813f24eb7ef737b9b43417452b196dcc46293351fd1bc56771936be`.
At `e958aef`, the 3,000-frame opening measured 3,869 FPS in Zaza
and 5,817 FPS in mGBA. Turning off mGBA idle detection gave 5,844 FPS.
Both emulators matched at frames 100, 300, 800, 1,600 and 3,000.
The opening benchmark settles on the new-player menu.
[Baseline and idle control](../.zig-cache/bench/i-spy/baseline.log) ·
[Opening checkpoints](../.zig-cache/bench/i-spy/reference.log)

The poll at `0x08001268–0x0800127C` accounted for 1,290 of 1,976
attributed guest samples. Each iteration loads the address of an EWRAM
flag from a ROM literal, reads a word, then jumps to a backward branch
while the flag is clear. The existing short ARM poll runner now accepts
aligned work RAM word loads and this two-branch form. It follows the
untaken condition to the ordinary interpreter and counts both branch
refills when repeating the loop. The differential test checks the
first flag change through HBlank DMA and timer edges.
[Guest and host profile](../.zig-cache/bench/i-spy/guest.log) ·
[Wait-loop disassembly](../.zig-cache/bench/i-spy/rom-1220.asm)

Six warmed, rotated 3,000-frame runs measured 3,971 FPS on stock,
5,503 FPS with the change and 5,891 FPS in mGBA. Median paired
throughput increased 38.5%. Paired throughput changed by +1.04% in
World Tennis Stars, −1.09% in Babar to the Rescue and +3.51% in Dreamer.
All 413 ReleaseFast tests passed. The four ROMs matched stock at 30
opening framebuffer checkpoints and produced identical final BMP and WAV
captures.
[Opening and control timings](../.zig-cache/bench/i-spy/bench-final.log) ·
[Opening output checks](../.zig-cache/bench/i-spy/verify-final.log) ·
[ReleaseFast test summary](../.zig-cache/bench/i-spy/build.log)

The Match Attack replay creates a profile, starts the first level and
shoots at several objects. Both Zaza builds matched at all eight
checkpoints and produced byte-identical final BMP and WAV captures.
The same inputs yielded different scores in mGBA after frame 2,142.
Across frames 1,943–3,142, six warmed pairs measured 3,043 FPS on
stock and 3,157 FPS with the change, a 4.1% median paired gain.
[Match Attack input](../.zig-cache/bench/i-spy/play.input) ·
[Match Attack checkpoints and timings](../.zig-cache/bench/i-spy/play-check.log)

The ARM wait remains the largest opening hotspot at 578 of 1,079
attributed guest samples. Measure the cost of re-probing the loop at
each scheduler interval before trying to reuse a validated iteration
across device edges. The IWRAM mixer near `0x03000048` is the next
code region to profile during Match Attack.
[Post-change profile](../.zig-cache/bench/i-spy/profile-final.log) ·
[Mixer disassembly](../.zig-cache/bench/i-spy/iwram-3000-0.asm)

### VCOUNT, fractional audio and interrupt returns in Bookworm, Legacy of Goku and Sword of Mana

On `4db02c0`, warmed 3,000-frame openings measured 3,020 versus
3,841 FPS in Sword of Mana (USA, Australia), 1,713 versus 2,430 FPS
in Bookworm (USA), and 4,790 versus 6,780 FPS in Dragon Ball Z – The
Legacy of Goku (USA). Turning mGBA idle detection off gave similar
throughput in all three. Bookworm and Legacy of Goku matched mGBA at
all five framebuffer checkpoints. Sword of Mana differed at frame
300 and matched at frames 100, 800, 1,600 and 3,000.
[Baseline and renderer controls](../.zig-cache/bench/three-under70/baseline.log) ·
[Cross-emulator checkpoints](../.zig-cache/bench/three-under70/reference.log)

- Bookworm spent 2,281 of 4,504 attributed samples at `0x08003974–0x0800397C`
  polling VCOUNT for line 160. The cartridge display runner now repeats
  this three-instruction poll within one device interval. It uses the
  existing fetch timing model, including the nonsequential fetch after
  the I/O read and the branch refill.
- Legacy of Goku spent 878 of 1,791 attributed samples in the fractional
  audio loops at `0x03003E64–0x03003EB0` and `0x03003F38–0x03003F84`.
  The IWRAM runner now batches the mono and stereo forms. It preserves
  sample address carries, signed accumulation, multiply timing and the
  last queued instruction pair. Matching at the interpreter's taken
  branch was flat. Matching the queued loads before native dispatch
  raised opening throughput by 59.2% in paired runs.
- Sword of Mana often switches back to IRQ mode at `0x0300165C` to
  restore IE before returning to the BIOS. The shared IRQ epilogue runner
  now accepts the stack layout that restores IE alone. Other opening
  hotspots include the Thumb HBlank callback at `0x08088510` and the
  signed-byte mixer in IWRAM around `0x03003A6C`.

[Host and guest profiles](../.zig-cache/bench/three-under70/guest.log)
· [Taken-branch trial](../.zig-cache/bench/three-under70/bench-combined.log)

Six warmed, rotated 3,000-frame runs measured the final changes.

| Game | Stock FPS | Candidate FPS | mGBA FPS | Median paired gain |
| --- | ---: | ---: | ---: | ---: |
| Sword of Mana | 3,156 | 3,362 | 4,040 | 6.4% |
| Bookworm | 1,732 | 3,173 | 2,443 | 82.9% |
| Legacy of Goku | 4,874 | 7,753 | 6,854 | 59.2% |

All 415 ReleaseFast tests passed. The VCOUNT poll, audio mixer and
interrupt return each have timed-step comparisons. The mixer also
checks the live code bytes before repeating a queued instruction pair.
[Opening and control timings](../.zig-cache/bench/three-under70/bench-verified.log) ·
[ReleaseFast suite](../.zig-cache/bench/three-under70/build-verified.log)

All three openings and the three controls matched stock at 30
framebuffer checkpoints and in the final BMP and full WAV captures.
The control timings moved by +0.74% in World Tennis Stars, −0.07% in
Super Mario Advance 4 and −0.43% in Boktai 2.
The Bookworm board replay also matched at every checkpoint and in the
final BMP and WAV. Across frames 4,190–5,389, six warmed pairs raised
Zaza throughput from 1,689 to 2,752 FPS, a 63.0% paired gain. The same
input produced different letter grids in mGBA, so the board timing
compares the two Zaza builds.
[Opening output checks](../.zig-cache/bench/three-under70/verify-verified.log) ·
[Bookworm board input](../.zig-cache/bench/three-under70/play.input) ·
[Bookworm board checkpoints](../.zig-cache/bench/three-under70/play-check.log) ·
[Bookworm board output check](../.zig-cache/bench/three-under70/play-verified.log)

Profile the HBlank callback and audio mixer independently in Sword of
Mana to measure which accounts for more of its remaining gap.

### Paired timer polling in Super Army War

Super Army War (USA), SHA-256
`fd88b21fee3c8630d3cb278ffdf788fb10b1981dc83bd776009c3b377268c334`.
On `f235e8c`, the 3,000-frame opening measured 861 FPS in Zaza and
3,028 FPS in mGBA. Disabling mGBA idle detection gave 3,031 FPS.
The opening captures matched pixel for pixel at 1,600 and 3,000.
Earlier checkpoints differed at frames 100, 300 and 800.
[Baseline and idle control](../.zig-cache/bench/super-army/baseline.log) ·
[Opening checkpoints](../.zig-cache/bench/super-army/reference.log)

The Thumb loop at `0x0801660A–0x08016618` accounted for 12,036
of 14,901 attributed guest samples. Timer 2 advances every 256 cycles
and clocks the upper half in timer 3 on overflow. Each iteration reads
the upper half first, reads the lower half, and tests whether 1,024
ticks have elapsed since the previous update. The shared timer runner
now recognizes this register flow and repeats whole iterations before
the next timer or device deadline. The first and last iterations run
through the timed bus to preserve the fetch state and sampled counters.
[Host and guest profiles](../.zig-cache/bench/super-army/guest.log) ·
[Wait-loop disassembly](../.zig-cache/bench/super-army/wait.asm) ·
[Timer controls](../.zig-cache/bench/super-army/timer-frames-0/reference.log)

Six warmed, rotated 3,000-frame openings measured 971 FPS on stock,
2,278 FPS with the timer batch and 3,243 FPS in mGBA. Median paired
throughput rose 132.5%. Paired control changes were −1.12% in Totally
Spies!, −1.11% in Street Racing Syndicate and −1.39% in Bookworm.
The four ROMs matched stock Zaza at 30 framebuffer checkpoints and
produced byte-identical final BMP and WAV captures. All 416 ReleaseFast
tests passed, including the paired timer wait compared with timed
stepping through prescaler ticks and a 32-bit rollover.
[Opening and control timings](../.zig-cache/bench/super-army/bench-timer.log) ·
[Opening output checks](../.zig-cache/bench/super-army/verify-final.log) ·
[ReleaseFast suite](../.zig-cache/bench/super-army/test-final.log)

A shorter probe budget computed from WAITCNT measured +1.08% in a
six-pair head-to-head comparison. The retained 128-cycle guard leaves
more time for both timed iterations and at least one skip.
[Probe budget comparison](../.zig-cache/bench/super-army/probe-budget.log)

The campaign replay launches the helicopter and fires during the
first mission. Both Zaza builds matched at all nine framebuffer
checkpoints and in the final BMP and full WAV. The same input matched
mGBA exactly at the last frame, with up to 41 differing pixels at
the sampled intermediate mission checkpoints. Over frames 2,431–3,630,
six warmed runs measured 2,136 FPS on stock, 2,147 FPS with the change
and 2,389 FPS in mGBA. The median paired gain was 0.78%.
[Mission input](../.zig-cache/bench/super-army/play.input) ·
[Mission timing and output checks](../.zig-cache/bench/super-army/play-final.log)

Profile the IWRAM audio IRQ handler at `0x0300000C` to see how much
of the remaining opening and mission gaps it accounts for.
[Post-change profile](../.zig-cache/bench/super-army/guest-timer.log)

### Projecting paired timer waits in Super Army War

At `a751a2d`, the timer wait still accounted for 1,968 of 3,171
attributed guest samples. WAITCNT
was `0x0000` at every 100-frame checkpoint, so the cartridge pipeline
had fixed sequential, nonsequential and refill costs. The timer
read beat and the next free-running timer tick can be projected from
the live wait states, divider and pending clocks.
[Follow-up profile](../.zig-cache/bench/super-army/guest-retained-rerun.log) ·
[WAITCNT trace](../.zig-cache/bench/super-army/waitcnt-frames-0/reference.log)

The shared Thumb runner now retires whole taken iterations with
prefetch disabled and all fetches inside one 128 KiB cartridge
window. It synchronizes the final low read at its original bus
beat and publishes the last register and fetch state. The batch
ends before the threshold sample or any device event. Prefetch-on
waits still use timed probe iterations.
[Direct timer trial](../.zig-cache/bench/super-army/bench-direct.log)

The IWRAM Thumb runner now keeps aligned IE, IF and IME accesses
inside the current device interval. The IRQ test checks that the
runner yields when a write would expose a pending interrupt. The
paired timer test compares exact state across prescaler ticks and
rollover with slow or fast Game Pak waits, including prefetch.
In a six-pair head-to-head, the IRQ work raised throughput from
2,885 to 3,082 FPS over the direct timer change alone, a 6.8%
median paired gain.
[IRQ access timings](../.zig-cache/bench/super-army/bench-irq-only.log)

Six warmed, rotated opening runs measured 2,282 FPS at `a751a2d`,
3,080 FPS with both changes and 3,246 FPS in mGBA. Median paired
throughput increased 34.8%. All 417 ReleaseFast tests passed. Super
Army War and three controls matched the baseline at 30 framebuffer
checkpoints and in their final BMP and full WAV captures.
Paired control timings changed by +1.10% in Totally Spies!, +0.18% in
Street Racing Syndicate and +0.63% in Bookworm.
[Opening and control timings](../.zig-cache/bench/super-army/bench-timer-irq.log) ·
[Opening output checks](../.zig-cache/bench/super-army/verify-timer-irq.log) ·
[ReleaseFast suite](../.zig-cache/bench/super-army/build-timer-irq.log)

The same first-mission input measured 2,157 FPS at `a751a2d`,
2,271 FPS with both changes and 2,429 FPS in mGBA over frames
2,431–3,630. Median paired gain was 4.9%. Zaza matched the baseline
at all nine checkpoints and in the final BMP and full WAV. The final
frame matched mGBA and sampled intermediate frames differed at up to
41 pixels. Profile the remaining FIFO writes and IRQ returns during
the mission to see whether batching those accesses would help.
[Mission timing and output checks](../.zig-cache/bench/super-army/play-irq.log)

## Indexed voice mixing and feedback in The Sum of All Fears

At `0e9a16c`, the 3,000-frame opening of the USA multilingual ROM
(SHA-256 `0a1b8862cf09f26416e4cd1a7e7c0f340b1be779f86f1d3d7ed902315965d873`)
settles on the language selector. In the initial runs stock Zaza
measured 5,253 FPS, mGBA measured 7,338 FPS, and disabling mGBA's idle
detection reduced it to 2,660 FPS. Zaza already recognizes the Thumb
RAM poll at `0x08005B2E`. That wait accounted for 443 of 2,622
attributed guest samples. The frame at 800 differed during the intro.
The checkpoints at 100, 300, 1,600 and 3,000 matched across emulators.
[Idle controls](../.zig-cache/bench/sum-of-fears/baseline.log) ·
[Opening checkpoints](../.zig-cache/bench/sum-of-fears/reference.log)

The IWRAM ARM audio IRQ contributed the largest sampled cost. Voice
mixing at `0x030003E4–0x03000434` accounted for 486 attributed samples,
including 401 in the loop at `0x030003F8`. The feedback loop at
`0x030004AC` accounted for 355 attributed samples. The
shared mapped runner matches the instruction sequences and batches
complete iterations within the device deadline. The voice loop keeps
the predicated reads and signed sample timing. The feedback loop
preserves the order of its RAM writes, including when operands alias.
[Host and guest profiles](../.zig-cache/bench/sum-of-fears/guest.log) ·
[Audio IRQ disassembly](../.zig-cache/bench/sum-of-fears/0-03000400-arm.asm)

The first-opcode dispatch check improved the opening by 30.9% in six
warmed, rotated runs. Bookworm's first control dropped 5.8% in wall
throughput and 0.9% in a 12-pair process CPU follow-up. Hardcore
Pinball dropped 2.2% in the CPU follow-up. Moving the full two-word
comparison into mapped dispatch dropped Hardcore Pinball's
throughput by 3.1% in the same CPU control.
[First-opcode timings](../.zig-cache/bench/sum-of-fears/bench-mixer.log) ·
[First-opcode CPU controls](../.zig-cache/bench/sum-of-fears/control-cpu-mixer.log) ·
[Two-word CPU control](../.zig-cache/bench/sum-of-fears/control-cpu-pair.log)

The retained check tests for an unconditional immediate word load into
r3 and confirms the instruction pair in the mixer. Across six warmed,
rotated 3,000-frame runs it reached 7,569 FPS against 5,713 on stock
and 7,746 in mGBA. Median paired throughput rose 32.5%. The paired
controls changed by −0.8% in Bookworm, −0.2% in Dragon Ball Z – The
Legacy of Goku, and −2.4% in Hardcore Pinball. Pinball's 12-pair CPU
control measured −2.8%. All four ROMs matched stock Zaza at 30
framebuffer checkpoints and in the final BMP and full WAV. All 418
ReleaseFast tests passed, including the timed-step comparison for
IRQ bank state, active and inactive voices, and overlapping writes.
[Opening timings](../.zig-cache/bench/sum-of-fears/bench-mask.log) ·
[Pinball CPU control](../.zig-cache/bench/sum-of-fears/control-cpu-mask.log) ·
[Output checks](../.zig-cache/bench/sum-of-fears/verify-mask.log) ·
[ReleaseFast suite](../.zig-cache/bench/sum-of-fears/build-mask.log)

The scripted replay assembles the team, starts Operation 01, and moves
and fires in the first room. Across six warmed pairs over frames
5,041–6,240, throughput rose from 2,287 to 2,542 FPS, a paired gain
of 11.1%. Both builds matched at all ten checkpoints and in the final
BMP and full WAV. mGBA matched through team setup and showed pixel
differences after mission entry, so the mission timing compares the
two Zaza builds. Profile the remaining audio work in this route,
starting with the signed clamp loop at `0x030004E8`, which accounted
for 162 samples in the stock opening.
[Mission input](../.zig-cache/bench/sum-of-fears/play.input) ·
[Mission timing and output checks](../.zig-cache/bench/sum-of-fears/play-mask.log)

## Four-voice ARM mixing in Treasure Planet

At `da54213`, the 3,000-frame opening of the USA ROM
(SHA-256 `c5e7ac2ffdaa46ab4cc6afc6be4dcad192321825c716fca5cba31ab0efdadd57`)
settles on the title screen. The initial control measured 4,154 FPS
on Zaza, 6,363 FPS in mGBA and 6,437 FPS in mGBA with idle detection
disabled. All five sampled frames matched at GBA color precision.
[Opening controls](../.zig-cache/bench/treasure-planet/baseline.log) ·
[Opening checkpoints](../.zig-cache/bench/treasure-planet/reference.log)

The system-mode IWRAM audio loop at `0x03000F14–0x03000F74`
accounted for 1,810 of 3,281 attributed guest samples. It reads
signed cartridge samples at four fixed-point phases and uses a ROM
table to map the sum into the byte buffer. The guest patches the
gain instructions in IWRAM as the voices change. Most samples at
the BIOS HALT return PC were in device advancement and rendering.
[Host and guest profile](../.zig-cache/bench/treasure-planet/guest.log) ·
[Mixer disassembly](../.zig-cache/bench/treasure-planet/0-03000f00-arm.asm)

The shared batch reads the live gain opcodes, applies each voice's
predication and signed sample offset, and keeps the store and loop
timing within the device deadline. The interpreter-only backedge
hook gained 0.9%. Ordinary native ARM blocks can take the backedge
directly. Calling the same batch there raised 3,000-frame throughput
from 4,363 FPS to 6,730 FPS over six warmed, rotated runs, a paired
gain of 54.3%. mGBA measured 6,663 FPS.
[Interpreter trial](../.zig-cache/bench/treasure-planet/bench-phase.log) ·
[Native trial](../.zig-cache/bench/treasure-planet/bench-native.log)

Median paired changes were +0.6% in Hardcore Pinball, +0.2% in
Super Army War, and −0.6% in The Sum of All Fears. All 419 ReleaseFast
tests passed. The mixer test compares complete iterations and the
loop exit against timed execution at two wait-state settings with
patched gains, inactive voices and negative phase offsets.
All four openings matched their stock Zaza recordings at 30
framebuffer checkpoints and in the final BMP and full WAV.
[ReleaseFast suite](../.zig-cache/bench/treasure-planet/build-native.log) ·
[Opening output checks](../.zig-cache/bench/treasure-planet/verify-native.log)

In six warmed pairs through the first playable area, throughput
rose from 2,055 to 2,572 FPS over frames 4,401–5,600. The median
paired gain was 25.5%. All ten checkpoints and the complete stereo
recording matched stock. Rain and lightning differed across
emulators in this route, so the gameplay timing compares the two
Zaza builds. Profile display composition and device advancement in
this area before extending the mixer further.
[Gameplay input](../.zig-cache/bench/treasure-planet/play.input) ·
[Gameplay timing and output checks](../.zig-cache/bench/treasure-planet/play-native.log)

## Tile copies and audio mixing in My Little Pony

The USA ROM (SHA-256
`e88bbb0e6e492c61e79bd513702319c3662c9ef41decf7dd31a159c9df824191`)
settles on the new-game menu. The baseline includes the four-voice
mixer work from the Treasure Planet experiment. The initial opening
measured 2,681 FPS on Zaza and 3,791 FPS in mGBA. Disabling mGBA
idle detection changed its median to 3,788 FPS. The last two of
five opening checkpoints differed at 34 and 113 pixels.

The unrolled IWRAM ARM halfword copy at `0x030007CC–0x03000810`
accounted for 565 of 2,715 attributed guest samples. It copies
mostly cartridge data into VRAM. Batching adjacent copies before
the next device event raised paired throughput by 19.5%, from
2,680 to 3,204 FPS. The same profile attributed another 593 samples
to the eight-sample mixer at `0x030008B0–0x03000944`. Its two
four-sample groups now load and store the accumulator words as a
batch and retain the carry from the sample phase advance.
[Opening controls](../.zig-cache/bench/pony-desert/baseline.log) ·
[Guest profile](../.zig-cache/bench/pony-desert/guest.log) ·
[Copy-only timings](../.zig-cache/bench/pony-desert/bench-copy.log)

With both batches, the final six warmed opening runs measured
4,012 FPS against 2,667 FPS on stock Zaza and 3,751 FPS in mGBA.
The median paired gain was 50.5%.
[Final timings](../.zig-cache/bench/pony-desert/bench-retry-controls.log)

The tutorial replay moves Rarity and advances the prompts. Over
frames 6,781–7,980, six warmed pairs measured 3,698 FPS on stock
and 4,730 FPS with the change, a paired gain of 28.5%. The ten
checkpoints, final BMP and full WAV matched stock Zaza. mGBA
showed different frames at several prompts.
[Tutorial input](../.zig-cache/bench/pony-desert/play-pony-tutorial.input) ·
[Tutorial timing and output checks](../.zig-cache/bench/pony-desert/play-pony-tutorial.log)

## Mixed ARM and Thumb display polling in Desert Strike Advance

The USA ROM (SHA-256
`88a788d084770f38c9d6e5bfb9ae4beafbbbe37bf96cca3a4296e31351d0ebf3`)
settles on an animated title screen. The initial opening measured
1,410 FPS on Zaza and 1,933 FPS in mGBA. Disabling mGBA idle
detection measured 1,937 FPS. The first two opening checkpoints
matched, with visible differences at the later checkpoints.

The hot path reads GBA DISPSTAT from a Thumb handler at
`0x08001468` reached through an IWRAM ARM wrapper at `0x03000218`.
Samples from the wrapper held the same interpreter input address
and cartridge program counter. The display loop recorder admits
only backed cartridge reads, work RAM accesses and a stable DISPSTAT
read. It replays complete iterations after checking the CPU, bus
and memory dependencies, up to the next device deadline.
[Opening controls](../.zig-cache/bench/pony-desert/baseline.log) ·
[Display-loop profiles](../.zig-cache/bench/pony-desert/guest.log) ·
[Opening checkpoints](../.zig-cache/bench/pony-desert/reference.log)

The first recording attempt was flat in six paired runs. A timed
probe identified a complete 76-instruction loop taking 236 guest
clocks. On display transitions, its first iteration can change the
guest's cached display status before the registers settle. The
retained version gates training on a repeated dispatcher input and
allows a new bounded set of probes each frame. Six warmed runs rose
from 1,394 to 1,766 FPS, a 26.5% paired gain, against 1,926 in mGBA.
[First trial](../.zig-cache/bench/pony-desert/bench-combined.log) ·
[Timed probe](../.zig-cache/bench/pony-desert/desert-diagnostic.log) ·
[Retained opening timings](../.zig-cache/bench/pony-desert/bench-retry-desert.log)

The combined build changed median paired throughput by +0.6% in
Treasure Planet, less than 0.1% in Hardcore Pinball, and +1.1% in
Super Army War. All 422 ReleaseFast tests passed. The display test
records and replays a mixed ARM and Thumb loop through the normal
scheduler and compares CPU state, bus state and timing with single
stepping.
[Control timings](../.zig-cache/bench/pony-desert/bench-retry-controls.log) ·
[ReleaseFast suite](../.zig-cache/bench/pony-desert/build-retry.log) ·
[Opening output checks](../.zig-cache/bench/pony-desert/verify-retry.log)

The first-flight input launches the helicopter from the carrier
and steers it over the water. Over frames 4,111–5,340, median
throughput rose from 1,399 to 1,737 FPS across six warmed pairs,
a paired gain of 23.9%. The ten checkpoints, final BMP and full
WAV matched stock Zaza. mGBA's playback differed in the flight
checkpoints, so the timing compares the two Zaza builds. Profile
the remaining interpreter dispatch during flight.
[Flight input](../.zig-cache/bench/pony-desert/play-desert.input) ·
[Flight timing and output checks](../.zig-cache/bench/pony-desert/play-desert-retry.log)

## Masked HBlank requests during HALT in Ms. Pac-Man

At `d533bc7`, the USA Maze Madness ROM (SHA-256
`4b10ce1f8775f02604dfd020ac564d8b0cc2e0d867c4c8dcc5a0cf5a34e8a7dc`)
spends much of the opening story in the BIOS interrupt wait.
Stock Zaza and mGBA matched at all five opening checkpoints.
The initial run measured 18,508 and 24,503 FPS respectively.
Disabling mGBA idle detection measured 24,901 FPS.

DISPSTAT enables HBlank requests while IE selects VBlank and
timer 1. The scheduler previously ended a quiet HALT interval
at each scanline edge under this configuration. Once HBlank IF
is latched, another masked request has the same effect. Zaza
can advance to the next wakeup or DMA boundary and draw the
intervening lines in the same call. The new path keeps the
ordinary event order for unlatched requests and VBlank DMA.
[Opening controls](../.zig-cache/bench/maze-soccer/baseline.log) ·
[Register checkpoints](../.zig-cache/bench/maze-soccer/registers-0.log) ·
[Host and guest profiles](../.zig-cache/bench/maze-soccer/guest.log)

Six warmed, rotated openings measured 23,474 FPS against 18,869
on stock and 25,083 in mGBA. The median paired gain was 24.1%.
The HALT differential test compares both masked request states
against timed execution through the next display edge.
[Final timings](../.zig-cache/bench/maze-soccer/bench-final.log) ·
[ReleaseFast suite](../.zig-cache/bench/maze-soccer/build-final.log)

The input route moves Ms. Pac-Man through the first maze and
collects pellets. Across six warmed pairs in frames 5,831–6,880,
Zaza measured 2,618 FPS on stock and 2,661 FPS with the change,
a paired gain of 1.1%. Ten checkpoints and the final BMP and
full WAV matched stock. The replay frames differed from mGBA,
so gameplay timing compares the two Zaza builds.
[Maze input](../.zig-cache/bench/maze-soccer/play-maze.input) ·
[Maze timing and output checks](../.zig-cache/bench/maze-soccer/play-maze.log)

## VRAM byte packing in Disney Sports – Soccer

At the same baseline, the USA Soccer ROM (SHA-256
`cb7ee4c90be3dd79d09721d3ef08459e14d6be33ab4d196a67119d8b62fa6fb1`)
reached 2,033 FPS against 2,785 in mGBA. Four of five checkpoints
matched at GBA color depth. Frame 3,000 was already in an attract
match and differed at 490 pixels. Disabling mGBA idle detection
lowered its median to 2,019 FPS. It detected the signed halfword
wait at `0x0800041E`. HBlank DMA is live in the attract match,
so Zaza's cached wait observes the intervening display edges.

IWRAM ARM code at `0x03000E0C–0x03000F2C` packs unaligned
VRAM bytes into a word. It accounted for 622 of 4,009 attributed
guest samples. The checked batch preserves byte and word
transfer timing, intermediate stores, overlapping source and
destination behavior, and the next instructions in the pipeline.
The copy trial gained 4.4% in paired runs.
[Opening controls](../.zig-cache/bench/maze-soccer/baseline.log) ·
[Pack-loop disassembly](../.zig-cache/bench/maze-soccer/1-03000e00-arm.asm) ·
[First trial](../.zig-cache/bench/maze-soccer/bench-first.log)

Building window masks once per scanline gave no additional gain
in the opening. The counted pack profile showed that all 33
samples at its entry had one to three bytes left, requiring a
separate guard for partial words and the early branch.
[Window-mask trial](../.zig-cache/bench/maze-soccer/bench-second.log)

The EWRAM ARM interpolation loop at `0x02002DBC–0x02002E00`
accounted for another 218 samples. It advances a fractional
position, mixes into a rotating word, and leaves the word store
to the caller. Batching complete iterations with their measured
multiply, branch and cartridge-read costs raised the paired
opening gain to 8.1% with the initial copy batch.
[Interpolation trial](../.zig-cache/bench/maze-soccer/bench-third.log)

Including the one- to three-byte tails, six warmed, rotated
openings measured 2,366 FPS against 2,143 on stock and 2,912 in
mGBA. The median paired gain was 10.8%. The differential tests
compare timed execution for partial writes, overlap, fractional
sample advances, and the mixed-word exit.
[Final timings](../.zig-cache/bench/maze-soccer/bench-final.log) ·
[ReleaseFast suite](../.zig-cache/bench/maze-soccer/build-final.log)

The scripted match selects the Super Stars and Charmers and
plays from kickoff. Across six warmed, rotated runs over frames
4,831–6,180, stock Zaza measured 1,534 FPS, the update measured
1,546 FPS, and mGBA measured 2,064 FPS. The paired Zaza gain was
0.8%. Both Zaza builds matched at ten checkpoints and in the
final BMP and full WAV. All eight match checkpoints matched
mGBA at GBA color precision. Profile the RAM wait across HBlank
DMA and compare device and composition costs in this match.
[Match input](../.zig-cache/bench/maze-soccer/play-soccer.input) ·
[Match timing and output checks](../.zig-cache/bench/maze-soccer/play-soccer.log)

All five openings matched stock Zaza at 30 framebuffer checkpoints
and in the final BMP and full WAV. All 424 ReleaseFast tests passed.
The paired wall-time controls changed by +1.2% in My Little Pony,
−0.2% in Desert Strike Advance, and −2.2% in Treasure Planet.
Treasure Planet's 12-pair process CPU follow-up measured −1.4%.
[Opening output checks](../.zig-cache/bench/maze-soccer/verify-final.log) ·
[Treasure Planet CPU control](../.zig-cache/bench/maze-soccer/treasure-control-cpu.log)

## Indexed ARM byte operations in Classic NES Donkey Kong

At `da2a22d`, the USA/Europe cartridge (SHA-256
`eb95e91780768410ed5236e9e19c30796b69b1f0386564045a2d2c11497c5d09`)
measured 1,268 FPS over its first 3,000 frames, against 1,821 in mGBA.
The reference measured 1,839 FPS with idle detection disabled and 2,017
with video disabled. All five reference framebuffer checkpoints matched
at GBA color depth, including the attract sequence.

The rotate and dispatch handler at `0x03004A1C–0x03004A40` accounted
for 2,977 of 11,127 attributed samples. The related byte-read handlers
at `0x0300332C–0x03003340` accounted for another 579. Both fetch an
operand from EWRAM and index an IWRAM byte. The checked batch handles
the rotate or mask, preserves the signed dispatch condition, and
refills ARM from the table target or the fallthrough. The general
runner handles other instruction sequences, memory layouts and
deadlines.

Six warmed, rotated runs measured 1,259 FPS on stock Zaza, 1,613
with the batch, and 1,843 in mGBA. The paired gain was 26.1%,
taking Zaza from 0.68× to 0.88× mGBA.

[Opening controls](../.zig-cache/bench/donkey-mirra/baseline.log) ·
[Guest samples](../.zig-cache/bench/donkey-mirra/guest.log) ·
[Rotate disassembly](../.zig-cache/bench/donkey-mirra/0-03004a00-arm.asm) ·
[Reference checkpoints](../.zig-cache/bench/donkey-mirra/reference.log) ·
[Final timings](../.zig-cache/bench/donkey-mirra/bench.log)

## Fixed-point ARM vertex transforms in Dave Mirra BMX 3

At the same revision, the USA/Europe cartridge (SHA-256
`c20d61f5f8524ee33b73697128143b0ab211996bc0972e03178446691ecf691d`)
measured 2,677 FPS over 3,000 frames, against 3,768 in mGBA.
The reference measured 3,772 FPS with idle detection disabled and 4,814
with video disabled. The first four sampled checkpoints matched at GBA
color depth. At frame 3,000, both emulators were rendering the skatepark
demo from different camera positions.

The IWRAM ARM mapped runner accounted for 1,229 of 3,600 host samples.
The guest loop at `0x03003AC4–0x03003BC8` reads packed vertices,
optionally morphs them, applies a fixed-point scale and matrix,
then tracks signed XY minima and writes the output vertices. The
batch checks live instructions, mapped operands and overlap, and
charges each multiply according to its ARM7 operand. The differential
test covers both morph and projection branches, the loop backedge,
the final refill and the complete CPU and bus state.

Six warmed, rotated runs measured 2,704 FPS on stock Zaza, 2,801
with the batch, and 3,774 in mGBA. The paired gain was 3.5%,
taking Zaza from 0.72× to 0.74× mGBA. In a separate 1,200-frame
Skate Park freeride, the paired gain was 7.2% (1,293 to 1,380 FPS).
The Zaza builds matched at all 12 replay checkpoints and in the
final BMP and full WAV. The rider and camera diverged from mGBA
after entering the park, so the freeride timing uses the two Zaza
builds. The rasterizer around `0x03003300–0x030038FF` is the next
hotspot to isolate on that replay.

Both targets and all three controls matched stock Zaza at 30
opening checkpoints and in the final BMP and full WAV. The paired
controls changed by +0.04% in Treasure Planet, −0.61% in Desert
Strike Advance, and −0.97% in Disney Sports – Soccer. All 426
ReleaseFast tests passed.

[Opening controls](../.zig-cache/bench/donkey-mirra/baseline.log) ·
[Guest samples](../.zig-cache/bench/donkey-mirra/guest.log) ·
[Vertex-loop entry](../.zig-cache/bench/donkey-mirra/1-03003a00-arm.asm) ·
[Vertex-loop body](../.zig-cache/bench/donkey-mirra/1-03003b00-arm.asm) ·
[Final timings](../.zig-cache/bench/donkey-mirra/bench.log) ·
[Opening output checks](../.zig-cache/bench/donkey-mirra/verify.log) ·
[Freeride input](../.zig-cache/bench/donkey-mirra/play-dave.input) ·
[Freeride output and timings](../.zig-cache/bench/donkey-mirra/play-dave.log)

## ARM decompression in Dragon Ball Z – Buu’s Fury

At `bdcb7d5`, the USA cartridge (SHA-256
`940ad5f01db4465b8877dfe739510cbf34f4ea3d390f3df13519808bc36f059e`)
measured 2,612 FPS over 3,000 frames, against 3,731 in mGBA.
The reference measured 3,732 FPS with idle detection disabled and
3,815 with video disabled. It matched at all five framebuffer
checkpoints at GBA color depth. The opening stays on the title
screen after the publisher logos.

The IWRAM decompressor at `0x03000040–0x030002D8` accounted for
2,415 of 3,694 attributed samples. The back-reference loop at
`0x03000264–0x03000270` took 519 samples. The bit-field reader at
`0x0300028C–0x030002D0` took 536, and the twelve four-instruction
single-bit readers accounted for another 865. The batches check
live ARM opcodes and the remaining device interval. Overlapping
back-references read the bytes written by earlier iterations.
Bit reads preserve the cartridge word load timing, shift flags,
registers, and IWRAM pipeline. Differential tests compare all of
that state against timed execution across both word and loop
boundaries.

Six warmed, rotated opening runs measured 2,512 FPS on stock Zaza,
3,803 with the batches, and 3,624 in mGBA. The median paired gain was
51.3%, taking Zaza from 0.69× to 1.05× mGBA.

The scripted Snake Way route measures 1,750 frames after the recap.
It includes walking, the running tutorial and double-tap movement.
Stock Zaza ran at 3,699 FPS, the update at 3,701, and mGBA at 3,853.
The paired Zaza change was −0.1%. Both Zaza builds matched at all
12 replay checkpoints and in the final BMP and full WAV. The active
framebuffer checks differed from mGBA by at most seven pixels at GBA
color depth. Sampling only the active route put 465 of 1,253 samples
in the IWRAM audio mixer and its output conversion
(`0x03000700–0x03000AFF`). The mixer is the next place to compare
the remaining 4% gap in steady play.

The opening and the three controls matched stock Zaza at 30
checkpoints and in the final BMP and full WAV. All 428 ReleaseFast
tests passed. The wall-time controls changed by −0.1% in Legacy
of Goku, −0.5% in Classic NES Donkey Kong, and −2.9% in Disney
Sports – Soccer. Soccer's twelve-pair process CPU follow-up measured
−1.7%. A fast rejection check on the second instruction made Soccer
another 1.7% slower and reduced Buu’s Fury's gain in the matched
follow-up. The result above uses the original opcode check.

[Opening controls](../.zig-cache/bench/buus-fury/baseline.log) ·
[Guest samples](../.zig-cache/bench/buus-fury/guest.log) ·
[Decoder disassembly](../.zig-cache/bench/buus-fury/0-03000200-arm.asm) ·
[Cross-emulator checkpoints](../.zig-cache/bench/buus-fury/reference.log) ·
[Final timings](../.zig-cache/bench/buus-fury/bench.log) ·
[Soccer CPU control](../.zig-cache/bench/buus-fury/soccer-cpu.log) ·
[Opcode check trial](../.zig-cache/bench/buus-fury/prefilter-cpu.log) ·
[Opening output checks](../.zig-cache/bench/buus-fury/verify.log) ·
[Snake Way input](../.zig-cache/bench/buus-fury/play.input) ·
[Snake Way timing and output checks](../.zig-cache/bench/buus-fury/play.log) ·
[Snake Way samples](../.zig-cache/bench/buus-fury/profile-play.log)

## Saturated ARM sample mixing in Rapala Pro Fishing

At `184fe69`, the USA/Europe cartridge (SHA-256
`0b60699d658b4510ae19236f3cce6f150559a89c1f237d935259258c94353ea5`)
measured 6,066 FPS over 3,000 frames against 8,250 in mGBA. The
reference measured 8,310 FPS with idle detection disabled and
8,871 with rendering disabled. Four of five reference checkpoints
matched at GBA color depth. Both emulators reached the scrolling
credits by frame 3,000, where 695 pixels differed.

The counted cartridge PCM mixer at `0x03001FA8–0x03001FE0`
accounted for 579 of 1,008 attributed guest samples. The
related phase-bounded form at `0x03002050–0x03002080`
accounted for another 54. Both scale signed cartridge samples,
add them to a RAM byte buffer, and clip to signed 8-bit output.
The batch verifies live code and retires taken iterations up to
the sample, buffer, instruction and device deadlines. It preserves
the ARM7 multiply timing and leaves wrap and exit handling to the
ordinary runner. The timed-step test covers both loop forms, positive
and negative clipping, and both work RAM banks.

Checking at loop entry gave a 73.0% paired opening gain. The three
direct controls ranged from −1.9% to −3.2%. Checking after the existing
decompression dispatch gave a 75.3% opening gain, with process CPU
throughput changes of −2.5% in Buu’s Fury, −1.8% in Dave Mirra BMX 3,
and less than 0.1% in Disney Sports – Soccer. An entry through the
taken-branch handler gained 1.0% in Rapala's opening. The result
below uses the check after decompression dispatch.

Six warmed, rotated openings measured 5,753 FPS on stock Zaza,
10,150 with the mixer batch, and 7,976 in mGBA. Zaza reached 1.27×
mGBA. A 2,100-frame Quick Fish replay on Lake Castaic measured
1,945 FPS on stock Zaza, 2,513 with the batch, and 2,273 in mGBA.
The paired Zaza gain was 28.7%. The cast and lure positions agreed
at the sampled checkpoints, with preexisting differences in water
and reflection pixels across the emulators.

The opening and all three controls matched stock Zaza at 30
framebuffer checkpoints and in the final BMP and full WAV. The
fishing replay matched at 13 checkpoints and in the full capture.
All 429 ReleaseFast tests passed. Trace the water and reflection
pixel differences using the same Lake Castaic route.

[Opening controls](../.zig-cache/bench/rapala/baseline.log) ·
[Guest samples](../.zig-cache/bench/rapala/guest.log) ·
[Counted mixer disassembly](../.zig-cache/bench/rapala/0-03001f00-arm.asm) ·
[Bounded mixer disassembly](../.zig-cache/bench/rapala/0-03002000-arm.asm) ·
[Reference checkpoints](../.zig-cache/bench/rapala/reference.log) ·
[First opening timings](../.zig-cache/bench/rapala/bench.log) ·
[Final opening and controls](../.zig-cache/bench/rapala/bench-ordered.log) ·
[Taken-branch trial](../.zig-cache/bench/rapala/bench-backedge.log) ·
[Opening output checks](../.zig-cache/bench/rapala/verify-ordered.log) ·
[Quick Fish input](../.zig-cache/bench/rapala/play.input) ·
[Quick Fish output checks and timings](../.zig-cache/bench/rapala/play-ordered.log)

## ARM bursts and display composition in Aggressive Inline

At `18f71a8`, the USA cartridge (SHA-256
`a75c9d5f1508dd114749c4418900a745fd075e276da09e2f6778069755510f08`)
measured 2,644 FPS over 3,000 frames against 3,730 in mGBA. The
reference also measured 3,730 with idle detection disabled, and
4,902 with rendering disabled. The first four framebuffer
checkpoints matched at GBA color depth. By frame 3,000, the
attract demos showed different positions.

The word-packed vertex transform at `0x03003868–0x03003938`
accounted for 232 of 3,029 attributed opening samples. Extending the
existing transform batch to handle word bursts and its fixed-point
shift gave a paired change of −0.5% in Aggressive Inline and −4.1%
in the Dave Mirra BMX 3 control. Both matched stock video and audio.
The vertex trial stays in the benchmark cache.

The two-sample decoder at `0x03006974–0x03006A28` accounted for
210 opening samples and 133 of 1,895 during the scripted skate.
Dave Mirra has the same instructions at `0x03006DB4–0x03006E68`.
The trial batch checked the live tables and cursor and passed the
timed-step test for predictor clipping, table indexes, flags and PCM
stores. It gained 1.2% in Aggressive Inline's opening and 1.5% in
Dave Mirra. The skate replay changed by −0.5% and Buu’s Fury's
process CPU throughput fell 4.0%. The ADPCM trial stays in the
benchmark cache.

The mapped IWRAM ARM runner can keep ordinary cartridge LDMs
inside its device budget. A verified burst charges the first
word nonsequentially, follows it with sequential beats, and
preserves writeback and the open data sequence at span exit.
This change alone gained 0.9% in the opening and 1.4% in the
scripted skate. Process CPU changes across the three controls
were between −0.75% and −0.46%.

From frame 1,800, the reference uses Mode 0 with OBJ windows
and OBJ alpha during the demo (`DISPCNT=0x9740`, `BLDCNT=0x3F50`).
The indexed compositor now selects the WINOUT mask for eight OBJ
window flags at a time when rectangular windows and per-pixel BG
masks are absent. Mixed window modes use the existing per-pixel path.

With both changes, six warmed, rotated opening runs measured 2,736
FPS on stock Zaza, 2,866 with the update, and 3,825 in mGBA.
The paired gain was 5.0%. Process CPU throughput changed by
+3.5% in Dave Mirra BMX 3, −0.8% in Buu’s Fury and −0.5% in Rapala.
All four openings matched stock at 30 checkpoints and in the final
BMP and full WAV. All 430 ReleaseFast tests passed.

The 1,520-frame Hometown Backyard skate ran at 1,370 FPS on
stock Zaza and 1,448 with the update, a 5.7% paired gain. All
11 checkpoints and the final BMP and full WAV matched between
the Zaza builds. The reference skater and camera followed a
different path later in the route, so the skate timing compares
the two Zaza builds. Align the reference route and isolate the
scanline setup at `0x030035FC–0x030036B0` for the next CPU profile.

[Opening controls](../.zig-cache/bench/inline/baseline.log) ·
[Opening profile](../.zig-cache/bench/inline/guest.log) ·
[Active-play profile](../.zig-cache/bench/inline/profile-play.log) ·
[Vertex trial](../.zig-cache/bench/inline/bench-vertex.log) ·
[ADPCM trial](../.zig-cache/bench/inline/bench-adpcm.log) ·
[ADPCM skate trial](../.zig-cache/bench/inline/play-adpcm.log) ·
[ARM burst timings](../.zig-cache/bench/inline/bench-burst.log) ·
[ARM burst skate replay](../.zig-cache/bench/inline/play-burst.log) ·
[Display registers](../.zig-cache/bench/inline/display-0/reference.log) ·
[Final opening and control timings](../.zig-cache/bench/inline/bench-window.log) ·
[Final opening output checks](../.zig-cache/bench/inline/verify-window.log) ·
[Hometown Backyard input](../.zig-cache/bench/inline/play.input) ·
[Hometown Backyard timing and output checks](../.zig-cache/bench/inline/play-window.log) ·
[Decoder first half](../.zig-cache/bench/inline/0-03006900-arm.asm) ·
[Decoder second half](../.zig-cache/bench/inline/range-6a00.asm)

## Interrupt waits, voice mixing, range decoding and division in four openings

The stock Zaza build was `cfda478`. Each opening covered 3,000 frames
from a fresh save with no keys pressed and the same emibios image.

| ROM | SHA-256 |
| --- | --- |
| Medal of Honor – Underground (USA) | `6fe19b51a15fd8dbcaed0e836cf05600a7c35189df153af049adcbf4d945af03` |
| Rocky (USA) | `d772fa74664726a4fa442b50820887b1409c759aef4beff1c96006731cc269ce` |
| Fear Factor – Unleashed (USA) | `dc9fed8d1465bc27608e6815f9bf48be4b0dd93a9260dfbdfc49ec8e00fd2276` |
| Barbie Horse Adventures – Blue Ribbon Race (USA) | `52c26ad39379d79b39a8f8b3cb5e6ef7f4ef74b710d192952d70708d40f68f27` |

**Medal of Honor.** Turning off mGBA’s idle detection reduced its initial
measurement from 17,113 to 3,394 FPS. The Thumb loop at `0x080035F6`
reads an interrupt-updated halfword at `0x03000C78` and tests it against
a mask held in `r10`. The Thumb polling runner now admits high-to-low
register moves and checks the live high-register operand on cache hits.
The existing quiet-scanline batching can then carry the wait through
scanlines on which neither interrupts nor DMA can change the flag.

**Rocky.** The IWRAM loop at `0x03000060–0x03000098` accounted for 1,003
of 1,374 attributed samples. Each active voice contributes one signed
cartridge sample to both channels using independent gains. Batching
checks the live loop and voice records, preserves both multiply timings
and phase writes, and hands end-of-sample cases back to the interpreter.

**Fear Factor.** Most samples were in an ARM range decoder. The
conditional `ADD` and `SUB` instructions that write PC relative to the
instruction address now stay in the mapped runner with the normal
pipeline refill cost. A separate Thumb Timer 3 threshold wait at
`0x0800865C–0x08008660` can advance to the next relevant counter or device
event while charging the original instructions.

**Barbie Horse Adventures.** The unrolled quotient steps around
`0x03000770–0x030008F0` accounted for about 500 of 4,093 attributed
samples. Validated `CMP`/`ADC`/`SUBHS` triplets advance as a group,
preserving the partial quotient, remainder, final comparison flags,
and the exact number of instructions and cycles.

Probing for both ARM batches on every mapped iteration cost 4.3% of CPU
throughput in Aggressive Inline and 5.4% in Buu’s Fury. Checking the
division at taken branches and the mixer in the transfer handler cut the
losses to 1.2% and 0.3%. Rocky fell back to stock throughput in this trial
because the JIT consumed the first load. Native discovery now leaves the
verified stereo loop to the mapped transfer handler.

Six warmed and rotated trials measured median opening wall throughput.

| Opening | Stock Zaza FPS | Updated Zaza FPS | mGBA FPS | Updated / mGBA |
| --- | ---: | ---: | ---: | ---: |
| Medal of Honor | 2,499 | 16,693 | 17,659 | 0.95× |
| Rocky | 3,382 | 7,238 | 5,194 | 1.39× |
| Fear Factor | 2,036 | 2,594 | 3,089 | 0.84× |
| Barbie Horse Adventures | 1,582 | 1,654 | 2,246 | 0.74× |

At GBA color depth, all five sampled opening frames matched mGBA in
Medal of Honor and Fear Factor. Rocky differed by 11 pixels at frame
3,000. The first three Barbie checkpoints matched, while the later
attract sequences differed at frames 1,600 and 3,000. Barbie’s
cross-emulator ratio covers the full openings with those differences.

Paired process CPU throughput changed by −1.08% in Aggressive Inline
and −0.16% in Buu’s Fury with the final placement. All four openings
and both controls matched stock Zaza at 30 framebuffer checkpoints and
in the final BMP and full WAV. All 435 ReleaseFast tests passed.

Gameplay timing starts after the scripted inputs reach each scene. Each
window uses six warmed pairs, with the stock and updated builds ordered
alternately. The end frame is exclusive.

| Scene | Frames | Stock Zaza FPS | Updated Zaza FPS | Paired change |
| --- | --- | ---: | ---: | ---: |
| Medal of Honor first mission | 2,910–3,620 | 1,933 | 1,932 | +0.24% |
| Rocky pad training | 4,200–5,780 | 5,718 | 7,236 | +26.65% |
| Fear Factor train-track stunt | 7,455–8,020 | 4,094 | 4,068 | −0.70% |
| Barbie Horse Adventures riding route | 2,500–4,100 | 1,181 | 1,267 | +7.24% |

Each route matched at seven framebuffer checkpoints and in the final
BMP and full WAV. Profile the riding route around the indexed vertex
loads and shading at `0x03002F88–0x03002FDC` to see how much of its
remaining cost is in the renderer.

[Initial opening controls](../.zig-cache/bench/four-openings/baseline.log) ·
[Guest samples](../.zig-cache/bench/four-openings/guest.log) ·
[Reference checkpoints](../.zig-cache/bench/four-openings/reference.log) ·
[Per-iteration probe trial](../.zig-cache/bench/four-openings/bench-combined.log) ·
[Transfer and branch trial](../.zig-cache/bench/four-openings/bench-ordered.log) ·
[Final opening trials](../.zig-cache/bench/four-openings/bench-voice-discovery.log) ·
[Opening output checks](../.zig-cache/bench/four-openings/verify-voice-discovery.log) ·
[Gameplay inputs](../.zig-cache/bench/four-openings/input) ·
[Gameplay output checks and trials](../.zig-cache/bench/four-openings/play-voice-discovery.log)

## Called display waits, ARM spans and cartridge polling in four openings

The stock Zaza build was `89a6720`. Each opening covered 3,000 frames
from a fresh save with no keys pressed and the same emibios image.

| ROM | SHA-256 |
| --- | --- |
| SEGA Smash Pack (USA) | `b86ae6c4df13def0f3c896c8038d61352bb8543703adad163793bcde5c95ac82` |
| Mario Golf – Advance Tour (USA) | `f58b827e5b1d2ccbd1cb5eab81d38a3dc6716f0ff6c2591475bb06a862bffc0f` |
| Madden NFL 2004 (USA) | `a5a607535a377b55822a5e1dc7a309c723d7334dc346cdd3d19ff94766e63e31` |
| Drome Racers (USA) | `0cb044d28fce4f56ae808284b6e37423d55735e3551ef0470efa4867920c9202` |

**SEGA Smash Pack.** The loop at `0x08001F12–0x08001F20` calls the
five-instruction helper at `0x08001F00` to read the VBlank bit of
DISPSTAT. It waits first for the bit to clear, then for it to set.
The two sites and helper accounted for 1,150 of 1,160 attributed
samples. The Thumb polling runner now follows cartridge calls whose
results are tested by a backedge to the call. It verifies the live
Thumb return address and keeps the link register in the repeat check.
mGBA ran at 4,376 FPS with idle detection and 4,525 FPS with it disabled.

**Mario Golf.** mGBA detected the IRQ-updated work RAM flag wait at
`0x08014E04`. Disabling its idle detection lowered the initial result
from 4,043 to 2,423 FPS. The Zaza guest profile also showed substantial
work in the IWRAM audio mixer around `0x03000A28–0x03000B5C`. Its
unrolled groups interpolate four signed samples and accumulate them
into four IWRAM words. The batch validates the instructions and
buffers, and charges the conditional multiply and accumulate cycles
for the original operands.

The first trial only matched the indexed phase step and gave a 1.1%
paired opening gain. Sampling the live IWRAM bytes during the mixer
found 210 unit-stride samples, 198 fractional-stride samples, and 12
indexed samples. The mixer rewrites its instructions as pitch changes.
The final batch checks all three code sequences and charges only the
sample reads selected by the original ARM conditions.

**Madden NFL 2004.** The EEPROM wait at `0x0800AE58` reads the
cartridge ready bit and a work RAM abort byte. It accounted for 87 of
1,067 host samples in the EEPROM polling runner. A known busy
iteration can repeat with the same fetch state until the write
completes or the next device event can set the abort byte.

**Drome Racers.** The renderer picks the first store in an unrolled
VRAM span using an indexed PC addition at `0x03002970`. The jump and
the stores through `0x03002B50` were among the busiest guest sites.
The mapped runner now refills directly at the computed address and
batches following halfword stores, including their VRAM revisions.

Six warmed and rotated trials measured median opening wall throughput.

| Opening | Stock Zaza FPS | Updated Zaza FPS | mGBA FPS | Updated / mGBA |
| --- | ---: | ---: | ---: | ---: |
| SEGA Smash Pack | 2,296 | 5,813 | 4,128 | 1.41× |
| Mario Golf | 2,687 | 3,352 | 3,919 | 0.86× |
| Madden NFL 2004 | 4,888 | 5,675 | 6,166 | 0.92× |
| Drome Racers | 1,566 | 1,701 | 2,291 | 0.74× |

At GBA color depth, SEGA and Mario Golf matched mGBA at four of
five opening checkpoints and differed at frame 300. Madden matched
at frame 100, and Drome matched at frames 100 and 300. Their later
opening checkpoints diverged. The table measures full opening
throughput from boot.

Golden Sun served as a control because it also patches its mixer
instructions. Paired process CPU throughput rose 31.83% in that
control, from 3,038 to 4,004 FPS.
Rocky and Aggressive Inline changed by −0.51% and −0.58%. All
seven openings matched stock Zaza at 30 framebuffer checkpoints
and in the final BMP and full WAV. All 439 ReleaseFast tests passed.

Gameplay timing starts inside the scripted scene and uses six warmed,
alternated pairs of Zaza builds. The end frame is exclusive.

| Scene | Frames | Stock Zaza FPS | Updated Zaza FPS | Paired change |
| --- | --- | ---: | ---: | ---: |
| SEGA Smash Pack, Ecco swimming | 3,410–3,930 | 5,087 | 5,232 | +3.70% |
| Mario Golf, clubhouse grounds | 5,010–5,590 | 2,705 | 3,697 | +36.70% |
| Madden NFL 2004, kickoff and return | 4,810–5,810 | 1,287 | 1,276 | −0.78% |
| Drome Racers, first race | 2,580–4,050 | 1,151 | 1,230 | +6.85% |

Each route matched stock Zaza at seven checkpoints and in the final
BMP and full WAV. Profile the remaining rasterizer costs in the Drome
race with a frame-aligned reference replay.

[Opening controls](../.zig-cache/bench/last-four/baseline.log) ·
[Guest and host samples](../.zig-cache/bench/last-four/guest.log) ·
[Cross-emulator checkpoints](../.zig-cache/bench/last-four/reference.log) ·
[Live PCM sampling code](../.zig-cache/bench/last-four/profile-mixer.c) ·
[Indexed-only PCM trial](../.zig-cache/bench/last-four/bench-combined.log) ·
[Final opening and control trials](../.zig-cache/bench/last-four/bench-strides.log) ·
[Opening output checks](../.zig-cache/bench/last-four/verify-strides.log) ·
[Gameplay inputs](../.zig-cache/bench/last-four/input) ·
[Gameplay trials and output checks](../.zig-cache/bench/last-four/play-strides.log)

## Counted ARM halfword copies in Back Track

Back Track (USA, Europe), SHA-256
`8878bfc3c6c5eacfc0c9e2a90d7c97068046376b93c50a5a0d5d1ec6d04eef94`,
spent 5,336 of 7,548 guest-attributed samples in two IWRAM blitters during
the first 3,000 display frames. The loop at `0x030001BC` copies every
halfword from cartridge ROM to VRAM. The loop at `0x030001FC` tests the
halfword for zero and preserves the destination for transparent pixels.
Both are busiest in the animated menu and attract sequence.

The shared mapped ARM runner recognizes the instruction encodings and checks
the live loop, distinct registers, cartridge and VRAM bounds, remaining
iterations, and device deadline. Each IWRAM opcode fetch breaks the cartridge
data sequence, so the batch charges a nonsequential Game Pak read and a load
completion cycle per halfword. The masked variant charges a VRAM write only
when its condition passes. The last subtraction supplies the guest flags.
Timed single-step tests compare the resulting CPU, pipeline, and bus state
across two WAITCNT settings and a VRAM bank boundary.

Six warmed 3,000-frame runs per emulator rotated the order of stock Zaza,
candidate Zaza, and mGBA. Median wall throughput was 1,791, 4,743, and
2,541 FPS respectively. The candidate reached 1.87× mGBA and gained 165.5%
in the median paired throughput comparison. Both cores used software video
and the bundled BIOS. Six of ten cross-emulator framebuffer checkpoints
agreed at GBA color depth. The other checkpoints include different frames of
the animated opening and attract sequence. Stock and candidate Zaza agreed
at all 30 opening checkpoints and produced byte-identical final BMP and WAV.
Golden Sun and Street Racing Syndicate matched those same checks and changed
by −0.82% and −0.22% in paired throughput.

In a scripted first-level run, the two copies accounted for 176 of 1,316
guest-attributed samples in frames 1,400–2,230. Over six alternating trials in
that window, stock and candidate reached 1,811 and 2,037 FPS, a paired gain
of 12.4%. Seven framebuffer checkpoints, the final BMP and the full WAV
matched. The largest group was the fixed-point texture column at
`0x0300040C–0x03000420`, with 344 samples. It reads indexed byte samples and
writes duplicated pixels at 240-byte VRAM strides. Profile that loop in a
frame-aligned first-level comparison.

[Opening profile](../.zig-cache/bench/back-track/profile.log) ·
[Opening checkpoints against mGBA](../.zig-cache/bench/back-track/captures.log) ·
[Opening and control timings](../.zig-cache/bench/back-track/bench.log) ·
[Opening and control output checks](../.zig-cache/bench/back-track/verify.log) ·
[First-level input](../.zig-cache/bench/back-track/gameplay/input.txt) ·
[First-level profile](../.zig-cache/bench/back-track/profile-play.log) ·
[First-level timings and output checks](../.zig-cache/bench/back-track/play.log)

## Scanline records and signed PCM in Famicom Mini Zelda

At `5d58dbe`, Famicom Mini 05 - Zelda no Densetsu 1 - The Hyrule
Fantasy (Japan), SHA-256
`998968a26587100d8e72b5b882f4f03c5bab20a324872ce1c8a1c67ed842d37f`,
ran at 2,039 FPS over 3,000 fresh-boot frames against 2,898 in mGBA.
The record writer at `0x03005C04–0x03005CA4` accounted for 809 of
6,372 guest-attributed samples. The table converter at
`0x03005E58–0x03005ED8` accounted for 396 and the signed-byte doubler
at `0x03000730–0x03000750` accounted for 277. Samples at BIOS
`0x000001B4` mainly came from rendering and device advancement
while the CPU was halted.

The ARM runner verifies the two display sequences against live IWRAM.
The record span preserves all three VRAM writes, the scroll wraps and
the conditional line-tag update. Its work RAM is normally the IWRAM
mirror at `0x03827400`. The converter handles both formats, reads
the alternate control word from the live literal, and maintains the
phase-dependent advance through the source table. The audio path
doubles and clips signed bytes in place and admits the normal buffer
layout in IRQ mode. Timed single-step tests check CPU and bus state,
including the two conversion formats, the IWRAM mirror, and audio
samples that hit both saturation limits.

The record and PCM spans reached 2,179 FPS against 1,991 for stock and
2,797 for mGBA in the same six warmed rotations. That was 0.78× mGBA,
so the next trial included the paired output-table conversion. It
reached 0.79×, with paired CPU throughput losses of 5.2% on Classic
NES Donkey Kong and 4.0% on Golden Sun. The following trial moved
the display checks to batch entry and matched branches and the
audio checks to matching loop backedges. It also batches the
five-buffer mixer at `0x03000798–0x030007D0`, preserving wrapping
word arithmetic and reads that can see the previous iteration's store.
The narrower trial measured 0.78× with paired CPU throughput changes
of +0.2% on Donkey Kong and +1.5% on Golden Sun.

Two identical waveform generators at `0x03000C3C–0x03000CD0` and
`0x030011F0–0x03001284` accounted for another 618 attributed samples.
Each taken iteration reads an IWRAM waveform pointer, moves its table
selection toward the target, and uses eight register-shifted phase
indices to write eight bytes. The batch preserves each ordered load
and store, the register-shift timing, and the last subtraction flags.
The backedge-only trial still sampled both guest loops 502 times and
sampled the new host routine zero times. The IRQ interpreter can
check the live entry before native dispatch.

With the waveform check at IRQ interpreter entry, six warmed,
rotated 3,000-frame runs measured 1,933 FPS on stock, 2,171 FPS on
the candidate and 2,689 FPS on mGBA, for 0.81×. The first rotation
showed CPU contention. A separate six-rotation confirmation
measured 1,993, 2,344 and 2,823 FPS, for 0.83× mGBA and a median
paired throughput gain of 16.7%. In the controls the candidate changed
paired CPU throughput by −2.2% on Classic NES Donkey Kong and
+0.03% on Golden Sun. All 445 tests passed. Each of the three
cartridges matched 30 stock framebuffer checkpoints and its final
BMP and full WAV.

[Fresh baseline](../.zig-cache/bench/famicom-zelda/baseline.log) ·
[Host and guest samples](../.zig-cache/bench/famicom-zelda/profile.log) ·
[Live registers](../.zig-cache/bench/famicom-zelda/profile-regs.log) ·
[Record and PCM trial](../.zig-cache/bench/famicom-zelda/bench-mirrored.log) ·
[Output-table trial](../.zig-cache/bench/famicom-zelda/bench-conversion.log) ·
[Narrow dispatch trial](../.zig-cache/bench/famicom-zelda/bench-targeted.log) ·
[Waveform backedge profile](../.zig-cache/bench/famicom-zelda/profile-wave.log) ·
[IRQ-entry timings](../.zig-cache/bench/famicom-zelda/bench-irq-entry.log) ·
[Confirmation](../.zig-cache/bench/famicom-zelda/bench-confirm.log) ·
[Opening and control output checks](../.zig-cache/bench/famicom-zelda/verify-irq-entry.log)

## Solid raster rows in Drome Racers and Shell insertion in Catwoman

On `14c345a`, the first 3,000 frames of Drome Racers (USA) attributed
1,626 of 8,403 guest samples to the solid span loop at
`0x03002940–0x03002B78`. The existing store batch starts after the
computed jump. The new row batch includes the fixed-point edge
setup, the two halfwords that can contain an untouched pixel, and
the row advance. Empty and terminal rows use their original branch
timing. The ROM SHA-256 is
`0cb044d28fce4f56ae808284b6e37423d55735e3551ef0470efa4867920c9202`.

Catwoman (USA, Europe) (En,Fr,De,Es,It,Nl) attributed 133 of 2,359
guest samples to the Shell insertion pass at `0x03003A98–0x03003ADC`.
It compares the high halfwords of packed words and swaps the full
words when the keys are out of order. The batch preserves the live
record order, the gap and comparison flags, and the inner and outer
branch paths. The ROM SHA-256 is
`55860b55712b7fd3a78cf029c6a6bf81f2ddd014a0654d094f6c842278c3ea56`.

The first trial reached 0.81× mGBA on Catwoman and 0.76× on Drome.
Drome improved by 1.7% in the paired runs. The follow-up profile
found nine host samples in the solid-row helper and 765 samples
with its full instruction sequence live, prompting a check for
the row before native dispatch. The textured spans also use a
computed PC addition scaled by eight to enter post-indexed
halfword copies, and a separate unrolled sequence packs two
fixed-point texture samples at a time. The mapped ARM runner
handles both forms, charging each texture read and VRAM write.

Checking texture pairs at every IWRAM instruction raised Drome to 0.81×
but took Catwoman back to 0.78×. Moving texture detection to the
computed jump and matching loop backedge raised Drome to 0.84× and
left Catwoman at 0.79×. The Catwoman profile also attributed 47 samples
to the short Thumb word-copy loop at `0x080038FC–0x08003902`. Its stores
copy IWRAM words to OAM. The mapped Thumb transfer now keeps those stores
in the current interval and uses the shared OAM invalidation. The
differential test covers aligned and unaligned mirrored OAM, a transfer
crossing the physical end, HBlank timing, and a register list containing
the writeback base.

OAM support brought Catwoman to 79.9%. The retained version keeps
single-word stores in the existing OAM writer and enters the solid
raster batch from the matching draw call, its loop backedge, or batch
entry. Recognizing the draw call covers the return-address store that
precedes the row loop. Removing early raster detection entirely recovered
Catwoman to 0.81× but dropped Drome to 0.77×. Both games use Mode 4.
In the stock sample, r11 pointed into VRAM in 1,640 of 1,690 Drome
samples from the row's code region and none of 711 Catwoman IWRAM
samples. Selecting a separate dispatch variant by that mapping still
regressed Catwoman. The next trial combines the initial probe for the
solid-span loop with the existing indexed bitmap blit probe using the
bits their entry opcodes share.

With the shared probe, six warmed, rotated 3,000-frame runs
measured 1,695 FPS for stock Drome, 1,836 FPS for the candidate and
2,245 FPS for mGBA, for 0.82×. Catwoman's initial runs showed timing
contention. A separate six-run confirmation with the same binaries
measured 3,708, 3,783 and 4,652 FPS, respectively, for 0.81×. The
paired process CPU throughput changes for the two controls were
−0.75% on Back Track and −1.64% on Golden Sun.

All 450 ReleaseFast tests passed. Both targets and both controls
matched stock at 30 framebuffer checkpoints each and produced
byte-identical final BMP and full WAV captures.

[Drome profile](../.zig-cache/bench/last-under-80/profile-drome.log) ·
[Catwoman profile](../.zig-cache/bench/last-under-80/profile-cat.log) ·
[Initial timings](../.zig-cache/bench/last-under-80/bench.log) ·
[Drome follow-up profile](../.zig-cache/bench/last-under-80/profile-drome-candidate.log) ·
[Texture checks at instruction entry](../.zig-cache/bench/last-under-80/bench-texture.log) ·
[Texture checks at branches](../.zig-cache/bench/last-under-80/bench-redirects.log) ·
[Thumb OAM trial](../.zig-cache/bench/last-under-80/bench-oam.log) ·
[Draw-call-only trial](../.zig-cache/bench/last-under-80/bench-raster-call.log) ·
[Row-register trial](../.zig-cache/bench/last-under-80/bench-raster-gate.log) ·
[Shared bitmap probe timings](../.zig-cache/bench/last-under-80/bench-bitmap-gate.log) ·
[Catwoman repeat](../.zig-cache/bench/last-under-80/bench-bitmap-cat-repeat.log) ·
[Opening and control output checks](../.zig-cache/bench/last-under-80/verify-bitmap-gate.log)

## IWRAM dispatch, unrolled division and ADPCM pairs

On stock Zaza at `508bbef`, the mapped IWRAM ARM runner accounted for
1,788 of 3,426 host samples in Barbie Horse Adventures – Blue Ribbon Race
and 728 of 1,871 in Aggressive Inline. Both profiles frequently hit the
code that checks for instruction pairs before native dispatch. A 64-bit
lookup now rejects impossible batch entries using six bits of the first
opcode. Surviving entries still check their full instruction patterns.
Cached native ARM blocks also compare their short instruction tails with
fixed-width loads while checking the two prefetched words separately.

Barbie also spent time in the quotient selection tree and unrolled
`CMP`/`ADC`/`SUBHS` instructions around `0x03000628–0x030008F0`.
A taken native branch can now enter the same quotient batch the mapped
interpreter uses. It budgets the quotient steps after the branch refill
and leaves unretired steps in the pipeline.

Aggressive Inline's ADPCM code at `0x03006974–0x03006A28` remained hot
after the earlier ARM burst and compositor work. The same pair decoder
also appears in Dave Mirra Freestyle BMX 3. The dispatch lookup enables
the earlier two-sample trial with less common-path overhead. The batch
checks the instruction bytes, table bounds, live cursor, output aliases
and cycle budget, then preserves the predictor clipping, PCM stores and
guest flags. The gate and native-cache changes alone reached 2,824 FPS
on Aggressive Inline in the four-way trial. Adding the decoder raised
it to 3,027 FPS in the same rotation.

Six warmed, rotated 3,000-frame openings used the same BIOS and no input.

| ROM | Stock Zaza FPS | Updated Zaza FPS | mGBA FPS | Updated / mGBA |
| --- | ---: | ---: | ---: | ---: |
| Barbie Horse Adventures – Blue Ribbon Race | 1,434.2 | 1,732.4 | 2,111.7 | 82.0% |
| Aggressive Inline | 2,603.3 | 2,942.0 | 3,663.6 | 80.3% |

Paired process CPU throughput rose 13.8% on Dave Mirra BMX 3, 10.7% on
Buu's Fury and 9.5% on Drome Racers. Both targets and all three controls
matched stock at 30 framebuffer checkpoints and produced byte-identical
final BMPs and full WAVs. All 452 ReleaseFast tests passed, including
native branches into partial quotient spans and ADPCM clipping in both
work RAM banks.

[Barbie host and guest samples](../.zig-cache/bench/horse-inline/profile-horse.log) ·
[Aggressive Inline host and guest samples](../.zig-cache/bench/horse-inline/profile-inline.log) ·
[Dispatch trial](../.zig-cache/bench/horse-inline/bench-gated.log) ·
[Decoder trial](../.zig-cache/bench/horse-inline/bench-adpcm.log) ·
[Final timings](../.zig-cache/bench/horse-inline/bench-final.log) ·
[Output comparison](../.zig-cache/bench/horse-inline/verify-final.log)

## Packed audio in Ace Combat Advance and masked texture pairs in Ozzy & Drix

Stock Zaza at `3012c38` measured 0.79× mGBA on each 3,000-frame
opening. Both ran with the bundled emibios and no input. Seven sampling
intervals put 539 of 2,194 attributed Ace Combat samples in the packed
interpolation loop at `0x03000B78–0x03000BC8`. The loop matches the
existing EWRAM mixer. The mapped runner now recognizes it in IWRAM
and charges single-cycle instruction fetches. Sample exhaustion and
device boundaries still return to the ordinary instruction path.

In Ozzy & Drix, 1,927 of 5,080 attributed samples occurred in the
texture loop at `0x03000BBC–0x03000BFC`. It looks up two palette
indices in cartridge ROM and packs them into a VRAM halfword. The
batch recognizes the loop backedge and the entry after the first
address advance. An opaque pair writes a halfword, one transparent
texel preserves its byte, and two transparent texels skip the write.
Both the register results and the costs of the taken branches depend
on the actual texels.

Adding both checks to the existing six-bit dispatch filter improved
the targets and reduced paired CPU throughput by 2.5–5.7% on Drome
Racers, Aggressive Inline and Barbie Horse Adventures. Restricting
the checks to batch entries and interpreted branches recovered
the controls and missed much of the targets' work. The retained
version uses an eight-bit opcode lookup that selects which checks
can match. Each selected batch still validates the live instructions
and operands before retiring anything.

Six warmed, rotated runs measured the following median opening speeds.

| ROM | Stock Zaza FPS | Updated Zaza FPS | mGBA FPS | Updated / mGBA |
| --- | ---: | ---: | ---: | ---: |
| Ace Combat Advance | 5,293.1 | 6,054.1 | 6,191.8 | 97.8% |
| Ozzy & Drix | 1,809.5 | 2,701.8 | 2,202.8 | 122.7% |

The paired wall-clock gains were 14.5% and 49.4%. Paired CPU throughput
rose 5.0% in Barbie Horse Adventures, 3.7% in Drome Racers and 5.0%
in Aggressive Inline. All 453 ReleaseFast tests passed, including
timed single-step comparisons for the mixer in both RAM banks and
for all texture transparency cases across the loop backedge and
final pair. Both targets and the three controls matched stock at
30 framebuffer checkpoints and in their final BMP and full WAV.

[Ace Combat host and guest samples](../.zig-cache/bench/ace-ozzy/profile-ace.log) ·
[Ozzy & Drix host and guest samples](../.zig-cache/bench/ace-ozzy/profile-ozzy.log) ·
[Initial benchmark](../.zig-cache/bench/ace-ozzy/baseline.log) ·
[Six-bit dispatch trial](../.zig-cache/bench/ace-ozzy/bench-entry-checks.log) ·
[Branch-triggered trial](../.zig-cache/bench/ace-ozzy/bench-edges.log) ·
[Eight-bit dispatch trial](../.zig-cache/bench/ace-ozzy/bench-lookup.log) ·
[Rotated timings](../.zig-cache/bench/ace-ozzy/bench-final.log) ·
[Output comparison](../.zig-cache/bench/ace-ozzy/verify-final.log)

## Saturating ARM audio in Minority Report

On `eb29a63`, the standard three-trial opening comparison measured
5,002 FPS in Zaza and 6,548 in mGBA. Of 2,268 attributed guest samples,
649 fell in the counted saturating byte mixer at
`0x0300323C–0x03003274`. Another 98 fell in its phase-bounded variant
at `0x03003328–0x03003358`.

The existing mixer batch now decodes the gain shift from the live ADD
instruction. It accepts a counted layout that leaves the next sample
index in r5 before checking for wrap, as well as the existing counted
and bounded layouts. The main loop verifies the wrap branch opcode and
hands the terminal and wrap iterations to the instruction runner,
which uses the original branch destination.

Six warmed, rotated 3,000-frame openings with the same BIOS and no
input measured 5,229.5 FPS on stock Zaza, 6,930.1 on the candidate,
and 6,778.0 in mGBA. The paired wall-clock gain was 31.9% and
the updated build reached 102.2% of mGBA. Paired CPU throughput changed
by +0.12% in Rapala Pro Fishing, +0.55% in Drome Racers and +0.04%
in Aggressive Inline.

All 453 ReleaseFast tests passed. The mixer tests cover negative
gain, alternate shifts, alternate wrap branch offsets and the
register state left at the backedge. The target and all three controls
matched stock at 30 framebuffer checkpoints and in their final BMP
and full WAV.

[Stock opening](../.zig-cache/bench/minority-report/stock-timing.log) ·
[Host and guest samples](../.zig-cache/bench/minority-report/profile.log) ·
[Rotated timings](../.zig-cache/bench/minority-report/bench.log) ·
[Output comparison](../.zig-cache/bench/minority-report/verify.log)

## ARM interrupt audio and RAM waits in Tomb Raider

On `f1d146b`, the 3,000-frame opening measured 7,319 FPS in Zaza
and 9,728 in mGBA. Keeping mGBA's other settings fixed, disabling
idle detection reduced mGBA from 9,690 to 2,901 FPS. Disabling
drawing moved it to 9,972 FPS. The sampled Thumb wait at
`0x0800F2D6` polls a word in EWRAM, while most remaining execution
samples were in masked ARM interrupt code. The four-voice mixer
at `0x03000D10–0x03000DD4` accounted for 361 of 1,990 attributed
guest samples.

Mapped EWRAM execution can now continue during a masked pending IRQ
and yield at the same status-changing instructions as the IWRAM
runner. A newly learned Thumb RAM wait can use the scanline extension
as soon as it has a repeatable state. Mapped EWRAM alone gained 2.4%
in paired opening timings. The two changes together gained 3.6%.

The IWRAM mixer evaluates up to four active voices per sample and
stores one channel to an interleaved word buffer. Its batch validates
live code, operand spans, and the instruction and cycle budgets.
It leaves the same cursor, completion flags, and banked IRQ link
register. Overlapping output and input spans use the ordinary runner.

Six warmed, rotated 3,000-frame openings measured 7,054.3 FPS on
stock Zaza, 8,046.2 FPS on the candidate, and 9,525.9 FPS in mGBA,
for 84.5% of mGBA and a paired wall-clock gain of 14.0%. Paired CPU
throughput changed by −0.81% in Minority Report, +0.02% in Ace
Combat Advance, and −0.77% in Drome Racers.

All 454 ReleaseFast tests passed. The new mixer test covers inactive
and active channels, partial batches and the loop exit. The masked
IRQ test covers both work RAM banks, HBlank DMA and IRQ delivery
after exception return. The target and all three controls matched
stock at 30 framebuffer checkpoints and in the final BMP and full WAV.

[Initial timing](../.zig-cache/bench/tomb-raider/baseline.log) ·
[Idle and drawing controls](../.zig-cache/bench/tomb-raider/controls.log) ·
[Host and guest samples](../.zig-cache/bench/tomb-raider/profile.log) ·
[Mapped EWRAM trial](../.zig-cache/bench/tomb-raider/bench-ewram.log) ·
[Newly learned waits trial](../.zig-cache/bench/tomb-raider/bench-poll.log) ·
[Final timings](../.zig-cache/bench/tomb-raider/bench-mixer.log) ·
[Output comparison](../.zig-cache/bench/tomb-raider/verify.log)

## RNG waits, signed PCM, and byte streams in five openings

Profiled 3,000 frames from boot on `93b0a45`. WarioWare spent
3,708 of 5,729 attributed samples around a Thumb wait that advances
a 16-bit random generator, reads a cartridge word and writes it on
the stack. The batch times one iteration and verifies that the
pipeline and cartridge timing state repeat. It advances the seed
and stack store up to the next device deadline. GPIO reads use the
ordinary path.

Knights' Kingdom spent 783 of 3,217 attributed samples at the
16-sample ARM mixer. The mixer batch preserves conditional multiply
cycles, packed accumulators and carry between the sample cursors.
Spyro Orange spent 937 of 3,688 attributed samples at the ARM
ring-buffer back-reference path. The byte copy preserves overlap
and index wrap.

The three-game cartridge spent 1,530 of 3,066 attributed samples in
its ARM transparent pixel path. The ROM ARM transfer runner can
now keep cartridge byte reads and VRAM transfers in a single
timed span. Top Gear Rally spent 227 of 5,210 attributed samples
in the fixed-point texture loop that reads and writes indexed
pixels in EWRAM. Its batch preserves the signed span comparison
and branch timing.

Six warmed, rotated 3,000-frame runs used the same emibios image
and started from boot with no input.

| Opening | Stock Zaza FPS | Candidate FPS | mGBA FPS | Candidate / mGBA | Paired FPS gain |
| --- | ---: | ---: | ---: | ---: | ---: |
| WarioWare – Twisted! | 2,216.5 | 2,768.4 | 2,906.3 | 95.3% | +25.0% |
| Knights' Kingdom | 4,159.3 | 4,568.2 | 5,363.4 | 85.2% | +9.7% |
| Super Breakout + Millipede + Lunar Lander | 2,476.6 | 3,070.0 | 3,213.7 | 95.5% | +23.7% |
| Top Gear Rally | 2,131.7 | 2,162.9 | 2,691.5 | 80.4% | +1.5% |
| Spyro Orange – The Cortex Conspiracy | 2,254.9 | 2,834.5 | 2,845.2 | 99.6% | +25.8% |

Top Gear Rally cleared 80% in all six pairs. Paired process CPU
throughput changed by −1.46% in Famicom Mini Zelda, −0.14% in Drome
Racers, +0.09% in Tomb Raider, +0.39% in Minority Report and +0.72%
in Ace Combat Advance.

All 459 ReleaseFast
tests passed. All five targets, Tomb Raider and Minority Report
matched stock at 30 framebuffer checkpoints and in the final BMP
and full WAV.

[Final timings](../.zig-cache/bench/under80-dec13/combined-bench.log) ·
[Output comparison](../.zig-cache/bench/under80-dec13/verify-combined.log) ·
[Tests](../.zig-cache/bench/under80-dec13/tests.log)

### Reusing RNG wait timing in WarioWare – Twisted!

The reported 0.73× result did not reproduce at `8fff0f5`. A fresh
3,000-frame boot with the shared emibios ran at 2,742 FPS against
2,891 FPS in mGBA. The Thumb loop at `0x0800130C` and its RNG helper
at `0x08001424` still accounted for 406 of 695 guest-attributed
samples. The ROM, save setup and input schedule were the same for
each Zaza comparison.

The RNG batch now keeps the timing of a completed iteration in
the frame's Thumb cache when the instructions, live CPU inputs and
cartridge fetch state allow another identical iteration. On a hit
it samples the flag, folds the seed updates and commits the final
stack value before the next device event. The existing checks for
ROM code and memory aliases still apply. Literal and table accesses that
can reach cartridge GPIO return to timed execution.

In five alternating runs, the initial cache raised throughput from
2,776 to 2,906 FPS (+4.7%). In the separate standard comparison it
ran at 2,913 FPS against 2,902 FPS in mGBA.

The retained version also uses verified timing when only one complete
iteration fits before the next device event. The cold path still
requires enough time to run an actual iteration and measure it.
Five rotated runs per build gave 2,758 FPS for stock, 2,916 FPS for
the initial cache and 3,094 FPS for the retained change (+12.2% over
stock). The standard benchmark gave 3,093 FPS against 2,897 FPS in
mGBA, with Zaza ahead in all three pairs. Retired host instructions
fell from 25.07 to 21.68 billion (13.5%). All 69 Thumb tests passed,
including reuse with enough room for exactly one iteration and a
fallback when that iteration would reach the event. All 30 frame
checkpoints, the final BMP and the full WAV matched stock on
Twisted!, Jurassic Park III and Spyro Orange.

Five warmed pairs per control measured −1.58% on Jurassic Park III,
−1.42% on Metroid – Zero Mission, and −0.45% on Spyro Orange.

[Stock comparison](../.zig-cache/bench/wario-twisted/baseline.log) ·
[Profile](../.zig-cache/bench/wario-twisted/profile-stock.log) ·
[Initial cache timings](../.zig-cache/bench/wario-twisted/cached-windows.log) ·
[Rotated timings](../.zig-cache/bench/wario-twisted/short-windows.log) ·
[Final mGBA comparison](../.zig-cache/bench/wario-twisted/short-mgba.log) ·
[Retired instructions](../.zig-cache/bench/wario-twisted/retired.log) ·
[Warmed controls](../.zig-cache/bench/wario-twisted/warmed-controls.log) ·
[Output checks](../.zig-cache/bench/wario-twisted/verify.log) ·
[Thumb tests](../.zig-cache/bench/wario-twisted/short-tests.log)

## RAM waits and BIOS halfword fills in Drake & Josh and Paws & Claws

Profiled fresh 3,000-frame openings on `f119732`. Drake & Josh
spent 906 of 3,359 attributed samples at a four-instruction Thumb
wait at `0x0802CC10`. It loads an EWRAM word, masks two bits, and
waits for the result to equal one. Disabling idle detection reduced
mGBA from 6,653 to 2,267 FPS. Zaza already repeats the wait through
its Thumb polling cache. A direct cartridge wait specialization
showed no consistent throughput gain and was dropped. A further
235 samples landed on the emibios CpuSet halfword fill. The Thumb
BIOS runner now batches its taken iterations in work RAM and
mapped VRAM.

Paws & Claws spent 5,508 of 5,986 attributed samples in the
five-instruction ARM wait at `0x08041F38`. It reads a word in IWRAM,
spills it to the stack, reloads it and compares it with the
previous value. Disabling idle detection changed mGBA from 4,724
to 4,684 FPS. A batch performs the stack store and repeats the
cycle cost of the work RAM accesses, compare and taken branch.
It checks the instruction pattern, the work RAM operands and
the cartridge prefetch state before batching.

Six warmed, rotated 3,000-frame runs used the same emibios image
and started from boot with no input.

| Opening | Stock Zaza FPS | Candidate FPS | mGBA FPS | Candidate / mGBA | Paired CPU throughput gain |
| --- | ---: | ---: | ---: | ---: | ---: |
| Drake & Josh | 5,765.1 | 6,084.8 | 7,109.6 | 85.6% | +7.7% |
| Paws & Claws – Best Friends – Dogs & Cats | 3,067.3 | 5,366.9 | 4,445.3 | 120.7% | +71.4% |

Wall-clock ratios ranged from 80.7% to 87.9% for Drake & Josh
and from 112.9% to 141.2% for Paws & Claws.
Paired CPU throughput changed by +1.27% in WarioWare, +0.25%
in Top Gear Rally and +0.36% in Tomb Raider.

Across three runs with macOS process instruction counters, Drake
& Josh went from 9.36 to 8.63 billion retired host instructions
(−7.8%). The dropped Thumb poll trial used 9.38 billion. Paws &
Claws went from 19.08 to 10.35 billion (−45.7%).

All 461 ReleaseFast tests passed. The new tests compare the ARM
wait and CpuSet fill with timed single steps, including cartridge
prefetch, both wait outcomes and fills crossing display edges.
Both targets, WarioWare and Top Gear Rally matched stock Zaza at
30 framebuffer checkpoints and in the final BMP and full WAV.

[Initial timings and idle controls](../.zig-cache/bench/drake-paws/baseline.log) ·
[Staged timings](../.zig-cache/bench/drake-paws/final-bench.log) ·
[Final timings](../.zig-cache/bench/drake-paws/bench-kept.log) ·
[Retired instructions](../.zig-cache/bench/drake-paws/retired.log) ·
[Output comparison](../.zig-cache/bench/drake-paws/verify-final.log)

## Transparent byte textures in Monster Truck Madness

With the headless core at `2ebdbdf`, the first 3,000 frames from boot
measured 1,680.5 FPS in Zaza and 2,164.1 in mGBA. Turning off idle
detection in mGBA gave 1,763.9 FPS. With idle detection enabled and
drawing disabled, mGBA reached 2,735.1 FPS.

The mapped ARM runner accounted for 2,565 of 6,740 host samples.
The fixed-point texture loop at `0x03007364–0x0300738C` accounted
for 677 of 6,676 guest-PC samples. It reads indexed pixels from
EWRAM, skips writes for transparent pixels and uses a signed
comparison to end each span. The existing byte texture batch
now handles this loop. It charges a write only for an opaque
pixel and preserves the final coordinates, comparison flags and
branch refill.

Six warmed, rotated runs of the 3,000-frame opening measured
1,558.9 FPS on stock Zaza, 1,729.8 FPS with the batch and 2,005.1 FPS
in mGBA. Zaza reached 86.3% of mGBA. Paired throughput rose 9.7%
by elapsed time and 10.1% by process CPU time. The first pair was
71.6% of mGBA. The remaining pairs ranged from 83.0% to 89.8%.
Paired CPU throughput changed by −0.48% in Top Gear Rally, −0.56%
in Drome Racers and −0.55% in Spyro Orange.

The median of three process instruction counts fell from 30.82
to 28.21 billion (−8.5%). All five tests in the focused ReleaseFast
run passed, including timed comparisons of opaque and transparent
spans with taken and terminal branches. The target and all three
controls matched stock at 30 framebuffer checkpoints and in the
final BMP and full WAV.

[Initial timings](../.zig-cache/bench/monster-truck/baseline.log) ·
[Host and guest samples](../.zig-cache/bench/monster-truck/profile-truck.log) ·
[Final timings](../.zig-cache/bench/monster-truck/final-bench.log) ·
[Retired instructions](../.zig-cache/bench/monster-truck/retired.log) ·
[Output comparison](../.zig-cache/bench/monster-truck/verify.log) ·
[Focused tests](../.zig-cache/bench/monster-truck/tests.log)

## ARM stereo mixing in Metroid Zero Mission and Sword of Mana

The stock headless build was `ed0a57e`. In the initial 3,000-frame
openings, Metroid reached 4,356.5 FPS against mGBA's 5,374.6, and
Sword of Mana reached 3,165.8 FPS against 3,987.6. Disabling mGBA
idle detection had little effect in either opening.

In Metroid, 766 of 1,417 attributed guest samples pointed into
the unrolled mixer at `0x03003DFC–0x03003EBC`. The IWRAM batch
interpolates two signed cartridge samples and accumulates the
result into a word per stereo channel. It charges both ROM reads,
the block load and store, and the original multiply timings.

In Sword of Mana, 623 of 2,229 attributed guest samples pointed
into the byte mixer and its exit at `0x03003A6C–0x03003C20`.
The IWRAM batch preserves the sign-dependent instruction counts
for all five voices, rounds both channel sums and writes the two
byte streams sixteen bytes apart.

The first build checked the two mixers independently and lost
1.0–1.7% CPU throughput across three controls. The retained build
checks both under the existing PCM dispatch bit.

Six warmed, rotated runs of the 3,000-frame openings used the
same emibios image and no input.

| Opening | Stock Zaza FPS | Candidate FPS | mGBA FPS | Candidate / mGBA | Paired CPU throughput gain |
| --- | ---: | ---: | ---: | ---: | ---: |
| Metroid – Zero Mission | 2,727.9 | 4,233.5 | 3,645.6 | 116.1% | +56.5% |
| Sword of Mana | 2,000.6 | 2,452.1 | 2,635.0 | 93.1% | +17.5% |

The first dispatch build ran during a faster timing window. It
reached 123.4% of mGBA in Metroid and 92.8% in Sword of Mana,
with paired CPU gains of 58.0% and 18.1%. The measured gains
persisted in the second window at lower overall host throughput.
One Metroid elapsed-time pair came in at 75.6% of mGBA. All six
of its process CPU-time pairs cleared 100%.

The final build retired 9.48 billion host instructions in Metroid
against 14.63 billion stock (−35.2%), and 17.84 billion in Sword of
Mana against 20.86 billion stock (−14.5%). Paired CPU throughput
changed by +0.89% in Legacy of Goku, +2.82% in Knights' Kingdom
and −1.88% in Monster Truck Madness. An instruction-count
check on Monster Truck Madness measured −0.28%.

All 11 focused ReleaseFast tests passed, including timed
comparisons of both new batches. Both targets and all three
controls matched stock at 30 framebuffer checkpoints and in the
final BMP and full WAV.

[Initial timings](../.zig-cache/bench/metroid-sword/baseline.log) ·
[Metroid profile](../.zig-cache/bench/metroid-sword/profile-metroid.log) ·
[Sword of Mana profile](../.zig-cache/bench/metroid-sword/profile-sword.log) ·
[Initial dispatch comparison](../.zig-cache/bench/metroid-sword/final-bench.log) ·
[Final timings](../.zig-cache/bench/metroid-sword/bench-kept.log) ·
[Retired instructions](../.zig-cache/bench/metroid-sword/retired-final.log) ·
[Output comparison](../.zig-cache/bench/metroid-sword/verify-final.log) ·
[Focused tests](../.zig-cache/bench/metroid-sword/tests-final.log)

## Thumb counter waits and halfword fills in Bomberman Max 2 and FIFA Soccer 2005

In the 3,000-frame opening at `9fa6488`, Bomberman Max 2 sampled
3,800 times at `0x0800029E–0x080002AC` out of 5,530 guest-attributed
samples. Each iteration increments a halfword counter in IWRAM
before checking a separate flag. The Thumb runner now folds whole
taken iterations before the first device event. It checks that
the RAM operands resolve to separate halfwords, commits the
wrapped counter and accounts for the original loads, store,
fetches and branch refills. The timed runner handles the iteration
that sees a change to the flag.

FIFA Soccer 2005 sampled 1,068 times at `0x08042D0A–0x08042D1C`
out of 2,201 attributed samples. This EWRAM fill uses the same
byte counter and halfword stride as the fill already batched in
FIFA Soccer 2004. The matcher now decodes the live source,
destination and scratch registers and verifies the instruction
sequence and its register dependencies.

| Opening | Stock Zaza FPS | Updated Zaza FPS | Gain vs. stock | Updated Zaza vs. mGBA |
| --- | ---: | ---: | ---: | ---: |
| Bomberman Max 2 – Red Advance | 1,799 | 3,537 | +96.6% | 1.60× |
| FIFA Soccer 2005 | 3,458 | 5,096 | +47.4% | 1.18× |

The stock and updated FPS use the alternating stock comparison.
In a separate three-pair comparison with mGBA,
Bomberman ran at 3,733 vs. 2,336 FPS and FIFA ran at 5,092 vs.
4,329 FPS. The benchmark used the shared emibios, fresh saves
and 3,000 frames from boot with no input.
After adding the RTC interrupt guard to the counter wait, the
final build confirmed 3,879 vs. 2,395 FPS on Bomberman and 5,242
vs. 4,524 FPS on FIFA. Both opened with byte-identical video and
audio against stock Zaza in the repeated output check.

All 12 focused cartridge Thumb tests passed. The counter wait
test covers wraparound, mirrored IWRAM and an HBlank DMA write
that releases the poll. The fill test covers both register
layouts, prefetch settings and an EWRAM mirror boundary.

Five warmed pairs per ROM measured +100.3% on Red Advance,
+46.3% on FIFA Soccer 2005, +99.1% on Blue Advance, +0.4% on
FIFA Soccer 2004 and +1.2% on WarioWare – Twisted!.
All five matched stock across 30 framebuffer checkpoints, the
final BMP and the complete WAV.

[Stock comparison](../.zig-cache/bench/max2-fifa05/baseline.log) ·
[Bomberman profile](../.zig-cache/bench/max2-fifa05/profile-bomberman-live.log) ·
[FIFA profile](../.zig-cache/bench/max2-fifa05/profile-fifa-live.log) ·
[Paired results](../.zig-cache/bench/max2-fifa05/paired.log) ·
[Warmed results and controls](../.zig-cache/bench/max2-fifa05/warmed.log) ·
[mGBA comparison](../.zig-cache/bench/max2-fifa05/final.log) ·
[Final mGBA confirmation](../.zig-cache/bench/max2-fifa05/confirmed.log) ·
[Output checks](../.zig-cache/bench/max2-fifa05/verify.log) ·
[Tests](../.zig-cache/bench/max2-fifa05/final-tests.log)

## General mixed-width RAM loops in the ARM64 JIT

Recent batches repeatedly remove dispatch between work RAM
transfers and arithmetic while preserving the original bus
cycles. The native compiler now recognizes complete IWRAM ARM
loops with byte, halfword and word transfers through up to two
RAM pointers. It validates both spans before each iteration
and supports ordered reads and writes through mirrored aliases.
The trace retires complete iterations up to the device deadline.
Ordinary native blocks also lower non-flag-setting MLA and
charge its accumulation cycle alongside the variable multiply
latency.

The first trial also compiled short mixed-width spans and
replaced the halfword trace. Its synthetic loop ran 5.3×
as fast, while Monster Truck Madness lost 5.1% in paired
CPU throughput. The retained compiler leaves short halfword
traces on the existing path and requires a complete backedge
of at least eight instructions for the new RAM loop.

The fixed `ARM_IWRAM_MIXED_SPANS` workload copies its mixer to
IWRAM at boot. The loop reads byte and signed halfword samples
from EWRAM, performs MLA into word accumulators, and writes word
and halfword results to IWRAM. This supplies a cartridge-independent
comparison for subsequent JIT changes.

Compared with stock Zaza at `832d1f1`, the fixture rose from 1,292
to 7,140 FPS and retired 79.3% fewer host instructions. Each opening
ran for 3,000 frames with fresh saves and a warm-up per build. The
table reports the median paired host CPU throughput change.

| Workload | Paired change |
| --- | ---: |
| Mixed-width loop fixture | +453.29% |
| Paws & Claws – Best Friends – Dogs & Cats | +5.03% |
| Metroid – Zero Mission | +0.57% |
| Sword of Mana | +0.46% |
| Mario Golf – Advance Tour | +0.26% |
| WarioWare – Twisted! | −0.13% |
| Golden Sun | −0.39% |
| Top Gear Rally | −1.05% |
| Monster Truck Madness | −1.18% |
| Eight commercial openings, geometric mean over six pairs per ROM | +0.43% |
| Six separate saved losses, geometric mean over four pairs per ROM | −0.09% |

Paws & Claws retired 4.0% fewer host instructions, and Monster
Truck Madness retired 1.2% more. The second panel sampled every
third entry among the first 18 remaining saved losses after
excluding the main panel and recorded wins. The fixture isolates
the payoff for an eligible loop. The commercial panels show the
effect on whole openings.

All 24 focused native tests passed. Every 100-frame framebuffer
checkpoint, the final BMP and the full WAV were byte-identical
across both builds on the fixture and the eight-ROM panel.

[Paired timings](../.zig-cache/bench/native-ram-spans/final-panel.log) ·
[Saved loss timings](../.zig-cache/bench/native-ram-spans/holdout.log) ·
[Retired instructions](../.zig-cache/bench/native-ram-spans/retired.log) ·
[Output checks, first group](../.zig-cache/bench/native-ram-spans/verify-a.log) ·
[Output checks, second group](../.zig-cache/bench/native-ram-spans/verify-b.log) ·
[Focused tests](../.zig-cache/bench/native-ram-spans/tests-loops.log)
