const gba = @import("gba");
const ui = @import("common.zig");
export var header linksection(".gbaheader") = gba.Header.init("TILEBUS", "ZTLE", "00", 0);
pub export fn main() void {
    ui.reg(u16, 0x4000000).* = 0x80;
    ui.reg(u16, 0x5000000).* = 0;
    ui.reg(u16, 0x5000002).* = 0x1f;
    ui.reg(u16, 0x5000004).* = 0x7fe0;
    for (0..8) |i| {
        ui.reg(u32, 0x600c000 + i * 4).* = 0x11110011;
        ui.reg(u32, 0x600c020 + i * 4).* = if (i % 2 == 0) 0x22222222 else 0;
    }
    // BG1 has priority. Swap the patterns fetched immediately around it.
    for (0..3) |layer| {
        ui.reg(u16, 0x4000008 + layer * 2).* = @intCast(12 + (layer << 8) + @as(usize, @intFromBool(layer != 1)));
        ui.reg(u32, 0x4000010 + layer * 4).* = 0;
        for (0..1024) |i| {
            const lower: u16 = @intFromBool(i / 32 >= 10);
            const tile: u16 = switch (layer) {
                0 => lower,
                1 => if (i % 32 < 5) 0 else if (i % 32 >= 25) 1 else 512,
                else => 1 - lower,
            };
            ui.reg(u16, 0x6000000 + layer * 2048 + i * 2).* = tile | (if (layer == 1) @as(u16, 0) else 0x1000);
        }
    }
    ui.reg(u16, 0x5000022).* = 0;
    ui.reg(u16, 0x5000024).* = 0;
    ui.reg(u16, 0x4000000).* = 0x700;
    ui.finish();
}
