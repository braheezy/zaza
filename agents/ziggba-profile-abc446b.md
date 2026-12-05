# ziggba throughput after live-word IRQ replay

On macOS ARM64, Zaza at `abc446b` beat mGBA on 25 of 32 ziggba ROMs and
reached at least 90% of mGBA throughput on 26. The median per-ROM throughput
ratio was 1.70×. Running every ROM for 3,000 frames consumed 5.192 CPU seconds
for Zaza and 10.963 for mGBA when summing each ROM's median time. The
equal-frame corpus throughput ratio was 2.11×.

## Measurement

Each ROM ran from a fresh boot for 3,000 frames with no input, the same
emibios and software video, with frame skipping and host synchronization off.
FPS divides the frame count by whole-process user plus system CPU time.
Eight rounds rotated and reversed the order of four builds. mGBA was
`0.11-9200-feeea8f5c` in Release with idle-loop detection enabled. Zaza used
ReleaseFast. The current and preceding default (`901a040`) both enabled the
ARM64 IWRAM JIT. The JIT-off control compiled the current source for the
same host with its native dispatch path disabled. The optional BIOS and
cartridge linked-block backend was off in all three Zaza builds. Counters,
sampling and framebuffer exports ran separately from timing.
[Per-run CPU times](../.zig-cache/bench/ziggba-abc446b/results.jsonl) ·
[ROM hashes](../.zig-cache/bench/ziggba-abc446b/roms.sha256) ·
[Measurement harness](../.zig-cache/bench/ziggba-abc446b/sweep.py)

## What the JIT and IRQ cache covered

The default IWRAM JIT retired 22,662,978 guest instructions in its block
runner across the corpus. Of those, 11,439,438 ran in generated ARM64
bodies, spread across 10,544,087 native calls. Helpers handled the other
instructions in the blocks. Twenty-five ROMs entered generated code.
`audio` and `soundDemo` accounted for 99.2% of the generated-body count.

| ROM | Guest instructions in JIT blocks | Guest instructions in generated bodies | Native calls | Guest instructions per native call | JIT-on change versus JIT-off |
| --- | ---: | ---: | ---: | ---: | ---: |
| audio | 14,371,048 | 7,191,506 | 7,167,578 | 1.00 | −0.2% |
| soundDemo | 8,115,716 | 4,153,890 | 3,318,530 | 1.25 | +0.4% |

The timing deltas above are median paired throughput changes. The generated
bodies did little work per call. With JIT off, the shared interpreter also
has a different host code layout, so a sub-percent timing change gives weak
evidence for the benefit of native execution alone. Against the JIT-off
build, the default had a −0.4% median per-ROM change. Against the preceding
default, the change was +0.4%.

The live-word IRQ optimization had zero hits in all 32 ROMs. A fresh
Van Helsing run in the same counter build recorded 540,961 hits covering
41,112,840 instructions on the same 3,000-frame budget. This explains why
the commercial result did not carry over to these demos.
[Generated code, calls and idle-loop counters](../.zig-cache/bench/ziggba-abc446b/trace.jsonl) ·
[Block runner and IRQ counts](../.zig-cache/bench/ziggba-abc446b/counters.jsonl)

## Where Zaza spends the extra time

Five static demos ran at 71.6–72.5% of mGBA. On `imageAsset`, all 733 Zaza
host samples after frame 100 found the guest at 0x08000238. The ROM contains
the Thumb instruction `B .` there, a branch to itself. Zaza spent 36% of
samples in CPU execution, 31% advancing devices and 28% rendering. mGBA's
482 samples put 6% in CPU execution and 3% in rendering. At frame 3,000
mGBA reported the same idle-loop address and a halted CPU. Turning off its
idle detector reduced it from 76,746 to 8,765 FPS in five paired runs.
All six ROMs below 90%, including audioSmoke, ended with mGBA halted at
a detected Thumb self-branch. Their frame-3,000 pixels agreed with Zaza. In a 30,000-frame check, `imageAsset` achieved 57,725 FPS
against 86,181. Startup therefore masks some of the steady-state gap.
[Host samples](../.zig-cache/bench/ziggba-abc446b/samples.log) ·
[Idle-detection control](../.zig-cache/bench/ziggba-abc446b/idle.jsonl) ·
[Long runs](../.zig-cache/bench/ziggba-abc446b/long.jsonl)

In the last frame of `imageAsset`, Zaza entered the cartridge Thumb runner
at the self-branch 456 times. Its read-only loop shortcut accounted for 25,081 guest instructions,
then the Thumb instruction stream executed 455 individual branches that
crossed a device deadline. The same counts occurred on `first` and
`swiDemo`. The next experiment is to compute the timing and fetch state of
that final branch in the idle-loop path and service the device at its
existing deadline. Check interrupt delivery and HBlank DMA against ordinary
execution. Re-run the five static demos to measure how much of the gap
belongs to that handoff. Rendering remains a separately measured cost.
[Frame counters](../.zig-cache/bench/ziggba-abc446b/trace.jsonl) ·
[Thumb idle loop](../src/core/thumb.zig) · [Device-edge handling](../src/core/machine.zig)

The largest absolute deficit was `interrupts`, at 66.4 extra CPU ms for
3,000 frames, compared with 15.4 ms on `imageAsset`. From frames 101–3,000,
852 of 998 Zaza samples were in CPU execution, including 247 with the Thumb
cartridge instruction runner as the leaf. IRQ replay checks and application
accounted for 46 samples. On mGBA, 793 of 890 samples were in CPU execution.
Only `interrupts` used the existing IRQ replay on this corpus, covering
15.22 million guest instructions. Its live-word update count was zero.
[Host samples](../.zig-cache/bench/ziggba-abc446b/samples.log) ·
[Replay and block activity](../.zig-cache/bench/ziggba-abc446b/counters.jsonl)

## Framebuffer check

At frame 3,000, all 38,400 pixels matched mGBA at native 5-bit-per-channel
precision on 28 ROMs. On `objAffine` and `swiVsync`, the Zaza image matched
mGBA frame 3,001 exactly. On `memory` (13 pixels) and `tileDemo` (9,536
pixels), the differences persisted when checking either adjacent mGBA frame.
The previous and current Zaza builds agreed on all four images. Throughput
for these titles includes those output differences. This check covers the
final video frame only.
[All endpoints](../.zig-cache/bench/ziggba-abc446b/screens.jsonl) ·
[Neighboring frames and previous Zaza](../.zig-cache/bench/ziggba-abc446b/neighbors.log)

## Full corpus by relative throughput

FPS values are rounded to the nearest integer. The last column counts guest
instructions covered by emitted ARM64 bodies over the full 3,000 frames.

| ROM | Zaza FPS | mGBA FPS | Zaza / mGBA | Prior Zaza FPS | JIT off FPS | Generated-body guest instructions |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| imageAsset | 55,439 | 77,419 | 71.6% | 55,488 | 55,612 | 135 |
| first | 55,625 | 77,678 | 71.6% | 55,830 | 56,018 | 0 |
| hello | 55,633 | 77,491 | 71.8% | 55,402 | 55,729 | 0 |
| swiDemo | 54,406 | 75,179 | 72.4% | 54,339 | 54,616 | 0 |
| debugPrint | 55,438 | 76,516 | 72.5% | 55,236 | 55,434 | 838 |
| audioSmoke | 36,155 | 43,322 | 83.5% | 36,405 | 36,440 | 1,775 |
| interrupts | 4,269 | 4,714 | 90.6% | 4,243 | 4,260 | 0 |
| soundDemo | 6,644 | 6,524 | 101.8% | 6,610 | 6,605 | 4,153,890 |
| mode3draw | 86,343 | 84,717 | 101.9% | 86,238 | 85,866 | 4,792 |
| memory | 84,868 | 79,103 | 107.3% | 84,663 | 84,636 | 11,065 |
| mode4draw | 92,615 | 85,742 | 108.0% | 92,133 | 92,547 | 3,375 |
| mode4flip | 79,689 | 73,575 | 108.3% | 80,438 | 80,062 | 496 |
| mode4fliplz | 85,509 | 77,619 | 110.2% | 85,241 | 85,693 | 2,486 |
| swiVsync | 24,350 | 22,086 | 110.3% | 24,237 | 24,260 | 58 |
| panic | 97,175 | 85,971 | 113.0% | 96,893 | 97,380 | 0 |
| audio | 5,298 | 3,974 | 133.3% | 5,252 | 5,290 | 7,191,506 |
| bgAffine | 27,252 | 13,187 | 206.6% | 27,139 | 27,177 | 63,470 |
| helloWorld | 11,928 | 5,378 | 221.8% | 11,811 | 11,958 | 0 |
| objAffine | 10,479 | 4,295 | 244.0% | 10,321 | 10,529 | 57 |
| tileDemo | 13,565 | 5,390 | 251.7% | 13,499 | 13,620 | 166 |
| secondsTimer | 16,881 | 5,338 | 316.2% | 16,704 | 17,134 | 0 |
| save-bench | 17,008 | 5,374 | 316.5% | 16,946 | 17,178 | 503 |
| jesuMusic | 15,280 | 4,697 | 325.3% | 15,148 | 15,349 | 119 |
| arctan2Test | 17,704 | 5,293 | 334.5% | 18,383 | 17,972 | 30 |
| surfaces | 18,148 | 5,401 | 336.0% | 17,771 | 18,399 | 743 |
| objDemo | 18,236 | 5,384 | 338.7% | 17,985 | 18,453 | 58 |
| charBlock | 18,402 | 5,398 | 340.9% | 18,073 | 18,557 | 8 |
| keydemo | 18,274 | 5,354 | 341.3% | 18,040 | 18,444 | 1,186 |
| stopWake | 18,603 | 5,398 | 344.6% | 18,417 | 18,774 | 2,392 |
| save | 18,486 | 5,363 | 344.7% | 18,365 | 18,658 | 12 |
| mathTest | 18,705 | 5,375 | 348.0% | 18,673 | 18,816 | 30 |
| screenBlock | 51,843 | 13,606 | 381.0% | 52,140 | 51,949 | 248 |
