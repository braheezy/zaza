# GBA hardware probes

From Zaza's root run `sh test/hardware/build.sh` with Zig 0.17.0, clang and the sibling ziggba checkout. The script builds five probes and two SDK examples, assembles the existing VBlank probe and includes the local sm64-gba benchmark when available.

Copy the .gba files in zig-out to microSD. Keep SHA256SUMS with the photos. Use Write to NOR Clean and Direct Boot. Record console model, boot path, cart firmware and any hangs or resets in the [checklist](../../agents/hardware-verification.md). Photograph the entire screen. These comparison values came from Zaza with its default BIOS.

| ROM | Action and Zaza comparison |
| --- | --- |
| dma | Immediate DMA3, two halfwords. RAM modes 2 and 3 repeat 1234. RAM mode 0 and all ROM rows give 1234 ABCD. |
| branch | Each row seeds NZCV as one hex digit. All eight DE01 cases jump and preserve the digit. |
| keys | Hold A until Held appears. Release to sleep. Hold L and R for a second then add Select. Record any early wake. Zaza shows 0000 twice then 1000. |
| stopWake | Original SDK control. Tap A, hold L and R, then add Select. Look for Awake. |
| tiles | Photograph the middle 160 pixels and side controls. BG1 requests tile 512 from block 3. BG0 and BG2 swap patterns halfway down. Zaza shows red vertical stripes above cyan horizontal stripes. |
| tileDemo | Original SDK scene. Photograph the full background including the corners. |
| fifo | PH 0 disables DMA. PH 1–26 set timer 0 to overflow after 13 + PH ticks, then change the reload to zero. Timer 1 measures the Thumb sequences in fifo.s. Zaza ADD drops from 80 to 22 at 15 and LDM from 90 to 32 at 25. Repeat after reboot to check stability. |
| vblank | Capture all eight binary rows. The checklist explains the two bytes per row. |
| sm64bench | Wait for BENCH DONE. Zaza displayed 1200 frames and 99.7% at 30 FPS. |
