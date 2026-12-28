//! Pack a visible, unflipped sprite from ROM into an IWRAM attribute list.
const std = @import("std");
const Cpu = @import("cpu.zig");
const Bus = @import("bus.zig");
const timing = @import("timing.zig");

const words = [_]u32{
    // Signed offsets and optional horizontal and vertical reflection.
    0xe1d150d0, 0xe3180001, 0x0a000004, 0xe59f7408,
    0xe7d77000, 0xe0855007, 0xe1e05005, 0xe2855003,
    0xe1d160d1, 0xe3180002, 0x0a000003, 0xe59f73ec,
    0xe7d77000, 0xe0866007, 0xe1e06006,
    // Clip Y, assemble attribute 0, then clip X and assemble attribute 1.
    0xe59d004c,
    0xe0800006, 0xe350009f, 0xca000037, 0xe3700060,
    0xba000035, 0xe20000ff, 0xe2086004, 0xe0800406,
    0xe5d16002, 0xe2066030, 0xe0800506, 0xe1c200b0,
    0xe59d0048, 0xe0800005, 0xe35000f0, 0xca00002a,
    0xe3700080, 0xba000028, 0xe1a00b80, 0xe1a00ba0,
    0xe5d16002, 0xe2088003, 0xe0266008, 0xe206600f,
    0xe0800606, 0xe1c200b2,
    // Advance the tile index, assemble attribute 2 and advance both cursors.
    0xe59d0050, 0xe2806002,
    0xe58d6050, 0xe59f6368, 0xe19000b6, 0xe1a00b00,
    0xe1a00b20, 0xe59d6054, 0xe0800506, 0xe59d6004,
    0xe0800606, 0xe1c200b4, 0xe2822008, 0xe2811006,
};
pub const entry = words[0];
const encoded = encode(&words);

fn encode(comptime ops: []const u32) [ops.len * 4]u8 {
    var bytes: [ops.len * 4]u8 = undefined;
    for (ops, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    return bytes;
}

pub noinline fn packVisible(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    // The two taken BEQs skip nine instructions and refill twice.
    const steps = words.len - 9;
    const loads = 11;
    const iwram_beats = 7 + 4;
    const cycles = steps + 4 + loads + iwram_beats + 4 * @as(u64, timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0));
    const r = &cpu.registers;
    if (limit < steps or budget < cycles or queue[1] != words[1] or r[8] & 3 != 0 or
        bus.observed_read != null or bus.dma_active or bus.immediate_dma_at != null or
        bus.matrix != null or bus.hasCartridgeGpio()) return .{};
    const pc = cpu.instruction_address;
    const sp = r[13];
    const out = r[2];
    const base = Bus.iwram_base;
    // Require disjoint canonical ranges for the code and literal pool, output
    // and stack. No writes can affect a later instruction or operand.
    if (pc < base or pc > base + 0x8000 - 0x428 or out < pc + 0x428 or
        sp > base + 0x8000 - 0x58 or sp < base + 8 or out > sp - 8 or
        (out | sp) & 3 != 0) return .{};
    const src = r[1] -% Bus.rom_base;
    if (src >= 0x0200_0000 - 2 or src + 3 > bus.rom.len or
        !std.mem.eql(u8, bus.iwram[pc - base ..][0..encoded.len], &encoded)) return .{};
    const dx = Cpu.signExtendByte(bus.rom[src]);
    const x = bus.iwramWord(sp + 0x48) +% dx;
    const y = bus.iwramWord(sp + 0x4c) +% Cpu.signExtendByte(bus.rom[src + 1]);
    if (x +% 128 > 368 or y +% 96 > 255) return .{};
    const index = bus.iwramWord(sp + 0x50);
    const tile = bus.iwramWord(pc + 0x424) +% index;
    if (tile < base or tile >= out or tile & 1 != 0) return .{};
    const id = std.mem.readInt(u16, bus.iwram[tile - base ..][0..2], .little);
    const attr: u32 = bus.rom[src + 2];
    const dest = bus.iwram[out - base ..][0..6];
    std.mem.writeInt(u16, dest[0..2], @truncate((y & 255) | ((r[8] & 4) << 8) | ((attr & 48) << 10)), .little);
    std.mem.writeInt(u16, dest[2..4], @truncate((x & 511) | ((attr & 15) << 12)), .little);
    std.mem.writeInt(u32, bus.iwram[sp + 0x50 - base ..][0..4], index +% 2, .little);
    r[6] = bus.iwramWord(sp + 4);
    r[0] = (id & 1023) +% (bus.iwramWord(sp + 0x54) << 10) +% (r[6] << 12);
    std.mem.writeInt(u16, dest[4..6], @truncate(r[0]), .little);
    r[1] += 6;
    r[2] += 8;
    r[5] = dx;
    r[8] = 0;
    cpu.writeFlags(Cpu.addWithCarry(x, 128, false).flags);
    cpu.internal_cycles += loads;
    bus.iwram_data_cycles += iwram_beats;
    cpu.instruction_address += encoded.len;
    queue.* = .{ bus.iwramWord(cpu.instruction_address), bus.iwramWord(cpu.instruction_address + 4) };
    return .{ .cycles = cycles, .steps = steps };
}

test "ARM sprite attributes match timed loads, clipping flags and stores" {
    const Machine = @import("machine.zig");
    const base = Bus.iwram_base;
    const pc = base + 0x100;
    const sp = base + 0x1800;
    const rom = [_]u8{ 0x80, 0xa0, 0x3d, 0 };
    for ([_]u16{ 0, 0x45b7 }) |waitcnt| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        @memcpy(bus.iwram[pc - base ..][0..encoded.len], &encoded);
        bus.waitcnt = waitcnt;
        bus.writeData(u32, pc + 0x424, base + 0x800);
        bus.writeData(u32, sp + 0x50, 2);
        bus.writeData(u16, base + 0x802, 0xa345);
        bus.writeData(u32, sp + 0x54, 3);
        bus.writeData(u32, sp + 4, 7);
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[1] = Bus.rom_base;
        machine.cpu.registers[2] = base + 0x1000;
        machine.cpu.registers[8] = 4;
        machine.cpu.registers[13] = sp;
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;
        for (0..words.len - 9) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        var queue = machine.cpu.pipeline.?;
        try std.testing.expectEqual(0, packVisible(&machine.cpu, bus, &queue, words.len, budget - 1).steps);
        const run = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), words.len - 9, budget, false);
        try std.testing.expectEqual(words.len - 9, run.steps);
        try std.testing.expectEqual(budget, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}

// Move a four-byte palette record to the front of a doubly linked list,
// then subtract the sprite's tile count from the caller's remaining count.
const promote_words = [_]u32{
    0xe28cc008, 0xe59f0484, 0xe1a07000, 0xe04c0000,
    0xe1a00120, 0xe5dc8002, 0xe5dca001, 0xe0879108,
    0xe5c9a001, 0xe087910a, 0xe5c98002, 0xe5d79005,
    0xe5cc9001, 0xe5c70005, 0xe5dc8001, 0xe0878108,
    0xe5c80002, 0xe3a00001, 0xe5cc0002, 0xe2833001,
    0xe5dc0003, 0xe58d0004, 0xe5d10002, 0xe200003c,
    0xe1a00120, 0xe59f7428, 0xe7d78000, 0xe59d9000,
    0xe0499008, 0xe58d9000, 0xe59d8044,
};
pub const promote_entry = promote_words[0];
const promote_code = encode(&promote_words);

pub noinline fn promote(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    const loads = 11;
    const iwram_beats = 9 + 8;
    const cycles = promote_words.len + loads + iwram_beats + 2 * @as(u64, timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0));
    const pc = cpu.instruction_address;
    const r = &cpu.registers;
    const base = Bus.iwram_base;
    const sp = r[13];
    if (limit < promote_words.len or budget < cycles or queue[1] != promote_words[1] or
        pc < base + 1024 or pc > base + bus.iwram.len - 0x498 or
        sp < pc + 0x498 or sp > base + bus.iwram.len - 0x48 or sp & 3 != 0 or
        bus.observed_read != null or bus.dma_active or bus.immediate_dma_at != null or
        bus.matrix != null or bus.hasCartridgeGpio()) return .{};
    if (!std.mem.startsWith(u8, bus.iwram[pc - base ..], &promote_code)) return .{};
    const table = bus.iwramWord(pc + 0x490);
    const record = r[12] +% 8;
    const index = record -% table;
    // All possible byte links must stay below the live code and stack.
    if (table < base or table > pc - 1024 or index >= 1024 or index & 3 != 0) return .{};
    const attr = r[1] +% 2 -% Bus.rom_base;
    const sizes = bus.iwramWord(pc + 0x494);
    const length = @min(bus.rom.len, 0x0200_0000);
    if (attr >= length) return .{};
    const shape: u32 = (bus.rom[attr] >> 2) & 15;
    const size = sizes +% shape -% Bus.rom_base;
    if (size >= length) return .{};

    const list = bus.iwram[table - base ..][0..1024];
    const prev: usize = list[index + 2];
    const next: usize = list[index + 1];
    // Preserve the order when the record is already first in the list.
    list[prev * 4 + 1] = @intCast(next);
    list[next * 4 + 2] = @intCast(prev);
    list[index + 1] = list[5];
    list[5] = @intCast(index / 4);
    const head: usize = list[index + 1];
    list[head * 4 + 2] = @intCast(index / 4);
    list[index + 2] = 1;
    const stack = bus.iwram[sp - base ..];
    std.mem.writeInt(u32, stack[4..8], list[index + 3], .little);
    r[0] = shape;
    r[3] +%= 1;
    r[7] = sizes;
    r[8] = bus.iwramWord(sp + 0x44);
    r[9] = bus.iwramWord(sp) -% bus.rom[size];
    r[10] = @intCast(next);
    r[12] = record;
    std.mem.writeInt(u32, stack[0..4], r[9], .little);
    cpu.internal_cycles += loads;
    bus.iwram_data_cycles += iwram_beats;
    cpu.instruction_address += promote_code.len;
    queue.* = .{ bus.iwramWord(cpu.instruction_address), bus.iwramWord(cpu.instruction_address + 4) };
    return .{ .cycles = cycles, .steps = promote_words.len, .last_iwram_bus = r[8] };
}

test "ARM sprite list promotion preserves links when the first record is reused" {
    const Machine = @import("machine.zig");
    const base = Bus.iwram_base;
    const pc = base + 0x800;
    const sp = base + 0x1800;
    const rom = [_]u8{ 0, 0, 0x84, 0, 0, 4, 0, 0 };
    for ([_]u8{ 2, 3 }) |slot| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        @memcpy(bus.iwram[pc - base ..][0..promote_code.len], &promote_code);
        bus.iwram[4..16].* = .{ 0, 2, 3, 0, 0, 3, 1, 6, 0, 1, 2, 9 };
        bus.writeData(u32, pc + 0x490, base);
        bus.writeData(u32, pc + 0x494, Bus.rom_base + 4);
        bus.writeData(u32, sp, 3);
        bus.writeData(u32, sp + 0x44, 5);
        machine.cpu.cpsr = 0x6000001f;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[1] = Bus.rom_base;
        machine.cpu.registers[12] = base + 4 * slot - 8;
        machine.cpu.registers[13] = sp;
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;
        for (0..promote_words.len) |_| try reference.stepTimed();
        const run = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), promote_words.len, reference.elapsed_cycles, false);
        try std.testing.expectEqual(promote_words.len, run.steps);
        try std.testing.expectEqual(reference.elapsed_cycles, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}
