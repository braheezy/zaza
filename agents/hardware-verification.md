# Hardware verification checklist

Only request a console run when an unresolved hardware question affects an implementation decision. Reuse captures, batch cases in one ROM and skip demos and repeat runs unless they resolve a specific ambiguity.

For each result, record the console model, exact ROM build, and observed output. A published hardware capture can also settle an item if it exercises the same case.

- [x] **Save bus read timing (REQ-046).** The [original GBA photo](../test/hardware/savebus.jpg) from 2026-12-25 matches Zaza on all 12 measurements for `savebus.gba` (SHA-256 `abc2d06ebc2f27bf6a0eb816fdec787ad07958e2d0eeee2ec2b29bf8fa974402`) in the read-only test. The [WAITCNT settings](https://rust-console.github.io/gbatek-gbaonly/#4000204h---waitcnt---waitstate-control-rw) select 4, 3, 2 and 8 wait cycles. Both report 115, 99, 83 and 179 total cycles respectively for 16 loads from IWRAM code at each access width, including measurement overhead. All three widths took the same time.
- [ ] **Save bus mirroring and wide reads.** Optional, only with a disposable 32 KiB SRAM save. Release all buttons, then hold L + R + A for two seconds. The ROM temporarily writes one byte at 0E000000, samples 0E008000 and wider loads, restores the original byte and verifies both addresses. Photograph the second screen. Zaza mirrors the byte at +32 KiB and repeats it across all lanes. A flashcart may implement different mapping. This test does not establish retail Flash or EEPROM behavior.

- [x] **DMA source address mode 3.** The USA/Europe release of Kelly Slater's Pro Surfer (`SHA-1 73328bfd274d1ec77c9a67351c026e22f09eeff5`) uses this reserved mode for a VBlank DMA3 ROM read in both the attract demo and Championship. With emibios, stock Zaza panicked at frame 1,481 without input and at frame 2,235 on the Championship route. On 2026-12-22 an original GBA with EZ-Flash Air ran the immediate DMA3 halfword probe without input ([hardware photo](../test/hardware/dma.jpg), `dma.gba` SHA-256 `8c0767291e18dfb3abc040b293fc98e5f9528a237cd2f5d42e01eb3e3730ed22`). IWRAM mode 0 returned `1234 ABCD` and modes 2 and 3 both returned `1234 1234`. Cartridge ROM returned `1234 ABCD` in all three modes. Zaza previously incremented IWRAM in mode 3. VBlank and word transfers use the same rule by inference. [GBATEK](https://mgba-emu.github.io/gbatek/#gba-dma-transfer-channels) · [mGBA implementation](https://github.com/mgba-emu/mgba/blob/feeea8f5c/src/gba/dma.c) · [Local replay](replays/kelly-slater-championship.input)

- [ ] **Reserved Thumb branch (`0xDExx`).** Zaza previously took the signed PC-relative branch and preserved CPSR, matching the NanoBoyAdvance-generated SingleStep vectors. On 2026-12-22 the original GBA with EZ-Flash Air showed [only the header](../test/hardware/branch.jpg) for `branch.gba` (SHA-256 `4d192eccc02567d1164f542f4c68e4413817aad701afac52f113bbd241bbb1bb`). No path or flags were visible. On the same console, [control.gba](../test/hardware/control.jpg) (SHA-256 `96493e7b44b3ac5054fa81dfbf9a95a78c86a67825797ca06e41e0a1e28e3fb3`) used ordinary Thumb B (`0xE001`) to the same target. All eight rows showed JUMP with NZCV preserved (0, 1, 2, 4, 8, 5, A, F), matching Zaza. The [trace run](../test/hardware/trace.jpg) on the same console (`trace.gba` SHA-256 `b146275c55ff3317b278f988624028d24ca2ecd49377856a73b35edc0730886f`) showed E001 JUMP, LR_und 00000000, SPSR_und 00000010. DE01 at 080002F2 showed EARLY, LR_und 080002F4 matching the expected return address, SPSR_und 000000FF (Thumb System mode with IRQ and FIQ masked). This confirms undefined instruction entry and resumption at 080002F0, two bytes before DE01, for NZCV zero. After the decode fix, Zaza with emibios matched both paths and all displayed register values. Other offsets and flag combinations remain open. [Vector provenance](../test/CPU-TEST-RESOURCES.md)
- [x] **Text-background open bus in ziggba’s tileDemo.** Zaza models a shared halfword latch for text fetches. The original demo looked correct on the console. The three-layer probe matched Zaza in both halves. See the capture below.
- [x] **SM64 benchmark frame hits.** The same 1,228-frame tour reported 100.0% on hardware and 99.7% in Zaza. Exact hits and adaptive quality are absent from the results screen.
- [x] **STOP wake.** The original GBA woke successfully in the SDK stopWake example on 2026-12-22.
- [x] **Held-key IRQ retrigger.** With A held, keypad IF remained clear immediately after acknowledgement and 30 frames later. The [same run](../test/hardware/keys.jpg) showed IF clear after STOP wake.
- [ ] **VCOUNT reads at VBlank IRQ entry.** Bad Apple polls line 160 before doing enough video DMA in its IRQ handler to outlast VBlank. Run the [Thumb polling probe](../test/vblank-poll/probe.S) on a GBA and photograph the eight result rows. Each row starts polling on line 159 with a different delay. Read the 16 bits left to right, white for one. The first byte is the last VCOUNT read and the second is the byte offset of the instruction that resumes after IRQ, relative to the polling load. Record the BIOS and boot path alongside the ROM hash. Zaza currently uses mGBA’s seven-cycle delay for VBlank IRQ delivery. Individual probe trials still disagree; exact hardware timing remains open.

  To build the probe from the repository root, supply a local bootable GBA cartridge for its standard header logo. These commands use Clang with ARM support and Zig.

  ```sh
  clang --target=armv4t-none-eabi -DHEADER_ROM='"test/roms/first.gba"' -c test/vblank-poll/probe.S -o /tmp/vblank-poll.o
  zig objcopy -O binary -j .text /tmp/vblank-poll.o /tmp/vblank-poll.gba
  ```

- [x] **Stereo FIFO DMA measurement (REQ-040, REQ-019).** The [phase sweep](../test/hardware/fifo.jpg) below covers the register-only and multi-word cases. The current replay matches 53 of 54 cycle counts. Use this capture for the remaining LDM boundary. No repeat console run is needed.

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

The [regression test](../src/core/machine.zig) runs the Thumb sequences with timed and batched execution. It permits the known phase 22 difference. At that phase Zaza grants the refill before the timer data read. The GBA reads the counter first. Changing the delay globally would also move the ADD cutoff and the six-phase LDM overlap window, which already match.

### FIFO phase 22 follow-up

- [ ] **One new console capture.** Run `test/hardware/zig-out/pending/fifoedge.gba` (SHA-256 `41e38bb54b0f2022fba2e7201b177cd087c49cbd220e78f50df8538e62ba012c`). No input is needed. Photograph all nine rows once the last row appears. Column 0 disables DMA. Other columns vary Timer 0 overflow by one clock at a time.

In Zaza the request becomes eligible at phase + 9 relative to the first timer read. For the original LDM, phases 21, 22 and 23 land at clocks 30, 31 and 32. Clock 31 is the boundary between the fetch and data access of the final LDRH. The original ADD case at phase 12 has the same tie at clock 21, yet the photo shows a stall there. A uniform tie-breaking change would move the error to ADD.

The [new probe](../test/hardware/fifoedge.zig) reuses the [original assembly](../test/hardware/fifo.s) for rows 1–2. ADD16 subtracts ten from the nonzero phase to compensate for its shorter duration. Zaza gives `22 80 80 80 80 22 22` for ADD16 and `32 90 90 90 90 32 32` for each remaining row. Compare column 22 across the [matched sequences](../test/hardware/fifoedge.s).

- ADD26 B and LDM4 B have equal baseline durations and aligned branch targets. LDM4 B+2 changes the target's halfword alignment.
- ADD29 and LDM4 ADD3 replace the three-clock branch with three register operations.
- LDM3 ADD6 and ADD6 LDM3 move the last memory access six clocks while holding the total duration fixed. Both end with a branch.

## Original GBA with EZ-Flash Air, 2026-12-22

The hashes identify the local builds prepared for this session.

- [fifo.gba](../test/hardware/fifo.jpg) — Phase 0 gave ADD/LDM 22/32. ADD took 80 cycles at phases 1–12 and 22 at 13–26. LDM took 90 at 1–11, 89 at 12–17, 90 at 18–21 and 32 at 22–26. Before bus arbitration, Zaza dropped to baseline at 15 and 25 respectively and missed the 89-cycle interval. See [timed instructions](../test/hardware/fifo.s). SHA-256 `0d9b1bab0921bba3d5892ab58e9338623c8507db5105d3672193e0505cf4b2f5`.
- [sm64bench.gba](../test/hardware/sm64bench.jpg) — BENCH DONE, 1,228 frames, 100.0% at 30 FPS. SHA-256 `e4430508f8a21dcbdf7f5f9e81aeaca1c6a518f7bb3b24726a5d083151b20107`.
- [tiles.gba](../test/hardware/tiles.jpg) — Red vertical stripes in the upper center and cyan horizontal stripes in the lower center match Zaza, including the side controls. SHA-256 `5e2b6ed8fbfca5a41014d9e0b898f082ec9a62bc04ade78ea5f1eebf3cdfde56`.
- [vblank.gba](../test/hardware/vblank.jpg) — Seven readable words from top to bottom are A004 A002 A004 9F00 9F00 9F06 A002. The first visible line is below the top edge. Leave trial numbers unassigned. Zaza showed A002 A004 A002 A002 9F00 9F00 9F00 9F06. The final visible A002 follows 9F06 on hardware. SHA-256 `975468f8375743ea4a1f973d856111e2cb4e20265302be38208fae58548a71ac`.
- [keys.gba](../test/hardware/keys.jpg) — Original release-A-to-sleep build, SHA-256 `c0a2055b29b1d7b457a7e993b6ff65bb6ecc29d3ade8c90c729c785b1802058d`. IF read `0000` after ACK, after 30 frames held and on wake with L + R + Select. Zaza previously reported `1000` on wake with IME disabled.
