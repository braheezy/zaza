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

test "native ARM branches enter unrolled quotient steps within the cycle budget" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cache = try alloc.create(Native.Cache);
    defer alloc.destroy(cache);
    cache.* = Native.Cache.init() orelse return error.CannotMapNativeCode;
    defer cache.deinit();

    const Machine = @import("../machine.zig");
    var initial: Machine = undefined;
    initial.initCartridge(&.{});
    const words = [_]u32{
        0xe3a0_2000, 0xeaff_ffff, // MOV r2,#0 and B to the next instruction.
        0xe150_0081, 0xe0a2_2002, 0x2040_0081, // Quotient bit for r1 LSL #1.
        0xe150_0001, 0xe0a2_2002, 0x2040_0001, // Quotient bit for r1.
    };
    for (words, 0..) |word, i| initial.bus.writeData(u32, base + @as(u32, @intCast(i * 4)), word);
    initial.cpu.cpsr = 0x1f;
    initial.cpu.instruction_address = base;
    initial.cpu.registers[0] = 31;
    initial.cpu.registers[1] = 8;
    initial.cpu.refillArmPipeline(&initial.bus);
    cache.discover(&initial.bus, base, initial.cpu.pipeline.?, (base & 0x7fff) >> 2);

    for (0..3) |triplets| {
        var reference = initial;
        var cpu = initial.cpu;
        var queue = cpu.pipeline.?;
        const steps = 2 + 3 * triplets;
        const cycles = steps + 2;
        const run = Native.execute(cache, &cpu, &initial.bus, &queue, words.len, cycles) orelse return error.ExpectedHit;
        cpu.pipeline = queue;
        try std.testing.expectEqual(steps, run.steps);
        try std.testing.expectEqual(cycles, run.cycles);
        for (0..steps) |_| try reference.stepTimed();
        try std.testing.expectEqual(cycles, reference.elapsed_cycles);
        try std.testing.expectEqualDeep(reference.cpu, cpu);
    }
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
    for (0..1024) |trial| {
        var words: [12]u32 = undefined;
        var have_flags = false;
        for (&words) |*w| {
            const rd: u32 = random.uintLessThan(u32, 15);
            const rn: u32 = random.uintLessThan(u32, 15);
            const rm: u32 = random.uintLessThan(u32, 15);
            const rs: u32 = random.uintLessThan(u32, 15);
            if (random.uintLessThan(u8, 4) == 0) {
                const accumulate: u32 = if (random.boolean()) 0x0020_0000 | (rn << 12) else 0;
                w.* = 0xe0000090 | (rd << 16) | (rs << 8) | rm | accumulate;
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
        if (trial % 2 == 0) {
            c.cpsr = (c.cpsr & ~@as(u32, 31)) | 0x12;
            c.banked.irq = .{ random.int(u32), random.int(u32) };
        }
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

test "native IRQ load, arithmetic tail and branch use the IRQ stack and link" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cache = try alloc.create(Native.Cache);
    defer alloc.destroy(cache);
    cache.* = Native.Cache.init() orelse return error.CannotMapNativeCode;
    defer cache.deinit();
    const bus = try alloc.create(Bus);
    defer alloc.destroy(bus);
    bus.* = .{ .rom = &.{} };
    const words = [_]u32{
        0xe59d0000, // LDR r0,[sp]
        0xe28ee001, // ADD lr,lr,#1
        0xe0ae1000, // ADC r1,lr,r0
        0xeb000001, // BL forward
    };
    for (words, 0..) |word, i| bus.writeData(u32, base + @as(u32, @intCast(4 * i)), word);
    bus.writeData(u32, Bus.ewram_base, 41);
    var cpu = Cpu{ .instruction_address = base, .pipeline = words[0..2].*, .cpsr = 0x20000092 };
    cpu.banked.irq = .{ Bus.ewram_base, 99 };
    var reference = cpu;
    const reference_bus = try alloc.create(Bus);
    defer alloc.destroy(reference_bus);
    reference_bus.* = bus.*;
    const before = reference_bus.bus_cycles;
    for (words) |_| try reference.step(reference_bus);
    cache.discover(bus, base, cpu.pipeline.?, (base & 0x7fff) / 4);
    var queue = cpu.pipeline.?;
    const result = Native.execute(cache, &cpu, bus, &queue, words.len, 128) orelse return error.ExpectedHit;
    cpu.pipeline = queue;
    try std.testing.expectEqual(words.len, result.steps);
    try std.testing.expectEqual(reference_bus.bus_cycles - before + reference.internal_cycles, result.cycles);
    try std.testing.expectEqualDeep(reference, cpu);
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
        0xe7dd_5004, // LDRB r5,[sp,r4]
        0xe294_4001, // ADDS r4,r4,#1
        0x4b00_0009, // BLMI out of the loop
        0xe7dd_6004, // LDRB r6,[sp,r4]
        0xe355_0002, // CMP r5,#2
        0x5065_5086, // RSBPL r5,r5,r6,LSL #1
        0xe8b0_0180, // LDMIA r0!,{r7,r8}
        0xe087_7005, // ADD r7,r7,r5
        0xe088_8006, // ADD r8,r8,r6
        0xe8ae_0180, // STMIA lr!,{r7,r8}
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
            if (waitcnt != 0) cpu.cpsr = 0x92;
            cpu.writeGeneralRegister(13, Bus.rom_base);
            cpu.writeGeneralRegister(14, Bus.iwram_base + 0x1002);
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
                    cpu.writeGeneralRegister(13, 0x8800_0001);
                },
                .code_alias => cpu.writeGeneralRegister(14, base + 0x8000 + 8),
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

test "native RAM field updates match timed execution and leave guarded exits untouched" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cache = try alloc.create(Native.Cache);
    defer alloc.destroy(cache);
    cache.* = Native.Cache.init() orelse return error.CannotMapNativeCode;
    defer cache.deinit();
    const bus = try alloc.create(Bus);
    defer alloc.destroy(bus);
    const ref_bus = try alloc.create(Bus);
    defer alloc.destroy(ref_bus);

    // Relocated code with a different register list exercises field-to-register mapping.
    const code = [_]u32{
        0xe896_0316, // LDMIA r6,{r1,r2,r4,r8,r9}
        0xe1d2_70d0, // LDRSB r7,[r2]
        0xe023_3497, // MLA r3,r7,r4,r3
        0xe088_8001, // ADD r8,r8,r1
        0xe1c6_80b6, // STRH r8,[r6,#6]
        0xe158_0009, // CMP r8,r9
        0xb586_300c, // STRLT r3,[r6,#12]
        0xbaff_ffed, // BLT to an earlier IWRAM address
    };
    const Case = enum { taken, fallthrough, unsigned, last_cycle, short_budget, short_limit, not_rom, outside_rom, unaligned, mirror_edge, code_alias, changed_word };
    for ([_]u32{ Bus.iwram_base, Bus.ewram_base }) |bank| {
        for (std.enums.values(Case)) |case| {
            bus.* = .{ .rom = &.{ 0, 0x81 }, .waitcnt = 0x4317 };
            var words = code;
            if (case == .unsigned) words[1] = 0xe5d2_7000;
            for (words, 0..) |word, i| bus.writeData(u32, base + @as(u32, @intCast(4 * i)), word);
            var queue = words[0..2].*;
            cache.discover(bus, base, queue, 32);
            var cpu = Cpu{ .instruction_address = base, .pipeline = queue, .cpsr = 0x1f };
            const record = bank + 0x1000;
            cpu.registers[6] = record;
            cpu.registers[3] = 0xabcd_1234;
            const fields = [_]u32{ 2, Bus.rom_base + 1, 0x1256_3487, 7, 10 };
            for (fields, 0..) |value, i| bus.writeData(u32, record + @as(u32, @intCast(i * 4)), value);
            var limit: usize = words.len;
            switch (case) {
                .taken, .last_cycle, .short_budget, .unsigned => {},
                .fallthrough => bus.writeData(u32, record + 16, 9),
                .short_limit => limit -= 1,
                .not_rom => bus.writeData(u32, record + 4, Bus.iwram_base),
                .outside_rom => bus.writeData(u32, record + 4, Bus.rom_base + 2),
                .unaligned => cpu.registers[6] += 1,
                .mirror_edge => cpu.registers[6] = bank + (if (bank == Bus.iwram_base) @as(u32, 0x7ffc) else 0x3fffc),
                .code_alias => cpu.registers[6] = base + 0x8000,
                .changed_word => bus.writeData(u32, base + 8, 0xe3a0_3000),
            }
            ref_bus.* = bus.*;
            var ref = cpu;
            const before = ref_bus.bus_cycles;
            const succeeds = switch (case) {
                .taken, .fallthrough, .unsigned, .last_cycle => true,
                else => false,
            };
            if (succeeds or case == .short_budget) {
                for (words) |_| try ref.step(ref_bus);
            }
            const cycles = ref_bus.bus_cycles - before + ref.internal_cycles;
            const budget: u64 = switch (case) {
                .last_cycle => cycles,
                .short_budget => cycles - 1,
                else => 1000,
            };
            const initial = cpu;
            const result = Native.execute(cache, &cpu, bus, &queue, limit, budget);
            if (succeeds) {
                const part = result orelse return error.ExpectedFieldTrace;
                try std.testing.expectEqual(words.len, part.steps);
                try std.testing.expectEqual(cycles, part.cycles);
                cpu.pipeline = queue;
                try std.testing.expectEqualDeep(ref, cpu);
                try std.testing.expectEqual(ref_bus.iwram_data_cycles, bus.iwram_data_cycles);
            } else {
                try std.testing.expect(result == null);
                try std.testing.expectEqualDeep(initial, cpu);
                try std.testing.expectEqual(words[0..2].*, queue);
            }
            // The short-budget reference ran the full block to derive the boundary.
            if (case == .short_budget) {
                try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&fields), bus.ramWordSpan(record, 5).?);
            } else {
                try std.testing.expectEqualSlices(u8, &ref_bus.iwram, &bus.iwram);
                try std.testing.expectEqualSlices(u8, &ref_bus.ewram, &bus.ewram);
            }
        }
    }
}

test "native pointer traversal charges each record and refetches patched list headers" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cache = try alloc.create(Native.Cache);
    defer alloc.destroy(cache);
    cache.* = Native.Cache.init() orelse return error.CannotMapNativeCode;
    defer cache.deinit();
    const bus = try alloc.create(Bus);
    defer alloc.destroy(bus);
    const ref_bus = try alloc.create(Bus);
    defer alloc.destroy(ref_bus);
    const words = [_]u32{
        0xe49a_6004, // LDR r6,[r10],#4
        0xe356_0000, // CMP r6,#0
        0x0a00_0007, // BEQ list end
        0xe896_0018, // LDMIA r6,{r3,r4}
        0xe5d3_1000, // LDRB r1,[r3]
        0xe281_1001, // ADD r1,r1,#1
        0xe586_1004, // STR r1,[r6,#4]
        0xeaff_fff7, // B back to the pointer load
    };
    const Case = enum { finish, sentinel_limit, short_limit, deadline, stale_header, invalid_next, second_alias, unaligned_cursor };
    for (std.enums.values(Case)) |case| {
        bus.* = .{ .rom = &.{ 0xaa, 0x22 } };
        for (words, 0..) |w, i| bus.writeData(u32, base + @as(u32, @intCast(i * 4)), w);
        const cursor = Bus.iwram_base + 0x1000;
        const first = Bus.ewram_base;
        const second = Bus.iwram_base + 0x2000;
        bus.writeData(u32, cursor, first);
        bus.writeData(u32, cursor + 4, second);
        bus.writeData(u32, cursor + 8, 0);
        bus.writeData(u32, first, Bus.rom_base + 1);
        bus.writeData(u32, second, Bus.rom_base);
        var cpu = Cpu{ .instruction_address = base, .pipeline = words[0..2].*, .cpsr = 0xf000_001f };
        cpu.registers[10] = cursor;
        var queue = words[0..2].*;
        cache.discover(bus, base, queue, 32);
        var limit: usize = 100;
        var budget: u64 = 200;
        var expected: usize = 2 * words.len + 3;
        switch (case) {
            .finish => {},
            .sentinel_limit => {
                limit = expected - 1;
                expected -= 3;
            },
            .short_limit => {
                limit = words.len;
                expected = limit;
            },
            .deadline => {
                // The first record is in EWRAM. Leave one cycle too few for the second.
                budget = (8 + 3 + 1 + 5 + 18 + 2) + (8 + 3 + 1 + 5 + 3 + 2) - 1;
                expected = words.len;
            },
            .stale_header => {
                bus.writeData(u32, base, 0xe3a0_1000);
                expected = words.len;
            },
            .invalid_next => {
                bus.writeData(u32, second, Bus.ewram_base);
                expected = words.len;
            },
            .second_alias => {
                bus.writeData(u32, cursor + 4, base + 0x8000);
                expected = words.len;
            },
            .unaligned_cursor => {
                cpu.registers[10] += 1;
                expected = 0;
            },
        }
        ref_bus.* = bus.*;
        var ref = cpu;
        const before = ref_bus.bus_cycles;
        for (0..expected) |_| try ref.step(ref_bus);
        const result = Native.execute(cache, &cpu, bus, &queue, limit, budget);
        try std.testing.expectEqual(expected, if (result) |r| r.steps else 0);
        try std.testing.expectEqual(ref_bus.bus_cycles - before + ref.internal_cycles, if (result) |r| r.cycles else 0);
        cpu.pipeline = queue;
        try std.testing.expectEqualDeep(ref, cpu);
        try std.testing.expectEqual(ref_bus.iwram_data_cycles, bus.iwram_data_cycles);
        try std.testing.expectEqualSlices(u8, &ref_bus.ewram, &bus.ewram);
        try std.testing.expectEqualSlices(u8, &ref_bus.iwram, &bus.iwram);
    }
}

test "native signed sample loop matches IRQ stepping at both exits and guarded boundaries" {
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
    const postincrement = [_]u32{ 0xe1a065c2, 0xe19060d6, 0xe0060697, 0xe1a06446, 0xe1d190f0, 0xe0866009, 0xe0c160b2, 0xe0822008, 0xe1510004, 0xaa000004, 0xe1520003, 0xbafffff3 };
    const indexed = [_]u32{ 0xe1a065c2, 0xe19060d6, 0xe0060697, 0xe1a06446, 0xe19190f5, 0xe0866009, 0xe18160b5, 0xe2855002, 0xe0822008, 0xe1550004, 0xaa000004, 0xe1520003, 0xbafffff2 };
    var reversed = indexed;
    reversed[8] = 0xe0422008; // SUB position, position, stride
    reversed[12] = 0xcafffff2; // BGT loop
    for ([_][]const u32{ &postincrement, &indexed, &reversed }) |words| {
        const uses_offset = words.len == indexed.len;
        const Case = enum { end_position, end_buffer, deadline, limit, overlap, odd, missing_sample, stale };
        for (std.enums.values(Case)) |case| {
            bus.* = .{ .rom = &.{ 0x85, 0x7f, 0xff } };
            for (words, 0..) |word, i| bus.writeData(u32, base + @as(u32, @intCast(4 * i)), word);
            var cpu = Cpu{ .instruction_address = base, .pipeline = words[0..2].*, .cpsr = 0x92 };
            cpu.registers[0] = Bus.rom_base;
            cpu.registers[1] = Bus.iwram_base + 0x1000;
            if (words[words.len - 1] >> 28 == 12) {
                cpu.registers[2] = 2 << 11;
                cpu.registers[3] = @bitCast(-@as(i32, 1 << 11));
            } else cpu.registers[3] = 3 << 11;
            cpu.registers[5] = if (uses_offset) 6 else 0;
            const cursor = if (uses_offset) cpu.registers[5] else cpu.registers[1];
            cpu.registers[4] = cursor + 16;
            cpu.registers[7] = 0xffffff00;
            cpu.registers[8] = 1 << 11;
            bus.writeData(u16, cpu.registers[1] + cpu.registers[5], 0xeee3);
            var queue = cpu.pipeline.?;
            cache.discover(bus, base, queue, 32);
            // Short device intervals must leave the IRQ trace usable at the next deadline.
            for (0..32) |_| try std.testing.expect(Native.execute(cache, &cpu, bus, &queue, words.len, 1) == null);
            var limit = 3 * words.len;
            var budget: u64 = 300;
            const steps: usize = switch (case) {
                .end_position => 3 * words.len,
                .end_buffer => blk: {
                    cpu.registers[4] = cursor + 4;
                    break :blk 2 * words.len - 2;
                },
                .deadline => blk: {
                    budget = 32;
                    break :blk words.len;
                },
                .limit => blk: {
                    limit = 11;
                    break :blk 0;
                },
                .overlap => blk: {
                    cpu.registers[1] = base + 0x8000 + 16;
                    break :blk 0;
                },
                .odd => blk: {
                    cpu.registers[1] += 1;
                    break :blk 0;
                },
                .missing_sample => blk: {
                    cpu.registers[2] = 3 << 11;
                    break :blk 0;
                },
                .stale => blk: {
                    bus.writeData(u32, base, 0xe3a06000);
                    break :blk words.len;
                },
            };
            reference_bus.* = bus.*;
            var ref = cpu;
            const before = reference_bus.bus_cycles;
            for (0..steps) |_| try ref.step(reference_bus);
            const run = Native.execute(cache, &cpu, bus, &queue, limit, budget);
            try std.testing.expectEqual(steps, if (run) |r| r.steps else 0);
            try std.testing.expectEqual(reference_bus.bus_cycles - before + ref.internal_cycles, if (run) |r| r.cycles else 0);
            cpu.pipeline = queue;
            try std.testing.expectEqualDeep(ref, cpu);
            try std.testing.expectEqual(reference_bus.iwram_data_cycles, bus.iwram_data_cycles);
            try std.testing.expectEqualSlices(u8, &reference_bus.iwram, &bus.iwram);
        }
    }
}

test "native EWRAM lookup loop preserves store order and yields before unsafe iterations" {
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
        0xe8b00030, // LDMIA r0!,{r4,r5}
        0xe7dc62c4, // LDRB r6,[r12,r4,ASR #5]
        0xe4816004, // STR r6,[r1],#4
        0xe7dc72c5, // LDRB r7,[r12,r5,ASR #5]
        0xe4827004, // STR r7,[r2],#4
        0xe2533001, // SUBS r3,r3,#1
        0x1afffff8, // BNE start
    };
    const Case = enum { finish, equal_outputs, input_overlap, read_after_store, unmapped_read, deadline, limit, stale };
    for (std.enums.values(Case)) |case| {
        bus.* = .{ .rom = &.{} };
        for (words, 0..) |w, i| bus.writeData(u32, base + @as(u32, @intCast(i * 4)), w);
        var cpu = Cpu{ .instruction_address = base, .pipeline = words[0..2].*, .cpsr = 0x1f };
        var q = cpu.pipeline.?;
        cache.discover(bus, base, q, 32);
        cpu.registers[0] = Bus.ewram_base + 0x400;
        cpu.registers[1] = Bus.ewram_base + 0x1000;
        cpu.registers[2] = Bus.ewram_base + 0x2000;
        cpu.registers[3] = 2;
        cpu.registers[12] = Bus.ewram_base + 0x800;
        bus.writeData(u8, cpu.registers[12] - 1, 0x7b);
        bus.writeData(u8, cpu.registers[12] + 1, 0xca);
        for (0..2) |i| {
            const pos = cpu.registers[0] + @as(u32, @intCast(i * 8));
            bus.writeData(u32, pos, 0xffffffe0);
            bus.writeData(u32, pos + 4, 32);
        }
        var limit: usize = 14;
        var budget: u64 = 200;
        const steps: usize = switch (case) {
            .finish => 14,
            .equal_outputs => blk: {
                cpu.registers[2] = cpu.registers[1] + 0x40000;
                break :blk 14;
            },
            .input_overlap => blk: {
                cpu.registers[1] = cpu.registers[0] + 8;
                break :blk 14;
            },
            .read_after_store => blk: {
                cpu.registers[1] = cpu.registers[12] + 0x40000;
                break :blk 0;
            },
            .unmapped_read => blk: {
                bus.writeData(u32, cpu.registers[0] + 4, 0x40000000);
                break :blk 0;
            },
            .deadline => blk: {
                budget = 48;
                break :blk 7;
            },
            .limit => blk: {
                limit = 13;
                break :blk 7;
            },
            .stale => blk: {
                bus.writeData(u32, base, 0xe3a00000);
                break :blk 7;
            },
        };
        reference_bus.* = bus.*;
        var ref = cpu;
        const before = reference_bus.bus_cycles;
        for (0..steps) |_| try ref.step(reference_bus);
        const result = Native.execute(cache, &cpu, bus, &q, limit, budget);
        try std.testing.expectEqual(steps, if (result) |r| r.steps else 0);
        try std.testing.expectEqual(reference_bus.bus_cycles - before + ref.internal_cycles, if (result) |r| r.cycles else 0);
        cpu.pipeline = q;
        try std.testing.expectEqualDeep(ref, cpu);
        try std.testing.expectEqualSlices(u8, &reference_bus.ewram, &bus.ewram);
    }
}

test "native signed ROM interpolation preserves the deadline and rolls back a failed second load" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cache = try alloc.create(Native.Cache);
    defer alloc.destroy(cache);
    cache.* = Native.Cache.init() orelse return error.CannotMapNativeCode;
    defer cache.deinit();
    const bus = try alloc.create(Bus);
    defer alloc.destroy(bus);
    const words = [_]u32{
        0xe0de40d1, // LDRSB r4,[lr],#1
        0xe1de50d0, // LDRSB r5,[lr]
        0xe0455004, // SUB r5,r5,r4
        0xe005059e, // MUL r5,lr,r5
        0xe0844745, // ADD r4,r4,r5,ASR #14
        0xe0200994, // MLA r0,r4,r9,r0
        0xe0211a94, // MLA r1,r4,r10,r1
    };
    const Case = enum { negative, swapped_signs, short_budget, short_limit, outside, modified };
    for (std.enums.values(Case)) |case| {
        bus.* = .{ .rom = &.{ 0xfe, 0x78, 0x81 }, .waitcnt = 0x4317 };
        for (words, 0..) |w, i| bus.writeData(u32, base + @as(u32, @intCast(4 * i)), w);
        bus.writeData(u32, base + words.len * 4, 0xef000000);
        var cpu = Cpu{ .instruction_address = base, .pipeline = words[0..2].*, .cpsr = 0xa000001f };
        cpu.registers[0] = 0x45678;
        cpu.registers[1] = 0x87654321;
        cpu.registers[9] = 0x7fff;
        cpu.registers[10] = 0x87654321;
        cpu.registers[14] = Bus.rom_base + @as(u32, @intFromBool(case == .swapped_signs));
        var q = cpu.pipeline.?;
        cache.discover(bus, base, q, 32);
        if (case == .outside) cpu.registers[14] = Bus.rom_base + 2;
        if (case == .modified) bus.writeData(u32, base + 12, 0xe3a05000);
        var ref = cpu;
        const before = bus.bus_cycles;
        const steps: usize = if (case == .negative or case == .swapped_signs) words.len else 0;
        for (0..steps) |_| try ref.step(bus);
        const result = Native.execute(cache, &cpu, bus, &q, if (case == .short_limit) words.len - 1 else words.len, if (case == .short_budget) 8 else 100);
        try std.testing.expectEqual(steps, if (result) |r| r.steps else 0);
        try std.testing.expectEqual(bus.bus_cycles - before + ref.internal_cycles, if (result) |r| r.cycles else 0);
        cpu.pipeline = q;
        try std.testing.expectEqualDeep(ref, cpu);
    }
}

test "native RAM spans mix transfer widths, preserve aliases and repeat guarded backedges" {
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
        0xe4d0_2004, // LDRB r2,[r0],#4
        0xe1d0_30f0, // LDRSH r3,[r0]
        0xe082_21c3, // ADD r2,r2,r3,ASR #3
        0xe591_4000, // LDR r4,[r1]
        0xe024_4592, // MLA r4,r2,r5,r4
        0xe481_4004, // STR r4,[r1],#4
        0xe1c1_30b2, // STRH r3,[r1,#2]
        0xe256_6001, // SUBS r6,r6,#1
        0x1aff_fff6, // BNE to the load
    };
    const Case = enum { two_banks, mirrored_alias, short_budget, misaligned, code_overlap, late_boundary, stale_entry };
    for (std.enums.values(Case)) |case| {
        bus.* = .{ .rom = &.{} };
        const source = if (case == .mirrored_alias) Bus.iwram_base + 0x8500 else Bus.ewram_base + 0x100;
        const dest = switch (case) {
            .misaligned => Bus.iwram_base + 0x502,
            .code_overlap => base + 8,
            .late_boundary => Bus.ewram_base + @as(u32, bus.ewram.len) - 8,
            else => Bus.iwram_base + 0x500,
        };
        for (0..16) |i| {
            const offset: u32 = @intCast(i);
            bus.writeData(u8, source + offset, @truncate(i * 37 + 0xf1));
            bus.writeData(u8, Bus.iwram_base + 0x500 + offset, @truncate(i * 11 + 0x75));
        }
        for (words, 0..) |word, i| bus.writeData(u32, base + @as(u32, @intCast(4 * i)), word);
        bus.writeData(u32, base + words.len * 4, 0xef00_0000);
        var cpu = Cpu{ .instruction_address = base, .pipeline = words[0..2].*, .cpsr = 0x1f };
        cpu.registers[0] = source;
        cpu.registers[1] = dest;
        cpu.registers[5] = 0xff80_06a3;
        cpu.registers[6] = 3;
        var queue = cpu.pipeline.?;
        const slot = (base & 0x7fff) / 4;
        cache.discover(bus, base, queue, slot);
        if (case == .stale_entry) bus.writeData(u32, base, 0xe1a0_0000);

        const steps: usize = switch (case) {
            .two_banks, .mirrored_alias => words.len * 3,
            .late_boundary, .stale_entry => words.len,
            .short_budget, .misaligned, .code_overlap => 0,
        };
        reference_bus.* = bus.*;
        var reference = cpu;
        const before = bus.bus_cycles;
        for (0..steps) |_| try reference.step(reference_bus);
        const result = Native.execute(cache, &cpu, bus, &queue, words.len * 3, if (case == .short_budget) 4 else 300);
        try std.testing.expectEqual(steps, if (result) |run| run.steps else 0);
        try std.testing.expectEqual(reference_bus.bus_cycles - before + reference.internal_cycles, if (result) |run| run.cycles else 0);
        try std.testing.expectEqual(reference_bus.iwram_data_cycles, bus.iwram_data_cycles);
        cpu.pipeline = queue;
        try std.testing.expectEqualDeep(reference, cpu);
        try std.testing.expectEqualSlices(u8, &reference_bus.ewram, &bus.ewram);
        try std.testing.expectEqualSlices(u8, &reference_bus.iwram, &bus.iwram);
    }
}

test "native halfword arithmetic preserves ordered writes and guarded exits" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cache = try alloc.create(Native.Cache);
    defer alloc.destroy(cache);
    cache.* = Native.Cache.init() orelse return error.CannotMapNativeCode;
    defer cache.deinit();
    const bus = try alloc.create(Bus);
    defer alloc.destroy(bus);
    const ref_bus = try alloc.create(Bus);
    defer alloc.destroy(ref_bus);
    const words = [_]u32{
        0xe1d3_50f2, // LDRSH r5,[r3,#2]
        0xe095_5004, // ADDS r5,r5,r4
        0xe1c3_50b0, // STRH r5,[r3]
        0xe1d3_70b0, // LDRH r7,[r3] observes that write
        0xe087_7004, // ADD r7,r7,r4
        0xe0c3_70b6, // STRH r7,[r3],#6
    };
    const Case = enum { exact, short, limit, odd, mirror, code, queued_successor, io, changed };
    for ([_]u32{ Bus.iwram_base, Bus.ewram_base }) |bank| {
        for (std.enums.values(Case)) |case| {
            bus.* = .{ .rom = &.{} };
            const addr = bank + 0x1000;
            for (words, 0..) |w, i| bus.writeData(u32, base + @as(u32, @intCast(4 * i)), w);
            // End this six-instruction block explicitly. Zero-filled ARM code decodes as ANDEQ.
            bus.writeData(u32, base + words.len * 4, 0xe12f_ff1e); // BX lr
            bus.writeData(u16, addr + 2, 0x8001);
            var queue = words[0..2].*;
            cache.discover(bus, base, queue, (base & 0x7fff) >> 2);
            var cpu = Cpu{ .instruction_address = base, .pipeline = queue, .cpsr = 0x1f };
            cpu.registers[3] = switch (case) {
                .odd => addr + 1,
                .mirror => bank + (if (bank == Bus.iwram_base) @as(u32, 0x7ffe) else 0x3fffe),
                .code => base + 0x8000,
                .queued_successor => base + 0x8000 + words.len * 4 + 4,
                .io => 0x0400_0000,
                else => addr,
            };
            cpu.registers[4] = 2;
            if (case == .changed) bus.writeData(u32, base + 8, 0xe1a0_0000);
            ref_bus.* = bus.*;
            var ref = cpu;
            const cycles: u64 = if (bank == Bus.iwram_base) 12 else 20;
            const part = Native.execute(cache, &cpu, bus, &queue, words.len - @intFromBool(case == .limit), cycles - @intFromBool(case == .short));
            if (case == .exact) {
                const run = part orelse return error.ExpectedNativeHalfwords;
                const before = ref_bus.bus_cycles;
                for (words) |_| try ref.step(ref_bus);
                try std.testing.expectEqual(words.len, run.steps);
                try std.testing.expectEqual(ref_bus.bus_cycles - before + ref.internal_cycles, run.cycles);
                cpu.pipeline = queue;
            } else {
                try std.testing.expect(part == null);
                try std.testing.expectEqual(words[0..2].*, queue);
            }
            try std.testing.expectEqualDeep(ref, cpu);
            try std.testing.expectEqual(ref_bus.iwram_data_cycles, bus.iwram_data_cycles);
            try std.testing.expectEqualSlices(u8, &ref_bus.iwram, &bus.iwram);
            try std.testing.expectEqualSlices(u8, &ref_bus.ewram, &bus.ewram);
        }
    }
}

test "native ROM byte and advancing RAM halfwords guard the entire span before writing" {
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
        0xe1d2_00d1, // LDRSB r0,[r2,#1]
        0xe006_0490, // MUL r6,r0,r4
        0xe1d3_50f0, // LDRSH r5,[r3]
        0xe085_5006, // ADD r5,r5,r6
        0xe0c3_50b2, // STRH r5,[r3],#2
        0xe1d3_70f0, // LDRSH r7,[r3]
        0xe087_7000, // ADD r7,r7,r0
        0xe0c3_70b2, // STRH r7,[r3],#2
        0xe283_3010, // ADD r3,r3,#16 ends the checked span.
    };
    const Case = enum { exact, deadline, rom_end, ram_end, patched };
    for (std.enums.values(Case)) |case| {
        bus.* = .{ .rom = &.{ 0, 0x81 } };
        for (words, 0..) |w, i| bus.writeData(u32, base + @as(u32, @intCast(i * 4)), w);
        bus.writeData(u32, base + words.len * 4, 0xe1c3_70b0); // STRH r7,[r3] after the base changed.
        var q = words[0..2].*;
        cache.discover(bus, base, q, (base & 0x7fff) >> 2);
        var cpu = Cpu{ .instruction_address = base, .pipeline = q, .cpsr = 0x1f };
        cpu.registers[2] = Bus.rom_base + @as(u32, @intFromBool(case == .rom_end));
        cpu.registers[3] = Bus.iwram_base + @as(u32, if (case == .ram_end) 0x7ffe else 0x1000);
        cpu.registers[4] = 0x0100_0103; // Four MUL cycles make the budget exact.
        bus.writeData(u32, Bus.iwram_base + 0x1000, 0x8001_fffe);
        if (case == .patched) bus.writeData(u32, base + 4 * 7, 0xe1a0_0000);
        reference_bus.* = bus.*;
        var reference = cpu;
        const cost = words.len + 4 + 3 + 4 + @as(u64, @import("../timing.zig").gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0));
        const run = Native.execute(cache, &cpu, bus, &q, words.len + 1, cost - @intFromBool(case == .deadline));
        if (case == .exact) {
            const result = run orelse return error.ExpectedNativeHalfwords;
            const before = reference_bus.bus_cycles;
            for (words) |_| try reference.step(reference_bus);
            try std.testing.expectEqual(words.len, result.steps);
            try std.testing.expectEqual(cost, result.cycles);
            try std.testing.expectEqual(reference_bus.bus_cycles - before + reference.internal_cycles, result.cycles);
        } else try std.testing.expect(run == null);
        cpu.pipeline = q;
        try std.testing.expectEqualDeep(reference, cpu);
        try std.testing.expectEqual(reference_bus.iwram_data_cycles, bus.iwram_data_cycles);
        try std.testing.expectEqualSlices(u8, &reference_bus.iwram, &bus.iwram);
    }
}

test "native signed multiply and shifted moves preserve partial ARM flags" {
    if (!@import("target.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cache = try alloc.create(Native.Cache);
    defer alloc.destroy(cache);
    cache.* = Native.Cache.init() orelse return error.CannotMapNativeCode;
    defer cache.deinit();
    const bus = try alloc.create(Bus);
    defer alloc.destroy(bus);
    bus.* = .{ .rom = &.{} };
    for (0..16) |nzcv| {
        for ([_]u32{ 0, 0x8000_0000, 0x7fff_ffff, 0xa5 }) |value| {
            for (0..4) |shift| {
                const words = [_]u32{
                    0xe010_0190, // MULS r0,r0,r1 (aliased destination)
                    0x4280_0080, // ADDMI r0,r0,#128
                    0xe1b0_0400 | (@as(u32, @intCast(shift)) << 5), // MOVS r0,r0,shift #8
                    0x2282_2001, // ADDCS r2,r2,#1
                    0x6283_3001, // ADDVS r3,r3,#1 consumes preserved V in the scalar tail
                };
                const queue = words[0..2].*;
                for ([_]usize{ 2, words.len }) |length| {
                    for (words[0..length], 0..) |w, i| bus.writeData(u32, base + @as(u32, @intCast(i * 4)), w);
                    bus.writeData(u32, base + @as(u32, @intCast(length * 4)), 0xef00_0000);
                    cache.discover(bus, base, queue, (base & 0x7fff) >> 2);
                    var cpu = Cpu{ .instruction_address = base, .pipeline = queue, .cpsr = (@as(u32, @intCast(nzcv)) << 28) | 0x1f };
                    cpu.registers[0] = value;
                    cpu.registers[1] = 3;
                    var ref = cpu;
                    const before = bus.bus_cycles;
                    for (words[0..length]) |_| try ref.step(bus);
                    const cycles = bus.bus_cycles - before + ref.internal_cycles;
                    var live = queue;
                    const run = Native.execute(cache, &cpu, bus, &live, length, 100) orelse return error.ExpectedNativePartialFlags;
                    try std.testing.expectEqual(length, run.steps);
                    try std.testing.expectEqual(cycles, run.cycles);
                    cpu.pipeline = live;
                    try std.testing.expectEqualDeep(ref, cpu);
                }
            }
        }
    }
}
