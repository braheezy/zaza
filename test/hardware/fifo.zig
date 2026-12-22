const gba = @import("gba");
const ui = @import("common.zig");
export var header linksection(".gbaheader") = gba.Header.init("STEREODMA", "ZFIE", "00", 0);
extern fn measure(timer: usize, start: u32, source: usize, multi: u32) u32;
fn trial(delay: u32, multi: u32) u16 {
    const source = 0x2020000;
    ui.reg(u16, 0x4000082).* = 0x9a00;
    for (0..2) |i| {
        const base = 0x40000bc + i * 12;
        ui.reg(u32, base).* = source;
        ui.reg(u32, base + 4).* = 0x40000a0 + i * 4;
        if (delay != 0) ui.reg(u32, base + 8).* = 0xb6400004;
    }
    const elapsed = measure(0x4000100, 0x810000 - 13 - delay, source, multi);
    ui.reg(u16, 0x40000c6).* = 0;
    ui.reg(u16, 0x40000d2).* = 0;
    return @truncate(elapsed);
}
pub export fn main() void {
    ui.start("PH ADD LDM   PH ADD LDM   PH ADD LDM");
    ui.reg([256]u32, 0x2020000).* = @splat(0);
    ui.reg(u16, 0x4000084).* = 0x80;
    ui.reg(u32, 0x4000104).* = 0x800000;
    for (0..9) |i| {
        const d: u32 = @intCast(i);
        ui.line(@intCast(i + 1), "{d:2} {d:3} {d:3}   {d:2} {d:3} {d:3}   {d:2} {d:3} {d:3}", .{
            d,      trial(d, 0),      trial(d, 1),
            d + 9,  trial(d + 9, 0),  trial(d + 9, 1),
            d + 18, trial(d + 18, 0), trial(d + 18, 1),
        });
    }
    ui.finish();
}
