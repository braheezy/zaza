//! Batch a Shell sort pass over packed words keyed by their high halfword.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const inner_backedge = 0x2aff_fff2;
pub const outer_backedge = 0x3aff_ffed;
const words = [_]u32{
    0xe1a0_4003, // Begin another insertion with r4 = r3.
    0xe081_5104,
    0xe1d5_60b2,
    0xe081_7104,
    0xe087_7102,
    0xe1d7_80b2,
    0xe156_0008, 0x9a00_0005, // Keep equal keys in the same order.
    0xe595_6000, 0xe597_8000,
    0xe585_8000, 0xe587_6000,
    0xe054_4002, inner_backedge,
    0xe283_3001, 0xe083_8002,
    0xe158_0000, outer_backedge,
};
const encoded = blk: {
    var bytes: [words.len * 4]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    break :blk bytes;
};

pub inline fn starts(queue: [2]u32) bool {
    return (queue[0] == words[0] and queue[1] == words[1]) or
        (queue[0] == words[1] and queue[1] == words[2]);
}

pub noinline fn run(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    if (!starts(queue.*) or bus.matrix != null or bus.dma_active or
        bus.immediate_dma_at != null or bus.observed_read != null) return .{};
    var next: u32 = if (queue[0] == words[0]) 0 else 4;
    const pc = cpu.instruction_address -% next;
    const code_offset = pc % bus.iwram.len;
    const code = bus.iwram[code_offset..];
    if (pc >> 24 != 3 or code.len < encoded.len + 8 or
        !std.mem.eql(u8, code[0..encoded.len], &encoded)) return .{};

    const count = cpu.registers[0];
    const base = cpu.registers[1];
    const gap = cpu.registers[2];
    const region: u8 = @truncate(base >> 24);
    if (gap == 0 or gap >= count or (region != 2 and region != 3) or base & 3 != 0) return .{};
    const records = bus.ramWordSpan(base, count) orelse return .{};
    if (region == 3) {
        const data_offset = base % bus.iwram.len;
        if (data_offset < code_offset + encoded.len + 8 and code_offset < data_offset + records.len) return .{};
    }
    const key_cycles: u64 = 2 * timing.ramAccessCycles(u16, region);
    const swap_cycles: u64 = 4 * timing.ramAccessCycles(u32, region);
    var outer = cpu.registers[3];
    var inner = cpu.registers[4];
    var low_address: u32 = undefined;
    var high_address: u32 = undefined;
    var low: u32 = undefined;
    var high: u32 = undefined;
    var flags = cpu.readFlags();
    var internal: u64 = 0;
    var data_cycles: u64 = 0;
    var result: Cpu.InstructionRun = .{};
    for (0..128) |_| {
        const beginning = next == 0;
        const index = if (beginning) outer else inner;
        if (index >= count - gap or outer >= count - gap) break;
        const lo = records[index * 4 ..][0..4];
        const hi = records[(index + gap) * 4 ..][0..4];
        const lhs = std.mem.readInt(u32, lo, .little);
        const rhs = std.mem.readInt(u32, hi, .little);
        const swapped = lhs >> 16 > rhs >> 16;
        const keep_inserting = swapped and index >= gap;
        const next_outer = outer + @as(u32, @intFromBool(!keep_inserting));
        const done = next_outer >= count - gap;
        const setup = 7 + @as(usize, @intFromBool(beginning));
        const steps = setup + (if (swapped) @as(usize, 6) else 0) +
            (if (keep_inserting) @as(usize, 0) else 4);
        const refills: u64 = (if (!swapped or keep_inserting) @as(u64, 2) else 0) +
            (if (!keep_inserting and !done) @as(u64, 2) else 0);
        const loads: u64 = if (swapped) 4 else 2;
        const memory = key_cycles + (if (swapped) swap_cycles else 0);
        const cycles = steps + refills + loads + memory;
        if (steps > limit - result.steps or cycles > budget - result.cycles) break;

        low_address = base + index * 4;
        high_address = base + (index + gap) * 4;
        low = lhs >> 16;
        inner = index;
        if (swapped) {
            std.mem.writeInt(u32, lo, rhs, .little);
            std.mem.writeInt(u32, hi, lhs, .little);
            low = lhs;
            inner -%= gap;
        }
        if (keep_inserting) {
            flags = Cpu.addWithCarry(index, ~gap, true).flags;
            high = rhs;
            next = 4;
        } else {
            high = next_outer + gap;
            flags = Cpu.addWithCarry(high, ~count, true).flags;
            next = if (done) encoded.len else 0;
        }
        outer = next_outer;
        internal += loads;
        data_cycles += memory;
        result.steps += steps;
        result.cycles += cycles;
        if (done) break;
    }
    if (result.steps == 0) return .{};
    cpu.registers[3..9].* = .{ outer, inner, low_address, low, high_address, high };
    cpu.writeFlags(flags);
    cpu.internal_cycles += internal;
    if (region == 3) bus.iwram_data_cycles += data_cycles;
    cpu.instruction_address = pc + next;
    queue.* = .{ bus.iwramWord(cpu.instruction_address), bus.iwramWord(cpu.instruction_address + 4) };
    return result;
}

test "Shell insertion matches timed steps including equal keys and both branch paths" {
    const Machine = @import("machine.zig");
    for ([_]u32{ Bus.ewram_base, Bus.iwram_base + 0x600 }) |base| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const bus = &machine.bus;
        const pc = Bus.iwram_base + 0x400;
        @memcpy(bus.iwram[0x400..][0..encoded.len], &encoded);
        const values = [_]u32{ 0x0009_0001, 0x0006_0002, 0x0004_0003, 0x0006_0004, 0x0001_0005 };
        for (values, 0..) |value, index| bus.writeData(u32, base + @as(u32, @intCast(index * 4)), value);
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[0..4].* = .{ values.len, base, 1, 0 };
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;
        const end = pc + @as(u32, encoded.len);
        var steps: usize = 0;
        while (reference.cpu.instruction_address != end and steps < 160) : (steps += 1)
            try reference.stepTimed();
        try std.testing.expectEqual(end, reference.cpu.instruction_address);
        const budget = reference.elapsed_cycles - machine.elapsed_cycles;
        const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, budget, false);
        try std.testing.expectEqual(steps, span.steps);
        try std.testing.expectEqual(budget, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}
