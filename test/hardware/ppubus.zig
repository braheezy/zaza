const std = @import("std");
const gba = @import("gba");
const ui = @import("common.zig");

export var header linksection(".gbaheader") = gba.Header.init("PPUBUS", "ZPPB", "00", 0);

const clocks = 1232;
const io = 0x0400_0000;
const Capture = extern struct {
    cycles: u16 = 0xffff,
    value: u16 = 0xffff,
};
extern fn videoSample(address: u32, delay: u32, line: u32, capture: *Capture) void;
extern fn videoSampleIrq() void;

const Case = struct {
    label: []const u8,
    display: u16,
    address: u32,
    bgcnt: u16 = 0,
    vblank: bool = false,
};

const cases = [_]Case{
    .{ .label = "RAM", .display = 0x0403, .address = 0x0300_7000 },
    .{ .label = "BLANK", .display = 0x0483, .address = 0x0600_0000 },
    .{ .label = "VBL", .display = 0x0403, .address = 0x0600_0000, .vblank = true },
    .{ .label = "M0-4", .display = 0x0100, .address = 0x0600_0000 },
    .{ .label = "M0-8", .display = 0x0100, .address = 0x0600_0000, .bgcnt = 0x80 },
    .{ .label = "M2", .display = 0x0402, .address = 0x0600_0000 },
    .{ .label = "M3-L", .display = 0x0403, .address = 0x0600_0000 },
    .{ .label = "M3-M", .display = 0x0403, .address = 0x0601_0000 },
    .{ .label = "M3-H", .display = 0x0403, .address = 0x0601_4000 },
    .{ .label = "M4", .display = 0x0404, .address = 0x0600_0000 },
    .{ .label = "M5", .display = 0x0405, .address = 0x0600_0000 },
    .{ .label = "PAL", .display = 0x0100, .address = 0x0500_0000 },
    .{ .label = "OBJ", .display = 0x1000, .address = 0x0601_0000 },
    .{ .label = "OAM", .display = 0x1000, .address = 0x0700_0000 },
};

var readings: [cases.len][clocks]u8 = undefined;

fn scanline(delay: usize, pass: usize, vblank: bool) u32 {
    // Uniform content on these scanlines, spaced far enough apart to finish
    // an IRQ even at maximum delay. The second pass shifts the line by one.
    const base: usize = if (vblank) 164 else 32;
    const slots: usize = if (vblank) 15 else 16;
    return @intCast(base + (delay % slots) * 4 + pass);
}

fn sample(address: u32, delay: usize, line: u32) Capture {
    var result: Capture = .{};
    videoSample(address, @intCast(delay), line, &result);
    return result;
}

fn calibrate(pass: usize, vblank: bool, errors: *usize) usize {
    var edge: ?usize = null;
    for (0..clocks) |delay| {
        const line = scanline(delay, pass, vblank);
        const observed = sample(io + 6, delay, line);
        if (observed.cycles == 0xffff) errors.* += 1;
        if (observed.value == line + 1) {
            if (edge == null) edge = delay;
        } else if (observed.value != line or edge != null) {
            errors.* += 1;
        }
    }
    if (edge == null or edge == 0) {
        errors.* += 1;
        return 0;
    }
    return edge.?;
}

fn configure(case: Case) void {
    ui.reg(u16, io).* = 0x80;
    ui.reg(u16, io + 8).* = case.bgcnt;
    ui.reg(u16, io + 0xc).* = 0;
    ui.reg(u16, io + 0x10).* = 0;
    ui.reg(u16, io + 0x12).* = 0;
    ui.reg(u16, io + 0x20).* = 0x100;
    ui.reg(u16, io + 0x22).* = 0;
    ui.reg(u16, io + 0x24).* = 0;
    ui.reg(u16, io + 0x26).* = 0x100;
    ui.reg(u32, io + 0x28).* = 0;
    ui.reg(u32, io + 0x2c).* = 0;
    ui.reg(u16, io + 0x50).* = 0;
    ui.reg(u16, io).* = case.display;
    // Let the display enable and affine reference latches settle.
    gba.display.naiveVSync();
    gba.display.naiveVSync();
}

fn text(y: usize, comptime fmt: []const u8, args: anytype) void {
    var buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch unreachable;
    gba.display.getMode3Surface().draw().text(msg, .init(.white), .{
        .x = 3,
        .y = @intCast(y),
        .pad_character_width = 5,
    });
}

fn storeReadings(edge: usize, blank_edge: usize, errors: usize, unstable: usize) void {
    // Byte writes match the save bus width. Keep raw stall counts for a save
    // file comparison if the summary and its CRC are insufficient.
    const save = ui.reg([32 * 1024]u8, 0x0e00_0000);
    const magic = "ZPPUBUS1";
    for (magic, 0..) |byte, i| save.*[i] = byte;
    for ([_]usize{ edge, blank_edge, errors, unstable }, 0..) |value, i| {
        save.*[8 + i * 2] = @truncate(value);
        save.*[9 + i * 2] = @truncate(value >> 8);
    }
    for (&readings, 0..) |*row, index| {
        for (row, 0..) |byte, phase| save.*[16 + index * clocks + phase] = byte;
    }
}

pub export fn main() void {
    ui.start("PPU BUS RUN");
    ui.line(2, "Automatic phase sweep", .{});
    ui.reg(u16, io + 0x84).* = 0;
    ui.reg(u32, 0x0300_7ffc).* = @intFromPtr(&videoSampleIrq);
    // Uniform tile data and three 64x64 objects covering every sampled line.
    ui.reg(u16, io).* = 0x80;
    for (0..0x18000 / 2) |i| ui.reg(u16, 0x0600_0000 + i * 2).* = 0;
    for (0..128) |i| {
        ui.reg(u16, 0x0700_0000 + i * 8).* = if (i < 3) 32 else 0x0200;
        ui.reg(u16, 0x0700_0002 + i * 8).* = if (i < 3) @as(u16, @intCast(i * 64)) | 0xc000 else 0;
        ui.reg(u16, 0x0700_0004 + i * 8).* = 0;
    }

    var errors: usize = 0;
    var unstable: usize = 0;
    configure(cases[0]);
    const edge = calibrate(0, false, &errors);
    if (calibrate(1, false, &errors) != edge) errors += 1;
    const blank_edge = calibrate(0, true, &errors);
    if (calibrate(1, true, &errors) != blank_edge) errors += 1;

    // IWRAM and a no-contention halfword access have the same base cost.
    const baseline = sample(cases[0].address, 0, 32).cycles;
    if (baseline == 0xffff) errors += 1;
    // EWRAM has two extra wait clocks. Verify that the timer interval
    // responds to a known slower access before interpreting zero stalls.
    const slower = sample(0x0200_0000, 0, 32).cycles;
    const positive = slower -| baseline;
    if (positive != 2) errors += 1;
    for (cases, 0..) |case, row| {
        configure(case);
        const origin = if (case.vblank) blank_edge else edge;
        for (0..2) |pass| {
            for (0..clocks) |delay| {
                const observed = sample(case.address, delay, scanline(delay, pass, case.vblank)).cycles;
                const phase = (delay + clocks - origin) % clocks;
                const valid = baseline != 0xffff and observed >= baseline and observed - baseline < 0xff;
                const stall: u8 = if (valid) @intCast(observed - baseline) else 0xff;
                if (!valid) errors += 1;
                if (pass == 0) {
                    readings[row][phase] = stall;
                } else if (readings[row][phase] != stall) {
                    unstable += 1;
                }
            }
        }
    }

    storeReadings(edge, blank_edge, errors, unstable);
    ui.start("PPU BUS DONE");
    gba.display.getMode3Surface().draw().fillRect(0, 0, 240, 160, .black);
    text(0, "DONE E{d} D{d} B{d} P{d} Z{d}/{d}", .{ errors, unstable, baseline, positive, edge, blank_edge });
    text(10, "CASE  FIRST LAST   N  MAX  MASK CRC32", .{});
    for (cases, &readings, 0..) |case, *row, index| {
        var first: usize = 0;
        var last: usize = 0;
        var count: usize = 0;
        var maximum: u8 = 0;
        var mask: u4 = 0;
        for (row, 0..) |stall, phase| {
            if (stall == 0) continue;
            if (count == 0) first = phase;
            last = phase;
            count += 1;
            maximum = @max(maximum, stall);
            if (phase >= 512 and phase < 516) mask |= @as(u4, 1) << @as(u2, @intCast(phase - 512));
        }
        text(20 + index * 10, "{s:<5} {d:>4} {d:>4} {d:>4} {d:>3}    {X} {X:0>8}", .{ case.label, first, last, count, maximum, mask, std.hash.Crc32.hash(row) });
    }
    ui.finish();
}
