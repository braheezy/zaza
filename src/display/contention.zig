const timing = @import("../core/timing.zig");
const Registers = @import("registers.zig");

/// Determine whether the background fetchers occupy their 16-bit VRAM port
/// on this scanline clock. The first and last fetches include the display
/// pipeline's lead-in and tail; HBlank status alone is insufficient.
pub fn backgroundBusy(control: u16, enabled: u4, registers: *const Registers, phase: u64) bool {
    if (control & 0x80 != 0 or enabled == 0) return false;
    const frame = phase % timing.cycles_per_frame;
    if (frame >= timing.vblank_start) return false;
    const cycle = frame % timing.cycles_per_line;
    const mode: u3 = @truncate(control);
    switch (mode) {
        0, 1 => {
            const layer: u2 = @truncate(cycle);
            const text_layers: u4 = if (mode == 0) 0b1111 else 0b0011;
            if (enabled & text_layers & (@as(u4, 1) << layer) != 0 and textBusy(registers, layer, cycle)) return true;
            if (mode == 1 and enabled & 4 != 0) return affineBusy(2, cycle);
        },
        2 => {
            // BG3 consumes phases 0/1, and BG2 consumes phases 2/3.
            const layer: u2 = if (cycle & 2 != 0) 2 else 3;
            if (enabled & (@as(u4, 1) << layer) != 0) return affineBusy(layer, cycle);
        },
        3...5 => return enabled & 4 != 0 and cycle >= 35 and cycle <= 1003 and cycle & 3 == 3,
        else => {},
    }
    return false;
}

fn textBusy(registers: *const Registers, layer: u2, cycle: u64) bool {
    const bg: u32 = layer;
    const scroll = registers.stored(0x0400_0010 + bg * 4) & 7;
    const first = 32 - @as(u64, scroll) * 4 + bg;
    if (cycle < first) return false;
    const delta = cycle - first;
    const tile = delta / 32;
    const slot = delta % 32;
    if (tile > 31 or (tile == 31 and scroll <= 4)) return false;
    // Fine scroll can require one more tile. At scroll five the first three
    // layers fetch its map entry only, before ending the line.
    if (tile == 31 and scroll == 5 and layer < 3) return slot == 0;
    const eight_bit = registers.stored(0x0400_0008 + bg * 2) & 0x80 != 0;
    return switch (slot) {
        0, 4, 20 => true,
        12, 28 => eight_bit,
        else => false,
    };
}

fn affineBusy(layer: u2, cycle: u64) bool {
    const first: u64 = if (layer == 2) 34 else 32;
    if (cycle < first) return false;
    const delta = cycle - first;
    // 244 tile-map reads, 243 corresponding pixel reads.
    return switch (delta & 3) {
        0 => delta <= 243 * 4,
        1 => delta <= 242 * 4 + 1,
        else => false,
    };
}

/// Indexed modes always need a primary palette lookup (even for backdrop).
/// Direct-color bitmaps can also select an indexed sprite or backdrop; those
/// pixel-dependent lookups and the second lookup for alpha blending require
/// the compositor's selection at the relevant clock.
pub fn indexedPaletteBusy(control: u16, enabled: u4, phase: u64) bool {
    if (control & 0x80 != 0) return false;
    const frame = phase % timing.cycles_per_frame;
    if (frame >= timing.vblank_start) return false;
    const mode: u3 = @truncate(control);
    const indexed = mode <= 2 or mode == 4 or (mode == 3 or mode == 5) and enabled & 4 == 0;
    const cycle = frame % timing.cycles_per_line;
    return indexed and cycle >= 47 and cycle <= 1003 and cycle & 3 == 3;
}
