const std = @import("std");
const Timers = @This();

pub const base: u32 = 0x0400_0100;
const no_deadline = std.math.maxInt(u64);
const prescalers = [_]u16{ 1, 64, 256, 1024 };
// All channels sample the same free-running ten-bit divider.
divider: u10 = 0,
// Counter values lag by pending_cycles; the deadline is relative to the current cycle.
pending_cycles: u64 = 0,
until_overflow: u64 = no_deadline,
overflowed: u4 = 0,
channels: [4]Timer = @splat(.{}),

pub const Timer = struct {
    reload: u16 = 0,
    counter: u16 = 0,
    control: u8 = 0,
    startup: Startup = .none,
};

const Startup = enum(u8) {
    none = 0,
    load = 1,
    overflow = 2,

    fn clocks(self: Startup) u1 {
        return @intFromBool(self != .none);
    }
};

pub fn contains(address: u32) bool {
    return address >= base and address < base + 16;
}

pub fn read(self: *Timers, comptime T: type, address: u32) T {
    std.debug.assert(contains(address));
    std.debug.assert(address + @sizeOf(T) <= base + 16);
    self.syncCounters();
    var result: T = 0;
    for (0..@sizeOf(T)) |index| {
        const offset = address - base + @as(u32, @intCast(index));
        const timer = self.channels[offset / 4];
        const byte: u8 = switch (offset % 4) {
            0 => @truncate(timer.counter),
            1 => @truncate(timer.counter >> 8),
            2 => timer.control,
            3 => 0,
            else => unreachable,
        };
        result |= @as(T, byte) << @intCast(index * 8);
    }
    return result;
}

pub fn write(self: *Timers, comptime T: type, address: u32, value: T) void {
    std.debug.assert(contains(address));
    std.debug.assert(address + @sizeOf(T) <= base + 16);
    self.syncCounters();
    for (0..@sizeOf(T)) |index| {
        const offset = address - base + @as(u32, @intCast(index));
        const timer = &self.channels[offset / 4];
        const byte: u8 = @truncate(value >> @intCast(index * 8));
        switch (offset % 4) {
            0 => timer.reload = (timer.reload & 0xFF00) | byte,
            1 => timer.reload = (timer.reload & 0x00FF) | (@as(u16, byte) << 8),
            2 => {
                const was_enabled = timer.control & 0x80 != 0;
                timer.control = byte & @as(u8, if (offset / 4 == 0) 0xC3 else 0xC7);
                if (!was_enabled and timer.control & 0x80 != 0) {
                    // A stopped counter at FFFF can overflow on its startup
                    // clock, before the normal loaded counter begins counting.
                    const period = prescalers[timer.control & 3];
                    const startup_edge = (@as(u16, self.divider) + 1) % period == 0;
                    timer.startup = if (timer.counter == 0xffff and timer.control & 4 == 0 and startup_edge) .overflow else .load;
                    timer.counter = timer.reload;
                } else if (timer.control & 0x84 != 0x80 and timer.startup == .overflow) {
                    timer.startup = .load;
                }
            },
            3 => {},
            else => unreachable,
        }
    }
    self.until_overflow = self.nextOverflow();
}

pub fn hasStartupOverflow(self: *const Timers) bool {
    for (self.channels) |timer| {
        if (timer.startup == .overflow) return true;
    }
    return false;
}

pub fn cyclesUntilOverflow(self: *const Timers) u64 {
    return self.until_overflow;
}

/// Find the first overflow that can trigger an IRQ or FIFO DMA.
pub fn cyclesUntilIrqOrFifoRefill(self: *const Timers, quiet_clocks: [2]u8) u64 {
    var earliest: u64 = no_deadline;
    var first: u64 = no_deadline;
    var period: u64 = 0;
    for (self.channels, 0..) |timer, index| {
        if (timer.control & 0x80 == 0) {
            first = no_deadline;
            continue;
        }
        // A startup pulse can change the IRQ, FIFO and cascade deadlines.
        if (timer.startup == .overflow) return 1;
        const reload_ticks = @as(u64, 0x10000) - timer.reload;
        if (timer.control & 4 != 0) {
            // Pending cycles cannot cross an upstream overflow. Count from its next tick.
            if (first == no_deadline) continue;
            first +|= (0xffff - @as(u64, timer.counter)) *| period;
            period *|= reload_ticks;
        } else {
            first = self.cyclesToOverflow(timer) - self.pending_cycles;
            period = reload_ticks * prescalers[timer.control & 3];
        }
        if (timer.control & 0x40 != 0) earliest = @min(earliest, first);
        if (index < quiet_clocks.len and quiet_clocks[index] != std.math.maxInt(u8)) {
            earliest = @min(earliest, first +| period *| quiet_clocks[index]);
        }
    }
    return earliest;
}

fn cyclesToOverflow(self: *const Timers, timer: Timer) u64 {
    return self.cyclesToTicks(timer, @as(u64, 0x10000) - timer.counter);
}

/// Time to the requested tick after sampling a free-running timer's counter.
pub fn cyclesUntilTicks(self: *const Timers, index: u2, ticks: u16) u64 {
    const timer = self.channels[index];
    std.debug.assert(self.pending_cycles == 0);
    std.debug.assert(timer.control & 0x84 == 0x80);
    std.debug.assert(ticks != 0);
    return self.cyclesToTicks(timer, ticks);
}

/// Project a clock-driven counter at a bus beat before any channel can overflow.
pub fn sampleBeforeOverflow(self: *const Timers, index: u2, ahead: u64) struct {
    counter: u16,
    until_tick: u64,
    period: u16,
} {
    const timer = self.channels[index];
    std.debug.assert(timer.control & 0x84 == 0x80);
    std.debug.assert(ahead < self.until_overflow);
    const elapsed = self.pending_cycles + ahead;
    const period = prescalers[timer.control & 3];
    const first = self.cyclesToTicks(timer, 1);
    const ticks = if (elapsed < first) 0 else 1 + (elapsed - first) / period;
    return .{
        .counter = timer.counter + @as(u16, @intCast(ticks)),
        .until_tick = first + ticks * period - elapsed,
        .period = period,
    };
}

inline fn cyclesToTicks(self: *const Timers, timer: Timer, ticks: u64) u64 {
    const period = prescalers[timer.control & 3];
    const startup = timer.startup.clocks();
    const phase = (@as(u16, self.divider) + startup) % period;
    return startup + ticks * period - phase;
}

// Cascade timers only tick when a clock-driven timer overflows.
pub fn nextOverflow(self: *const Timers) u64 {
    var earliest: u64 = std.math.maxInt(u64);
    for (self.channels) |timer| {
        if (timer.control & 0x80 == 0 or timer.control & 4 != 0) continue;
        if (timer.startup == .overflow) return 1;
        earliest = @min(earliest, self.cyclesToOverflow(timer));
    }
    return earliest;
}

// Before an overflow only the divider or the amount of deferred work changes.
pub fn advanceBeforeOverflow(self: *Timers, cycles: u64) void {
    std.debug.assert(cycles < self.until_overflow);
    self.overflowed = 0;
    if (self.until_overflow == no_deadline) {
        self.divider +%= @truncate(cycles);
    } else {
        self.pending_cycles += cycles;
        self.until_overflow -= cycles;
    }
}

pub fn advance(self: *Timers, cycles: u64) u14 {
    if (cycles < self.until_overflow) {
        self.advanceBeforeOverflow(cycles);
        return 0;
    }
    self.overflowed = 0;
    if (self.until_overflow == no_deadline) {
        self.divider +%= @truncate(cycles);
        return 0;
    }
    self.syncCounters();
    const interrupts = self.advanceCounters(cycles);
    self.until_overflow = self.nextOverflow();
    return interrupts;
}

fn syncCounters(self: *Timers) void {
    if (self.pending_cycles == 0) return;
    const interrupts = self.advanceCounters(self.pending_cycles);
    std.debug.assert(interrupts == 0);
    self.pending_cycles = 0;
}

fn advanceCounters(self: *Timers, cycles: u64) u14 {
    const start = self.divider;
    self.divider +%= @truncate(cycles);
    var previous_overflows: u64 = 0;
    var interrupts: u14 = 0;
    for (&self.channels, 0..) |*timer, index| {
        if (timer.control & 0x80 == 0) {
            previous_overflows = 0;
            continue;
        }
        var ticks = previous_overflows;
        previous_overflows = 0;
        if (timer.control & 4 == 0) {
            const period = prescalers[timer.control & 3];
            const startup = timer.startup.clocks();
            const phase = (@as(u16, start) + startup) % period;
            const counting = cycles -| startup;
            if (cycles != 0) {
                if (timer.startup == .overflow and phase == 0) previous_overflows = 1;
                timer.startup = .none;
            }
            ticks = counting / period;
            const remainder = counting % period + phase;
            ticks += remainder / period;
        }
        const until_overflow = @as(u64, 0x10000) - timer.counter;
        if (ticks < until_overflow) {
            timer.counter += @intCast(ticks);
        } else {
            const period = @as(u64, 0x10000) - timer.reload;
            const remaining = ticks - until_overflow;
            previous_overflows += 1 + remaining / period;
            timer.counter = timer.reload + @as(u16, @intCast(remaining % period));
        }
        if (previous_overflows != 0) {
            self.overflowed |= @as(u4, 1) << @intCast(index);
            if (timer.control & 0x40 != 0) interrupts |= @as(u14, 1) << @intCast(3 + index);
        }
    }
    return interrupts;
}

test "timer reload writes do not replace a running counter and overflow cascades" {
    var timers: Timers = .{};
    timers.write(u32, base, 0x00C0_FFFE);
    timers.write(u32, base + 4, 0x00C4_FFFF);
    try std.testing.expectEqual(@as(u14, 0), timers.advance(2));
    timers.write(u16, base, 0xFFFD);
    try std.testing.expectEqual(@as(u16, 0xFFFF), timers.read(u16, base));
    try std.testing.expectEqual(@as(u14, 0x18), timers.advance(1));
    try std.testing.expectEqual(@as(u16, 0xFFFD), timers.read(u16, base));
    try std.testing.expectEqual(@as(u14, 0x18), timers.advance(6));
}

test "RAM poll deadlines distinguish timer IRQs and FIFO clocks" {
    var timers: Timers = .{};
    timers.write(u32, base, 0x00c1_fc00);
    timers.write(u32, base + 4, 0x0080_fc00);
    timers.write(u32, base + 12, 0x0084_0000); // No input from the disabled timer 2.
    _ = timers.advance(100);
    try std.testing.expectEqual(925, timers.cyclesUntilOverflow());
    const unused = std.math.maxInt(u8);
    try std.testing.expectEqual(925 + 15 * 1024, timers.cyclesUntilIrqOrFifoRefill(.{ unused, 15 }));
    try std.testing.expectEqual(65536 - 100, timers.cyclesUntilIrqOrFifoRefill(.{ unused, unused }));
    timers.write(u32, base + 8, 0x0084_fff0); // Now timer 1 also clocks a cascade.
    try std.testing.expectEqual(925 + 15 * 1024, timers.cyclesUntilIrqOrFifoRefill(.{ unused, 15 }));
}

test "cascade deadlines count upstream overflows through multiple stages" {
    var timers: Timers = .{};
    timers.write(u32, base, 0x0080_ff00);
    timers.write(u32, base + 4, 0x0084_fffd);
    timers.write(u32, base + 8, 0x00c4_fffe);
    _ = timers.advance(64);
    const unused = std.math.maxInt(u8);
    const irq = timers.cyclesUntilIrqOrFifoRefill(.{ unused, unused });
    try std.testing.expectEqual(193 + 5 * 256, irq);
    try std.testing.expectEqual(193 + 2 * 256, timers.cyclesUntilIrqOrFifoRefill(.{ unused, 0 }));
    try std.testing.expectEqual(@as(u14, 0), timers.advance(irq - 1));
    try std.testing.expectEqual(@as(u14, 1 << 5), timers.advance(1));
}

test "all timer prescalers retain fractional cycles and disabled timers stop" {
    for ([_]u16{ 1, 64, 256, 1024 }, 0..) |period, select| {
        var timers: Timers = .{};
        timers.write(u8, base + 2, 0x80 | @as(u8, @intCast(select)));
        _ = timers.advance(if (period == 1) 1 else period - 1);
        try std.testing.expectEqual(@as(u16, 0), timers.read(u16, base));
        _ = timers.advance(1);
        try std.testing.expectEqual(@as(u16, 1), timers.read(u16, base));
        timers.write(u8, base + 2, 0);
        _ = timers.advance(1024);
        try std.testing.expectEqual(@as(u16, 1), timers.read(u16, base));
    }
}

test "staggered timer enables share a divider edge across wraparound" {
    var timers: Timers = .{};
    _ = timers.advance(1000);
    timers.write(u32, base, 0x00C1_FFFF); // Divide by 64.
    _ = timers.advance(20);
    timers.write(u32, base + 4, 0x00C3_FFFF); // Divide by 1024.
    try std.testing.expectEqual(@as(u64, 4), timers.cyclesUntilOverflow());
    try std.testing.expectEqual(@as(u14, 0), timers.advance(3));
    try std.testing.expectEqual(@as(u14, 0x18), timers.advance(1));

    // Changing the rate of a running timer also selects an existing divider tap.
    timers.write(u8, base + 2, 0);
    _ = timers.advance(200);
    timers.write(u8, base + 6, 0xC2);
    try std.testing.expectEqual(@as(u64, 56), timers.cyclesUntilOverflow());
    try std.testing.expectEqual(@as(u14, 0x10), timers.advance(56));
}

test "timer control byte masks and restart load the latest reload value" {
    // Timer zero has no cascade input; high control bytes are unused.
    var timers: Timers = .{};
    timers.write(u16, base, 0x1234);
    timers.write(u16, base + 2, 0xFFFF);
    try std.testing.expectEqual(@as(u32, 0x00C3_1234), timers.read(u32, base));
    timers.write(u16, base, 0x5678);
    timers.write(u8, base + 2, 0);
    timers.write(u8, base + 2, 0x80);
    try std.testing.expectEqual(@as(u16, 0x5678), timers.read(u16, base));
}

test "restarting a timer at FFFF delivers a startup overflow without advancing the reload" {
    var timers: Timers = .{};
    timers.write(u32, base, 0x0080_fffd);
    _ = timers.advance(3);
    timers.write(u8, base + 2, 0);
    try std.testing.expectEqual(@as(u16, 0xffff), timers.read(u16, base));
    _ = timers.advance(256);
    timers.write(u32, base + 4, 0x00c4_ffff);
    timers.write(u32, base, 0x00c0_ffdc);
    try std.testing.expectEqual(@as(u64, 1), timers.cyclesUntilOverflow());
    try std.testing.expectEqual(@as(u14, 0x18), timers.advance(1));
    try std.testing.expectEqual(@as(u4, 3), timers.overflowed);
    try std.testing.expectEqual(@as(u16, 0xffdc), timers.read(u16, base));
    try std.testing.expectEqual(@as(u64, 36), timers.cyclesUntilOverflow());
    try std.testing.expectEqual(@as(u14, 0), timers.advance(35));
    try std.testing.expectEqual(@as(u14, 0x18), timers.advance(1));
}

test "timer restart overflow respects the selected divider edge" {
    for ([_]u16{ 62, 63 }) |divider| {
        var timers: Timers = .{ .divider = @intCast(divider) };
        timers.channels[0].counter = 0xffff;
        timers.write(u32, base, 0x00c1_ffdc);
        try std.testing.expectEqual(divider == 63, timers.hasStartupOverflow());
        const irq: u14 = if (divider == 63) 8 else 0;
        try std.testing.expectEqual(irq, timers.advance(1));
        try std.testing.expectEqual(@as(u16, 0xffdc), timers.read(u16, base));
    }
}
