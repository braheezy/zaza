const std = @import("std");
const gba = @import("gba");
const ui = @import("common.zig");

export var header linksection(".gbaheader") = gba.Header.init("WAKEFIFO", "ZWHF", "00", 0);

const io = 0x0400_0000;
const source = 0x0202_0000;
const sample_count = 32;
const missing: u16 = 0xffff;
const timer_irq = 1 << 3;
const dma_irq = 1 << 8;

const Capture = extern struct {
    returned_at: u16 = missing,
    flags: u16 = 0,
};

const WakeObservation = struct {
    first: i16,
    last: i16,
    returned: i16,
    tail: i16,
    valid: bool,
};

extern fn haltTrial(start: u32, control: u32, capture: *Capture) void;
extern fn measure(timer: usize, start: u32, address: usize, multi: u32) u32;
extern fn measurePhase(timer: usize, start: u32, address: usize, multi: u32, phase: u32) u32;

fn wake(ticks: u16, enable_dma: bool, dma_wake: bool) WakeObservation {
    ui.reg(u16, io + 0x208).* = 0;
    ui.reg(u32, io + 0x100).* = 0;
    ui.reg(u32, io + 0xb8).* = 0;
    ui.reg(u16, io + 0x202).* = 0x3fff;
    ui.reg(u16, io + 0x200).* = timer_irq | if (dma_wake) @as(u16, dma_irq) else 0;

    var samples: [sample_count]u16 align(4) = @splat(missing);
    var capture: Capture = .{};
    ui.reg(u32, io + 0xb0).* = io + 0x100;
    ui.reg(u32, io + 0xb4).* = @intFromPtr(&samples);
    const control: u32 = if (enable_dma) (if (dma_wake) @as(u32, 0xe100_0000) else 0xa100_0000) | sample_count else 0;
    const start = 0x00c0_0000 | (0x10000 - @as(u32, ticks));
    haltTrial(start, control, &capture);
    ui.reg(u16, io + 0x202).* = 0x3fff;

    var valid = capture.flags & (if (dma_wake) @as(u16, dma_irq) else timer_irq) != 0 and capture.returned_at != missing;
    const observed: *volatile [sample_count]u16 = &samples;
    const first = observed[0];
    const last = observed[sample_count - 1];
    if (enable_dma) {
        for (0..sample_count) |i| {
            if (observed[i] != first +% @as(u16, @intCast(i * 2))) valid = false;
        }
    }
    return .{
        .first = @bitCast(first),
        .last = @bitCast(last),
        .returned = @bitCast(capture.returned_at),
        .tail = @bitCast(capture.returned_at -% last),
        .valid = valid,
    };
}

const History = enum { clean, add22, ldm21, original };
const FifoCase = struct {
    label: []const u8,
    delay: u32,
    history: History = .clean,
};

const fifo_cases = [_]FifoCase{
    .{ .label = "C21", .delay = 21 },
    .{ .label = "C22", .delay = 22 },
    .{ .label = "C23", .delay = 23 },
    .{ .label = "A22", .delay = 22, .history = .add22 },
    .{ .label = "L21", .delay = 22, .history = .ldm21 },
    .{ .label = "SEQ", .delay = 22, .history = .original },
};

fn fifoTrial(delay: u32, multi: bool, phase: ?u32) u32 {
    ui.reg(u16, io + 0x82).* = 0x9a00;
    for (0..2) |i| {
        const base = io + 0xbc + i * 12;
        ui.reg(u32, base).* = source;
        ui.reg(u32, base + 4).* = io + 0xa0 + i * 4;
        if (delay != 0) ui.reg(u32, base + 8).* = 0xb640_0004;
    }
    const start = 0x810000 - 13 - delay;
    const elapsed = if (phase) |p|
        measurePhase(io + 0x100, start, source, @intFromBool(multi), p)
    else
        measure(io + 0x100, start, source, @intFromBool(multi));
    ui.reg(u16, io + 0xc6).* = 0;
    ui.reg(u16, io + 0xd2).* = 0;
    return elapsed;
}

fn fifoHistory(history: History) void {
    ui.reg(u32, io + 0x100).* = 0;
    ui.reg(u16, io + 0x84).* = 0;
    ui.reg(u16, io + 0x84).* = 0x80;
    switch (history) {
        .clean => {},
        .add22 => _ = fifoTrial(22, false, null),
        .ldm21 => _ = fifoTrial(21, true, null),
        .original => {
            // Same trial order as fifo.gba through ADD phase 22, without
            // drawing between groups. The final LDM is tested separately.
            for (0..5) |row| {
                for (0..3) |column| {
                    const delay: u32 = @intCast(row + column * 9);
                    _ = fifoTrial(delay, false, null);
                    if (delay != 22) _ = fifoTrial(delay, true, null);
                }
            }
        },
    }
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

pub export fn main() void {
    ui.start("WAKE FIFO RUN");
    ui.reg(u16, io + 0x84).* = 0;
    const baseline = wake(1000, false, false);
    var errors: usize = @intFromBool(!baseline.valid);
    const ticks = [_]u16{ 960, 985, 1000, 1020, 1040, 1080 };
    var observations: [ticks.len]WakeObservation = undefined;
    for (ticks, 0..) |tick, i| {
        const control = wake(tick, false, false);
        if (!control.valid or control.returned != baseline.returned) errors += 1;
        observations[i] = wake(tick, true, false);
        if (!observations[i].valid) errors += 1;
    }
    const dma = wake(2048, true, true);
    if (!dma.valid) errors += 1;
    ui.reg(u16, io + 0x200).* = 0;

    ui.reg([256]u32, source).* = @splat(0);
    ui.reg(u32, io + 0x104).* = 0x800000;
    var intervals: [fifo_cases.len][8]u16 = undefined;
    var unstable: usize = 0;
    var phase_offset: ?u3 = null;
    for (fifo_cases, 0..) |case, row| {
        for (0..8) |phase| {
            for (0..3) |repeat| {
                fifoHistory(case.history);
                const result = fifoTrial(case.delay, true, @intCast(phase));
                const elapsed: u16 = @truncate(result);
                const offset: u3 = @as(u3, @truncate(result >> 16)) -% @as(u3, @intCast(phase));
                if (phase_offset == null) phase_offset = offset;
                if (offset != phase_offset.?) errors += 1;
                if (repeat == 0) {
                    intervals[row][phase] = elapsed;
                } else if (intervals[row][phase] != elapsed and intervals[row][phase] != missing) {
                    unstable += 1;
                    intervals[row][phase] = missing;
                }
            }
        }
    }
    ui.reg(u16, io + 0x84).* = 0;
    ui.reg(u32, io + 0x104).* = 0;

    ui.start("WAKE FIFO DONE");
    gba.display.getMode3Surface().draw().fillRect(0, 0, 240, 160, .black);
    text(0, "DONE E{d} D{d} BASE {d} PH +{d}", .{ errors, unstable, baseline.returned, phase_offset orelse 0 });
    text(10, "HALT T  FIRST  LAST   END EXTRA", .{});
    for (ticks, observations, 0..) |tick, observed, row| {
        text(20 + row * 10, "{d:>6} {d:>6} {d:>5} {d:>5} {d:>5}", .{ tick, observed.first, observed.last, observed.returned, observed.returned - baseline.returned });
    }
    text(80, "   DMA {d:>6} {d:>5} {d:>5} {d:>5}", .{ dma.first, dma.last, dma.returned, dma.tail });
    text(90, "FIFO  0   1   2   3   4   5   6   7", .{});
    for (fifo_cases, intervals, 0..) |case, row, i| {
        var buf: [64]u8 = undefined;
        var stream = std.Io.Writer.fixed(&buf);
        stream.print("{s:<4}", .{case.label}) catch unreachable;
        for (row) |value| {
            if (value == missing) {
                stream.writeAll("  **") catch unreachable;
            } else {
                stream.print("{d:>4}", .{value}) catch unreachable;
            }
        }
        text(100 + i * 10, "{s}", .{stream.buffered()});
    }
    ui.finish();
}
