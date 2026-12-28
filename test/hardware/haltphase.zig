const std = @import("std");
const gba = @import("gba");
const ui = @import("common.zig");

export var header linksection(".gbaheader") = gba.Header.init("HALTPHASE", "ZHLP", "00", 0);

const io = 0x0400_0000;
const timer_irq = 1 << 3;
const dma_irq = 1 << 8;
const missing: u16 = 0xffff;
const first_phase = -4;
const last_phase = 8;
const phase_count = last_phase - first_phase + 1;
const flag_count = 6;

const Capture = extern struct {
    returned_at: u16 = missing,
    flags: u16 = 0,
};

extern fn haltTrial(start: u32, control: u32, capture: *Capture) void;

const Wake = struct {
    returned: i16,
    last: i16,
    valid: bool,
};

fn reset() void {
    ui.reg(u16, io + 0x208).* = 0;
    ui.reg(u16, io + 0x200).* = 0;
    ui.reg(u32, io + 0x100).* = 0;
    ui.reg(u32, io + 0xb8).* = 0;
    ui.reg(u32, io + 0xc4).* = 0;
    ui.reg(u16, io + 0x202).* = 0x3fff;
}

fn wake(ticks: u16, count: u16, completion_irq: bool) Wake {
    reset();
    ui.reg(u16, io + 0x200).* = timer_irq | if (completion_irq) @as(u16, dma_irq) else 0;
    var capture: Capture = .{};
    var samples: [32]u16 align(4) = @splat(missing);
    ui.reg(u32, io + 0xb0).* = io + 0x100;
    ui.reg(u32, io + 0xb4).* = @intFromPtr(&samples);
    const control: u32 = if (count == 0) 0 else (if (completion_irq) @as(u32, 0xe100_0000) else 0xa100_0000) | count;
    haltTrial(0x00c0_0000 | (0x10000 - @as(u32, ticks)), control, &capture);
    const observed: *volatile [32]u16 = &samples;
    const last = if (count == 0) 0 else observed[count - 1];
    var valid = capture.returned_at != missing and capture.flags & (if (completion_irq) @as(u16, dma_irq) else timer_irq) != 0;
    for (0..count) |i| {
        if (observed[i] != observed[0] +% @as(u16, @intCast(i * 2))) valid = false;
    }
    reset();
    return .{ .returned = @bitCast(capture.returned_at), .last = @bitCast(last), .valid = valid };
}

const Phase = struct {
    minimum: i16 = std.math.maxInt(i16),
    maximum: i16 = std.math.minInt(i16),

    fn record(self: *Phase, value: i16) void {
        self.minimum = @min(self.minimum, value);
        self.maximum = @max(self.maximum, value);
    }
};

const Sweep = struct {
    phases: [phase_count]Phase = @splat(.{}),
    baseline: Phase = .{},
    errors: usize = 0,
};

fn sweep(count: u16, center: u16) Sweep {
    var result: Sweep = .{};
    // Polling can shift the actual DMA phase. Bin by the final timer sample,
    // using the timer-only control at the same programmed countdown.
    for (0..3) |_| {
        for (center - 18..center + 19) |ticks| {
            const control = wake(@intCast(ticks), 0, false);
            const observed = wake(@intCast(ticks), count, false);
            if (!control.valid or !observed.valid) {
                result.errors += 1;
                continue;
            }
            result.baseline.record(control.returned);
            if (observed.last >= first_phase and observed.last <= last_phase) {
                const slot: usize = @intCast(observed.last - first_phase);
                result.phases[slot].record(observed.returned - control.returned);
            }
        }
    }
    return result;
}

const FlagTrial = struct {
    bits: [flag_count]u8,
    gap: u16,
    valid: bool,
};

fn flagTrial(count: u16, completion_irq: bool, read_timer: bool) FlagTrial {
    reset();
    var first: [32]u16 align(4) = @splat(missing);
    var second: [flag_count]u16 align(4) = @splat(missing);
    ui.reg(u32, io + 0xb0).* = io + 0x100;
    ui.reg(u32, io + 0xb4).* = @intFromPtr(&first);
    ui.reg(u32, io + 0xbc).* = if (read_timer) io + 0x100 else io + 0x202;
    ui.reg(u32, io + 0xc0).* = @intFromPtr(&second);
    // Both channels request the same HBlank. DMA1 samples immediately after
    // DMA0 completes, without a CPU instruction or BIOS return between them.
    while (ui.reg(u16, io + 6).* == 80) {}
    while (ui.reg(u16, io + 6).* != 80) {}
    ui.reg(u32, io + 0x100).* = 0x0080_0000;
    ui.reg(u32, io + 0xc4).* = 0xa100_0000 | flag_count;
    ui.reg(u32, io + 0xb8).* = (if (completion_irq) @as(u32, 0xe100_0000) else 0xa100_0000) | count;
    while (ui.reg(u16, io + 0xc6).* & 0x8000 != 0 and ui.reg(u16, io + 6).* < 82) {}
    const observed_first: *volatile [32]u16 = &first;
    const observed_second: *volatile [flag_count]u16 = &second;
    var valid = ui.reg(u16, io + 0xc6).* & 0x8000 == 0 and
        (ui.reg(u16, io + 0x202).* & dma_irq != 0) == completion_irq;
    for (0..count) |i| {
        if (observed_first[i] == missing or observed_first[i] != observed_first[0] +% @as(u16, @intCast(i * 2))) valid = false;
    }
    var bits: [flag_count]u8 = undefined;
    for (&bits, 0..) |*bit, i| {
        const value = observed_second[i];
        if (value == missing or (read_timer and value != observed_second[0] +% @as(u16, @intCast(i * 2)))) valid = false;
        bit.* = if (value & dma_irq != 0) '1' else '0';
    }
    const gap = observed_second[0] -% observed_first[count - 1];
    reset();
    return .{ .bits = bits, .gap = gap, .valid = valid };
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

fn drawSweep(y: usize, count: u16, result: Sweep, maximum: bool) void {
    var buf: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    writer.print("{d:>2}{c}", .{ count, if (maximum) @as(u8, 'H') else 'L' }) catch unreachable;
    for (result.phases) |phase| {
        if (phase.minimum > phase.maximum) {
            writer.writeAll("  .") catch unreachable;
        } else {
            writer.print("{d:>3}", .{if (maximum) phase.maximum else phase.minimum}) catch unreachable;
        }
    }
    text(y, "{s}", .{writer.buffered()});
}

pub export fn main() void {
    ui.start("HALT PHASE 32");
    ui.reg(u16, io + 0x84).* = 0;
    const long = sweep(32, 1063);
    ui.start("HALT PHASE 8");
    const short = sweep(8, 1015);
    ui.start("HALT PHASE IRQ");
    const dma_long = wake(2048, 32, true);
    const dma_short = wake(2048, 8, true);
    var errors = long.errors + short.errors + @intFromBool(!dma_long.valid) + @intFromBool(!dma_short.valid);

    ui.start("HALT PHASE DONE");
    text(13, "BASE 32 {d}-{d}  8 {d}-{d}", .{ long.baseline.minimum, long.baseline.maximum, short.baseline.minimum, short.baseline.maximum });
    text(25, "LST -4 -3 -2 -1  0  1  2  3  4  5  6  7  8", .{});
    drawSweep(35, 32, long, false);
    drawSweep(45, 32, long, true);
    drawSweep(55, 8, short, false);
    drawSweep(65, 8, short, true);
    text(77, "DMA TAIL 32 {d}  8 {d}", .{ dma_long.returned - dma_long.last, dma_short.returned - dma_short.last });
    text(89, "DMA IF    OFF     ON     GAP", .{});
    for ([_]u16{ 1, 8, 32 }, 0..) |count, row| {
        const off = flagTrial(count, false, false);
        const on = flagTrial(count, true, false);
        const timer = flagTrial(count, true, true);
        errors += @as(usize, @intFromBool(!off.valid)) + @intFromBool(!on.valid) + @intFromBool(!timer.valid);
        text(101 + row * 12, "{d:>3}     {s}  {s}   {d}", .{ count, &off.bits, &on.bits, timer.gap });
    }
    text(140, "E{d}  L=MIN H=MAX .=MISSING", .{errors});
    ui.finish();
}
