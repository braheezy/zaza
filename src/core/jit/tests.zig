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
        var have_flags = false;
        for (&words) |*w| {
            const rd: u32 = random.uintLessThan(u32, 15);
            const rn: u32 = random.uintLessThan(u32, 15);
            const rm: u32 = random.uintLessThan(u32, 15);
            const rs: u32 = random.uintLessThan(u32, 15);
            if (random.uintLessThan(u8, 4) == 0) {
                w.* = 0xe0000090 | (rd << 16) | (rs << 8) | rm;
            } else {
                const ops = [_]u32{ 0, 1, 2, 3, 4, 10, 11, 12, 13, 14, 15 };
                const op = ops[random.uintLessThan(usize, ops.len)];
                const imm = random.boolean();
                const s = op == 10 or op == 11 or ((op == 2 or op == 3 or op == 4) and random.boolean());
                const src = if (op == 13 or op == 15) 0 else rn;
                const shift = random.uintLessThan(u32, 4);
                const amount = random.uintLessThan(u32, 32);
                const operand = if (imm) ((@as(u32, 1) << 25) | random.uintLessThan(u32, 4096)) else ((@max(amount, @as(u32, @intFromBool(shift == 3))) << 7) | (shift << 5) | rm);
                const cond: u32 = if (have_flags and !s and random.boolean()) random.uintLessThan(u32, 14) else 14;
                have_flags = have_flags or s;
                w.* = (cond << 28) | (op << 21) | (@as(u32, @intFromBool(s)) << 20) | (src << 16) | (rd << 12) | operand;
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

test "native block reads a shifted Game Pak byte before running arithmetic" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cache = try alloc.create(Native.Cache);
    defer alloc.destroy(cache);
    cache.* = Native.Cache.init() orelse return error.CannotMapNativeCode;
    defer cache.deinit();
    const bus = try alloc.create(Bus);
    defer alloc.destroy(bus);
    bus.* = .{ .rom = &.{ 0, 0x80, 0x42, 0 } };
    const words = [_]u32{
        0xe7d1_85c4, // LDRB r8, [r1, r4, ASR #11]
        0xe288_0001, // ADD r0, r8, #1
    };
    for (words, 0..) |w, i| bus.writeData(u32, base + @as(u32, @intCast(i)) * 4, w);
    bus.writeData(u32, base + 8, 0xef00_0000);
    cache.discover(bus, base, words, 32);
    for ([_]u16{ 0, 0x45B7 }) |waitcnt| {
        bus.waitcnt = waitcnt;
        var cpu = Cpu{ .instruction_address = base, .pipeline = words, .cpsr = 0x1f };
        cpu.registers[1] = Bus.rom_base + 2;
        cpu.registers[4] = 0xffff_f800;
        const initial = cpu;
        var reference = cpu;
        const start = bus.bus_cycles;
        for (words) |_| try reference.step(bus);
        const cycles = bus.bus_cycles - start + reference.internal_cycles;
        var queue = words;
        try std.testing.expect(Native.execute(cache, &cpu, bus, &queue, 2, cycles - 1) == null);
        try std.testing.expectEqualDeep(initial, cpu);
        try std.testing.expectEqual(words, queue);
        const run = Native.execute(cache, &cpu, bus, &queue, 2, cycles) orelse return error.ExpectedHit;
        cpu.pipeline = queue;
        try std.testing.expectEqual(cycles, run.cycles);
        try std.testing.expectEqualDeep(reference, cpu);
        try std.testing.expectEqual(@as(u32, 0x81), cpu.registers[0]);
    }
}

test "native memory loops commit complete iterations and resume at the precise exit" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cache = try alloc.create(Native.Cache);
    defer alloc.destroy(cache);
    cache.* = Native.Cache.init() orelse return error.CannotMapNativeCode;
    defer cache.deinit();
    const bus = try alloc.create(Bus);
    defer alloc.destroy(bus);
    const reference_bus = try alloc.create(Bus);
    defer alloc.destroy(reference_bus);

    const words = [_]u32{
        0xe7d1_5004, // LDRB r5,[r1,r4]
        0xe294_4001, // ADDS r4,r4,#1
        0x4b00_0009, // BLMI out of the loop
        0xe7d1_6004, // LDRB r6,[r1,r4]
        0xe355_0002, // CMP r5,#2
        0x5065_5086, // RSBPL r5,r5,r6,LSL #1
        0xe8b0_0180, // LDMIA r0!,{r7,r8}
        0xe087_7005, // ADD r7,r7,r5
        0xe088_8006, // ADD r8,r8,r6
        0xe8a2_0180, // STMIA r2!,{r7,r8}
        0xe253_3001, // SUBS r3,r3,#1
        0x1aff_fff3, // BNE to the first LDRB
    };
    const Case = enum { finish, limit, deadline, last_byte, taken_call, code_alias, crosses_ram, prefetched, patched };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        for (std.enums.values(Case)) |case| {
            bus.* = .{ .rom = &.{ 0, 1, 2, 3, 4 }, .waitcnt = waitcnt };
            for (words, 0..) |word, i| bus.writeData(u32, base + @as(u32, @intCast(4 * i)), word);
            var cpu = Cpu{ .instruction_address = base, .pipeline = words[0..2].*, .cpsr = 0x1f };
            var queue = cpu.pipeline.?;
            cache.discover(bus, base, queue, 32);
            cpu.registers[0] = Bus.ewram_base + 1;
            cpu.registers[1] = Bus.rom_base;
            cpu.registers[2] = Bus.iwram_base + 0x1002;
            cpu.registers[3] = 3;
            for (0..6) |i| bus.writeData(u32, Bus.ewram_base + @as(u32, @intCast(i * 4)), @as(u32, @intCast(11 + i)));
            var limit: usize = 3 * words.len;
            var budget: u64 = 300;
            switch (case) {
                .finish => {},
                .limit => limit -= 1,
                .deadline => budget = words.len + 2 * (1 + @as(u32, @import("../timing.zig").gamePakAccessCycles(u8, .nonsequential, waitcnt, 0))) + 14 + 2,
                .last_byte => cpu.registers[4] = 3,
                .taken_call => {
                    cpu.registers[4] = 0x7fff_ffff;
                    cpu.registers[1] = 0x8800_0001;
                },
                .code_alias => cpu.registers[2] = base + 0x8000 + 8,
                .crosses_ram => cpu.registers[0] = Bus.ewram_base + 0x3fffc,
                .prefetched => bus.writeData(u32, base, 0xe3a0_507f),
                .patched => bus.writeData(u32, base + 12, 0xe3a0_607f),
            }
            reference_bus.* = bus.*;
            var reference = cpu;
            const result = Native.execute(cache, &cpu, bus, &queue, limit, budget);
            const iterations: usize = switch (case) {
                .finish => 3,
                .limit => 2,
                .last_byte, .prefetched => 1,
                .deadline, .taken_call, .code_alias, .crosses_ram, .patched => 0,
            };
            const steps = iterations * words.len;
            try std.testing.expectEqual(steps, if (result) |r| r.steps else 0);
            const before = reference_bus.bus_cycles;
            for (0..steps) |_| try reference.step(reference_bus);
            const cycles = reference_bus.bus_cycles - before + reference.internal_cycles;
            try std.testing.expectEqual(cycles, if (result) |r| r.cycles else 0);
            cpu.pipeline = queue;
            try std.testing.expectEqualDeep(reference, cpu);
            try std.testing.expectEqual(reference_bus.iwram_data_cycles, bus.iwram_data_cycles);
            try std.testing.expectEqualSlices(u8, &reference_bus.iwram, &bus.iwram);
            try std.testing.expectEqualSlices(u8, &reference_bus.ewram, &bus.ewram);
        }
    }
}

test "memory traces yield to an ordinary block after persistent misses" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cache = try alloc.create(Native.Cache);
    defer alloc.destroy(cache);
    cache.* = Native.Cache.init() orelse return error.CannotMapNativeCode;
    defer cache.deinit();
    const bus = try alloc.create(Bus);
    defer alloc.destroy(bus);
    bus.* = .{ .rom = &.{ 2, 3 } };
    const words = [_]u32{
        0xe7d1_5004, // LDRB r5,[r1,r4]
        0xe285_5001, // ADD r5,r5,#1
        0xe7d2_6004, // LDRB r6,[r2,r4]
        0xe286_6001, // ADD r6,r6,#1
        0xef00_0000, // SWI ends discovery
    };
    for (words, 0..) |word, i| bus.writeData(u32, base + @as(u32, @intCast(4 * i)), word);
    var queue = words[0..2].*;
    var cpu = Cpu{ .instruction_address = base, .pipeline = queue, .cpsr = 0x1f };
    cpu.registers[1] = Bus.rom_base;
    cpu.registers[2] = Bus.ewram_base; // Only the first load is a cartridge read.
    cache.discover(bus, base, queue, 32);
    const initial = cpu;
    for (0..64) |_| {
        if (Native.execute(cache, &cpu, bus, &queue, 10, 100)) |run| {
            try std.testing.expectEqual(2, run.steps);
            try std.testing.expectEqual(3, cpu.registers[5]);
            try std.testing.expectEqual(base + 8, cpu.instruction_address);
            return;
        }
        try std.testing.expectEqualDeep(initial, cpu);
        try std.testing.expectEqual(words[0..2].*, queue);
    }
    return error.ExpectedOrdinaryBlock;
}
