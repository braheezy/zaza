const gba = @import("gba");
const ui = @import("common.zig");

export var header linksection(".gbaheader") = gba.Header.init("FIFOROUTE", "ZFRD", "00", 0);

const io = 0x0400_0000;
const fifo_a = io + 0xa0;
const sentinel = 0xdead_beef;
const words = [4]u32{ 0x1111_1111, 0x2222_2222, 0x3333_3333, 0x4444_4444 };

fn reset() void {
    ui.reg(u16, io + 0x208).* = 0;
    ui.reg(u16, io + 0x200).* = 0;
    ui.reg(u32, io + 0x100).* = 0;
    ui.reg(u32, io + 0x104).* = 0;
    ui.reg(u32, io + 0xc4).* = 0;
    ui.reg(u32, io + 0xd0).* = 0;
    ui.reg(u16, io + 0x202).* = 0x3fff;
    ui.reg(u16, io + 0x84).* = 0x80;
    // Both channels have an output route, but use separate timers.
    ui.reg(u16, io + 0x82).* = 0xda00;
}

fn arm(channel: u32, source: u32, destination: u32) void {
    const base = io + 0xb0 + channel * 12;
    ui.reg(u32, base).* = source;
    ui.reg(u32, base + 4).* = destination;
    // Deliberately request one halfword with an incrementing destination.
    // Direct Sound forces four words and a fixed destination.
    ui.reg(u32, base + 8).* = 0xf200_0001;
}

fn pulse(timer: u32) void {
    const base = io + 0x100 + timer * 4;
    ui.reg(u32, base).* = 0x0080_ff00;
    ui.reg(u16, base).* = 0; // Reload zero, so only one overflow occurs.
    while (ui.reg(u16, base).* >= 0x8000) {}
    // Leave time for DMA arbitration and completion IF to propagate.
    while (ui.reg(u16, base).* < 64) {}
    ui.reg(u16, base + 2).* = 0;
}

const Route = struct {
    fired: bool,
    memory: u8,
};

fn route(timer: u32, channel: u32, destination: u32) Route {
    reset();
    var source align(4) = words;
    var target: [4]u32 align(4) = @splat(sentinel);
    arm(channel, @intFromPtr(&source), if (destination == 2) @intFromPtr(&target) else fifo_a + destination * 4);
    pulse(timer);
    const irq = @as(u16, 1) << @intCast(8 + channel);
    const fired = ui.reg(u16, io + 0x202).* & irq != 0;
    const observed: *volatile [4]u32 = &target;
    var memory: u8 = '-';
    if (destination == 2) {
        memory = '?';
        if (observed[0] == sentinel and observed[1] == sentinel and observed[2] == sentinel and observed[3] == sentinel) {
            memory = 'N';
        } else if (observed[0] == words[3] and observed[1] == sentinel and observed[2] == sentinel and observed[3] == sentinel) {
            memory = 'F';
        } else if (observed[0] == words[0] and observed[1] == words[1] and observed[2] == words[2] and observed[3] == words[3]) {
            memory = 'I';
        }
    }
    reset();
    return .{ .fired = fired, .memory = memory };
}

fn waitForRefill() u8 {
    var source align(4) = words;
    arm(1, @intFromPtr(&source), fifo_a);
    var tick: u8 = 1;
    while (tick <= 40) : (tick += 1) {
        pulse(0);
        if (ui.reg(u16, io + 0x202).* & 0x0200 != 0) break;
    }
    reset();
    return tick;
}

fn refill(comptime T: type, count: usize) u8 {
    reset();
    // Test the high lanes for narrow accesses. Timing can be observed using IF alone.
    for (0..count) |_| ui.reg(T, fifo_a + 4 - @sizeOf(T)).* = 0;
    return waitForRefill();
}

fn outputStage(overflow: bool) u8 {
    reset();
    ui.reg(u32, fifo_a).* = 0;
    pulse(0); // Load the output stage and play its first byte.
    if (overflow) {
        for (0..8) |_| ui.reg(u32, fifo_a).* = 0;
    } else {
        ui.reg(u16, io + 0x82).* = 0xda00;
    }
    for (0..4) |_| ui.reg(u32, fifo_a).* = 0;
    // A retained output word delays the first refill by three overflows.
    return waitForRefill();
}

pub export fn main() void {
    ui.start("FIFO ROUTE RUN");
    var observations: [4][3]Route = undefined;
    for (0..2) |timer| {
        for (1..3) |channel| {
            for (0..3) |destination| {
                observations[timer * 2 + channel - 1][destination] = route(@intCast(timer), @intCast(channel), @intCast(destination));
            }
        }
    }
    const counts = [_]usize{ 0, 3, 4, 7, 8 };
    var refills: [3][counts.len]u8 = undefined;
    for (counts, 0..) |count, i| {
        refills[0][i] = refill(u32, count);
        refills[1][i] = refill(u16, count);
        refills[2][i] = refill(u8, count);
    }
    const overflow = outputStage(true);
    const cleared = outputStage(false);

    ui.start("FIFO ROUTE DONE");
    ui.line(0, "FIFO ROUTE DONE O{d} R{d}", .{ overflow, cleared });
    ui.line(1, "T DMA   A   B  RAM", .{});
    for (observations, 0..) |row, i| {
        ui.line(@intCast(i + 2), "{c}  {d}    {d}   {d}  {d}{c}", .{
            if (i < 2) @as(u8, 'A') else 'B',
            i % 2 + 1,
            @intFromBool(row[0].fired),
            @intFromBool(row[1].fired),
            @intFromBool(row[2].fired),
            row[2].memory,
        });
    }
    ui.line(6, "WRITES    0   3   4   7   8", .{});
    for (refills, [_]u8{ 32, 16, 8 }, 0..) |row, width, i| {
        ui.line(@intCast(7 + i), "{d:>2}-BIT {d:>4}{d:>4}{d:>4}{d:>4}{d:>4}", .{ width, row[0], row[1], row[2], row[3], row[4] });
    }
    ui.finish();
}
