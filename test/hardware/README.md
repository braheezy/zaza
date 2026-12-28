# GBA hardware probes

Run `sh test/hardware/build.sh` with Zig 0.17.0 and the sibling ziggba checkout. The build places `fifoedge.gba`, `irqdma.gba`, `prefetchmix.gba`, `ppubus.gba`, `savebus.gba` and `sweep.gba` in `test/hardware/zig-out/pending/`. Use the checklist to decide which builds need a console run. The save bus timing and byte captures, FIFO edge table, and eight-row VBlank capture are complete. Keep the sweep available for follow-up on reserved Thumb branches.

For reproduction, `sh test/hardware/build.sh --archive` builds the full collection in `zig-out` with clang and includes the local sm64-gba benchmark when available. The table is a reference for interpreting captures. [Hardware checklist](../../agents/hardware-verification.md)

| ROM | Action and Zaza comparison |
| --- | --- |
| irqdma | Run once without input and photograph the complete DONE table. Distinguishes IRQ delivery during DMA from IF latching using three instruction paths, ten timer phases and three DMA configurations. [Predicted readings](../../agents/hardware-verification.md#phase-controlled-dma-and-irq-probe) |
| prefetchmix | Run without input and photograph the DONE table. Compares ARM and Thumb branch targets at several distances, with and without cartridge prefetch. [Predicted readings](../../agents/hardware-verification.md#mixed-width-prefetch-probe) |
| ppubus | Run without input and wait for DONE (about 45–55 seconds; the display changes during measurement). Photograph the table. If the flashcart exports a save for this test, retain it for the exact stall counts. [Predicted readings](../../agents/hardware-verification.md#video-memory-contention-probe) |
| fifoedge | [Hardware capture](fifoedge.jpg) matched all 63 readings. [Phase 22 controls and expected readings](../../agents/hardware-verification.md#fifo-phase-22-follow-up) |
| savebus | The [timing retest](savebus-retest.jpg) matched all 12 read timings. The [byte test](savebus-byte.jpg) confirmed byte replication and no 32 KiB mirror on the flashcart. |
| sweep | Run once without input. Photograph DONE or the stalled RUN line. Covers DE00–DEFF with all 16 NZCV combinations at both halfword positions in a word. |
| dma | Immediate DMA3, two halfwords. RAM modes 2 and 3 repeat 1234. RAM mode 0 and all ROM rows give 1234 ABCD. |
| branch | Each row seeds NZCV as one hex digit. Before the exception fix Zaza jumped and preserved all eight digits. [Hardware shows only the header](branch.jpg). |
| trace | Automatic E001 then DE01 with NZCV clear. Photograph the whole screen, even if the second section stops at RUN. Zaza with emibios matches [hardware](trace.jpg) with JUMP / ZERO for E001 and EARLY / MATCH for DE01. |
| control | Ordinary E001 branch to the same target. [Hardware](control.jpg) and Zaza show JUMP and unchanged NZCV for all eight rows. |
| keys | Hold A until Held appears. Release A to keep both readings visible. Tap Start to sleep (blank LCD). Hold L and R for a second then add Select. [Hardware](keys.jpg) showed 0000 for all three IF reads in the original release-to-sleep version. |
| stopWake | SDK wake control passed on hardware. |
| tiles | Photograph the middle 160 pixels and side controls. BG1 requests tile 512 from block 3. BG0 and BG2 swap patterns halfway down. Zaza shows red vertical stripes above cyan horizontal stripes. |
| tileDemo | Original SDK scene that prompted the tiles test. Already checked visually. |
| fifo | PH 0 disables DMA. PH 1–26 set timer 0 to overflow after 13 + PH ticks, then change the reload to zero. Timer 1 measures the Thumb sequences in fifo.s. Zaza matches all ADD phases and all LDM phases except 22. See the [comparison](../../agents/hardware-verification.md#stereo-fifo-scheduling-investigation). |
| vblank | [Complete eight-row capture](vblank-full.jpg). See the [decoded hardware comparison](../../agents/hardware-verification.md#original-gba-console-batch-2026-12-27). |
| sm64bench | Wait for BENCH DONE. Zaza displayed 1228 frames and 99.7% at 30 FPS. |

## Reading trace.gba

Each run clears the undefined-mode link register. MATCH means the register holds the address immediately after the sample, evidence of an undefined instruction exception. Check UND SPSR bit 5 for the saved Thumb state. ZERO means the register was still zero when sampled. OTHER shows an unexpected address.

EARLY, NEXT, MID and JUMP mark execution at offsets −2, +2, +4 and +6 bytes from the opcode. A RUN line alone means no result was displayed. The probe can read exception state only if execution reaches a marker and returns to the recorder.

## Reading sweep.gba

The RUN line shows the opcode, byte offset within a word and NZCV digit. The 32 controls use E001 and DD01 and check for preserved flags, zero LR_und and no early return. Zaza with emibios passes all controls and all 8,192 reserved cases. Each reserved case checks LR_und against the next halfword, SPSR_und against the seeded flags and Thumb System state, return to the preceding halfword, and restored NZCV. DE FAIL counts cases missing any check. FIRST identifies the first mismatch and shows the captured state.

## Reading irqdma.gba

T is the number of timer ticks programmed until overflow. N, M and L are the IWRAM NOP, multiply and EWRAM load paths. The suffix 0 disables DMA, R uses an IWRAM source and D uses the IF register as the DMA source. These three columns for each path show the decimal index of the resumed ARM instruction, starting at the first NOP after the timer reload write. F gives the zero-based index of the first of 16 DMA reads that sees the timer IF bit set.

The title shows D for inconsistent repeats at LCD lines 0, 79 and 160, and E for invalid captures or transfers. A successful diagnostic can show D0 E0 with any measured timing values. A cell with `--` means no DMA sample observed the flag, and `??` means the trial could not obtain a valid result. Photograph the entire screen, including any nonzero counts or RUN title.


## Reading prefetchmix.gba

The table gives timer intervals in CPU clocks. OFF uses WAITCNT 0014 and ON uses 4014. ARM and THB identify the target instruction set. Before samples the interval immediately before the branch. Head reaches the address after the old ARM pipeline fetch; Ahead4 and Ahead20 skip that head by four and twenty bytes. Each target executes one NOP before reading the timer. Ahead4 0 removes that NOP. History repeats the Ahead4 case after an ARM-to-Thumb transition, two EWRAM loads and a Thumb-to-ARM transition. Inconsistent repeats should be zero.

## Reading ppubus.gba

The two sweeps in each configuration sample all 1,232 clocks at adjacent scanlines with uniform display content. A HBlank IRQ interrupts a NOP stream in IWRAM, then an IWRAM callback waits the selected number of clocks and measures a halfword load. A separate VCOUNT sweep identifies the scanline transition for both visible drawing and VBlank. The E field counts calibration or sampling errors; D counts inconsistent repeats. B gives the IWRAM baseline in clocks, P gives the extra delay for a known EWRAM access and Z shows the calibrated visible/VBlank transition delays measured from callback entry. E0 D0 B6 P2 is the expected control result.

FIRST and LAST are the first and last stalled phase relative to the observed VCOUNT transition, N is the number of stalled phases, MAX is the largest extra delay and MASK describes the four phases 512–515 (bit 0 corresponds to phase 512). CRC32 covers all 1,232 bytes of extra delay for that configuration. RAM, BLANK and VBL are the IWRAM, forced-blank VRAM and VBlank VRAM controls. M3-L, M3-M and M3-H use VRAM addresses 06000000, 06010000 and 06014000. OBJ measures object VRAM with three enabled 64×64 objects; OAM uses the same scene and reads object attribute memory.

The test writes its result to the SRAM save associated with this ROM. The first eight bytes are ASCII `ZPPUBUS1`, followed by four little-endian u16 values (visible transition delay, VBlank transition delay, errors, inconsistent repeats). At offset 16 are fourteen consecutive 1,232-byte arrays in screen order, with one byte of extra wait per phase. FF indicates an invalid sample. The save can recover exact timings even when the displayed summaries and hashes are insufficient.
