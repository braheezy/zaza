const std = @import("std");

pub const Access = enum { nonsequential, sequential };

pub const cycles_per_line = 1232;
pub const lines_per_frame = 228;
pub const cycles_per_frame = cycles_per_line * lines_per_frame;
pub const bg_enable_latch = 40;
pub const first_pixel_merge = 46;
pub const cycles_per_pixel = 4;
pub const hblank_start = 1007;
pub const vblank_start = cycles_per_line * 160;
pub const vblank_end = cycles_per_line * 227;

pub fn multiplyCycles(multiplier: u32, allow_ones: bool) u8 {
    // ARM7 exits once the unprocessed high bytes are all zero or sign fill.
    const signed_fill = if (allow_ones and multiplier >> 31 != 0) ~multiplier else multiplier;
    if (signed_fill >> 8 == 0) return 1;
    if (signed_fill >> 16 == 0) return 2;
    if (signed_fill >> 24 == 0) return 3;
    return 4;
}

pub fn cyclesUntil(phase: u64, edge: u64, period: u64) u64 {
    std.debug.assert(phase < period);
    std.debug.assert(edge < period);
    return if (phase < edge) edge - phase else period - phase + edge;
}

pub fn gamePakAccessCycles(comptime T: type, access: Access, waitcnt: u16, window: u2) u8 {
    comptime std.debug.assert(T == u8 or T == u16 or T == u32);
    std.debug.assert(window < 3);
    const shift: u4 = 2 + @as(u4, window) * 3;
    const settings: u3 = @truncate(waitcnt >> shift);
    // Each ROM window has eight WAITCNT settings. A word adds one sequential halfword.
    const cycles = comptime blk: {
        var table: [3][2][8]u8 = undefined;
        for (&table, 0..) |*by_access, bank| {
            for (0..8) |bits| {
                const first = [_]u8{ 5, 4, 3, 9 };
                const slow = [_]u8{ 3, 5, 9 };
                const next = if (bits & 4 != 0) 2 else slow[bank];
                const extra = if (T == u32) next else 0;
                by_access[@intFromEnum(Access.nonsequential)][bits] = first[bits & 3] + extra;
                by_access[@intFromEnum(Access.sequential)][bits] = next + extra;
            }
        }
        break :blk table;
    };
    return cycles[window][@intFromEnum(access)][settings];
}

// ROM is immutable, so the FIFO only needs its address and the number of
// sequential bus cycles already spent fetching up to eight halfwords.
pub const CartridgePrefetch = struct {
    next_address: ?u32 = null,
    halfword_cycles: u8 = 0,
    progress: u8 = 0,

    pub fn advance(self: *CartridgePrefetch, cycles: u64) void {
        const capacity = self.halfword_cycles * 8;
        self.progress += @intCast(@min(cycles, capacity - self.progress));
    }

    // A cartridge transfer in its final clock completes before the bus changes owner.
    pub fn stop(self: *CartridgePrefetch) u8 {
        const finishing = self.next_address != null and
            self.progress % self.halfword_cycles == self.halfword_cycles - 1;
        self.* = .{};
        return @intFromBool(finishing);
    }

    pub fn continues(self: *const CartridgePrefetch, address: u32, access: Access) bool {
        return access == .sequential and self.next_address == address and address & 0x1_FFFF != 0;
    }

    pub fn consume(self: *CartridgePrefetch, comptime T: type, address: u32) u8 {
        const needed = self.halfword_cycles * (@sizeOf(T) / 2);
        self.next_address = address + @sizeOf(T);
        if (self.progress >= needed) {
            // Consuming a buffered fetch leaves room for one cycle of prefetch.
            self.progress = self.progress - needed + 1;
            return 1;
        }
        const remaining = needed - self.progress;
        self.progress = 0;
        return remaining;
    }

    pub fn fetch(self: *CartridgePrefetch, comptime T: type, address: u32, access: Access, miss_cycles: u8, sequential_halfword_cycles: u8) u8 {
        if (self.continues(address, access)) return self.consume(T, address);
        // A branch to the active prefetch head can keep a completed or
        // in-flight access. With no progress the branch starts a new sequence.
        if (self.next_address == address and address & 0x1_FFFF != 0 and
            self.progress != 0) return self.consume(T, address);
        const cycles = miss_cycles + self.stop();
        self.next_address = address + @sizeOf(T);
        self.halfword_cycles = sequential_halfword_cycles;
        return cycles;
    }

    /// Refill both pipeline entries, allowing each opcode to consume the FIFO.
    pub fn refill(self: *CartridgePrefetch, comptime T: type, address: u32, first: u8, sequential: u8) u8 {
        const halfword = sequential / (@sizeOf(T) / 2);
        const head = self.fetch(T, address, .nonsequential, first, halfword);
        return head + self.fetch(T, address + @sizeOf(T), .sequential, sequential, halfword);
    }
};

/// Count fetches for a taken backedge whose opcode queue has already been refilled.
/// Each stall follows its opcode fetch and breaks the cartridge fetch sequence.
pub fn armCartridgeBackedgeFetchCycles(
    pc: u32,
    first: u8,
    sequential: u8,
    prefetch: bool,
    initial: CartridgePrefetch,
    comptime steps: usize,
    stalls: [steps]u8,
) ?u64 {
    const width = @sizeOf(u32);
    if (pc & 0x1ffff > 0x1ffff - (steps + 1) * width) return null;
    const halfword = sequential / (width / 2);
    var fifo = initial;
    var miss = sequential;
    var cycles: u64 = 0;
    for (stalls, 0..) |stall, i| {
        const fetch = pc + @as(u32, @intCast((i + 2) * width));
        cycles += if (prefetch) fifo.fetch(u32, fetch, .sequential, miss, halfword) else miss;
        fifo.advance(stall);
        miss = if (stall == 0) sequential else first;
    }
    cycles += if (prefetch) fifo.refill(u32, pc, first, sequential) else first + sequential;
    return if (std.meta.eql(initial, fifo)) cycles else null;
}

pub fn ramAccessCycles(comptime T: type, region: u8) u8 {
    // EWRAM uses the default two waits per halfword. 32-bit palette and VRAM
    // accesses likewise use two bus beats, with zero waits absent PPU contention.
    return switch (region) {
        0x02 => if (T == u32) 6 else 3,
        0x05, 0x06 => if (T == u32) 2 else 1,
        else => 1,
    };
}

pub fn saveAccessCycles(waitcnt: u16) u8 {
    const waits = [_]u8{ 4, 3, 2, 8 };
    return 1 + waits[waitcnt & 3];
}

test "Game Pak window 0 charges each halfword of a word access" {
    try std.testing.expectEqual(@as(u8, 5), gamePakAccessCycles(u16, .nonsequential, 0, 0));
    try std.testing.expectEqual(@as(u8, 3), gamePakAccessCycles(u16, .sequential, 0, 0));
    try std.testing.expectEqual(@as(u8, 8), gamePakAccessCycles(u32, .nonsequential, 0, 0));
    try std.testing.expectEqual(@as(u8, 6), gamePakAccessCycles(u32, .sequential, 0, 0));
}

test "WAITCNT independently selects first and subsequent wait states" {
    for ([_]u8{ 3, 5, 9 }, 0..) |slow, index| {
        const window: u2 = @intCast(index);
        const shift: u4 = 2 + @as(u4, window) * 3;
        for ([_]u8{ 5, 4, 3, 9 }, 0..) |first, select| {
            for ([_]u8{ slow, 2 }, 0..) |next, fast| {
                const bits: u16 = @intCast(select + fast * 4);
                const waitcnt = ~(@as(u16, 7) << shift) | (bits << shift);
                inline for (.{ u8, u16, u32 }) |T| {
                    const extra = if (T == u32) next else 0;
                    try std.testing.expectEqual(first + extra, gamePakAccessCycles(T, .nonsequential, waitcnt, window));
                    try std.testing.expectEqual(next + extra, gamePakAccessCycles(T, .sequential, waitcnt, window));
                }
            }
        }
    }
}

test "Game Pak prefetch caps at eight halfwords and discards a redirected stream" {
    var fifo: CartridgePrefetch = .{};
    const base: u32 = 0x0800_0100;
    try std.testing.expectEqual(@as(u8, 8), fifo.fetch(u32, base, .nonsequential, 8, 3));
    fifo.advance(100);
    try std.testing.expectEqual(@as(u8, 24), fifo.progress);
    try std.testing.expectEqual(@as(u8, 1), fifo.fetch(u32, base + 4, .sequential, 8, 3));
    try std.testing.expectEqual(@as(u8, 8), fifo.fetch(u32, base, .nonsequential, 8, 3));
    fifo.advance(2);
    try std.testing.expectEqual(@as(u8, 1), fifo.stop());
    try std.testing.expectEqual(@as(u8, 0), fifo.stop());
}
