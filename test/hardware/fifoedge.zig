const std = @import("std");
const gba = @import("gba");
const ui = @import("common.zig");
export var header linksection(".gbaheader") = gba.Header.init("FIFOEDGE", "ZFED", "00", 0);
extern fn measure(timer: usize, start: u32, source: usize, multi: u32) u32;
extern fn addBranch(timer: usize, start: u32, source: usize) u32;
extern fn loadBranch(timer: usize, start: u32, source: usize) u32;
extern fn loadOffset(timer: usize, start: u32, source: usize) u32;
extern fn addStraight(timer: usize, start: u32, source: usize) u32;
extern fn loadStraight(timer: usize, start: u32, source: usize) u32;
extern fn loadEarly(timer: usize, start: u32, source: usize) u32;
extern fn loadLate(timer: usize, start: u32, source: usize) u32;

const Case = enum { short, multi, add, load, offset, straight, linear, early, late };

fn trial(phase: u32, case: Case) u16 {
    // The original ADD loop is ten clocks shorter. Shift its timer by
    // the same amount so the final read races the same request.
    const delay = if (case == .short and phase != 0) phase - 10 else phase;
    const source = 0x2020000;
    ui.reg(u16, 0x4000082).* = 0x9a00;
    for (0..2) |i| {
        const base = 0x40000bc + i * 12;
        ui.reg(u32, base).* = source;
        ui.reg(u32, base + 4).* = 0x40000a0 + i * 4;
        if (delay != 0) ui.reg(u32, base + 8).* = 0xb6400004;
    }
    const timer = 0x4000100;
    const start = 0x810000 - 13 - delay;
    const elapsed = switch (case) {
        .short, .multi => measure(timer, start, source, @intFromBool(case == .multi)),
        .add => addBranch(timer, start, source),
        .load => loadBranch(timer, start, source),
        .offset => loadOffset(timer, start, source),
        .straight => addStraight(timer, start, source),
        .linear => loadStraight(timer, start, source),
        .early => loadEarly(timer, start, source),
        .late => loadLate(timer, start, source),
    };
    ui.reg(u16, 0x40000c6).* = 0;
    ui.reg(u16, 0x40000d2).* = 0;
    return @truncate(elapsed);
}

fn cell(row: usize, column: usize, value: u16) void {
    var buf: [5]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d:2}", .{value}) catch unreachable;
    gba.display.getMode3Surface().draw().text(text, .init(.white), .{
        .x = @intCast(79 + column * 23),
        .y = @intCast(4 + row * 15),
    });
}

pub export fn main() void {
    ui.start("FIFO EDGE");
    const phases = [_]u16{ 0, 19, 20, 21, 22, 23, 24 };
    for (phases, 0..) |phase, column| cell(0, column, phase);
    ui.reg([256]u32, 0x2020000).* = @splat(0);
    ui.reg(u16, 0x4000084).* = 0x80;
    ui.reg(u32, 0x4000104).* = 0x800000;
    const names = [_][]const u8{
        "ADD16 -10", "LDM4 ORIG", "ADD26 B  ", "LDM4 B   ", "LDM4 B+2 ",
        "ADD29    ", "LDM4 ADD3", "LDM3 ADD6", "ADD6 LDM3",
    };
    for (names, 0..) |name, i| {
        const case: Case = @fromBackingInt(@intCast(i));
        ui.line(@intCast(i + 1), "{s}", .{name});
        for (phases, 0..) |phase, column| cell(i + 1, column, trial(phase, case));
    }
    ui.finish();
}
