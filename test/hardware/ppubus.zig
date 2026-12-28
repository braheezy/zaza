const std = @import("std");
const gba = @import("gba");
const ui = @import("common.zig");

export var header linksection(".gbaheader") = gba.Header.init("PPUBUS2", "ZPP2", "00", 0);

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

fn scanline(pass: usize, vblank: bool) u32 {
    // Select the next eligible uniform line with time for ROM-side setup.
    // If a trial ran long, skip a slot instead of waiting for a whole frame.
    const base: u32 = @as(u32, if (vblank) 164 else 32) + @as(u32, @intCast(pass));
    const end: u32 = if (vblank) 221 else 93;
    const current = @as(u32, ui.reg(u16, io + 6).*);
    const earliest = current + 2;
    if (earliest <= base or earliest > end) return base;
    const next = base + (earliest - base + 3) / 4 * 4;
    return if (next <= end) next else base;
}

fn sample(address: u32, delay: usize, line: u32) Capture {
    var result: Capture = .{};
    videoSample(address, @intCast(delay), line, &result);
    return result;
}

fn calibrate(pass: usize, vblank: bool, errors: *usize) ?usize {
    var edge: ?usize = null;
    var missed: usize = 0;
    for (0..clocks) |delay| {
        const line = scanline(pass, vblank);
        const observed = sample(io + 6, delay, line);
        if (observed.cycles == 0xffff) {
            errors.* += 1;
            missed += 1;
            if (missed >= 3) return null;
            continue;
        }
        if (observed.value == line + 1) {
            if (edge == null) edge = delay;
        } else if (observed.value != line or edge != null) {
            errors.* += 1;
        }
    }
    if (edge == null or edge == 0) {
        errors.* += 1;
        return null;
    }
    return edge;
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

// Keep completed measurements recoverable if the probe is stopped before DONE.
fn storeHeader(edge: usize, blank_edge: usize, errors: usize, unstable: usize, completed: usize) void {
    const save = ui.reg([32 * 1024]u8, 0x0e00_0000);
    const magic = "ZPPUBUS2";
    for (magic, 0..) |byte, i| save.*[i] = byte;
    for ([_]usize{ edge, blank_edge, errors, unstable, completed }, 0..) |value, i| {
        save.*[8 + i * 2] = @truncate(value);
        save.*[9 + i * 2] = @truncate(value >> 8);
    }
}

fn storeRow(index: usize) void {
    const save = ui.reg([32 * 1024]u8, 0x0e00_0000);
    for (&readings[index], 0..) |byte, phase| save.*[18 + index * clocks + phase] = byte;
}

fn progress(comptime fmt: []const u8, args: anytype) void {
    var buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch unreachable;
    ui.reg(u16, io).* = 0x80;
    const draw = gba.display.getMode3Surface().draw();
    draw.fill(.white);
    draw.text("PPU BUS 2", .init(.black), .{ .x = 12, .y = 30 });
    draw.text(msg, .init(.black), .{ .x = 12, .y = 55 });
    draw.text("Wait for DONE", .init(.black), .{ .x = 12, .y = 80 });
    gba.display.ctrl.* = .initMode3(.{});
    for (0..30) |_| gba.display.naiveVSync();
    ui.reg(u16, io).* = 0x80;
    // Restore uniform data before selecting the measured video mode.
    draw.fill(.black);
}

fn failed(message: []const u8, errors: usize) noreturn {
    ui.start("PPU BUS ERROR");
    ui.line(2, "{s}", .{message});
    ui.line(4, "Errors {d}", .{errors});
    ui.finish();
}

pub export fn main() void {
    ui.reg(u16, io + 0x208).* = 0;
    progress("Starting automatic sweep", .{});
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
    progress("1/4 Visible IRQ check", .{});
    configure(cases[0]);
    // IWRAM and a no-contention halfword access have the same base cost.
    const baseline = sample(cases[0].address, 0, scanline(0, false)).cycles;
    const slower = sample(0x0200_0000, 0, scanline(0, false)).cycles;
    const positive = slower -| baseline;
    if (baseline == 0xffff or slower == 0xffff or positive != 2) {
        failed("Timer or IRQ control", errors + 1);
    }
    const edge = calibrate(0, false, &errors) orelse failed("Visible calibration", errors);
    progress("2/4 Visible repeat", .{});
    configure(cases[0]);
    if (calibrate(1, false, &errors) != edge) errors += 1;
    progress("3/4 VBlank calibration", .{});
    configure(cases[0]);
    const blank_edge = calibrate(0, true, &errors);
    progress("4/4 VBlank repeat", .{});
    configure(cases[0]);
    if (blank_edge != null and calibrate(1, true, &errors) != blank_edge) errors += 1;
    storeHeader(edge, blank_edge orelse 0xffff, errors, unstable, 0);

    for (cases, 0..) |case, row| {
        progress("Case {d}/{d} {s}", .{ row + 1, cases.len, case.label });
        configure(case);
        const origin = if (case.vblank) blank_edge orelse {
            // Preserve the other measurements if a VBlank IRQ is unavailable.
            readings[row] = @splat(0xff);
            storeRow(row);
            storeHeader(edge, 0xffff, errors, unstable, row + 1);
            continue;
        } else edge;
        for (0..2) |pass| {
            for (0..clocks) |delay| {
                const observed = sample(case.address, delay, scanline(pass, case.vblank)).cycles;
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
        storeRow(row);
        storeHeader(edge, blank_edge orelse 0xffff, errors, unstable, row + 1);
    }

    ui.start("PPU BUS DONE");
    gba.display.getMode3Surface().draw().fillRect(0, 0, 240, 160, .black);
    text(0, "DONE E{d} D{d} B{d} P{d} Z{d}/{d}", .{ errors, unstable, baseline, positive, edge, blank_edge orelse 0xffff });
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
