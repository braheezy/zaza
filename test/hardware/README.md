# GBA hardware probes

Run `sh test/hardware/build.sh` with Zig 0.17.0 and the sibling ziggba checkout. The build places `fifoedge.gba`, `fiforoute.gba`, `fifostate.gba`, `haltphase.gba`, `intrwaitrace.gba`, `irqdma.gba`, `prefetchblock.gba`, `prefetchmix.gba`, `ppubus.gba`, `savebus.gba`, `sweep.gba` and `wakefifo.gba` in `test/hardware/zig-out/pending/`. Use the checklist to decide which builds need a console run. The save bus timing and byte captures, FIFO edge table, and eight-row VBlank capture are complete. Keep the sweep available for follow-up on reserved Thumb branches.

The December 28 console sessions captured `irqdma.gba`, `prefetchmix.gba`, `wakefifo.gba`, revised `ppubus.gba`, `fifostate.gba`, `haltphase.gba` and `fiforoute.gba`. All seven captures are recorded in the checklist. The reconstructed PPU wait arrays match all fourteen photographed CRCs; the raw `ppubus` SRAM file remains an optional independent check if available.

The December 29 console session captured `prefetchblock.gba` and `intrwaitrace.gba`. All 14 block-transfer readings and all 192 IntrWait retry classifications plus both elapsed controls match Zaza and NanoBoyAdvance with zero inconsistent repeats.

For reproduction, `sh test/hardware/build.sh --archive` builds the full collection in `zig-out` with clang and includes the local sm64-gba benchmark when available. The table is a reference for interpreting captures. [Hardware checklist](../../agents/hardware-verification.md)

| ROM | Action and Zaza comparison |
| --- | --- |
| irqdma | [Hardware capture](irqdma.jpg) selected the paused CPU IRQ synchronizer model across all 120 cells. [Predicted readings](../../agents/hardware-verification.md#phase-controlled-dma-and-irq-probe) |
| prefetchmix | [Hardware capture](prefetchmix.jpg) matches all 24 readings after the initial-halfword restart correction. [Predicted readings](../../agents/hardware-verification.md#mixed-width-prefetch-probe) |
| prefetchblock | [Hardware capture](prefetchblock.jpg) matches all 14 Zaza and NanoBoyAdvance readings. [Observed readings](../../agents/hardware-verification.md#thumb-block-transfer-probe) |
| intrwaitrace | [Hardware capture](intrwaitrace.jpg) matches all 192 retry classifications and both elapsed controls in Zaza with emibios. [Comparison](../../agents/hardware-verification.md#bios-intrwait-lost-wake-probe) |
| ppubus | [Hardware capture](ppubus.jpg) establishes the contention phase ranges and CRCs for fourteen configurations. [Observed readings](../../agents/hardware-verification.md#video-memory-contention-probe) |
| wakefifo | [Hardware capture](wakefifo.jpg) confirms the preceding-trial FIFO difference and constrains HALT/DMA wake timing. [Predicted readings](../../agents/hardware-verification.md#halt-wake-and-fifo-history-probe) |
| haltphase | [Hardware capture](haltphase.jpg) verifies delayed completion IF and the two-clock timer-wake release overlap. [Observed readings](../../agents/hardware-verification.md#halt-restart-and-dma-completion-irq-timing) |
| fifostate | [Hardware capture](fifostate.jpg) isolates the preceding timer disable boundary independently of DMA history and FIFO reset. All twelve rows match after modeling the timer restart overflow. [Observed readings](../../agents/hardware-verification.md#fifo-request-history-controls) |
| fiforoute | [Hardware capture](fiforoute.jpg) confirms fixed DMA routing, narrow-write occupancy, and overflow/reset behavior. [Observed readings](../../agents/hardware-verification.md#direct-sound-dma-routing-and-overflow-controls) |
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

## Reading prefetchblock.gba

Each cell gives the timer interval in CPU clocks for 64 iterations. OFF uses WAITCNT 0014 and ON uses 4014. BASE is a four-instruction loop without memory transfers. COPY ROM loads one word from Game Pak ROM with LDMIA and stores it to IWRAM with STMIA. LDM ROM and STM RAM isolate one transfer each. COPY RAM uses an IWRAM source and destination. PUSH/POP transfers five stack words in each direction. IWRAM CODE repeats COPY ROM using instructions located in IWRAM. Inconsistent repeats should be zero.

The completed table is also available in EWRAM, beginning with the ASCII magic `PBLK`, followed by fourteen little-endian u32 timings in screen order and the inconsistent-repeat count as a final u32.

## Reading intrwaitrace.gba

Each row shows 24 consecutive programmed target-timer delays starting at the decimal phase on the left. A dot means IntrWait returned after the first target IRQ. X means it slept until the second target IRQ, which is scheduled 2048 clocks later. A question mark means an invalid IRQ count or timer sample. D counts inconsistent repeats and E counts invalid trials. The T0 and T191 values are elapsed Timer 2 clocks at return for phases zero and 191.

The completed EWRAM data begins with ASCII `IWRC`, followed by the little-endian u32 inconsistent and invalid counts. Each of the 192 records contains four u32 values in order (non-target IRQ count, target IRQ count, elapsed Timer 2 clocks, first target's saved IRQ link address).

## Reading ppubus.gba

The two sweeps in each configuration sample all 1,232 clocks at adjacent scanlines with uniform display content. A HBlank IRQ interrupts a NOP stream in IWRAM, then an IWRAM callback waits the selected number of clocks and measures a halfword load. A separate VCOUNT sweep identifies the scanline transition for both visible drawing and VBlank. The E field counts calibration or sampling errors; D counts inconsistent repeats. B gives the IWRAM baseline in clocks, P gives the extra delay for a known EWRAM access and Z shows the calibrated visible/VBlank transition delays measured from callback entry. E0 D0 B6 P2 is the expected control result.

FIRST and LAST are the first and last stalled phase relative to the observed VCOUNT transition, N is the number of stalled phases, MAX is the largest extra delay and MASK describes the four phases 512–515 (bit 0 corresponds to phase 512). CRC32 covers all 1,232 bytes of extra delay for that configuration. RAM, BLANK and VBL are the IWRAM, forced-blank VRAM and VBlank VRAM controls. M3-L, M3-M and M3-H use VRAM addresses 06000000, 06010000 and 06014000. OBJ measures object VRAM with three enabled 64×64 objects; OAM uses the same scene and reads object attribute memory.

The revised test writes completed rows to its SRAM save as the measurement progresses. The first eight bytes are ASCII `ZPPUBUS2`, followed by five little-endian u16 values (visible transition delay, VBlank transition delay, errors, inconsistent repeats, completed rows). At offset 18 are fourteen consecutive 1,232-byte arrays in screen order, with one byte of extra wait per phase. FF indicates an invalid sample; a VBlank transition value of FFFF indicates unavailable calibration. The original build uses magic `ZPPUBUS1` with four header values and arrays beginning at offset 16. The save can recover exact timings even when the displayed summaries and hashes are insufficient.

## Reading wakefifo.gba

The top table measures BIOS Halt with IME disabled. HALT T is the programmed number of clocks until Timer 0 overflow. FIRST and LAST are the signed Timer 0 values sampled by the first and last reads of a 32-halfword HBlank DMA. Negative values precede overflow. END is the first Timer 0 reading following the return from Halt; EXTRA is END minus BASE (the no-DMA timer-only return measurement). For the DMA row, an IRQ on DMA completion wakes the CPU and a later timer overflow provides a fallback. EXTRA is END minus LAST for this row. Comparing END minus LAST with the timer-only BASE cancels a constant BIOS return overhead when DMA spans the wake event. E counts invalid samples, unexpected control results or inconsistent phase alignment.

The bottom table reports elapsed clocks from the original `fifo.s` LDM trial across eight successive Timer 1 phases. PH gives the constant offset between the requested phase and the timer reading just before the original routine. C21, C22 and C23 use a clean sound setup at timer delays 21, 22 and 23. A22 and L21 use delay 22 after ADD22 and LDM21 respectively. SEQ runs the original sweep's trial sequence through ADD22, then measures LDM22. Each cell repeats three times. D counts cells with differing outcomes and `**` marks such a cell. Photograph all rows and the title, including nonzero diagnostic counts.


## Reading haltphase.gba

BASE gives the minimum and maximum timer-only HALT return readings for each sweep. LST is the last Timer 0 sample during HBlank DMA, measured relative to overflow. The 32L/32H and 8L/8H rows give the minimum and maximum additional clocks beyond the corresponding timer-only control for 32- and 8-halfword transfers. A dot indicates a phase that was never sampled. Each phase is collected from three countdown sweeps and grouped by actual Timer 0 readings.

DMA TAIL gives the difference between the last DMA sample and the first timer access following a DMA-completion IRQ wake, for both transfer lengths. The DMA IF rows use simultaneous HBlank requests. DMA0 transfers 1, 8 or 32 halfwords and DMA1 samples IF six times. OFF and ON show the DMA0 completion bit with IRQ generation disabled and enabled respectively. GAP is the distance from the last DMA0 timer sample to the first DMA1 timer sample in a separate timing control. E counts invalid timer, transfer or interrupt samples.

## Reading fiforoute.gba

T selects the timer driving FIFO A or B. DMA selects the armed channel (1 or 2). The A, B and RAM columns give the DMA completion IF bit for each destination. The RAM result includes a memory check. N means all four destination words retained their initial value, F means the final source word reached the fixed destination, I means all four source words were written to consecutive addresses, and ? indicates a different result.

WRITES contains the number of preceding FIFO register writes at each width. Each value in the three rows is the timer overflow number on which the first completion IRQ is observed. A value of 41 indicates a timeout after 40 overflows. O and R at the top give the first refill overflow number after overflowing the queue or explicitly resetting it while a word is playing, then adding four words. A value of 5 indicates the remaining three samples in the output word delayed the refill, and 2 indicates the output word was cleared.

## Reading fifostate.gba

PRE is the preceding timed trial's elapsed clocks and PF is its interrupt-flag mask after DMA is disabled. A mask value of 1 means Timer 0 overflow, 2 means DMA1 completed and 4 means DMA2 completed. TM0A and TM0B give the signed Timer 0 counter at the original first and last checkpoints with the target DMA disabled. Negative readings precede overflow. BOTH is the normal LDM22 interval with both FIFO DMA channels enabled, TF is the target's IRQ-flag mask from a corresponding IRQ-enabled trial, and A and B are the intervals with just DMA1 or DMA2 enabled respectively. E counts differences between the timed target with and without IRQ generation enabled, and D counts inconsistent repeated rows.

CLEAN starts with a sound master reset. RESET pulses the FIFO reset without a timer, ENABLE enables and disables the FIFO DMA channels without a timer, and A22-T runs the previous ADD22 with DMA disabled. A21, A22, A23, A12 and L21 run their named preceding trials. MASTER power-cycles sound after ADD22, NO RST skips the target FIFO reset, and WAIT inserts a 256-clock IWRAM NOP sequence after ADD22. The target is LDM22 in every row.
