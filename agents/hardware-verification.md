# Hardware verification checklist

Only request a console run when an unresolved hardware question affects an implementation decision. Reuse captures, batch cases in one ROM and skip demos and repeat runs unless they resolve a specific ambiguity.

For each result, record the console model, exact ROM build, and observed output. A published hardware capture can also settle an item if it exercises the same case.

## Hardware accuracy pass closeout

The December 28–29 investigation is complete for the identified hardware discrepancies. REQ-002, REQ-015, REQ-017, REQ-018, REQ-019, REQ-021, REQ-024, REQ-028, REQ-039, REQ-040 and REQ-115 are accepted for the current pass. The existing measurements and automated regressions establish the implemented behavior of the investigated cases.

- The final PPU contention probe matches all fourteen photographed CRCs and 17,248 reconstructed phase samples. The IRQ/DMA probe matches all 120 cells, the mixed-width prefetch probe matches all 24 cells, and the corrected HALT probe matches the measured wake and completion boundaries.
- The timer restart correction matches all 54 original stereo FIFO readings, all 63 follow-up controls, the twelve FIFO history rows, and the 48 combined-probe FIFO phase cells. The Direct Sound routing and overflow controls match hardware.
- The final build passes 589 unit tests with two skipped and preserves the expected 40,800-frame hardware-verified SMA4 replay digest. The mGBA suite yields 6,988/6,998 with identical failure messages before and after the timer correction.

Deferred observations include the one-clock DMA-triggered HALT difference and VBlank IRQ-entry sequence that depend on BIOS or startup phase, the remaining suite expectation differences (including the reserved Thumb vectors), the historical SM64 frame-hit difference, and the flashcart versus retail SRAM mapping question. Additional coverage for affine and HBlank sprite timing, pixel-dependent palette accesses, register latching, simultaneous IRQ sources, link timing and audio waveforms is also deferred. Reuse the recorded evidence if a game, hardware capture or trace supplies a concrete discrepancy. A new flashing session is only warranted to resolve a specific discrepancy that the existing measurements cannot determine.

## Probe checklist

- [x] **Save bus read timing (REQ-046).** The [original GBA photo](../test/hardware/savebus.jpg) from 2026-12-25 matches Zaza on all 12 measurements for `savebus.gba` (SHA-256 `abc2d06ebc2f27bf6a0eb816fdec787ad07958e2d0eeee2ec2b29bf8fa974402`) in the read-only test. The [WAITCNT settings](https://rust-console.github.io/gbatek-gbaonly/#4000204h---waitcnt---waitstate-control-rw) select 4, 3, 2 and 8 wait cycles. Both report 115, 99, 83 and 179 total cycles respectively for 16 loads from IWRAM code at each access width, including measurement overhead. All three widths took the same time.
- [x] **Save bus mirroring and wide reads on the flashcart.** The [read timing retest](../test/hardware/savebus-retest.jpg) on 2026-12-27 matches all 12 counts again. The [byte test](../test/hardware/savebus-byte.jpg) shows FF at both 0E000000 and 0E008000 before the write. Writing 5A at 0E000000 leaves 0E008000 at FF. Read16 is 5A5A and Read32 is 5A5A5A5A. The probe verifies both original bytes after restoration. Zaza with a 32 KiB SRAM save instead reads 5A at +32 KiB, while the wider reads match. Keep the 32 KiB SRAM model pending evidence from a retail cartridge with that capacity. The flashcart result establishes its address mapping and the replication behavior on wider reads.

- [x] **DMA source address mode 3.** The USA/Europe release of Kelly Slater's Pro Surfer (`SHA-1 73328bfd274d1ec77c9a67351c026e22f09eeff5`) uses this reserved mode for a VBlank DMA3 ROM read in both the attract demo and Championship. With emibios, stock Zaza panicked at frame 1,481 without input and at frame 2,235 on the Championship route. On 2026-12-22 an original GBA with EZ-Flash Air ran the immediate DMA3 halfword probe without input ([hardware photo](../test/hardware/dma.jpg), `dma.gba` SHA-256 `8c0767291e18dfb3abc040b293fc98e5f9528a237cd2f5d42e01eb3e3730ed22`). IWRAM mode 0 returned `1234 ABCD` and modes 2 and 3 both returned `1234 1234`. Cartridge ROM returned `1234 ABCD` in all three modes. Zaza previously incremented IWRAM in mode 3. VBlank and word transfers use the same rule by inference. [GBATEK](https://mgba-emu.github.io/gbatek/#gba-dma-transfer-channels) · [mGBA implementation](https://github.com/mgba-emu/mgba/blob/feeea8f5c/src/gba/dma.c) · [Local replay](replays/kelly-slater-championship.input)

- [x] **Reserved Thumb branch (`0xDExx`).** Zaza previously took the signed PC-relative branch and preserved CPSR, matching the NanoBoyAdvance-generated SingleStep vectors. On 2026-12-22 the original GBA with EZ-Flash Air showed [only the header](../test/hardware/branch.jpg) for `branch.gba` (SHA-256 `4d192eccc02567d1164f542f4c68e4413817aad701afac52f113bbd241bbb1bb`). No path or flags were visible. On the same console, [control.gba](../test/hardware/control.jpg) (SHA-256 `96493e7b44b3ac5054fa81dfbf9a95a78c86a67825797ca06e41e0a1e28e3fb3`) used ordinary Thumb B (`0xE001`) to the same target. All eight rows showed JUMP with NZCV preserved (0, 1, 2, 4, 8, 5, A, F), matching Zaza. The [trace run](../test/hardware/trace.jpg) on the same console (`trace.gba` SHA-256 `b146275c55ff3317b278f988624028d24ca2ecd49377856a73b35edc0730886f`) showed E001 JUMP, LR_und 00000000, SPSR_und 00000010. DE01 at 080002F2 showed EARLY, LR_und 080002F4 matching the expected return address, SPSR_und 000000FF (Thumb System mode with IRQ and FIQ masked). This confirms undefined instruction entry and resumption at 080002F0, two bytes before DE01, for NZCV zero. After the decode fix, Zaza with emibios matched both paths and all displayed register values. Other offsets and flag combinations are deferred pending contrary evidence. [Vector provenance](../test/CPU-TEST-RESOURCES.md)
- [x] **Text-background open bus in ziggba’s tileDemo.** Zaza models a shared halfword latch for text fetches. The original demo looked correct on the console. The three-layer probe matched Zaza in both halves. See the capture below.
- [x] **SM64 benchmark frame hits.** The same 1,228-frame tour reported 100.0% on hardware and 99.7% in Zaza. Exact hits and adaptive quality are absent from the results screen.
- [x] **STOP wake.** The original GBA woke successfully in the SDK stopWake example on 2026-12-22.
- [x] **Held-key IRQ retrigger.** With A held, keypad IF remained clear immediately after acknowledgement and 30 frames later. The [same run](../test/hardware/keys.jpg) showed IF clear after STOP wake.
- **Deferred — VCOUNT reads at VBlank IRQ entry.** Bad Apple polls line 160 before doing enough video DMA in its IRQ handler to outlast VBlank. The [Thumb polling probe](../test/vblank-poll/probe.S) now has a [complete eight-row hardware capture](../test/hardware/vblank-full.jpg). Each row starts polling on line 159 with a different delay. The first byte is the last VCOUNT read and the second is the resume instruction offset relative to the polling load. The first row is faint near the bezel but readable at the source resolution with increased contrast. See the [2026-12-27 results](#original-gba-console-batch-2026-12-27) for the decoded sequence and boot-path comparison. Zaza retains its seven-cycle VBlank CPU delivery boundary pending a measurement that isolates IRQ activation from the polling phase and BIOS callback timing.

  To build the probe from the repository root, supply a local bootable GBA cartridge for its standard header logo. These commands use Clang with ARM support and Zig.

  ```sh
  clang --target=armv4t-none-eabi -DHEADER_ROM='"test/roms/first.gba"' -c test/vblank-poll/probe.S -o /tmp/vblank-poll.o
  zig objcopy -O binary -j .text /tmp/vblank-poll.o /tmp/vblank-poll.gba
  ```

- [x] **Stereo FIFO DMA measurement (REQ-040, REQ-019).** The [phase sweep](../test/hardware/fifo.jpg) below covers the register-only and multi-word cases. The initial replay matched 53 of 54 cycle counts. The [timer restart overflow correction](#timer-restart-overflow-and-fifo-phase-22) matches all 54, including the history-dependent LDM boundary. No repeat console run is needed.

  From the repository root, run `zig build cli` followed by `zig-out/bin/zaza-cli replay test/hardware/zig-out/fifo.gba 120 zig-out/fifo-review.bmp`. Compare the ADD and LDM columns with the capture below. The [probe](../test/hardware/fifo.s) measures elapsed CPU cycles between timer reads, so the result alone cannot isolate the FIFO request delay from DMA bus arbitration.

### Stereo FIFO scheduling investigation

The [CPU bus](../src/core/bus.zig) clocks the sample at timer overflow and makes the FIFO request eligible three clocks later. Each CPU bus access can grant a ready transfer. The first takeover clock can overlap the internal cycle after a load. This model is inferred from the sweep. The photo measures elapsed cycles and cannot establish the exact internal scheduling of the GBA.

| Phase | ADD hardware | ADD Zaza | LDM hardware | LDM Zaza |
| --- | ---: | ---: | ---: | ---: |
| 0 | 22 | 22 | 32 | 32 |
| 1–11 | 80 | 80 | 90 | 90 |
| 12 | 80 | 80 | 89 | 89 |
| 13–17 | 22 | 22 | 89 | 89 |
| 18–21 | 22 | 22 | 90 | 90 |
| 22 | 22 | 22 | 32 | 90 |
| 23–26 | 22 | 22 | 32 | 32 |

The original [regression test](../src/core/machine.zig) ran each Thumb sequence in isolation and allowed the phase 22 difference. At that phase Zaza granted the refill before the timer data read. The GBA read the counter first. The corrected regression covers clean runs and the preceding ADD histories separately.

### FIFO phase 22 follow-up

- [x] **Follow-up console capture.** The [2026-12-27 hardware table](../test/hardware/fifoedge.jpg) for `test/hardware/zig-out/pending/fifoedge.gba` (SHA-256 `41e38bb54b0f2022fba2e7201b177cd087c49cbd220e78f50df8538e62ba012c`) matches Zaza on all 63 measurements. Column 0 disables DMA. Other columns vary Timer 0 overflow by one clock at a time.

In Zaza the request becomes eligible at phase + 9 relative to the first timer read. For the original LDM, phases 21, 22 and 23 land at clocks 30, 31 and 32. Clock 31 is the boundary between the fetch and data access of the final LDRH. The original ADD case at phase 12 has the same tie at clock 21, yet the photo shows a stall there. A uniform tie-breaking change would move the error to ADD.

The [new probe](../test/hardware/fifoedge.zig) reuses the [original assembly](../test/hardware/fifo.s) for rows 1–2. ADD16 subtracts ten from the nonzero phase to compensate for its shorter duration. Zaza gives `22 80 80 80 80 22 22` for ADD16 and `32 90 90 90 90 32 32` for each remaining row. Hardware gives the same values across the [matched sequences](../test/hardware/fifoedge.s), including 90 for LDM4 ORIG at phase 22. The original sweep still shows 32 there. The two ROMs contain identical LDM measurement instructions at the same IWRAM address (the cached ELF symbols put `measure` at Thumb address 03000209). Both data sets remain valid evidence. The standalone sweep alternates ADD and LDM at multiple phases within each displayed row, whereas the follow-up runs each instruction case across its phases before proceeding to the next case. The discrepancy depends on context outside the measured sequence. A correction must account for that context.

- ADD26 B and LDM4 B have equal baseline durations and aligned branch targets. LDM4 B+2 changes the target's halfword alignment.
- ADD29 and LDM4 ADD3 replace the three-clock branch with three register operations.
- LDM3 ADD6 and ADD6 LDM3 move the last memory access six clocks while holding the total duration fixed. Both end with a branch.

## Accuracy investigation and next console batch

Use the existing hardware-backed test suites and published measurements before preparing a new probe. Run the tests in Zaza, identify the specific failing case and compare the expected values and test conditions. Emulator-generated references can help localize a discrepancy. Check their provenance before treating them as hardware evidence.

Relevant community resources:

- [mGBA suite](https://github.com/mgba-emu/suite) and the [author's test results](https://forums.mgba.io/showthread.php?pid=63) cover CPU, memory, timing, DMA and interrupt behavior.
- [NanoBoyAdvance hardware tests](https://github.com/nba-emu/hw-test) cover IRQ delay, DMA startup and other hardware boundaries. Check the expected values and hardware provenance in the test sources.
- [GBA test results and ROM index](https://emulation.gametechwiki.com/index.php/GBA_Tests) identify additional suites for timing, audio and display. Consult the linked original tests for their acceptance criteria.
- [HBlank hardware measurements](https://github.com/mgba-emu/mgba/issues/2310) distinguish interrupt assertion timing from scanline transitions. Compare these with the mGBA miscellaneous tests before choosing any timing change.

On December 27, the existing local CLI ran all 13 scored menus of the sibling mGBA suite build (`8cf68cd31c5468a70aca8a1c5b63dc372fe755c40b446cf6aa6d0fc6e3a1f035`). It reproduced the published score of 6,993/6,998. The failures were DMA Prefetch Break and H-blank bit start Hblank, Flip 1, Flip 2 and Flip 3. The existing test source specifies exact expected values for these cases. Investigate those failures in the emulator first.

### Miscellaneous edge case investigation

The suite's `runMiscEdgeSuite` passes expected and measured values in reverse order to its failure logger. Interpret the first number in each failure message as the expected value. The expected constants were also confirmed in the ROM bytes. The local suite source is pinned at `e6942030d25ffe3ba76c72b73a86da073ec857cc`.

| Case | Expected | Full suite, Zaza | Miscellaneous only, Zaza |
| --- | ---: | ---: | ---: |
| DMA Prefetch Break | 10002A94 | 10002650 | 10002BA4 |
| HBlank interval | 1232 | 1235 | 1235 |
| Flip 1 | 135 | 136 | 136 |
| Flip 2 | 1004 | 1005 | 1005 |
| Flip 3 | 229 | 227 | 227 |

Addresses are hexadecimal and times are decimal clocks. Running only the miscellaneous menu after 400 idle frames and twelve Down presses changed the prefetch break address. Running that route with emibios startup enabled gave identical values. The DMA test measures the number of open-bus reads before the HBlank DMA interrupts a cartridge instruction loop. Control the starting scanline and instruction phase before using this count to infer DMA arbitration behavior.

A temporary ReleaseFast build changing `hblank_start` from 1006 to 1007 retained 6,993/6,998 passes. It changed the full-suite prefetch break to 100025C8 and left the four HBlank mismatches identical. The change was reverted. The [community HBlank timing investigation](https://github.com/mgba-emu/mgba/issues/2310) and [mGBA suite history](https://github.com/mgba-emu/suite/commit/a58437f) show that the exact sample times depend on event ordering and the compiled polling sequence.

### Independent PPU timing tests

Ran the existing [status-irq-dma ROM](https://github.com/nba-emu/hw-test/tree/master/ppu/status-irq-dma) from NanoBoyAdvance (SHA-256 `c441a13a5ffe5eabcfa9b392a53e5ead1e1c7d731c4f0b3a3334ee3650f59ed4`). Select each menu entry from a fresh start after 60 idle frames. Allow 1,800 frames for completion. The local ROM and screenshots are in the ignored `zig-out/hw-community/` directory.

| Test | Expected | Baseline | HBlank 1007 trial |
| --- | ---: | ---: | ---: |
| DISPSTAT HBlank clear | 144 | 149 | 148 |
| DISPSTAT HBlank set | 1151 | 1155 | 1155 |
| DISPSTAT VCOUNT match set | 145 | 149 | 148 |
| DISPSTAT VBlank clear | 144 | 149 | 148 |
| DISPSTAT VBlank set | 144 | 149 | 148 |
| VCOUNT increment | 144 | 149 | 148 |
| IF HBlank | 1153 | 1157 | 1157 |
| IF VBlank | 146 | 149 | 148 |
| IF VCOUNT match | 147 | 151 | 150 |

These delays are relative to an HBlank IRQ handler running through the BIOS. Since Zaza uses emibios, separate BIOS dispatch overhead from hardware event timing before treating absolute offsets as PPU errors. Relative differences are also informative: VCOUNT match appears simultaneously with VCOUNT and its IF bit follows two clocks later in both builds. The test expects match one clock after VCOUNT and IF VBlank two clocks after VBlank status.

The DMA menu previously stalled waiting for DMA3 special video transfer. [Zaza's DMA dispatch](../src/core/bus.zig) now supports programmed transfer blocks on lines 2–161, armed at line 163 of the preceding frame and stopped at line 162. This follows the start-of-line scheduling and arming model of [NanoBoyAdvance's PPU](https://github.com/nba-emu/NanoBoyAdvance/blob/master/Sources/NanoBoyAdvance/Sources/HW/PPU/PPU.cc), whereas [mGBA](https://github.com/mgba-emu/mgba/blob/master/src/gba/video.c) couples the transfers to HBlank. The [GBATEK description](https://mgba-emu.github.io/gbatek/#gba-dma-transfer-channels) establishes the capture window. The community timer reading distinguishes the two schedules. A first trial without the arming latch transferred early and measured 131 clocks for video DMA. The armed implementation completes the test:

| DMA timer reading | Expected | Zaza |
| --- | ---: | ---: |
| HBlank DMA | 1137 | 1138 |
| VBlank DMA | 1362 | 1364 |
| Video DMA | 22069 | 22068 |

The video transfer is now within one clock of the expected value. The exact request propagation and late enable/disable behavior need further evidence, as does the BIOS contribution to the timer origin. Keep the remaining timing discrepancy open and use the existing community ROM for further investigation. All 13 mGBA suite menus retained 6,993/6,998 checks. Focused tests cover the capture window, count, width, destination reload, IRQ, one-shot transfer, and isolation from audio DMA. Portable states preserve the arming latch in v16 and older states retain their layout.

### Display IRQ event ordering

The independent PPU ROM above now passes all nine DISPSTAT, VCOUNT and IF checks. A trial delaying only the HBlank IRQ improved four checks. Adding the one-clock VCOUNT comparison delay, the later IF assertions and the HBlank status edge at cycle 1007 completed the set. Display IRQ requests now enter the existing peripheral IRQ synchronizer. HBlank and VBlank IF appear two clocks after their status flags, while the VCOUNT match flag follows VCOUNT by one clock and its IF appears two clocks later. Retain the seven-clock VBlank CPU delivery boundary until the exact IRQ entry timing is settled.

| Check | Expected | Previous Zaza | Current Zaza |
| --- | ---: | ---: | ---: |
| HBlank clear | 144 | 149 | 144 |
| HBlank set | 1151 | 1155 | 1151 |
| VCOUNT match | 145 | 149 | 145 |
| VBlank clear | 144 | 149 | 144 |
| VBlank set | 144 | 149 | 144 |
| VCOUNT increment | 144 | 149 | 144 |
| IF HBlank | 1153 | 1157 | 1153 |
| IF VBlank | 146 | 149 | 146 |
| IF VCOUNT match | 147 | 151 | 147 |

The same ROM's DMA checks now report 1135, 1358 and 22062 against 1137, 1362 and 22069. Correcting IRQ entry shifts the handler-relative timer origin, exposing the display DMA request propagation and source access timing gaps. Display-triggered transfers still execute at the retired display boundary. A DMA timer read without an instruction origin does not synchronize to its source bus beat.

The local mGBA suite score changes from 6,993/6,998 to 6,990/6,998. All misses remain in the miscellaneous menu. NanoBoyAdvance v1.8.3, using the same emibios, ROM and standalone menu inputs, also gives the six HBlank timing mismatches at exactly the same values as current Zaza (3 more clocks for the HBlank interval and the same five Flip values on both). Both pass the status start check when the menu runs alone. The full menu route adds a status start mismatch in Zaza. This supports investigating the HALT and BIOS handler path separately from the directly measured display events. The mGBA prefetch break value varies with menu history in both emulators. NanoBoyAdvance passes it when run alone but reports 10002540 on the full route against 10002A94 expected. Zaza reports 10002BA4 alone and 100025C8 after the other menus. The separate [force-nseq-access ROM](https://github.com/nba-emu/hw-test/tree/master/dma/force-nseq-access) (`e623d15dc8962731f38e5a467689f88cf49a270d367cbbb970203d11f186eb8b`) passes both EWRAM and ROM DMA timing checks at 88 clocks. The [burst-into-tears ROM](https://github.com/nba-emu/hw-test/tree/master/dma/burst-into-tears) (`803ce6e7d444ad4a1397fb12bee1e2144aa5e95731ff31e9c2d68077e45958ce`) exposes a separate Game Pak sequential-address issue when the source crosses into ROM as the destination crosses out. Investigate its three failed checks without conflating this case with the open-bus prefetch test.

The VBlank polling probe now gives `A002 A004 A002 A002 9F00 9F06 9F00 A006`. NanoBoyAdvance gives `9F00 9F00 9F00 9F00 A004 A004 9F00 9F06` with the same emibios. The original partially cropped console capture left one row unresolved. The [follow-up photograph](#original-gba-console-batch-2026-12-27) establishes the complete sequence. The SMA4 hardware-verified replay still passes its final framebuffer digest after 40,800 frames. The portable movie fixture needed new state hashes because the emulated timing changed, while its inputs and frame count are identical.

### Display DMA request timing

The display DMA menu now matches all three hardware-derived timer readings. HBlank and VBlank requests become eligible for the existing DMA bus arbitration two clocks after their display edge. DMA3 video capture has an additional three-clock request delay, consistent with the [NanoBoyAdvance DMA and PPU scheduling](https://github.com/nba-emu/NanoBoyAdvance/tree/master/Sources/NanoBoyAdvance/Sources/HW). The deadline accounts for cycles already elapsed after the edge. DMA reads sample timers on their bus beat, including transfers while the CPU is halted. Display, immediate and ready FIFO requests share the channel priority order.

| Check | Expected | Previous Zaza | Current Zaza |
| --- | ---: | ---: | ---: |
| HBlank DMA | 1137 | 1135 | 1137 |
| VBlank DMA | 1362 | 1358 | 1362 |
| Video DMA | 22069 | 22062 | 22069 |

All nine status and IRQ checks still pass. Both FIFO probe images are pixel-identical to the preceding build, including the original phase 22 discrepancy and all 63 follow-up measurements. The immediate DMA, IRQ delay and forced-nonsequential access probes also retain their results. The mGBA suite remains at 6,990/6,998 and the 40,800-frame SMA4 hardware-verified replay still reaches its expected framebuffer digest. Pending display requests survive portable states using v18.

Display edges are discovered at CPU instruction retirement. A request that matures during a long CPU instruction may therefore miss an earlier arbitration point. The active-DMA case is investigated separately below. Exact late enable/disable behavior remains open. The [Game Pak burst investigation](#game-pak-dma-bursts-and-128-kib-boundaries) below addresses the next independent discrepancy.

### Game Pak DMA bursts and 128 KiB boundaries

The [burst-into-tears ROM](https://github.com/nba-emu/hw-test/blob/master/dma/burst-into-tears/source/main.c) programs three halfword transfers from 07FFFFFE (OAM) to 08000000 (ROM), incrementing the source and decrementing the destination. The first write establishes the cartridge burst at 08000000. The next two reads retrieve 08000002 and 08000004 while the destination moves into OAM. Zaza previously read 08000000 and 08000002, and charged an extra nonsequential access. The cartridge bus uses an address latch and advances it between sequential beats, as described in [Game Bub's logic-analyzer investigation](https://eli.lipsitz.net/posts/introducing-gamebub/#cartridge-timing).

| Check | Expected | Previous Zaza | Burst model |
| --- | ---: | ---: | ---: |
| First halfword | EA00 | 002E | EA00 |
| Second halfword | FF24 | EA00 | FF24 |
| DMA time | 41 | 43 | 41 |

The independent [128kb-boundary ROM](https://github.com/nba-emu/hw-test/blob/master/bus/128kb-boundary/source/main.c) (SHA-256 `e4397b9d87fd8f3f9e77ef02f8bd3ba326897849fd6e832f7e805c1e1b64b8b1`) tests six CPU loads, six incrementing DMAs and six decrementing DMAs. The decrement from 08000008 into OAM establishes that the programmed source address still decrements, although the cartridge supplies sequential bytes while a ROM burst is active. The two pairs of decrement tests around 128 KiB boundaries distinguish a request following the last word of a page from a simple page-change check. Accessing the last word of the requested page ends the burst. The [DMA_ROM_Fixed ROM](https://github.com/alyosha-tas/gba-tests/blob/master/DMA/DMA_ROM_Fixed.asm) (SHA-256 `3ed7a17ced8ccecd886ef524e11ce645a87e2e93f80cdaa047b7906dc6aaac41`) checks the same rule when the programmed source never advances.

The revised model passes all 18 boundary measurements, including the three previous decrement failures. The fixed-source ROM reports all tests passed.

| Check | Expected | Previous Zaza | Current Zaza |
| --- | ---: | ---: | ---: |
| DMA DEC 07FFFFF8 | 63 | 68 | 63 |
| DMA DEC 0801FFF0 | 70 | 68 | 70 |
| DMA DEC 0803FFF0 | 70 | 68 | 70 |
| DMA_ROM_Fixed (timer low byte) | 48 | 244 | 48 |

The implementation retains a shared cartridge address for the duration of each DMA block. Internal transfers leave the burst active. When the requested address reaches the end of a page, the next external beat starts a new nonsequential access. Logical source and destination pointers follow the programmed modes. The consecutive-copy fast path is limited to incrementing source addresses, as fixed and decrementing modes can have different boundary timing and final pointers. Cartridge data after a restarted burst with unusual address modes remains an inference from the bus protocol. The boundary and fixed-source ROMs measure timing, so additional data observations would be needed to independently verify that case.

The original DMA mode 3 and both FIFO probe images remain pixel-identical, as do the immediate DMA, IRQ delay, forced-nonsequential access and all four display test menus. The mGBA suite still passes 6,990/6,998. Kelly Slater's Pro Surfer reaches the same framebuffer on the 3,000-frame Championship replay. The CLI checkpoint and portable replay tests pass, and the 40,800-frame SMA4 hardware-verified replay reaches its expected framebuffer digest. One isolated uncapped run per ReleaseFast build measured 2,973 FPS before and 2,890 FPS after. The [DMA preemption investigation](#dma-preemption) below uses Alyosha's hardware pause probes.

### Cartridge prefetch and CPU/DMA open bus

The [Alyosha prefetcher ROMs](https://github.com/alyosha-tas/gba-tests/tree/master/prefetcher) measure timer values after nearby branches, register loads, full-buffer sequences and cartridge page boundaries. All 18 ROMs and their available assembly sources are staged in `zig-out/hw-community/prefetch-ppu/prefetcher/`. Eight original ROMs passed on the preceding core. Ten failed. The comparison harness observes each guest CMP operand before suppressing the diagnostic's failure branch, so it can report all 77 comparison outcomes across the 13 short branch, full-buffer and DMA ROMs. The longer boundary probes are checked by their original result screens.

A nearby branch can keep a completed or partially fetched opcode when its target equals the active prefetch head. The initial active-head fix starts a new nonsequential transfer when progress is zero. The previous core always discarded prefetch on a branch, including branches to the head. Both the timed and optimized paths now share a two-opcode refill that consumes the FIFO separately for each instruction. Cartridge fetches across a 128 KiB boundary continue to force a nonsequential access.

| Probe | Before | Active-head refill | Initial pause experiment | Demand restart |
| --- | ---: | ---: | ---: | ---: |
| Branch Thumb | 6/9 | 9/9 | 9/9 | 9/9 |
| Branch Thumb 2 | 9/21 | 21/21 | 21/21 | 21/21 |
| Branch Thumb 3 | 8/11 | 9/11 | 9/11 | 11/11 |
| Branch Thumb 4 | 0/7 | 0/7 | 1/7 | 7/7 |
| Branch Thumb 5 | 0/3 | 3/3 | 3/3 | 3/3 |
| Branch Thumb 6 | 1/1 | 1/1 | 1/1 | 1/1 |
| Branch Thumb/ARM | 0/2 | 2/2 | 2/2 | 2/2 |
| Branch Thumb/ARM 3 | 0/2 | 0/2 | 0/2 | 1/2 |
| Branch Thumb/ARM 4 | 1/1 | 1/1 | 1/1 | 1/1 |
| DMA | 2/2 | 2/2 | 2/2 | 2/2 |
| Full ARM | 5/10 | 6/10 | 9/10 | 10/10 |
| Full ARM 2 | 0/1 | 0/1 | 0/1 | 1/1 |
| Full Thumb | 6/7 | 7/7 | 7/7 | 7/7 |
| Total | 38/77 | 61/77 | 65/77 | 76/77 |

The original ROMs report 13/18 passes with the active-head refill fix, including all five boundary ROMs and the DMA/prefetch ROM. Cold boot reproduces all 18 result screens. The test author's [prefetch notes](https://github.com/alyosha-tas/gba-tests/blob/master/prefetcher/readme.txt) describe a full buffer pausing until empty, followed by a nonsequential restart. A temporary implementation with this behavior improves four additional timer comparisons, including the last Thumb branch 4 case (60 before, 65 expected, 65 in the full-buffer trial). Full ARM 2 still measures 105 clocks against 110. The experimental model needs more work to account for ROM data accesses, the empty-buffer restart and the exact 128 KiB boundary behavior. Its patch and comparison logs are stored alongside the diagnostics. The retained branch fix does not require any new portable-state fields. The full unit suite passes 561 tests with two skipped, followed by five linked-block checks. All 27 earlier probe screens, including the staged IRQ/DMA probe, are pixel-identical. The mGBA suite retains 6,990/6,998 passes. GBI conversion, session replay and link checkpoint tests pass. The 40,800-frame hardware-verified SMA4 replay retains its expected digest. Isolated ReleaseFast runs on the same host measure 2,134 FPS before and 2,086 FPS after.

The subsequent model keeps a full FIFO paused as the CPU consumes its contents. A drained FIFO resumes on the next CPU fetch, using nonsequential timing. The active-stream flag distinguishes a newly initialized stream from a stream whose buffered clocks have just been consumed. Both flags survive portable state restoration (v20). The timer sweep matches 76/77 readings, including all full-buffer checks. Branch Thumb/ARM 3 has one outstanding ARM-to-Thumb transition at 102 clocks against 106 expected. At the cartridge page boundary the FIFO cannot queue more halfwords, but the timing phase continues. The original boundary probes distinguish successive phases by one clock, so abandoning a pending boundary transfer still charges its final clock when applicable. The boundary trace verifies the five expected values (0x29, 0x52, 0x52, 0x54, 0x54). The optimized remainder loop now charges its path-specific branch refills and the Advance Wars polling shortcut checks the full FIFO state. The original ROMs pass 17/18, with identical cold-boot and direct-start screens for all 18. The full unit suite passes 564 tests with two skipped and the linked-block suite passes five checks. All 27 earlier probe screens are pixel-identical. The mGBA suite retains 6,990/6,998, and GBI conversion, session replay and link checkpoint checks pass. The 40,800-frame hardware-verified SMA4 replay reaches the expected digest. Consecutive isolated ReleaseFast runs measure 2,855 FPS with the preceding active-head fix and 2,697 FPS with demand restart (5.5% lower).

The initial six [Alyosha bus ROMs](https://github.com/alyosha-tas/gba-tests/tree/master/Bus) produce three passes and three failures. The failing tests are DMA_IWRAM_Bus, DMA_OAM_Bus and LDRSH_misaligned. They measure the data driven by different CPU access widths and memory regions before DMA samples unused I/O. Their expected high bytes are AE, 07 and 24 respectively. Timed traces identify the DMA grant during the internal cycle of the preceding CPU load. In each case Zaza supplies the duplicated Thumb opcode 0x1C001C00. The IWRAM load needs a persistent upper halfword from a prior 32-bit DMA write, the OAM load observes the aligned 32-bit word, and the odd-address LDRSH observes the aligned ROM halfword before CPU sign extension. The CPU fetch latch alone cannot represent these cases. An isolated timed-path prototype yields 0x51AE0605, 0x08070605 and 0xFF24FF24 in DMA destination memory, satisfying all three guest comparisons. Its patch and traces are staged in `zig-out/hw-community/prefetch-ppu/` as `open-bus-experiment.diff` and `open-bus-experiment.log`. The existing ROMs and their [bus notes](https://github.com/alyosha-tas/gba-tests/blob/master/Bus/ReadMe.txt) provide the measurements for the integrated model.

The core now maintains a persistent IWRAM byte-lane latch across instruction fetches, CPU reads and writes, DMA spans, native loops and specialized instruction groups. When an enabled DMA can reach unused I/O, the CPU uses timed bus beats and records the data driven after the opcode fetch. DMA grants can observe that value during the internal load clock. After each DMA read the observed CPU bus contains the transferred data. IRQ replay computes the final IWRAM lanes from the last recorded access to each lane and the live RAM effects. Advance Wars phase replay similarly carries the lanes touched within each replayed interval. Portable state v21 preserves the IWRAM and DMA-visible CPU latches. All six original bus ROMs pass with identical direct-start and cold-boot screens. The 17/18 prefetch result and all 27 prior probe screens are preserved. The mGBA suite retains 6,990/6,998 passes. The full unit suite passes 566 tests with two skipped and all five linked-block checks pass. GBI conversion, session replay and link checkpoint checks pass. The strict controller-only movie fixture retains the same inputs and uses the updated v21 hashes. The 40,800-frame SMA4 hardware-verified replay reaches its expected digest. Consecutive isolated ReleaseFast runs measure 2,715 FPS before and 2,606 FPS after (4.0% lower).

### PPU memory contention and display-control latching

The [NanoBoyAdvance RAM-access timing ROM](https://github.com/nba-emu/hw-test/tree/master/ppu/ram-access-timing) generates 1,231 single-halfword access samples across a scanline and writes the observed stall bits to SRAM. Zaza completed the Mode 3, Mode 4 and Mode 5 sweeps, with all 1,231 bits clear in each. The current fixed RAM costs account for access width, but they do not model the display controller's memory bus occupancy. [GBATEK](https://mgba-emu.github.io/gbatek/#lcd-vram-overview) documents the extra wait on simultaneous video-memory access. The community test exposes the exact per-cycle question that needs resolution. Its result is a raw measurement, with no expected bitmap in the test repository. Seek a published hardware bitmap or use a compact automatic measurement from several representative modes in the consolidated console batch.

The [DISPCNT latch ROM](https://github.com/nba-emu/hw-test/tree/master/ppu/dispcnt-latch) toggles BG0, OBJ, forced blank and window enables on successive lines. Zaza reproduces the visible text, blank and sprite boundaries in the published reference image. The supplied reference has been scaled and its colors differ, and the README does not identify the capture method. The comparison image and source are staged in `zig-out/hw-community/prefetch-ppu/`. No additional latch test is needed unless a specific discrepancy is identified.

### DMA preemption

The seven [DMA pause ROMs](https://github.com/alyosha-tas/gba-tests/tree/master/DMA) use DMA0 HBlank requests to interrupt a DMA1 immediate block, then measure a timer. They vary the trigger phase around the end of a 32-halfword block, or interrupt the block in the middle. The ROM-to-IWRAM variant measures the complete transfer while the high-priority channel transfers between internal addresses. Their initialization does not synchronize to an LCD line. Consequently, the absolute readings depend on the BIOS handoff phase and the timing of the instructions before DMA enable.

Swept all 1,232 cartridge entry phases at line 126 using the timed core and the same bundled BIOS entry register state. The common phase 833 (174 clocks before HBlank) reproduces the seven expected readings with the new arbitration. The physical BIOS handoff phase remains unmeasured. The table compares the committed baseline and the candidate at that same phase, sampling the guest comparison operand in each ROM. The ordinary cartridge entry phase remains 890. At that phase the baseline happens to match the first three tests, while the candidate matches none. Those startup-dependent scores cannot isolate the preemption behavior.

| Probe | Expected | Baseline at 833 | Zaza at 833 |
| --- | ---: | ---: | ---: |
| DMA_pause_timing_end_1 | 11 | 11 | 11 |
| DMA_pause_timing_end_2 | 12 | 12 | 12 |
| DMA_pause_timing_end_3 | 13 | 13 | 13 |
| DMA_pause_timing_end_4 | 10 | 14 | 10 |
| DMA_pause_timing_mid_1 | 9 | 69 | 9 |
| DMA_pause_timing_mid_2 | 10 | 70 | 10 |
| DMA_pause_timing_ROM_to_IWRAM | 115 | 117 | 115 |

The mid-block cases demonstrate that a higher-priority transfer can run between completed read/write pairs. The scheduler detects LCD edges during a timed DMA grant and renders crossed lines before granting the resulting display request. A request that becomes eligible on the release clock starts another grant before CPU activity resumes. The ROM case takes two more clocks than a resumed sequential access with WAITCNT 0014, consistent with restarting the Game Pak burst on resumption. The test measures elapsed time, so the effective cartridge address after a resumed fixed-source burst is still inferred. ROM and RAM storage copies use per-beat execution if a device or DMA event could interrupt the span. Portable states retain their format because the in-flight grant exists only inside the instruction step.

The pinned ROMs have the following SHA-256 hashes.

- `end_1` `05a7150c2eb080ce7c351b2cd53465ae29d8d97c2cebb228595ba5100640f94b`
- `end_2` `5bd45969d700e8dddaf244072c597c8be3c8821365df17401dfbb52c2df6e44f`
- `end_3` `be8166c363cfa9af9c1da728596a6a1429f2b1458fc94cbe7ff9d278f40d9213`
- `end_4` `0b527ea4d339eacb72d157274ff57b04734abe9473467171ad525dbb40e72247`
- `mid_1` `8f3aa2237189b390e28af28a96fcd30e48d63e2a02370dceb31e523a57b9c929`
- `mid_2` `49f94c9105912e2ce5cddab12e47b632c4f350a1ed7d866d4c2fbb1d0ded63f2`
- `ROM_to_IWRAM` `4ec821851989b53debf1c91162becf462b88281ec2ccf51b98291c948700e6ca`

These ROMs are staged in `zig-out/hw-community/`. The phase sweep harness is saved as `dma_pause_phase_sweep.zig.inc` alongside them. It uses the normal timed machine stepping path with a controlled initial display phase. A diagnostic CLI cartridge-entry phase override would make this investigation directly reproducible through a headless session.

All 550 unit tests passed, with two skipped. The 40,800-frame hardware-verified SMA4 replay still reaches the expected framebuffer digest. CLI portable replay and link checkpoints pass. Both FIFO probes, the original mode 3 test, the immediate and forced-nonsequential DMA tests, the Game Pak burst and page-boundary tests, the IRQ delay test and all four display test menus remain pixel-identical to the baseline. The mGBA suite remains 6,990/6,998.

The release-clock handling bounds successive immediate takeovers within one CPU bus arbitration. The original stereo FIFO phase 22 context remains a separate question. No new physical console run is needed for the seven pause observations.

### Display DMA during CPU instructions

The display edge cursor now covers the entire timed CPU instruction, including periods of DMA bus ownership. CPU memory and instruction fetch arbitration can discover a crossed edge, render the affected row, and request DMA at the established two-clock HBlank/VBlank or five-clock video latency. Register-list transfers and cartridge fetch pairs fall back to individual accesses when an enabled display channel could interrupt the span. Accelerated Thumb polling and the Advance Wars traces hand off before an instruction might cross the edge. The linked block tail also accounts for a load's internal-cycle overlap.

The physical FIFO LDM measurements establish that DMA can interrupt a CPU register transfer, and the community display timer probe establishes the display request latencies. Applying these observations together predicts the ordering of display DMA within LDM/STM. Synthetic tests exercise ARM and Thumb load and store lists for all three display triggers, IWRAM stack loads, enable writes after an edge, and a load that overlaps DMA startup. The existing polling differential tests exercise every cycle of the Advance Wars loops with HBlank DMA. A direct hardware measurement of the combined display and register-list case is still outstanding. Exact same-clock channel control writes, partial cartridge accesses, CPU internal-cycle boundaries, and mid-scanline effects remain open.

The full unit suite passes 553 tests with two skipped, followed by the focused linked block tail check. All 13 probe images remain pixel-identical, and the controlled DMA pause phase 833 still matches all seven readings. The mGBA suite retains 6,990/6,998 passes. Portable replay and link checkpoints pass. The SMA4 hardware-verified replay reaches the expected 40,800-frame digest at 2,894 FPS in one isolated ReleaseFast run.


### DMA overlap with CPU internal cycles

The 13 [Alyosha interaction ROMs](https://github.com/alyosha-tas/gba-tests/tree/master/Interactions) beginning with `Internal_Cycle_DMA_` measure timer values and saved IRQ return addresses around HBlank DMA. Their setup does not synchronize to an LCD line. Sweep cartridge entry across all 1,232 clocks of line 126 with emibios register state, then read the operands at each ROM's comparison instruction. This also distinguishes a passing comparison from a failure that happens to display zero. Five of the 13 comparisons pass at the default entry phase of 890. The best common phase before the fix is 831 with ten matches.

The multiply-only ROM expects 38 timer clocks. Before the fix no entry phase produces 38. At phase 833, the four-clock ARM multiply begins its internal execution at line clock 1008, and the DMA request matures at 1009. Three internal clocks can occur during the four-clock transfer. The measured value falls from 41 to 38, matching the hardware observation. At phase 831, one clock overlaps and the timer falls from 41 to 40. The timed CPU and linked block paths now use the same internal-cycle retirement function, including DMA requests that mature partway through a multiply. A synthetic IWRAM test covers four phases around HBlank through single stepping and batched dispatch.

| Probe | Hardware | Baseline at 833 | Overlap fix at 833 |
| --- | ---: | ---: | ---: |
| Mul, timer | 38 | 41 | 38 |
| IRQ, link offset | 10 | 6 | 6 |
| IRQ_7, link offset | 8 | 6 | 6 |
| MUL_IRQ, timer (hex) | BC | C1 | BE |
| MUL_IRQ, link offset (hex) | 16 | 16 | 16 |
| All comparisons | 13 | 5 | 6 |

The test author's description specifies that IRQ propagation continues during CPU internal cycles and HALT, but stalls when DMA prevents a CPU bus access. A trial implementation that holds the CPU synchronizer during a DMA grant while allowing timers and IF to advance improves phase 833 to eight matching comparisons, but reduces phase 831 from ten to eight. The IWRAM branch and NOP probes both become two bytes late at phase 831. The trial synchronizer change is deferred. The remaining evidence needs a phase-controlled IRQ delivery test that distinguishes timer overflow, IF latching, CPU bus wait states and internal-cycle execution without relying on the BIOS handoff.

The original ROMs and assembly, phase and trace harnesses, measurement logs and experimental IRQ patch are staged in `zig-out/hw-community/irq-dma/`. The cartridge entry phase stays at its existing setting. The final controlled sweep reproduces all 1,232 interaction results and all seven earlier DMA-pause hardware readings at phase 833. The main unit run passes 559 tests with two skipped, followed by seven focused checks including the multiply-phase regression and five linked-block checks. The 26 comparison screenshots (13 interaction ROMs, four IRQ/HALT ROMs, six DMA and IRQ timing probes, and the three local DMA/FIFO probes) are pixel-identical to the previous CLI at the default boot phase. The mGBA suite retains 6,990/6,998 passes. GBI conversion, session replay and link checkpoint tests pass. The 40,800-frame hardware-verified SMA4 run reaches its expected framebuffer digest.

### Phase-controlled DMA and IRQ probe

The [irqdma.gba](../test/hardware/zig-out/pending/irqdma.gba) diagnostic was run in the December 28 console batch. SHA-256 is `3c21338619644a3722e700a5bd4506314582fe52d119e40c1d0d70d3751af941`. The [IWRAM assembly](../test/hardware/irqdma.s) starts Timer 0, clears the reload latch for a single overflow during the trial, and enables immediate DMA after two NOPs. Its NOP, multiply and EWRAM load paths align DMA readiness with a CPU fetch, four internal clocks or a data access respectively. Each path runs with DMA disabled, with a fixed IWRAM source, and with IF as the fixed source. Sixteen halfword transfers to IWRAM expose when the timer IF flag first becomes readable while the CPU is stalled. The BIOS callback records the saved IRQ return address relative to the first NOP following the reload write, avoiding dependence on handler execution time.

Ten timer reload values and three DMA configurations yield 90 trials. Repeating the sweep from LCD lines 0, 79 and 160 produces 270 trials, with a single result screen. A good capture has D0 E0, indicating repeatable readings and successful transfers and IRQ entries. The table displays decimal resumed instruction indices and the first DMA sample that saw the timer IF bit. See the [probe README](../test/hardware/README.md#reading-irqdmagba) for the column labels and error markers.

Both the preceding core and the experimental IRQ synchronizer pause model produce D0 E0, independently of cartridge entry or emibios cold boot. They agree on the no-DMA control values and the first IF sample. They differ in 44 displayed resumed-instruction cells, covering 22 instruction/phase combinations with both DMA source types. The expected measurements below combine R (the IWRAM source) and D (the IF source), since both models predict the same IRQ return address for those sources. Each slash pair gives the preceding core and experimental pause model readings respectively.

| T | N0 | N R/D | NF | M0 | M R/D | MF | L0 | L R/D | LF |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 5 | 7 | 6/7 | 0 | 5 | 5/5 | 0 | 4 | 4/4 | 0 |
| 6 | 8 | 6/7 | 0 | 5 | 5/5 | 0 | 4 | 4/4 | 0 |
| 7 | 9 | 6/7 | 0 | 5 | 5/5 | 0 | 4 | 4/4 | 0 |
| 8 | 10 | 6/7 | 1 | 6 | 5/6 | 1 | 4 | 4/4 | 0 |
| 9 | 11 | 6/7 | 1 | 7 | 5/7 | 1 | 4 | 4/4 | 0 |
| 10 | 12 | 6/7 | 2 | 8 | 5/7 | 2 | 5 | 4/5 | 0 |
| 11 | 13 | 6/7 | 2 | 9 | 5/7 | 2 | 6 | 4/6 | 0 |
| 12 | 14 | 6/7 | 3 | 10 | 5/7 | 3 | 7 | 4/6 | 0 |
| 13 | 15 | 6/7 | 3 | 11 | 5/7 | 3 | 8 | 4/6 | 1 |
| 14 | 16 | 6/7 | 4 | 12 | 5/7 | 4 | 9 | 4/6 | 1 |

The [December 28 hardware capture](../test/hardware/irqdma.jpg) reports D0 E0 and matches every cell of the paused model: all 60 DMA resume indices, all 30 no-DMA indices and all 30 IF sample indices. The 44 distinguishing indices all select the paused model. The CPU IRQ synchronizer now advances during internal execution and HALT while IF latching and other peripherals continue through the DMA grant. The scheduler synchronizes device time before and after a timed DMA grant and accounts for the overlapping internal-clock interval. The new overlap deadline is transient and portable-state encoding stays compatible. The ReleaseFast CLI reproduces the paused-model screenshot byte-for-byte. A regression runs all 90 combinations from the hardware table through the timed core and checks the resumed instruction index and DMA data. The full unit suite passed 566 tests with two skipped before adding the hardware table regression, and the focused regression run passes all seven tests. The eight earlier FIFO, prefetch, HALTCNT, IE, IF and VBlank probe screens stay pixel-identical. The 40,800-frame SMA4 replay verifies its expected digest. Emulator screenshots are staged under `zig-out/hw-community/irq-pause-hardware/`. The HALT wake-specific results remain a separate scheduling question.

### Mixed-width prefetch probe

The last unmatched [prefetcher branch test](https://github.com/alyosha-tas/gba-tests/blob/master/prefetcher/prefetcher_branch_thumb_arm_3.asm) expects timer checkpoints 76 and 106. The preceding timed-core trace gives 76 and 102. Between reads, the ARM timer load leaves two clocks of prefetched data, the AND consumes it, CMP and the failed BNE each cost four clocks, and BX redirects to a Thumb target four bytes beyond the FIFO head. The old ARM fetch and Thumb refill cost ten clocks together. The first hardware table isolated the four-clock interval.

The new [prefetchmix.gba source](../test/hardware/prefetchmix.s) isolates the 26-clock interval, while retaining a control before the branch and varying the redirect distance, target width and prior mode-switch history. It runs three repeats with prefetch off and on. The build staged in `test/hardware/zig-out/pending/prefetchmix.gba` has SHA-256 `4552e232ec4472225a06b29cfc6e29d161500bfb819c8db45b3b56dc08166913`. The preceding ReleaseFast CLI produced the same screenshot with cartridge entry and emibios startup, including zero inconsistent repeats.

| Case | OFF ARM | OFF Thumb | ON ARM | ON Thumb |
| --- | ---: | ---: | ---: | ---: |
| Before | 20 | 20 | 16 | 16 |
| Head | 38 | 30 | 32 | 24 |
| Ahead4 | 38 | 30 | 34 | 26 |
| Ahead20 | 38 | 30 | 34 | 26 |
| Ahead4 0 | 34 | 28 | 30 | 24 |
| History | 38 | 30 | 34 | 26 |

The original hardware-derived comparison requires an interval of 30 clocks. The Ahead4 and History rows reproduce Zaza's interval of 26. The [December 28 console table](../test/hardware/prefetchmix.jpg) matches the first five rows exactly. History reports 38/30 with prefetch off and 38/30 with prefetch on. The four extra clocks therefore occur after the earlier mode switches and EWRAM loads, for both final instruction widths. The isolated Ahead4 redirect matches. In the timed trace, the Thumb-to-ARM BX begins with 13 prefetch-progress clocks and redirects behind the FIFO head, discarding the old stream. The five ARM instructions before the first timer read leave a freshly restarted empty stream (`started=false`); the Ahead4 control has an empty but started stream. The preceding implementation granted two prefetched clocks during the timer load in both paths. The trace is at `zig-out/hw-community/prefetch-ppu/hardware-history-trace.log`.

The [GBAHawk prefetch research code](https://github.com/alyosha-tas/GBAHawk/blob/master/libHawk/GBAHawk/GBA_System.cpp) distinguishes the beginning of a new prefetch stream from later clocks. A trial model that retains this distinction through the initial halfword reproduces all 77 published timer comparisons. The newly restarted stream remains unestablished while it buffers its first halfword. An ensuing nonsequential ARM opcode request discards that first halfword and charges the regular nonsequential word access. In the History paths the AND instruction's fetch consequently costs six clocks instead of two. The established stream in Ahead4 continues to cost two clocks. The hardware-derived first and second timer reads of Branch Thumb/ARM 3 now agree at 76 and 106.

The existing portable-state flag represents establishment once an opcode has used any prefetched clocks or the stream has progressed past its initial halfword. The v21 state format preserves an unestablished stream with nonzero buffered progress without introducing another wire format. Older states retain their recorded or previously inferred active-stream flag. Timing calls in the optimized ARM and Thumb execution paths and linked-block cost models use the same prefetch rules. The full ReleaseFast suite passes 569 tests with two skipped, including normal-bus and portable-state checks, and all five linked-block checks pass. The integrated sweep and traces are staged in `zig-out/hw-community/prefetch-ppu/research/integrated-sweep.log`. All 18 original prefetch ROMs now pass through the normal ReleaseFast CLI, including the five boundary ROMs. The mixed-width ROM reproduces all 24 photographed table cells with identical direct-entry and emibios-boot screens. The other 17 prefetch screens, all six CPU/DMA open-bus screens, and the five FIFO/IRQ/HALT diagnostic screens remain pixel-identical to the preceding build. The 40,800-frame SMA4 replay verifies its expected final digest. Final screenshots and the replay log are staged in `zig-out/hw-community/prefetch-ppu/history-final/`.

### Thumb block transfer probe

The Land Before Time startup trace identifies a repeated Thumb ROM-to-IWRAM
copy with one-register LDMIA and STMIA instructions as one source of the
timer phase difference between Zaza and mGBA. The [startup trace comparison](profiling.md)
describes the difference before Timer 1 is enabled.

The [prefetchblock.gba source](../test/hardware/prefetchblock.s) measures
64 iterations of that loop using Timer 0, then isolates the load and store
operations, internal memory transfers, stack transfers and execution from
IWRAM. All measurements run three times with interrupts disabled,
WAITCNT 0014 (OFF) and 4014 (ON). The build at
`test/hardware/zig-out/pending/prefetchblock.gba` has SHA-256
`7217dc3c30762a5d76b33a5506e11c73061a81e258d5b51ae52f2188f680380d`.

| Case | Hardware, Zaza and NBA OFF | Hardware, Zaza and NBA ON | mGBA OFF | mGBA ON |
| --- | ---: | ---: | ---: | ---: |
| BASE | 896 | 892 | 896 | 892 |
| COPY ROM | 1664 | 1470 | 1408 | 1212 |
| LDM ROM | 1472 | 1470 | 1216 | 1212 |
| STM RAM | 1088 | 892 | 1088 | 892 |
| COPY RAM | 1344 | 894 | 1344 | 892 |
| PUSH/POP | 1856 | 1405 | 1856 | 892 |
| IWRAM CODE | 897 | 897 | 641 | 641 |

Zaza (ReleaseFast CLI, direct entry and emibios boot) and NanoBoyAdvance
v1.8.3 agree on all 14 readings, and all three cores report zero
inconsistent repeats. The 256-clock difference in ROM LDM timing with
prefetch disabled is four clocks per iteration. In mGBA 0.11.0,
`GBALoadMultiple` initializes its wait adjustment as sequential minus
nonsequential although subsequent accesses use sequential wait states.
Reversing that adjustment for ROM loads in a temporary comparison harness
adds four clocks per iteration. It yields 1664/1468 for COPY ROM,
1472/1468 for LDM ROM and 897/897 for IWRAM CODE. The small remaining
prefetch-enabled differences and the larger stack-transfer difference
involve mGBA's distinct `GBAMemoryStall` approximation.

The screen and raw EWRAM result table agree in Zaza, with identical
DONE screenshots for both boot paths. The [December 29 hardware capture](../test/hardware/prefetchblock.jpg)
matches all 14 Zaza and NanoBoyAdvance timer intervals, including COPY ROM
1664/1470, PUSH/POP 1856/1405 and zero inconsistent repeats. mGBA matches
six of the 14 intervals. This confirms the ROM load and prefetch timing
differences on physical hardware. Retain the current Zaza model.

### Video memory contention probe

The [RAM access timing research](https://github.com/nba-emu/hw-test/tree/master/ppu/ram-access-timing) uses HBlank IRQ callbacks and NOP delays to measure individual memory accesses across a scanline. The new [ppubus.gba source](../test/hardware/ppubus.zig) uses this measurement approach across fourteen configurations automatically. It first calibrates the VCOUNT transition in visible lines and VBlank, then checks a known slower EWRAM access and repeats every phase on adjacent lines to detect instability. The rows cover forced blank, VBlank, tiled and affine backgrounds, all bitmap modes, palette memory, the three VRAM address ranges and sprite memory. The three objects span the measured lines, and tile and bitmap data are uniform.

The staged build `test/hardware/zig-out/pending/ppubus.gba` has SHA-256 `9e1b830e70c4e8234987a322092a90fd017ffc54522605266ae6688b96788e00`. Zaza's fixed-width access timings predict zero extra wait clocks for all 17,248 individual phases. The expected CRC32 is `71BCA8C6` for every row. The positive EWRAM control should show two additional clocks. The observed VCOUNT transition anchors each set of results to a scanline even when the BIOS IRQ callback overhead differs. The exact extra cycles are also stored in the ROM's SRAM save. See the [screen and save format](../test/hardware/README.md#reading-ppubusgba).

The probe runs automatically in approximately 45–55 seconds on a 60 Hz console. It changes display modes while measuring and restores a Mode 3 summary when finished. The final ReleaseFast CLI with emibios startup produces `DONE E0 D0 B6 P2 Z193/193`, with zero extra waits and CRC `71BCA8C6` in every row. The automatically detected 32 KiB SRAM file contains the expected header and all 17,248 zero samples. The screenshot and save are staged at `zig-out/hw-community/prefetch-ppu/ppubus-final.png` and `ppubus-final.sav` in that directory. On December 28 the user observed a dark screen with an intermittent white line and obtained no DONE capture from this build. The display mode changes and uniform data used for timing leave most measurement intervals dark, which made the earlier build difficult to follow.

The revised build, SHA-256 `ade0dfc4709218af0597553b4c8334e91fd796365afdb9028d631d9f43c3dcdc`, displays a readable white progress screen before each calibration and configuration. An early IWRAM/EWRAM control reports an IRQ or timer error if the measuring callback fails. It dynamically selects the next eligible scanline, avoiding an entire frame of waiting after a late trial. VBlank calibration failure marks the VBlank row invalid and preserves the other results. Each completed configuration writes its raw data and progress count to SRAM incrementally. The emibios-booted ReleaseFast runner completes all fourteen rows with E0 D0 B6 P2 Z193/193 and a valid 32 KiB save headed `ZPPUBUS2`, including 14 completed rows. All 17,248 extra-wait samples remain zero in Zaza. The progress and DONE screenshots are staged at `zig-out/hw-community/prefetch-ppu/ppubus-v2-progress.png` and `ppubus-v2-final.png`. The revised ROM is available for the next console session.

The [December 28 completed console run](../test/hardware/ppubus.jpg) reports E0 D0 B6 P2 Z193/193. Both calibration values and the RAM, forced-blank, and VBlank controls agree with Zaza. The remaining rows measure real CPU memory contention during display rendering.

| Case | First | Last | N | Max | Mask | CRC32 |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| RAM | 0 | 0 | 0 | 0 | 0 | 71BCA8C6 |
| BLANK | 0 | 0 | 0 | 0 | 0 | 71BCA8C6 |
| VBL | 0 | 0 | 0 | 0 | 0 | 71BCA8C6 |
| M0-4 | 32 | 1012 | 93 | 1 | 1 | 82B15C5E |
| M0-8 | 32 | 1020 | 155 | 1 | 1 | E00BD46B |
| M2 | 34 | 1006 | 487 | 2 | C | 08B30969 |
| M3-L | 35 | 1003 | 243 | 1 | 8 | DADCA2BE |
| M3-M | 35 | 1003 | 243 | 1 | 8 | DADCA2BE |
| M3-H | 0 | 0 | 0 | 0 | 0 | 71BCA8C6 |
| M4 | 35 | 1003 | 243 | 1 | 8 | DADCA2BE |
| M5 | 35 | 1003 | 243 | 1 | 8 | DADCA2BE |
| PAL | 47 | 1003 | 240 | 1 | 8 | 1025E8F1 |
| OBJ | 45 | 235 | 96 | 1 | 0 | 2459B90B |
| OAM | 41 | 481 | 131 | 1 | 0 | F06A28DD |

Simple periodic wait patterns reproduce the photographed summary and CRC of thirteen configurations. For M0-4, 31 consecutive 32-clock fetch groups beginning at phase 32 stall by one clock at offsets 0, 4 and 20. For M0-8, the offsets are 0, 4, 12, 20 and 28. M2 waits two clocks at phases 34 through 1002 in steps of four, one at phases 35 through 1003 in steps of four, and one at 1006. The four contended bitmap rows wait one clock every four clocks from 35 through 1003. Palette waits one every four clocks from 47 through 1003, and OBJ waits one every two clocks from 45 through 235. Unlisted phases have zero waits. The bitmap VRAM split at 06014000 is directly established by M3-M and M3-H.

The [GBAHawk sprite evaluation sequence](https://github.com/alyosha-tas/GBAHawk/blob/9ec31aaa3cb47d0416e8757e18579780e0e8ffb4/libHawk/GBAHawk/PPU.cpp) suggests the first sprite attributes are scanned at 41 and its third attribute at 43. The evaluator scans the next sprite during the first VRAM fetch of the current one, and reads its third attribute when the current sprite's fetches finish. For the three enabled 64-pixel objects in PPUBUS2, the candidate OAM stall phases are 41, 43, 45, 107, 109, 171, 173, and every odd phase from 235 through 481. Each wait is one clock. This reconstructs all 131 stalls and matches CRC `F06A28DD`. All fourteen CRC-confirmed candidate arrays are staged at `zig-out/hw-community/batch-20261229/ppubus-crc-candidates.json`. Implementing the sprite waits requires accounting for object visibility, affine setup, fetch width, and evaluation progress as OAM changes.

#### Background VRAM and indexed palette implementation

The new [contention model](../src/display/contention.zig) expresses the measured background fetch slots per enabled layer. Text fetches use the tile map and character halfword slots, with the fine-scroll offset shifting the start. Affine layers use two adjacent slots per pixel and bitmap BG2 uses a single slot. The primary indexed palette lookup occurs once per rendered pixel. The GBAHawk rendering code supplies the layer and fine-scroll scheduling hypotheses for configurations beyond the measured uniform scene. Secondary alpha-blend palette reads and palette reads selected by sprites or backdrop in direct-color bitmap modes depend on the compositor's pixel selection and remain open, as do precise mid-scanline register latch effects.

Timed data and opcode fetches use the scanline phase of each halfword's nominal completion, accounting for deferred CPU time and the instruction bus cursor. Word accesses arbitrate both beats separately, including waits across pairs of affine fetch slots. BG and OBJ VRAM banks are resolved according to display mode and physical mirroring. DMA uses the same timing on its read and write beats. Optimized fixed-cycle spans, scalar transfers and mapped VRAM code hand off when video contention can affect their timing. Ordinary VBlank, forced blank and late HBlank paths retain their shortcuts. Sound DMA targeting video memory also uses timed arbitration. No new portable-state fields are needed for these steady-configuration background fetches.

The final normal ReleaseFast CLI run of the unmodified PPUBUS2 ROM produces E0 D0 B6 P2 Z193/193. All twelve background, palette and control configurations match the photographed CRCs, phase summaries and 14,784 reconstructed raw samples. The OBJ and OAM rows await implementation of sprite evaluation contention. The emulator-side raw 32 KiB save and screenshot are staged under `zig-out/hw-community/ppu-contention/`. Regressions cover all twelve CRCs, bitmap bank selection, word and DMA access costs, the long wait with simultaneous affine backgrounds, and timed versus batched CPU data and opcode accesses. The full suite passes 581 tests with two skipped. The palette block-store invalidation fixture now runs with forced blank to test the uncontended shortcut.

The 40,800-frame SMA4 hardware-verified replay retains its expected digest. `haltphase`, `irqdma`, `fifostate`, `fiforoute`, `fifoedge` and `prefetchmix` remain pixel-identical to the preceding build. The combined `wakefifo` probe's timer-only baseline remains 26, the three DMA-spanning timer rows have END minus LAST of 24, and the DMA IRQ row retains its 28-clock tail. Applying contention to the earlier graphics setup shifts the VCOUNT polling phase in the T960, T985 and T1000 rows. Their actual sampled phase changes while the measured wake relations remain consistent; the FIFO-history rows are unchanged.

#### Sprite evaluation implementation

The [sprite evaluator](../src/display/sprite_timing.zig) begins at clock 41 and prepares the following scanline. It reads the first two OAM attributes together, filters by canvas geometry, and fetches the third attribute in the next available slot. Normal objects occupy one OBJ VRAM slot per two canvas pixels, affine objects add four coefficient reads and a processing slot before accessing one pixel per VRAM slot. The next object's first two attributes can overlap the current object's fetches. With HBlank interval free set, the modeled final OBJ VRAM and OAM phases are 999 and 1001. Otherwise evaluation can continue through phase 39 of the following line. Evaluation is inactive for the visible-to-VBlank transition and resumes on line 227 for line zero.

The evaluator advances lazily to timed CPU, DMA and OAM/control-write bus beats. Changes to OAM or the evaluation control bits preserve attributes already sampled. Portable state v23 and the cable digest carry that history when it cannot be reconstructed from memory. Fixed-cycle CPU spans hand off when sprite contention is possible, and contiguous OAM DMA uploads remain available within the safe VBlank interval.

The unmodified PPUBUS2 ROM now matches all fourteen photographed CRCs, including OBJ `2459B90B` and OAM `F06A28DD`. The SRAM contains all 17,248 CRC-confirmed reconstructed phase values and calibration E0 D0 B6 P2 Z193/193. The broad ReleaseFast suite passed 585 tests with two skipped and one new save-state fixture failing because it started at the cartridge handoff phase on line 126. After aligning that fixture with BIOS entry at line zero, all 26 sprite-related tests pass, including affine setup, HBlank limits, DMA and portable state restoration. The final 40,800-frame SMA4 replay verifies the same digest, and `haltphase`, `wakefifo`, `irqdma`, `fifostate`, `fiforoute`, `fifoedge` and `prefetchmix` screenshots are pixel-identical to the preceding build. Outputs are staged under `zig-out/hw-community/ppu-sprite/`. The hardware evidence directly covers three ordinary 64-pixel objects. Affine setup, clipping, the precise HBlank-free cutoff, OBJ enable changes and continued OBJ fetches during forced blank follow the referenced GBAHawk evaluation schedule and remain extrapolations for Zaza's console corpus. Pixel compositing still uses the existing scanline renderer. Pixel-dependent palette contention and additional mid-line register effects remain open.

### IE and IF register propagation

The [Alyosha IRQ tests](https://github.com/alyosha-tas/gba-tests/tree/master/irq) vary the timing of a Thumb I/O access by one clock per trial around Timer 0 overflow. The original ROMs and assembly are staged in `zig-out/hw-community/irq-halt/`. The unchanged ROM hashes are IE `89c5034ec30693fdc188ddaaffcb3fae64ccacc84f82cbbdbaf484469dffaea9`, IF `97470b11be500b2b1d8be32d1e24780225f371286c43dec309d8258487bfb0a1` and IF_Timer `f58a113ff0763de4d2054eacd1d92e89aa66475054cf89909c3f3e0f9a040779`.

The timed trace continues each diagnostic trial by preventing its failure branch from being taken after observing the comparison. The unmodified ReleaseFast ROM runs independently report all tests passed for IE, IF and IF_Timer. The phase trace harness and logs are staged alongside the ROMs. Values in each row correspond to accesses one clock before overflow, on the overflow clock, one clock after and two clocks after. IF values are hexadecimal. IRQ delivery is recorded as 0 or 1.

| Observation | Hardware | Previous Zaza | Candidate |
| --- | --- | --- | --- |
| Read IF | 0 0 8 8 | 0 0 8 8 | 0 0 8 8 |
| Acknowledge IF, then read IF | 8 0 0 0 | 8 8 0 0 | 8 0 0 0 |
| Acknowledge IF with IRQ enabled | 1 0 1 1 | 1 1 0 0 | 1 0 1 1 |
| Disable IE with IRQ enabled | 0 0 1 1 | 0 0 0 0 | 0 0 1 1 |

An IF write on the overflow clock suppresses the pending request before the flag latches. Once the flag has latched, acknowledgment or IE disable clears the register-level source, but the previously asserted signal continues through the CPU synchronizer. The observed pulse during the following clocks is represented as a three-bit release mask. The common two-clock assertion delay covers IE as well as IME enabling a latched IF, and both delays advance on device clocks, including HALT intervals. The exact timing of simultaneous unrelated IRQ sources, IME deassertion and IE-induced HALT wake still needs direct measurement. The original VBlank delivery delay stays in place.

Timed dispatch samples the transient line at instruction boundaries. Optimized IRQ register writes hand off if they would change the line. IRQ replay preserves the final pulse at the end of the replay's device interval, and portable states store it in v19. V17 retains the existing assertion-delay byte. Synthetic tests exercise the four phases through both timed and batched dispatch. All 13 prior probe images remain pixel-identical. HALTCNT retains five of six checks with the 4153-clock DMA result, the mGBA suite retains 6,990/6,998 passes, and the 40,800-frame SMA4 hardware-verified replay retains its expected digest. In separate ReleaseFast runs, the preceding build ran at 2,927 FPS and the candidate at 2,839 FPS. Portable replay and link checkpoint checks pass. The full unit run passed 557 tests with two skipped and two synthetic IME fixtures that needed to retire the sampled bus write before advancing further clocks. Both corrected fixtures pass their focused reruns, including the IE assertion case.

### HALT entry and BIOS control writes

The [HALTCNT hardware test](https://github.com/nba-emu/hw-test/tree/master/haltcnt) exercises direct, CpuSet and DMA writes to the shared POSTFLG/HALTCNT address, then measures entry with an already pending interrupt. The ROM (SHA-256 `819b7968c4dc781b868eb2b97c12c17773d7cadd2e54fdd2a934112b1f191374`) is staged at `zig-out/hw-community/irq-halt/haltcnt.gba`.

| Check | Hardware | Previous Zaza | Wide writes and entry clock | Current Zaza |
| --- | ---: | ---: | ---: | ---: |
| Direct cartridge write | 12 | 12 | 12 | 12 |
| CpuSet | 4155 | 150 | 4155 | 4155 |
| POSTFLG | 1 | 1 | 1 | 1 |
| CpuSet DMA | 4154 | 173 | 4150 | 4153 |
| HALT with IF already pending (IWRAM) | 125 | 123 | 125 | 125 |
| HALT with IF already pending (ROM) | 249 | 247 | 249 | 249 |

BIOS halfword and word stores to 04000300 now also supply the HALTCNT byte. POSTFLG cannot be cleared once set. The HALT entry clock accounts for the one-clock deficit in both pending-IF measurements after the wide-write fix. The published [NanoBoyAdvance HALTCNT implementation](https://github.com/nba-emu/NanoBoyAdvance/blob/master/Sources/NanoBoyAdvance/Sources/Bus/IO.cc) also charges an entry clock. The fast emibios IntrWait retry uses the same cost.

Timed tracing shows that CpuSet enables DMA0, which becomes ready before the Thumb branch at emibios address 0362. Previously Zaza executed all three branch fetch clocks after DMA wrote HALTCNT and before the CPU slept. Granting an already-ready DMA before BIOS instruction dispatch leaves the branch queued until wake. The timer then reads 4153, one clock short of hardware. Differences in the original BIOS implementation or HALT during a DMA grant could account for the remaining clock. HALT taking effect partway through an instruction or IRQ entry still needs direct measurement. The final ReleaseFast CLI reproduces the five passing rows and the 4153-clock DMA result. The full unit suite passes 557 tests with two skipped. All 13 previously checked hardware-derived probe images remain pixel-identical, the mGBA suite retains 6,990/6,998 passes, and the SMA4 hardware-verified replay reaches the expected 40,800-frame digest. Portable replay and link checkpoint checks pass.

### VBlank IRQ delivery phase

The [console capture](#original-gba-console-batch-2026-12-27) contains four distinct VCOUNT/resume-offset pairs: 9F00, 9F06, A002 and A004. In a temporary timed-core harness, begin at the existing probe's Thumb load at 08000122 with R4=159 and R5=VCOUNT. Sweep 64 starting phases before the VBlank edge for delivery delays of 4–12 clocks. With WAITCNT=0000, each delay from four through eight clocks can produce all four observed pairs at some phase. At nine or more clocks the 9F06 pair is absent. With WAITCNT=4014 or 4317, 9F06 is absent throughout the tested range. These outcomes are individual possible observations. Matching the eight successive rows also requires matching the preceding BIOS handler, cartridge timing and instruction phase. The seven-clock delivery boundary stays unchanged. The timed sweep and HALT operand harness are saved as `zig-out/hw-community/irq-halt/irq_phase_sweep.zig.inc`. A diagnostic CLI phase override and register trace at IRQ entry would make this experiment reproducible through the regular headless runner.

The [Alyosha HALT IRQ probes](https://github.com/alyosha-tas/gba-tests/tree/master/Interactions) supply additional timing readings, but their original BIOS return-link values differ from emibios. With the baseline cartridge entry phase, Halt_IRQ and Halt_DMA_IRQ respectively measure timer values 53 and 83 hexadecimal against 55 and 87 on hardware. Both expect a saved IRQ link ending in 74; emibios interrupts at 000001B4 with saved link ending B8. The [timer HALT probes](https://github.com/alyosha-tas/gba-tests/tree/master/irq) likewise show BIOS-dependent return addresses. A phase-controlled probe that measures IRQ entry with minimal IWRAM work and separately measures HALT wake with IME disabled would distinguish the remaining CPU and BIOS timing questions. The [VBlank/timer synchronization report](https://github.com/mgba-emu/mgba/issues/2413) also documents a hardware-specific phase relation between these IRQ sources.

### BIOS IntrWait lost-wake probe

The [BizHawk replay investigation](profiling.md#bizhawk-movie-synchronization)
found a missed input poll when a Timer 1 wake overlaps emibios VBlankIntrWait.
The original movie identifies firmware SHA-1
`300c20df6731a33952ded8c436f7f186d25d3492`. The bundled emibios image
used for comparisons has SHA-1 `02b9cddc48d0f0def8fdcc56b4d74ea0594ec0c3`.
A matching original BIOS image was unavailable locally. Skipping the
startup animation still leaves the game's SWI calls and IRQ dispatcher
dependent on the selected BIOS.

In emibios the retry reads the software interrupt flags with IME disabled,
tests the target mask, enables IME and branches back to HALTCNT if the
test was zero. If the target IRQ is serviced and acknowledged after
the test and before HALT, the handler sets the software flag but the
retry still follows the prior zero condition. The next enabled IRQ
must wake the CPU before the software flag is tested again.

The [intrwaitrace.gba source](../test/hardware/intrwaitrace.s) isolates
this sequence with two independent timers and the BIOS SWI 04 entry.
Timer 0 produces a non-target IRQ 512 clocks after enable. Timer 1's
initial countdown is 512 plus a programmable phase from 0 through 191;
its enable store follows Timer 0's, so the actual interrupt spacing also
includes that fixed instruction latency. The IWRAM callback counts each
observed IRQ, sets the corresponding BIOS software flag and acknowledges
IF. The non-target timer is reloaded with zero, while the target repeats
2048 clocks later to recover from a lost wake. Timer 2 measures the
return interval. Three repeats per phase give the following results.
The emulator runs use the same bundled emibios.

| Core or BIOS | Phases requiring second target IRQ | Phase 0 elapsed | Phase 191 elapsed | Inconsistent / invalid |
| --- | --- | ---: | ---: | ---: |
| Original GBA hardware | 79–92 | 662 | 842 | 0 / 0 |
| Zaza | 79–92 | 662 | 842 | 0 / 0 |
| NanoBoyAdvance 1.8.3 | 79–92 | 662 | 842 | 0 / 0 |
| mGBA 0.11.0 | 76–91 | 661 | 841 | 0 / 0 |

Zaza and NanoBoyAdvance agree on all 192 return intervals and IRQ counts.
Their saved first-target IRQ links differ only at phase 90 (000017AC
in Zaza, 000017E8 in NanoBoyAdvance). For phase 79 in Zaza, the first
target IRQ interrupts the retry branch and the SWI returns at Timer 2
value 2770, after the target's second overflow. Phases 78 and 93 return
after the first target IRQ. Both direct entry and emibios startup
produce identical raw records and DONE screenshots in Zaza.

The staged build `test/hardware/zig-out/pending/intrwaitrace.gba` has
SHA-256 `fa5162f2a1615f94bd8c53d691fdf09ee00f9a87adfb928c8a1a75dd9548d44a`.
The [December 29 original GBA capture](../test/hardware/intrwaitrace.jpg)
shows D0 E0, seven dots followed by fourteen Xs and three dots in row
072, and dots in every other row. The T0 and T191 readings are 662 and
842. Zaza with emibios and NanoBoyAdvance match all 192 classifications
and both elapsed controls. mGBA differs at phases 76–78 and 92, and its
elapsed controls are each one clock shorter. This confirms that the
original BIOS exhibits the same lost-wake interval as emibios for this
probe. The photograph establishes the displayed classifications and
elapsed controls. BIOS code and emulator IRQ timing remain as before.

### FIFO arbitration reference comparison

NanoBoyAdvance v1.8.3 with emibios reproduces the physical phase 22 reading of 32 clocks in the original FIFO sweep, but differs from hardware in four other cases: ADD phase 13 (80 instead of 22), LDM phase 12 (90 instead of 89), LDM phase 18 (89 instead of 90) and LDM phase 23 (90 instead of 32). Its follow-up `fifoedge.gba` control rows all remain stalled through phase 23. Zaza drops to baseline at phase 23 across the matched controls. The existing console capture still favors Zaza overall at 53/54 measurements. The alternate implementation does not settle the hardware's arbitration boundary. The follow-up console run now matches Zaza across all 63 readings, while NanoBoyAdvance holds the matched controls through phase 23. The display IRQ changes preserve the original FIFO result pixel-for-pixel.

### HALT wake and FIFO history probe

The original stereo FIFO and follow-up ROMs were stepped through their unmodified machine code. At LDM phase 22, both enter `measure` with empty queued and output words, no pending sound request, and both DMA sources reset to 02020000. The two programs execute `measure` at Thumb address 03000209. Timer 0 overflows one clock into the final branch; the next timer load encounters a ready DMA grant and retires in 61 clocks, giving an interval of 90 in both ROMs. Absolute instruction clocks at entry are 648856 and 522997 respectively in the timed run. The preceding trial is ADD22 in the original and LDM21 in the follow-up. The existing core has no observable FIFO or channel-state difference at the measured entry. The alternate absolute timing and preceding histories are the remaining hypotheses. The trace and harness are staged under `zig-out/hw-community/halt-fifo/`.

The community HALTCNT ROM enters HALT from emibios address 035C for the CpuSet control and 0362 during the DMA case. In both cases the new timer request latches IF a clock after overflow, the wake synchronizer takes a further clock and the CPU resumes on the next clock. The one-clock difference from the hardware CpuSet DMA result cannot be localized solely by those measurements because the original BIOS return path is different. In particular, the [Alyosha HALT/DMA interaction probes](https://github.com/alyosha-tas/gba-tests/tree/master/Interactions) also report BIOS-dependent IRQ return links.

The new [wakefifo source](../test/hardware/wakefifo.zig) combines the two questions on one screen. It compares six timer-controlled HALT wake phases against a timer-only baseline, with 32 HBlank DMA reads of Timer 0 and IME disabled throughout. A DMA-completion IRQ wake provides an independent source comparison. The first and last DMA readings establish the actual phase in each trial. Subtracting the common no-DMA return cost from the resume measurement removes constant BIOS return overhead. The FIFO section retains the original measurement instructions at 03000209 and sweeps the pre-call Timer 1 phase modulo eight, after each of the two observed preceding trial histories and the original sweep sequence without intervening screen drawing.

The staged build `test/hardware/zig-out/pending/wakefifo.gba` has SHA-256 `a846b444e0866e635da9160adef45f31fb925b86dca3210fd605023c97f4d240`. The ReleaseFast CLI produces an identical DONE screen with cartridge entry and emibios startup, with E0 D0 and a timer-only baseline of 26. The phase offset is +5. The [screen format](../test/hardware/README.md#reading-wakefifogba) explains the measurements.

| HALT T | First | Last | End | Extra |
| ---: | ---: | ---: | ---: | ---: |
| 960 | 42 | 104 | 26 | 0 |
| 985 | 16 | 78 | 91 | 65 |
| 1000 | -4 | 58 | 84 | 58 |
| 1020 | -22 | 40 | 66 | 40 |
| 1040 | -41 | 21 | 47 | 21 |
| 1080 | -79 | -17 | 26 | 0 |
| DMA | -1050 | -988 | -962 | 26 |

The exact first and last samples can vary with the VCOUNT polling phase. In the three central rows where the DMA includes the timer overflow, END minus LAST equals the no-DMA baseline in Zaza. The DMA IRQ row also gives this baseline. The endpoints demonstrate wake before and after the grant. These relations can be compared even if the physical BIOS has different return costs.

The [December 28 console capture](../test/hardware/wakefifo.jpg) reports E1 D0 BASE 26 PH +5. Its HALT measurements are below. The single E flag means one control or sample check failed; comparisons use the actual sampled DMA phase.

| HALT T | First | Last | End | Extra |
| ---: | ---: | ---: | ---: | ---: |
| 960 | 42 | 104 | 26 | 0 |
| 985 | 16 | 78 | 91 | 65 |
| 1000 | -4 | 58 | 82 | 56 |
| 1020 | -20 | 42 | 66 | 40 |
| 1040 | -39 | 23 | 47 | 21 |
| 1080 | -84 | -22 | 26 | 0 |
| DMA | -1048 | -986 | -958 | 28 |

For the three central timer wake rows, END minus LAST is 24 clocks on hardware versus the Zaza baseline of 26. The DMA IRQ wake tail is 28 on hardware versus 26 in Zaza. The no-DMA control and wake-before/after transfer controls agree. This constrains CPU restart during HALT while DMA still owns the bus, and the DMA completion IRQ delivery boundary.

Every column of each FIFO row is identical across the eight phases and three repetitions. Zaza produces 90 for C21, C22, A22, L21 and SEQ and 32 for C23. Hardware produces 90 for C21, C22 and L21 and 32 for C23, A22 and SEQ. The preceding ADD22 trial is enough to reproduce the original discrepancy; the whole sequence confirms it. The phase sweep rules out the sampled modulo-eight clock phase as the source of the variation. A uniform FIFO latency change would break the matched C22 and L21 rows. The preceding trial's exact timer overflow and DMA completion status are still unobserved on hardware. A timer restart delay or a difference in request/reset state could produce the same observed boundary.

### HALT restart and DMA completion IRQ timing

Timed execution of the unmodified `wakefifo.gba` at the timer-only overflow shows IF latching on the first clock, the wake synchronizer settling on the second, and a restart clock before emibios executes at 000001B4. The first timer access after the BIOS return is at clock 26. In the T1000 trial, DMA owns the bus from clock -6 through +60 and samples Timer 0 at -4 through +58. IF and the wake synchronizer both settle during the grant. The implementation waits until the grant ends to execute the restart clock, then samples Timer 0 at +84. In the DMA-completion IRQ trial, IF latches at the final DMA write before the release clock. The subsequent restart follows the same one-clock path.

Two isolated timing experiments tested the independent effects. The first consumes the wake clock inside an active DMA grant and queues a completion IRQ into the existing peripheral IRQ latch at the final write. The second additionally delays the DMA IRQ request by one clock and charges a second restart clock outside the grant. The [GBAHawk implementation](https://github.com/alyosha-tas/GBAHawk) also models a delayed DMA IRQ and a HALT departure countdown that continues during DMA. Its timing sequence supplies a hypothesis for the experiment. The physical results are the acceptance criteria.

| Model | Timer-only base | Timer wake tail | DMA IRQ wake tail | Timer delta | DMA delta |
| --- | ---: | ---: | ---: | ---: | ---: |
| Console | 26 | 24 | 28 | -2 | +2 |
| Zaza | 26 | 26 | 26 | 0 | 0 |
| Overlapped wake, queued DMA IRQ | 26 | 25 | 27 | -1 | +1 |
| Additional restart and DMA IRQ clocks | 27 | 25 | 29 | -2 | +2 |

Each tail is END minus LAST for the relevant DMA trial. Each delta subtracts the timer-only base. The second experiment agrees with both console deltas, but its absolute timer-only return shifts by one clock. The effects of BIOS return cost and the precise restart boundary remain ambiguous. The experimental core changes are withheld pending a direct measurement of completion IF visibility and the timing of a wake near the last DMA write. The existing passing pending-IF HALTCNT controls constrain a general restart change as well.

The [haltphase probe](../test/hardware/haltphase.zig) reuses the HALT measurement instructions and sweeps across the last DMA sample from -4 to +8, for 32- and 8-halfword HBlank transfers. Each observed phase is compared with a timer-only control at the same countdown. This records the transition from a normal timer wake to a wake held by DMA, including minimum and maximum values across three sweeps. A separate control enables simultaneous DMA0 and DMA1 HBlank requests. DMA0 transfers timer samples with or without its completion interrupt, and DMA1 reads IF six times before the CPU resumes. Repeating with DMA1 reading the timer establishes the actual gap between the last DMA0 sample and first DMA1 sample. The IF sampling control avoids BIOS and HALT restart costs.

The staged `test/hardware/zig-out/pending/haltphase.gba` has SHA-256 `89d4578ade1e1dd1719cdc89d850422fbc3dd6e573865885a8c3bdca63e36ccb`. The current ReleaseFast CLI completes with E0 and identical cartridge-entry and emibios-startup screens. Its results are BASE 26–26, additional clocks `0 0 0 0 0 1 2 3 4 5 6 7 8` for each transfer length and DMA TAIL 26 for both lengths. All three chained-grant controls give OFF `000000`, ON `111111` and GAP 2. The second experimental core completes with E0, BASE 27–27 and DMA TAIL 29. Its additional wake delays diverge from the current core near the DMA release, and its ON readings are `011111` across all three transfer lengths with GAP still 2. The probe therefore distinguishes the delayed DMA IRQ hypothesis independently of BIOS timing. Screens, the trace harness, logs and the experimental diff are staged in `zig-out/hw-community/halt-wake/`. The [screen format](../test/hardware/README.md#reading-haltphasegba) explains the readings. Stage this probe with the revised PPU test and FIFO history controls for the next console session.

The [completed console run](../test/hardware/haltphase.jpg) reports E0, BASE 26–26 for both lengths and DMA TAIL 28 for both lengths. The minimum and maximum rows agree at every sampled phase. Missing phases are marked with dots in the photograph.

| Last DMA timer sample | -4 | -3 | -2 | -1 | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 32 halfwords | 0 | . | 0 | . | 0 | . | 0 | 1 | 2 | 3 | 4 | 5 | 6 |
| 8 halfwords | 0 | 0 | . | . | 0 | 0 | 0 | 1 | 2 | 3 | . | 5 | 6 |

Every sampled phase follows `max(0, last - 2)`. This establishes the two-clock difference at the release boundary for both grant lengths, with the timer-only return remaining at 26. All three DMA IF rows read OFF `000000`, ON `011111`, GAP 2. The physical IF results select the delayed DMA-completion latch, independently of the HALT restart path. The previous experimental model's absolute BASE 27 is excluded. The next correction should preserve the no-DMA control, permit wake progress during a grant and account for the remaining release overlap, then verify all sampled phases and the completion flag timing.

A third isolated core experiment retains the existing one-clock HALT restart, allows it to retire during DMA, and omits the extra bus-release clock for a grant that began while halted. The final-write DMA IRQ request passes through the extra peripheral stage before IF latches. It reproduces BASE 26, DMA TAIL 28, every observed phase in both transfer lengths, and every observed DMA IF bit and gap. It also reproduces the seven HALT rows of `wakefifo.gba`, including the absolute timer samples and return times. The FIFO history rows retain their separate discrepancy. The matching screenshots and experimental diff are in `zig-out/hw-community/batch-20261229/`. Production integration must preserve an in-flight DMA IRQ stage across state restoration, account for grants outside timed bus intervals, and verify the CPU and IRQ scheduler paths before adopting the experiment.

The integrated correction retains the measured release overlap when the CPU has completed its HALT restart by the end of a grant that began while halted. Grants that enter HALT by writing HALTCNT preserve the queued BIOS instruction, and grants ending with the CPU still halted retain their release clock. This preserves the existing DMA preemption and HALTCNT controls while retaining the observed wake boundary. The DMA-completion request now passes through a separate four-channel stage on the first clock after the final write and through the existing peripheral latch on the following clock. HALT and interrupt-bearing sound requests scheduled during device-only intervals wait for timed arbitration, so the normal machine scheduler places their completion at the data beat.

The portable-state encoding adds v22 only when a DMA completion is in flight. Older layouts clear that stage, and the link digest includes both players' pending completion masks when needed. Regressions sweep every phase from -4 through +8 for both transfer lengths, measure completion-only wake and chained IF reads, verify timing of a device-scheduled sound DMA, and restore an in-flight completion after an overlapped HALT wake. The full ReleaseFast suite passes 578 tests with two skipped. Both HALT ROMs reproduce the matching isolated experiment's screenshots, including the timer-only 26-clock control, two 28-clock DMA wake tails, and all three `011111` chained IF rows. The earlier `irqdma`, `fifostate`, `fiforoute`, `fifoedge`, `prefetchmix` and published Direct Sound timing screens are pixel-identical to their previous results. The community IE, IF, and IF_Timer ROMs pass, as do all three IRQ delay measurements and the immediate DMA start check. The HALTCNT ROM retains five passing rows and the known 4153-clock CpuSet DMA result versus the hardware value of 4154. The 40,800-frame SMA4 replay verifies the expected digest. Final screenshots and replay output are staged in `zig-out/hw-community/halt-integration/`.

### FIFO request history controls

The new [fifostate probe](../test/hardware/fifostate.zig) reproduces the prior ADD and LDM histories and isolates twelve preceding conditions. The original IWRAM measurement routine keeps its instruction layout and both timer checkpoints. For direct Timer 0 phase measurements the probe changes only the load address and return-value instruction, then restores the original opcodes. DMA is disabled for those measurements. Separate trials measure both channels and each channel independently, and enable the timer and DMA completion IRQ flags with IME disabled to determine whether the antecedent and target transfers completed. The unmodified both-channel trial serves as a control for the IRQ-enabled measurement.

The staged build `test/hardware/zig-out/pending/fifostate.gba` has SHA-256 `75a0f846526c3582f1cd22a6c66b128dd21fe5c6adf698f2aa088b077fdd34a9`. The ReleaseFast CLI reaches E0 D0 with identical cartridge-entry and emibios-boot screens. The prefetch correction preserves that screen. On Zaza every target has a Timer 0 reading of -28 at the first checkpoint and +4 at the last, a both-channel interval of 90, all three target IF bits set (7), and a single-channel interval of 62 for either channel. These control results establish that the instrumentation preserves the original measured timing.

| History | Prior interval | Prior IF |
| --- | ---: | ---: |
| CLEAN | 0 | 0 |
| RESET | 0 | 0 |
| ENABLE | 0 | 0 |
| A22-T | 22 | 0 |
| A21 | 22 | 7 |
| A22 | 22 | 0 |
| A23 | 22 | 0 |
| A12 | 80 | 7 |
| L21 | 90 | 7 |
| MASTER | 22 | 0 |
| NO RST | 22 | 0 |
| WAIT | 22 | 0 |

A22-T runs the preceding ADD22 with DMA disabled, ENABLE enables/disables the channels without a timer start, RESET pulses the FIFO reset alone, MASTER power-cycles sound after ADD22, and NO RST omits the target's FIFO reset. WAIT inserts 256 IWRAM clocks after the preceding ADD22. The physical timer and IRQ readings will determine whether the previous ADD22 actually overflows or transfers after the measured interval, whether the target's timer phase shifts, and whether the delay depends on each individual channel or on the prior reset. No core FIFO timing change is justified until those alternatives can be distinguished. The [screen format](../test/hardware/README.md#reading-fifostategba) describes all columns. Stage this ROM with the revised PPU test for the next console session.

The [completed console run](../test/hardware/fifostate.jpg) reports E0 D0. Every preceding interval and IF mask agrees with Zaza, including A21's PF7. Every target reads -28 and +4 at the two Timer 0 checkpoints and TF7 after returning. The measured transfer delays are below.

| History | Both | A | B |
| --- | ---: | ---: | ---: |
| CLEAN | 90 | 62 | 62 |
| RESET | 90 | 62 | 62 |
| ENABLE | 90 | 62 | 62 |
| A22-T | 32 | 32 | 32 |
| A21 | 90 | 62 | 62 |
| A22 | 32 | 32 | 32 |
| A23 | 90 | 62 | 62 |
| A12 | 90 | 62 | 62 |
| L21 | 90 | 62 | 62 |
| MASTER | 32 | 32 | 32 |
| NO RST | 32 | 32 | 32 |
| WAIT | 32 | 32 | 32 |

The five shortened targets are reproduced with DMA disabled for the antecedent, with master sound power-cycled, with the target FIFO reset omitted, and after 256 intervening clocks. The timer-only counter phases and eventual completion flags match. A21 completes its overflow and transfers, and A23 stops earlier without an overflow; both controls retain normal target timing. The narrowed investigation is the Timer 0 disable boundary in ADD22 and propagation of the subsequent timer-to-DMA request. Both channels complete after the target's last timing checkpoint in the shortened cases. A prior channel transfer, FIFO contents, sampled timer count, or short-lived pending request alone cannot explain the observations.

### Timer restart overflow and FIFO phase 22

The [GBAHawk timer startup logic](https://github.com/alyosha-tas/GBAHawk/blob/9ec31aaa3cb47d0416e8757e18579780e0e8ffb4/libHawk/GBAHawk/GBA_System.h#L5220-L5250) identifies an extra overflow pulse on enabling a stopped timer with an internal counter of FFFF. The output pulse is conditional on the selected divider tap and occurs on the startup clock before normal counting from the new reload. The pulse reaches timer IRQs, cascaded timers and Direct Sound. This offers a single explanation for the five shortened `fifostate.gba` histories. A stop at FFFF preserves the antecedent through a sound reset, disabled DMA and intervening clocks.

For the ADD22 trial, Timer 0 stops at FFFF. Restarting with the target LDM22 reload causes a FIFO tick before the first Timer 1 measurement. DMA refills the empty FIFO before that checkpoint. On the ordinary target overflow, the FIFO has four queued words, above the three-word request threshold, so it drains a sample without another DMA grant. Both timer checkpoints retain their previous values. ADD21 completes its ordinary overflow before disabling, and ADD23 stops before FFFF, so their following LDM22 still takes 90 clocks with both channels enabled.

The integrated [timer model](../src/hardware/timers.zig) schedules the extra pulse through the existing overflow, IRQ and FIFO paths, preserves the normal reload counter, and includes the pending pulse in the next device deadline. Portable save state v24 and link digests preserve an in-flight restart overflow. The original FIFO sweep now matches all 54 readings. The follow-up `fifoedge` matches all 63 and the twelve `fifostate` histories match every measured interval, counter and IRQ flag, including the 32-clock target with either or both DMA channels enabled after ADD22. The six `wakefifo` FIFO rows match all eight sampled phases. Its HALT rows and the full `fiforoute` screen remain pixel-identical to the preceding build. The timed and batched Thumb regression exercises ADD21, ADD22 and ADD23 with the target configured for either or both DMA channels. The timer tests cover the startup pulse, cascade propagation and divider selection, and the portable-state test restores the pulse before IF is latched. The full ReleaseFast suite passes 589 tests with two skipped. The `haltphase`, `irqdma`, `prefetchmix` and published Direct Sound timing screens are pixel-identical, and the PPU probe SRAM is byte-identical. The 40,800-frame SMA4 hardware-verified replay retains its expected digest. The mGBA suite scores 6,988/6,998 on both the preceding PPU build and the integrated timer build, with identical failure messages, including the two existing ROM-prefetch timing misses. Timer count-up (936/936) and timer IRQ (90/90) scores are unchanged. Final screenshots, raw PPU data, suite logs and replay output are staged in `zig-out/hw-community/fifo-restart-final/`. The prior console captures are sufficient to establish the history-dependent correction.

### Published Direct Sound FIFO evidence

[Gericom's Direct Sound report](https://github.com/mgba-emu/mgba/issues/1847) includes a DS Lite GBA-mode capture, a runnable timing ROM and the loop being measured. The archive and reference images are staged under `zig-out/hw-community/directaudio/`. The ROM SHA-256 is `dcd66e16e75051f84f2ea9cebe89b703dc83bf9486e6027edff90eb53d73ab33`. Zaza's visible output has the same repeated 0x0B-clock intervals and three 0x15-clock markers, at the same positions in the first, third and nineteenth rows as the published capture. This supports the regular FIFO refill timing already covered by the two physical console captures.

The report identifies a word-oriented ring that advances once per register write, wraps when its seven-word usable capacity is exceeded, and retains the unaffected bytes in a partially written slot. Zaza previously stored incoming bytes individually and saturated at 32 queued bytes. The corrected FIFO modifies the addressed lanes of the current slot, advances by four bytes, and empties the queued words when the write position catches the read position. The separately playing word and the slot contents survive this natural ring wrap in the model. Whether the real overflow also resets the output stage is a distinct measurement. The three-word request threshold and output-stage refill order already cover the regular four-word DMA case illustrated by the ROM.

The existing state encoding carries every slot, the byte-based head and count, and the partially consumed output word. These fields retain their wire layout. Older byte-oriented states can still drain their queued bytes, including partial words. The regression saves and restores previously used slots, performs subsequent narrow bus writes, and verifies the emitted samples. The deterministic stereo ramp cartridge and two scheduler fixtures now prefill seven words to avoid overflowing the FIFO.

After the correction, the full ReleaseFast suite passes 572 tests with two skipped. The published Direct Sound timing ROM and all five previously checked FIFO and HALT timing screens remain pixel-identical. The 40,800-frame SMA4 replay verifies the expected digest. Screens and the replay result are staged in `zig-out/hw-community/fifo-ring/`.

### Direct Sound DMA routing and overflow controls

Gericom's report also observes that a FIFO request can trigger a DMA transfer to ordinary memory. The [Nintendo programming manual](https://mutantstargoat.com/~nuclear/tmp/gba_prog_manual.pdf#page=85) depicts DMA1 feeding FIFO A and DMA2 feeding FIFO B. The fixed-channel request hypothesis explains the off-FIFO destination case, whereas Zaza currently decodes the destination address to select a FIFO request. A direct console measurement can distinguish these models before changing DMA arbitration.

The [fiforoute probe](../test/hardware/fiforoute.zig) runs timer 0 for FIFO A or timer 1 for FIFO B, independently enabling DMA1 or DMA2 with a FIFO A, FIFO B or IWRAM destination. It checks the completion IF bit and, for IWRAM, verifies that all four words were transferred to a fixed address. The single-overflow test uses separate timer selections for the two sound channels. The second section counts how many timer overflows are needed for the next DMA IRQ after writing 0, 3, 4, 7 or 8 values of each register width. The O and R controls start with a partly consumed output word, then overflow or explicitly clear the queue before adding four new words. This distinguishes whether the playing word survives each operation using refill timing, without an audio capture.

| Number of FIFO writes | 0 | 3 | 4 | 7 | 8 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Previous 32-bit | 1 | 1 | 2 | 14 | 18 |
| Previous 16-bit | 1 | 1 | 1 | 2 | 2 |
| Previous 8-bit | 1 | 1 | 1 | 1 | 1 |
| Corrected, all widths | 1 | 1 | 2 | 14 | 1 |

Both versions produce the same routing table. The A timer triggers either DMA channel with a FIFO A destination, the B timer triggers either with FIFO B, and neither triggers a memory destination. The corrected overflow/explicit-reset controls report O5 R2, compared with O21 R2 in the previous build. A console result of O2 would indicate the overflow also discards the playing word. The staged `test/hardware/zig-out/pending/fiforoute.gba` has SHA-256 `d015bcb39abaa07dd2e67b9e97c3772bc8554b60673f46b57d8cf2e9d91a27ed`. The corrected CLI reaches identical DONE screens with cartridge entry and emibios startup. The [screen format](../test/hardware/README.md#reading-fiforoutegba) describes the readings. Include this probe with `fifostate`, `haltphase` and revised `ppubus` in the next console session.

The [completed console run](../test/hardware/fiforoute.jpg) confirms all fifteen corrected write-count readings and O5 R2. The routing rows establish fixed channel selection independent of destination, including four words written to a fixed IWRAM address.

| FIFO timer | DMA | FIFO A destination | FIFO B destination | IWRAM destination |
| --- | ---: | ---: | ---: | --- |
| A | 1 | 1 | 1 | 1F |
| A | 2 | 0 | 0 | 0N |
| B | 1 | 0 | 0 | 0N |
| B | 2 | 1 | 1 | 1F |

The request bits now directly select DMA1 and DMA2 in the timed arbiter, nested preemption, and deadline recomputation. The selected channel still writes to its programmed destination using the existing forced four-word fixed transfer. The twelve-case bus regression verifies selection, source advancement and IWRAM writes. Existing pending-state masks retain their representation. The corrected ReleaseFast CLI matches every displayed cell of `fiforoute.gba`. The `fifostate`, `haltphase`, `fifoedge`, and published Direct Sound timing screens remain pixel-identical to the preceding build. All 573 unit tests pass with two skipped, and the 40,800-frame SMA4 replay verifies its expected digest. The new screenshots and replay log are staged in `zig-out/hw-community/batch-20261229/`.

### IRQ enable and DMA start timing

Ran two targeted community ROMs from the archived NanoBoyAdvance hardware test repository. [IRQ delay](https://github.com/nba-emu/hw-test/tree/master/irq/irq-delay) (`70d36ec5765f21a6a1690a14fe046d377f51283901a6d15958ca0b5a6147b125`) raises a timer IRQ with IME cleared, waits for the request to settle, resets the timer, then enables IME. The handler measures elapsed clocks. [DMA start delay](https://github.com/nba-emu/hw-test/tree/master/dma/start-delay) (`dfd922caac35579b1ea2ef60aa2c12b92f7025ae9f17c75fee053f2c870ed9c8`) measures a DMA0 immediate halfword read from a timer.

| Test | Expected | Baseline | IME and DMA fixes |
| --- | ---: | ---: | ---: |
| IRQ IWRAM | 92 | 89 | 92 |
| IRQ EWRAM | 112 | 104 | 112 |
| IRQ ROM | 120 | 110 | 120 |
| Immediate DMA | 20 | 21 | 20 |

The memory-region differences indicate that the previous implementation interrupted execution too soon after a guest IME store. NanoBoyAdvance propagates the CPU IRQ line after the IRQ register update. Zaza now delays activation by two clocks from the timed IME write when IE and IF already identify a pending request. HALT wake remains independent of IME, the scheduler retires ordinary instructions while the line is propagating, and IRQ replay ends its reusable prefix at a write that schedules activation. All three community IRQ measurements match exactly with emibios. IE enable and IRQ line deassertion still require separate verification. Portable states preserve an in-flight activation in v17.

The immediate DMA sample was one clock late because Zaza only overlapped a CPU load's internal clock with sound FIFO DMA. [NanoBoyAdvance permits CPU internal execution during DMA](https://github.com/nba-emu/NanoBoyAdvance/blob/master/Sources/NanoBoyAdvance/Sources/Bus/Timing.cc). Generalizing the existing first-clock overlap to immediate requests fixes the measurement while retaining the two-clock activation delay. The stereo FIFO phase sweep remains pixel-identical, including its known phase 22 mismatch. All 13 mGBA suite menus retain 6,993/6,998 passes. The independent PPU test results were unchanged by the IME fix. Use the relative status and IF transitions in that test to investigate display IRQ propagation and the remaining display DMA and prefetch discrepancies.


| Question | Evidence and next action |
| --- | --- |
| IRQ propagation during DMA stalls (REQ-019, REQ-021, REQ-024) | The December 28 capture matches all 120 cells of the paused-synchronizer model. The corrected core and 90-trial regression match hardware. |
| DMA prefetch and open bus (REQ-017, REQ-018, REQ-019) | The corrected first-halfword restart model passes all 18 prefetch ROMs and all 77 short timer readings, plus all 24 mixed-width console table cells. The December 29 Thumb block-transfer probe also matches all 14 hardware readings. The separate video-memory contention sweep now matches all fourteen cases. |
| HALT and HBlank/VBlank IRQ delivery (REQ-021, REQ-024, REQ-028) | The integrated HALT wake overlap and delayed DMA completion IF reproduce every measured `haltphase.gba` value and all seven HALT rows in `wakefifo.gba`. The intrwaitrace.gba capture matches all 192 lost-wake classifications and both elapsed controls using emibios. The remaining BIOS-dependent IRQ entry and one-clock CpuSet DMA/HALTCNT difference are deferred pending a concrete compatibility issue. |
| PPU memory contention and mid-scanline effects (REQ-017, REQ-018, REQ-028) | All fourteen `ppubus.gba` CRCs and reconstructed phase arrays match after integrating background, primary indexed-palette, OBJ VRAM and OAM contention. Defer further timing work until a concrete discrepancy is identified. |
| Stereo FIFO phase 22 (REQ-019, REQ-040) | The timer restart overflow correction reproduces all 54 original readings, the 63 follow-up controls, all twelve history rows and all 48 combined-probe FIFO phase cells. The measured discrepancy is resolved. |
| Reserved Thumb branch (REQ-015) | Existing DE01 capture contradicts generated vectors. Sweep only if evidence suggests the remaining offsets or flags behave differently. |
| SRAM mirroring (REQ-017) | The flashcart does not mirror at 32 KiB. Wider loads replicate the byte. Retail cartridge capacity and mapping remain separate. Defer until a real compatibility problem requires this check. |
| APU accuracy (REQ-039) | The physical `fiforoute.gba` capture confirms all narrow-write, overflow and output-stage controls and fixed DMA request routing. Zaza now selects the DMA channel independently of its destination. |

When future concrete discrepancies require hardware tests, batch the questions into one flashing session. Prefer a single ROM with independently selectable tests when the instruction layout, boot conditions and timing can be preserved. Otherwise stage the necessary standalone ROMs together with hashes, the exact action for each and the expected Zaza result. Screen results should include row identifiers. Ask for captures only once the emulator-side investigation is complete.

## Original GBA with EZ-Flash Air, 2026-12-22

The hashes identify the local builds prepared for this session.

- [fifo.gba](../test/hardware/fifo.jpg) — Phase 0 gave ADD/LDM 22/32. ADD took 80 cycles at phases 1–12 and 22 at 13–26. LDM took 90 at 1–11, 89 at 12–17, 90 at 18–21 and 32 at 22–26. Before bus arbitration, Zaza dropped to baseline at 15 and 25 respectively and missed the 89-cycle interval. See [timed instructions](../test/hardware/fifo.s). SHA-256 `0d9b1bab0921bba3d5892ab58e9338623c8507db5105d3672193e0505cf4b2f5`.
- [sm64bench.gba](../test/hardware/sm64bench.jpg) — BENCH DONE, 1,228 frames, 100.0% at 30 FPS. SHA-256 `e4430508f8a21dcbdf7f5f9e81aeaca1c6a518f7bb3b24726a5d083151b20107`.
- [tiles.gba](../test/hardware/tiles.jpg) — Red vertical stripes in the upper center and cyan horizontal stripes in the lower center match Zaza, including the side controls. SHA-256 `5e2b6ed8fbfca5a41014d9e0b898f082ec9a62bc04ade78ea5f1eebf3cdfde56`.
- [vblank.gba](../test/hardware/vblank.jpg) — Seven readable words from top to bottom are A004 A002 A004 9F00 9F00 9F06 A002. The first visible line is below the top edge. Leave trial numbers unassigned. Zaza showed A002 A004 A002 A002 9F00 9F00 9F00 9F06. The final visible A002 follows 9F06 on hardware. SHA-256 `975468f8375743ea4a1f973d856111e2cb4e20265302be38208fae58548a71ac`.
- [keys.gba](../test/hardware/keys.jpg) — Original release-A-to-sleep build, SHA-256 `c0a2055b29b1d7b457a7e993b6ff65bb6ecc29d3ade8c90c729c785b1802058d`. IF read `0000` after ACK, after 30 frames held and on wake with L + R + Select. Zaza previously reported `1000` on wake with IME disabled.


## Original GBA console batch, 2026-12-27

The console in the photographs appears to be the same original GBA as in the December 22 capture. The flashcart is assumed to be the same EZ-Flash Air since this was the continuing test session. Full-resolution evidence copies omit camera metadata.

- [Save bus timing retest](../test/hardware/savebus-retest.jpg) and [byte test](../test/hardware/savebus-byte.jpg) for `savebus.gba` (SHA-256 `abc2d06ebc2f27bf6a0eb816fdec787ad07958e2d0eeee2ec2b29bf8fa974402`). The 12 timings are identical to the earlier photo. The byte test displays No 32K mirror and Original bytes verified.
- [FIFO edge controls](../test/hardware/fifoedge.jpg) for `fifoedge.gba` (SHA-256 `41e38bb54b0f2022fba2e7201b177cd087c49cbd220e78f50df8538e62ba012c`). The ADD16 row is 22, 80, 80, 80, 80, 22, 22. Each of the remaining eight rows is 32, 90, 90, 90, 90, 32, 32. This matches all 63 Zaza readings.
- [VBlank polling](../test/hardware/vblank-full.jpg) for `vblank.gba` (SHA-256 `975468f8375743ea4a1f973d856111e2cb4e20265302be38208fae58548a71ac`). Complete row sequence below. Increasing the contrast of the original image for inspection reveals the faint first stripe pattern as 9F00. The remaining seven rows agree with the first hardware photo.

| Trial | Hardware | Zaza cartridge entry | Zaza emibios boot |
| ---: | ---: | ---: | ---: |
| 0 | 9F00 | A002 | 9F06 |
| 1 | A004 | A004 | 9F00 |
| 2 | A002 | A002 | A004 |
| 3 | A004 | A002 | A004 |
| 4 | 9F00 | 9F00 | 9F00 |
| 5 | 9F00 | 9F06 | 9F00 |
| 6 | 9F06 | 9F00 | 9F00 |
| 7 | A002 | A006 | 9F00 |

The Zaza results were reproduced using the recorded ROM and the display-order-final ReleaseFast CLI. The result sequence changes when emibios startup is enabled. The hardware run starts through its physical BIOS and flashcart menu. The ROM synchronizes to line 159 and uses successive delays, but the exact instruction phase within that line and the timing of the previous IRQ handler also affect its result. The complete capture establishes a reference for this boot path. Determining a unique CPU IRQ delivery latency requires isolating these effects. Keep the directly verified display IF transitions and current CPU delay while investigating phase-controlled entry. No further run of these identical ROMs is needed now.


## Original GBA console batch, 2026-12-28

The new photographs use the same apparent original GBA and flashcart setup as the previous batches. The ROM hashes identify the staged builds and the evidence copies remove camera metadata.

- [IRQ/DMA propagation](../test/hardware/irqdma.jpg), `irqdma.gba`, SHA-256 `3c21338619644a3722e700a5bd4506314582fe52d119e40c1d0d70d3751af941`. D0 E0. All 120 cells select the paused IRQ model. The core correction is verified against the capture.
- [Mixed-width prefetch](../test/hardware/prefetchmix.jpg), `prefetchmix.gba`, SHA-256 `4552e232ec4472225a06b29cfc6e29d161500bfb819c8db45b3b56dc08166913`. Zero inconsistent repeats. History with prefetch on gives 38 ARM and 30 Thumb, both four clocks above the preceding Zaza model. All 24 cells now match the integrated initial-halfword restart correction.
- [HALT and FIFO context](../test/hardware/wakefifo.jpg), `wakefifo.gba`, SHA-256 `a846b444e0866e635da9160adef45f31fb925b86dca3210fd605023c97f4d240`. E1 D0 BASE26 PH+5. The observed HALT and FIFO values are recorded in the [combined probe section](#halt-wake-and-fifo-history-probe).
- PPU memory contention, initial `ppubus.gba`, SHA-256 `9e1b830e70c4e8234987a322092a90fd017ffc54522605266ae6688b96788e00`. The user reported a mostly black display and occasional flashing line. No completed table was captured. The revised build is documented in the [contention probe section](#video-memory-contention-probe).

## Original GBA console batch, 2026-12-29

- [Thumb block transfers](../test/hardware/prefetchblock.jpg), `prefetchblock.gba`, SHA-256 `7217dc3c30762a5d76b33a5506e11c73061a81e258d5b51ae52f2188f680380d`. The photographed original GBA displays DONE with zero inconsistent repeats. All 14 cells match Zaza and NanoBoyAdvance. See the [comparison table](#thumb-block-transfer-probe). The full-resolution evidence copy omits camera metadata.
- [BIOS IntrWait lost wake](../test/hardware/intrwaitrace.jpg), `intrwaitrace.gba`, SHA-256 `fa5162f2a1615f94bd8c53d691fdf09ee00f9a87adfb928c8a1a75dd9548d44a`. D0 E0, retry phases 79–92, T0 662 and T191 842. Zaza with emibios and NanoBoyAdvance match all displayed readings. See the [comparison table](#bios-intrwait-lost-wake-probe). The full-resolution evidence copy omits camera metadata.
