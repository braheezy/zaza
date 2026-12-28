const std = @import("std");
const gba = @import("gba");
const ui = @import("common.zig");

export var header linksection(".gbaheader") = gba.Header.init("FIFOSTATE", "ZFSH", "00", 0);

const io = 0x0400_0000;
const source = 0x0202_0000;
const timer = io + 0x100;

extern fn measure(timer_address: usize, start: u32, address: usize, multi: u32) u32;
extern fn fifoWait() void;
extern var measureMultiStartRead: u16;
extern var measureEndRead: u16;
extern var measureReturnDelta: u16;

const History = enum {
    clean,
    reset_only,
    enable_only,
    add_no_dma,
    add21,
    add22,
    add23,
    add12,
    ldm21,
    add22_master,
    add22_no_reset,
    add22_wait,
};

const Case = struct {
    label: []const u8,
    history: History,
};

const cases = [_]Case{
    .{ .label = "CLEAN", .history = .clean },
    .{ .label = "RESET", .history = .reset_only },
    .{ .label = "ENABLE", .history = .enable_only },
    .{ .label = "A22-T", .history = .add_no_dma },
    .{ .label = "A21", .history = .add21 },
    .{ .label = "A22", .history = .add22 },
    .{ .label = "A23", .history = .add23 },
    .{ .label = "A12", .history = .add12 },
    .{ .label = "L21", .history = .ldm21 },
    .{ .label = "MASTER", .history = .add22_master },
    .{ .label = "NO RST", .history = .add22_no_reset },
    .{ .label = "WAIT", .history = .add22_wait },
};

const Result = struct {
    elapsed: u16,
    flags: u3,
};

const Row = struct {
    prior: Result,
    first: i16,
    last: i16,
    both: u16,
    target: Result,
    a: u16,
    b: u16,
};

fn stopDma() void {
    ui.reg(u16, io + 0xc6).* = 0;
    ui.reg(u16, io + 0xd2).* = 0;
}

fn setupDma(channels: u2, irq: bool) void {
    for (0..2) |i| {
        const base = io + 0xbc + i * 12;
        ui.reg(u32, base).* = source;
        ui.reg(u32, base + 4).* = io + 0xa0 + i * 4;
        if (channels & (@as(u2, 1) << @as(u1, @intCast(i))) != 0) {
            ui.reg(u32, base + 8).* = if (irq) 0xf640_0004 else 0xb640_0004;
        }
    }
}

fn flags() u3 {
    const observed = ui.reg(u16, io + 0x202).*;
    return @as(u3, @truncate(observed >> 3 & 1)) | @as(u3, @truncate(observed >> 8 & 6));
}

fn trial(delay: u32, multi: bool, channels: u2, irq: bool, reset: bool) Result {
    if (reset) ui.reg(u16, io + 0x82).* = 0x9a00;
    setupDma(channels, irq);
    const start = (if (irq) @as(u32, 0xc10000) else 0x810000) - 13 - delay;
    const elapsed: u16 = @truncate(measure(timer, start, source, @intFromBool(multi)));
    stopDma();
    return .{ .elapsed = elapsed, .flags = if (irq) flags() else 0 };
}

fn resetMaster() void {
    ui.reg(u16, io + 0x84).* = 0;
    ui.reg(u16, io + 0x84).* = 0x80;
}

fn prepare(history: History, irq: bool) Result {
    stopDma();
    ui.reg(u32, timer).* = 0;
    ui.reg(u16, io + 0x202).* = 0x3fff;
    resetMaster();
    switch (history) {
        .clean => {},
        .reset_only => ui.reg(u16, io + 0x82).* = 0x9a00,
        .enable_only => {
            ui.reg(u16, io + 0x82).* = 0x9a00;
            setupDma(3, irq);
            fifoWait();
            stopDma();
        },
        .add_no_dma => return trial(22, false, 0, irq, true),
        .add21 => return trial(21, false, 3, irq, true),
        .add22, .add22_no_reset => return trial(22, false, 3, irq, true),
        .add23 => return trial(23, false, 3, irq, true),
        .add12 => return trial(12, false, 3, irq, true),
        .ldm21 => return trial(21, true, 3, irq, true),
        .add22_master => {
            const prior = trial(22, false, 3, irq, true);
            resetMaster();
            return prior;
        },
        .add22_wait => {
            const prior = trial(22, false, 3, irq, true);
            fifoWait();
            return prior;
        },
    }
    return .{ .elapsed = 0, .flags = if (irq) flags() else 0 };
}

// Read Timer 0 at either of the original Timer 1 checkpoints. The two
// changed instructions retain the IWRAM layout and all instruction costs.
fn counter(history: History, early: bool) i16 {
    _ = prepare(history, false);
    const load: *volatile u16 = if (early) &measureMultiStartRead else &measureEndRead;
    const result: *volatile u16 = &measureReturnDelta;
    const old_load = load.*;
    const old_result = result.*;
    load.* = if (early) 0x8801 else 0x8802; // LDRH r1/r2,[r0]
    result.* = if (early) 0x1c08 else 0x1c10; // ADDS r0,r1/r2,#0
    defer {
        load.* = old_load;
        result.* = old_result;
    }
    return @bitCast(trial(22, true, 0, false, history != .add22_no_reset).elapsed);
}

fn target(history: History, channels: u2, irq: bool) Result {
    _ = prepare(history, false);
    if (irq) ui.reg(u16, io + 0x202).* = 0x3fff;
    return trial(22, true, channels, irq, history != .add22_no_reset);
}

fn observe(history: History) Row {
    return .{
        .prior = prepare(history, true),
        .first = counter(history, true),
        .last = counter(history, false),
        .both = target(history, 3, false).elapsed,
        .target = target(history, 3, true),
        .a = target(history, 1, false).elapsed,
        .b = target(history, 2, false).elapsed,
    };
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
    ui.start("FIFO STATE RUN");
    ui.reg(u16, io + 0x200).* = 0;
    ui.reg([256]u32, source).* = @splat(0);
    ui.reg(u32, timer + 4).* = 0x0080_0000;
    if (@as(*volatile u16, &measureMultiStartRead).* != 0x8881 or
        @as(*volatile u16, &measureEndRead).* != 0x8882 or
        @as(*volatile u16, &measureReturnDelta).* != 0x1a50)
    {
        ui.line(2, "Instruction check failed", .{});
        ui.finish();
    }

    var rows: [cases.len]Row = undefined;
    var errors: usize = 0;
    var unstable: usize = 0;
    for (cases, 0..) |case, index| {
        for (0..3) |repeat| {
            const row = observe(case.history);
            if (row.both != row.target.elapsed) errors += 1;
            if (repeat == 0) {
                rows[index] = row;
            } else if (!std.meta.eql(rows[index], row)) {
                unstable += 1;
            }
        }
    }
    stopDma();
    ui.reg(u32, timer + 4).* = 0;
    ui.reg(u16, io + 0x84).* = 0;
    ui.start("FIFO STATE DONE");
    gba.display.getMode3Surface().draw().fillRect(0, 0, 240, 160, .black);
    text(0, "FIFO STATE DONE E{d} D{d}", .{ errors, unstable });
    text(10, "CASE    PRE PF  TM0A  TM0B BOTH TF   A   B", .{});
    for (cases, rows, 0..) |case, row, index| {
        text(20 + index * 10, "{s:<7} {d:>3} {X} {d:>5} {d:>5} {d:>4}  {X} {d:>3} {d:>3}", .{
            case.label, row.prior.elapsed, row.prior.flags, row.first, row.last, row.both, row.target.flags, row.a, row.b,
        });
    }
    text(145, "IF bits 1=T 2=A 4=B", .{});
    ui.finish();
}
