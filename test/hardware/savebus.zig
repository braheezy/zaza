const gba = @import("gba");
const ui = @import("common.zig");
export var header linksection(".gbaheader") = gba.Header.init("SAVEBUS", "ZSBE", "00", 0);

extern fn read8(timer: usize, address: usize) u32;
extern fn read16(timer: usize, address: usize) u32;
extern fn read32(timer: usize, address: usize) u32;

const timer = 0x04000100;
const base = 0x0e000000;
const wait = ui.reg(u16, 0x04000204);
const keys = ui.reg(u16, 0x04000130);
const byte = ui.reg(u8, base);
const mirror = ui.reg(u8, base + 0x8000);

fn measure(comptime sample: anytype) u16 {
    ui.reg(u32, timer).* = 0x00800000;
    const cycles: u16 = @truncate(sample(timer, base));
    ui.reg(u16, timer + 2).* = 0;
    return cycles;
}

pub export fn main() void {
    ui.start("SAVE BUS 1   SRAM");
    ui.line(1, "16 reads / CPU cycles", .{});
    ui.line(2, "WAIT    8b   16b   32b", .{});
    const original = wait.*;
    for ([_]u16{ 4, 3, 2, 8 }, 0..) |delay, i| {
        wait.* = (original & 0xfffc) | @as(u16, @intCast(i));
        const b = measure(read8);
        const h = measure(read16);
        const w = measure(read32);
        wait.* = original;
        ui.line(@intCast(3 + i), "  {d}   {d:>4}  {d:>4}  {d:>4}", .{ delay, b, h, w });
    }
    ui.line(7, "Read only. Optional write:", .{});
    ui.line(8, "Hold L + R + A for 2 sec", .{});
    ui.line(9, "Use a spare save only", .{});
    const chord = 0x301;
    while (keys.* & chord != chord) gba.display.naiveVSync();
    var held: u8 = 0;
    while (held < 120) {
        gba.display.naiveVSync();
        held = if (keys.* & chord == 0) held + 1 else 0;
    }

    // Use the longest save wait. Choose a marker distinct from both
    // initial values, so an unrelated byte cannot look like a mirror.
    wait.* = original | 3;
    const old = byte.*;
    const high = mirror.*;
    const marker: u8 = if (old != 0x5a and high != 0x5a) 0x5a else if (old != 0xa5 and high != 0xa5) 0xa5 else 0x3c;
    byte.* = marker;
    const low = byte.*;
    const other = mirror.*;
    const half = ui.reg(u16, base).*;
    const word = ui.reg(u32, base).*;
    byte.* = old;
    const restored = byte.* == old and mirror.* == high;
    wait.* = original;

    ui.start("SAVE BUS 1   BYTE TEST");
    ui.line(1, "              0000  8000", .{});
    ui.line(2, "Before          {X:0>2}    {X:0>2}", .{ old, high });
    ui.line(3, "Write {X:0>2}        {X:0>2}    {X:0>2}", .{ marker, low, other });
    ui.line(4, "Read16  {X:0>4}", .{half});
    ui.line(5, "Read32  {X:0>8}", .{word});
    ui.line(7, "{s}", .{if (low != marker) "Write not observed" else if (other == marker) "32K mirror observed" else "No 32K mirror"});
    ui.line(9, "{s}", .{if (restored) "Original bytes verified" else "RESTORE CHECK FAILED"});
    ui.finish();
}
