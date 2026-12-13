//! Batch post-indexed ARM halfword copies from cartridge or work RAM to VRAM.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const mapped_entries = [_]u32{load};

const load = 0xe0d1_30b2; // LDRH r3, [r1], #2.
const store = 0xe0c0_30b2; // STRH r3, [r0], #2.
const max_pairs = 8;

pub inline fn starts(queue: [2]u32) bool {
    return queue[0] == load and queue[1] == store;
}

pub inline fn startsAny(queue: [2]u32) bool {
    return queue[0] & postindexed_load_mask == postindexed_load and
        queue[1] & 0xfff0_0fff == 0xe0c0_00b2 and (queue[0] ^ queue[1]) & 0xf000 == 0;
}

pub const postindexed_load_mask = 0xfff0_0fff;
pub const postindexed_load = 0xe0d0_00b2; // LDRH Rt, [Rn], #2.

/// Retire taken iterations of a counted cartridge-to-VRAM copy. The masked
/// form uses ORRS and STRHNE to skip zero halfwords.
pub noinline fn repeat(
    cpu: *Cpu,
    bus: *Bus,
    queue: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const src: u4 = @truncate(queue[0] >> 16);
    const value_reg: u4 = @truncate(queue[0] >> 12);
    if (src == Cpu.program_counter) return .{};
    const from = cpu.registers[src];
    if (from < Bus.rom_base or from >= 0x0d00_0000 or from & 1 != 0 or
        bus.immediate_dma_at != null or bus.matrix != null or bus.dma_active or bus.observed_read != null) return .{};

    const pc = cpu.instruction_address;
    const code = bus.iwram[pc % bus.iwram.len ..];
    const value_field = @as(u32, value_reg) << 12;
    const masked = queue[1] == 0xe190_0000 | (@as(u32, value_reg) << 16) | value_field | value_reg;
    const steps: usize = if (masked) 6 else 4;
    if (code.len < (steps + 2) * 4 or limit < 2 * steps) return .{};
    if (wordAt(code, 0) != queue[0] or wordAt(code, 1) != queue[1]) return .{};

    const write = if (masked) wordAt(code, 2) else queue[1];
    const write_opcode: u32 = if (masked) 0x11c0_00b0 else 0xe0c0_00b2;
    if (write & 0xfff0_ffff != write_opcode | value_field) return .{};
    const dst: u4 = @truncate(write >> 16);
    const dst_field = @as(u32, dst);
    if (masked and wordAt(code, 3) != 0xe280_0002 | (dst_field << 16) | (dst_field << 12)) return .{};

    const subtract = wordAt(code, steps - 2);
    const counter: u4 = @truncate(subtract >> 16);
    if (subtract & 0xfff0_ffff != 0xe250_0001 | (@as(u32, counter) << 12)) return .{};
    const backedge: u32 = if (masked) 0xcaff_fff9 else 0xcaff_fffb;
    if (wordAt(code, steps - 1) != backedge) return .{};
    var seen: u16 = 0;
    for ([_]u4{ src, value_reg, dst, counter }) |reg| {
        const bit = @as(u16, 1) << reg;
        if (reg == Cpu.program_counter or seen & bit != 0) return .{};
        seen |= bit;
    }

    const to = cpu.registers[dst];
    const remaining = cpu.registers[counter];
    if (to >> 24 != 6 or to & 1 != 0 or remaining < 3 or remaining > std.math.maxInt(i32)) return .{};
    const read = timing.gamePakAccessCycles(u16, .nonsequential, bus.waitcnt, @truncate(from >> 25));
    // The IWRAM fetch before each load breaks the cartridge data sequence.
    const base_cycles = steps + 2 + read + 1;
    const store_cycles = timing.ramAccessCycles(u16, 6);
    const period = base_cycles + @as(u64, if (masked) 0 else store_cycles);
    const capacity: u32 = @intCast(@min(128, remaining - 1, limit / steps, budget / period));
    if (capacity < 2) return .{};

    const size = capacity * 2;
    const offset = from & 0x01ff_ffff;
    if (offset + size > 0x0200_0000 or offset + size > bus.rom.len or
        (offset < 0xca and offset + size > 0xc4 and bus.hasCartridgeGpio())) return .{};
    const source = bus.rom[offset..][0..size];
    const target = bus.ramTransferSpan(u16, to, capacity) orelse return .{};

    var count = capacity;
    var cycles = period * capacity;
    if (masked) {
        count = 0;
        cycles = 0;
        while (count < capacity) : (count += 1) {
            const byte = count * 2;
            const value = std.mem.readInt(u16, source[byte..][0..2], .little);
            const cost = base_cycles + if (value == 0) @as(u8, 0) else store_cycles;
            if (cost > budget - cycles) break;
            cycles += cost;
            if (value != 0) bus.storeMappedVram(u16, to + byte, target[byte..][0..2], value);
        }
    } else {
        bus.copyMappedVram(u16, to, target, source);
    }

    std.debug.assert(count != 0);
    const last = Cpu.addWithCarry(remaining - count + 1, ~@as(u32, 1), true);
    cpu.registers[counter] = last.value;
    cpu.writeFlags(last.flags);
    cpu.registers[src] = from + count * 2;
    cpu.registers[dst] = to + count * 2;
    cpu.registers[value_reg] = std.mem.readInt(u16, source[count * 2 - 2 ..][0..2], .little);
    cpu.internal_cycles += count;
    // A taken branch restores the same live pipeline at the loop head.
    return .{ .steps = count * steps, .cycles = cycles };
}

inline fn wordAt(code: []const u8, index: usize) u32 {
    return std.mem.readInt(u32, code[index * 4 ..][0..4], .little);
}

pub noinline fn copy(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const input: u4 = @truncate(queue[0] >> 16);
    const output: u4 = @truncate(queue[1] >> 16);
    const temporary: u4 = @truncate(queue[0] >> 12);
    if (input == Cpu.program_counter or output == Cpu.program_counter or temporary == Cpu.program_counter or
        input == output or input == temporary or output == temporary) return .{};
    const from = cpu.readRegister(input);
    const to = cpu.readRegister(output);
    const region: u8 = @truncate(from >> 24);
    if ((from | to) & 1 != 0 or to >> 24 != 6 or bus.immediate_dma_at != null or
        bus.matrix != null or bus.dma_active or bus.observed_read != null) return .{};
    const cartridge = from >= Bus.rom_base and from < 0x0d00_0000;
    if (!cartridge and region != 2 and region != 3) return .{};
    const read: u64 = if (cartridge)
        timing.gamePakAccessCycles(u16, .nonsequential, bus.waitcnt, @truncate(from >> 25))
    else
        timing.ramAccessCycles(u16, region);
    const period = 2 + 1 + read + timing.ramAccessCycles(u16, 6);
    const capacity: u32 = @intCast(@min(max_pairs, limit / 2, budget / period));
    if (capacity < 2) return .{};
    const pc = cpu.instruction_address;
    const offset = pc % bus.iwram.len;
    if (offset + 24 > bus.iwram.len) return .{};
    const available: u32 = @intCast((bus.iwram.len - offset - 8) / 8);
    var count: u32 = 1;
    while (count < @min(capacity, available)) : (count += 1) {
        const next = pc + count * 8;
        if (bus.iwramWord(next) != queue[0] or bus.iwramWord(next + 4) != queue[1]) break;
    }
    if (count < 2) return .{};

    const size = count * 2;
    const source = if (cartridge) blk: {
        const address = from & 0x01ff_ffff;
        if (address + size > 0x0200_0000 or address + size > bus.rom.len or
            (bus.hasCartridgeGpio() and address < 0xca and address + size > 0xc4)) return .{};
        break :blk bus.rom[address..][0..size];
    } else bus.ramTransferSpan(u16, from, count) orelse return .{};
    const target = bus.ramTransferSpan(u16, to, count) orelse return .{};
    bus.copyMappedVram(u16, to, target, source);

    cpu.writeGeneralRegister(output, to + size);
    cpu.writeGeneralRegister(input, from + size);
    cpu.writeGeneralRegister(temporary, std.mem.readInt(u16, source[size - 2 ..][0..2], .little));
    cpu.instruction_address = pc + count * 8;
    queue.* = .{
        bus.iwramWord(cpu.instruction_address),
        bus.iwramWord(cpu.instruction_address + 4),
    };
    cpu.internal_cycles += count;
    if (region == 3) bus.iwram_data_cycles += count;
    return .{ .steps = count * 2, .cycles = count * period };
}

test "consecutive ARM halfword copies match timed VRAM writes and the next pipeline" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    for ([_]u32{ Bus.rom_base, Bus.ewram_base }) |source| {
        var initial: Machine = undefined;
        initial.initCartridge(&rom);
        const pc = Bus.iwram_base + 0x100;
        @memcpy(initial.bus.ewram[0..rom.len], &rom);
        initial.bus.writeData(u16, Bus.waitcnt_address, 0x4317);
        for (0..4) |index| {
            const address = pc + @as(u32, @intCast(index * 8));
            initial.bus.writeData(u32, address, load);
            initial.bus.writeData(u32, address + 4, store);
        }
        initial.cpu.registers[0] = Bus.vram_base + 0x18020;
        initial.cpu.registers[1] = source;
        initial.cpu.instruction_address = pc;
        initial.cpu.refillArmPipeline(&initial.bus);
        for ([_]usize{ 4, 8 }) |limit| {
            var reference = initial;
            for (0..limit) |_| try reference.stepTimed();
            const budget = reference.elapsed_cycles - initial.elapsed_cycles;
            var batched = initial;
            const run = batched.cpu.runMappedArm(
                &batched.bus,
                batched.bus.codeMapping(.iwram),
                limit,
                budget,
                false,
            );
            try std.testing.expectEqual(limit, run.steps);
            try std.testing.expectEqual(budget, run.cycles);
            batched.bus.advanceWithinDisplayInterval(run.cycles);
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
        }
    }
}

test "counted ARM halfword copies match timed opaque and transparent VRAM writes" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 0, 0, 0x34, 0x12, 0, 0, 0x67, 0x45, 0xaa, 0xbb, 0, 0, 0x89, 0xab, 0xef, 0xcd };
    const unmasked = [_]u32{ 0xe0d8_10b2, 0xe0c7_10b2, 0xe255_5001, 0xcaff_fffb };
    const masked = [_]u32{ 0xe0d8_10b2, 0xe191_1001, 0x11c7_10b0, 0xe287_7002, 0xe255_5001, 0xcaff_fff9 };
    for ([_][]const u32{ &unmasked, &masked }) |words| {
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            var initial: Machine = undefined;
            initial.initCartridge(&rom);
            const pc = Bus.iwram_base + 0x100;
            const target = Bus.vram_base + 0xfffc;
            initial.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            initial.bus.writeData(u16, target, 0x9999);
            initial.bus.writeData(u16, target + 2, 0x1234);
            initial.bus.writeData(u16, target + 4, 0x8888);
            for (words, 0..) |word, index| {
                initial.bus.writeData(u32, pc + @as(u32, @intCast(index * 4)), word);
            }
            initial.cpu.cpsr = 0x1f;
            initial.cpu.instruction_address = pc;
            initial.cpu.registers[5] = 8;
            initial.cpu.registers[7] = target;
            initial.cpu.registers[8] = Bus.rom_base + 0x0200_0000;
            initial.cpu.refillArmPipeline(&initial.bus);

            var reference = initial;
            const steps = words.len * 5;
            for (0..steps) |_| try reference.stepTimed();
            const budget = reference.elapsed_cycles - initial.elapsed_cycles;
            const run = initial.cpu.runMappedArm(&initial.bus, initial.bus.codeMapping(.iwram), steps, budget, false);
            try std.testing.expectEqual(steps, run.steps);
            try std.testing.expectEqual(budget, run.cycles);
            initial.bus.advanceWithinDisplayInterval(run.cycles);
            try std.testing.expectEqualDeep(reference.cpu, initial.cpu);
            try std.testing.expectEqualDeep(reference.bus, initial.bus);
        }
    }
}

test "scaled ARM computed branch enters copies with different registers" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    const bus = &machine.bus;
    const pc = Bus.iwram_base + 0x100;
    bus.writeData(u32, pc, 0xe08f_f186); // ADD pc, pc, r6, LSL #3.
    for (0..4) |index| {
        const p = pc + 16 + @as(u32, @intCast(index * 8));
        bus.writeData(u32, p, 0xe0da_70b2);
        bus.writeData(u32, p + 4, 0xe0c5_70b2);
    }
    machine.cpu.cpsr = 0x1f;
    machine.cpu.instruction_address = pc;
    machine.cpu.registers[5] = Bus.vram_base + 0xfffc;
    machine.cpu.registers[6] = 1;
    machine.cpu.registers[10] = Bus.rom_base;
    machine.cpu.refillArmPipeline(bus);
    var reference = machine;
    const steps = 9;
    for (0..steps) |_| try reference.stepTimed();
    const budget = reference.elapsed_cycles - machine.elapsed_cycles;
    const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, budget, false);
    try std.testing.expectEqual(steps, span.steps);
    try std.testing.expectEqual(budget, span.cycles);
    bus.advanceWithinDisplayInterval(span.cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
}
