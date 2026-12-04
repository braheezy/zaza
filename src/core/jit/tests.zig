//! Verify generated code against guest arithmetic, deadlines and mutable code.
const std = @import("std");
const Native = @import("cache.zig");
const Cpu = @import("../cpu.zig");
const Bus = @import("../bus.zig");
const base = Bus.iwram_base + 128;

test "compiled IWRAM respects prefetched words, mirrored DMA and restored memory" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cache = try alloc.create(Native.Cache);
    defer alloc.destroy(cache);
    cache.* = Native.Cache.init() orelse return error.CannotMapNativeCode;
    defer cache.deinit();
    const bus = try alloc.create(Bus);
    defer alloc.destroy(bus);
    bus.* = .{ .rom = &.{} };
    const words = [_]u32{ 0xe2800001, 0xe2800002, 0xe2800004, 0xe2800008 };
    for (words, 0..) |w, i| bus.writeData(u32, base + @as(u32, @intCast(i)) * 4, w);
    var c = Cpu{ .instruction_address = base, .cpsr = 0x1f };
    var q = words[0..2].*;
    bus.writeData(u32, base + 16, 0xef000000);
    cache.discover(bus, base, q, 32);
    try std.testing.expectEqual(@as(u8, 255), cache.tags[32]);
    try std.testing.expect(Native.execute(cache, &c, bus, &q, 3, 100) == null);
    try std.testing.expect(Native.execute(cache, &c, bus, &q, 4, 3) == null);
    try std.testing.expectEqual(@as(u32, 0), c.registers[0]);
    bus.writeData(u32, base, 0xe2800010);
    const part = Native.execute(cache, &c, bus, &q, 4, 4) orelse return error.ExpectedHit;
    try std.testing.expectEqual(@as(u32, 4), part.cycles);
    try std.testing.expectEqual(@as(u32, 15), c.registers[0]);
    try std.testing.expectEqual(bus.iwramWord(base + 16), q[0]);
    c.instruction_address = base;
    q = .{ bus.iwramWord(base), words[1] };
    try std.testing.expect(Native.execute(cache, &c, bus, &q, 4, 4) == null);
    cache.discover(bus, base, q, 32);
    bus.writeData(u32, Bus.ewram_base, 0xe2800020);
    const dma = @import("../../hardware/dma.zig").base;
    bus.writeData(u32, dma, Bus.ewram_base);
    bus.writeData(u32, dma + 4, base + 0x8000 + 8);
    bus.writeData(u32, dma + 8, 0x94000001); // One word at VBlank.
    bus.runDma(.vblank);
    try std.testing.expectEqual(@as(u32, 0xe2800020), bus.iwramWord(base + 8));
    try std.testing.expect(Native.execute(cache, &c, bus, &q, 4, 4) == null);
    cache.discover(bus, base, q, 32);
    _ = Native.execute(cache, &c, bus, &q, 4, 4) orelse return error.ExpectedHit;
    try std.testing.expectEqual(@as(u32, 73), c.registers[0]);
    for (words, 0..) |w, i| std.mem.writeInt(u32, bus.iwram[128 + i * 4 ..][0..4], w, .little);
    c.instruction_address = base;
    q = words[0..2].*;
    try std.testing.expect(Native.execute(cache, &c, bus, &q, 4, 4) == null);
}

test "native register blocks match interpreter arithmetic and multiply cycles" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cache = try alloc.create(Native.Cache);
    defer alloc.destroy(cache);
    cache.* = Native.Cache.init() orelse return error.CannotMapNativeCode;
    defer cache.deinit();
    const bus = try alloc.create(Bus);
    defer alloc.destroy(bus);
    bus.* = .{ .rom = &.{} };
    var prng = std.Random.DefaultPrng.init(0x12345678);
    const random = prng.random();
    for (0..1024) |_| {
        var words: [12]u32 = undefined;
        for (&words) |*w| {
            const rd: u32 = random.uintLessThan(u32, 15);
            const rn: u32 = random.uintLessThan(u32, 15);
            const rm: u32 = random.uintLessThan(u32, 15);
            const rs: u32 = random.uintLessThan(u32, 15);
            if (random.uintLessThan(u8, 4) == 0) {
                w.* = 0xe0000090 | (rd << 16) | (rs << 8) | rm;
            } else {
                const ops = [_]u32{ 0, 1, 2, 4, 10, 11, 12, 13, 14, 15 };
                const op = ops[random.uintLessThan(usize, ops.len)];
                const imm = random.boolean();
                const s = op == 10 or op == 11 or ((op == 2 or op == 4) and random.boolean());
                const src = if (op == 13 or op == 15) 0 else rn;
                const shift = random.uintLessThan(u32, 4);
                const amount = random.uintLessThan(u32, 32);
                const operand = if (imm) ((@as(u32, 1) << 25) | random.uintLessThan(u32, 4096)) else ((@max(amount, @as(u32, @intFromBool(shift == 3))) << 7) | (shift << 5) | rm);
                w.* = 0xe0000000 | (op << 21) | (@as(u32, @intFromBool(s)) << 20) | (src << 16) | (rd << 12) | operand;
            }
        }
        for (words, 0..) |w, i| bus.writeData(u32, base + @as(u32, @intCast(i)) * 4, w);
        bus.writeData(u32, base + words.len * 4, 0xef000000);
        var c = Cpu{ .instruction_address = base, .pipeline = words[0..2].*, .cpsr = (random.int(u32) & 0xf0000000) | 0x1f };
        for (&c.registers) |*reg| reg.* = switch (random.uintLessThan(u8, 4)) {
            0 => @as(u8, random.int(u8)),
            1 => @as(u16, random.int(u16)),
            2 => ~@as(u32, random.int(u24)),
            else => random.int(u32),
        };
        var ref = c;
        const bus_start = bus.bus_cycles;
        for (words) |_| try ref.step(bus);
        const cycles = bus.bus_cycles - bus_start + ref.internal_cycles;
        var q = c.pipeline.?;
        cache.discover(bus, base, q, 32);
        const b = Native.execute(cache, &c, bus, &q, words.len, 200) orelse return error.ExpectedHit;
        c.pipeline = q;
        try std.testing.expectEqual(words.len, b.steps);
        try std.testing.expectEqual(cycles, b.cycles);
        try std.testing.expectEqualDeep(ref, c);
    }
}
