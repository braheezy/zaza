//! Batch ARM byte packing and halfword fills within a mapped VRAM interval.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");

const first_byte = 0xe4d0_8001; // LDRB r8, [r0], #1.
const next_byte = 0xe4d0_3001; // LDRB r3, [r0], #1.
const store = 0xe481_8004; // STR r8, [r1], #4.
const subtract = 0xe252_2001; // SUBS r2, r2, #1.
const straight = [_]u32{
    first_byte, next_byte, 0xe188_8403, next_byte, 0xe188_8803, next_byte, 0xe188_8c03, store,
};
const counted = [_]u32{
    first_byte, subtract, 0x0aff_ff8f, // Stop on a partial word.
    0xe359_0001, 0x9481_8000, // CMP r9, #1; STRLS r8, [r1].
    next_byte,   0xe188_8403,
    subtract,    0x0aff_ff98,
    0xe359_0002, 0x9481_8000,
    next_byte,   0xe188_8803,
    subtract,    0x0aff_ffa1,
    0xe359_0003, 0x9481_8000,
    next_byte,   0xe188_8c03,
    store,       subtract,
};

pub inline fn starts(queue: [2]u32) bool {
    return queue[0] == first_byte and (queue[1] == next_byte or queue[1] == subtract);
}

pub inline fn startsFill(queue: [2]u32) bool {
    return queue[0] == queue[1] and queue[0] & 0xfff0_0fff == 0xe0c0_00b2;
}

/// Retire consecutive, unconditional STRH instructions with post-increment by two.
pub noinline fn fill(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (bus.matrix != null or bus.dma_active or bus.immediate_dma_at != null) return .{};
    const word = queue[0];
    const base: u4 = @truncate(word >> 16);
    const source: u4 = @truncate(word >> 12);
    if (base == source or base == 15 or source == 15) return .{};
    const address = cpu.readRegister(base);
    if (address >> 24 != 6 or address & 1 != 0) return .{};

    const pc = cpu.instruction_address;
    const code = bus.iwram[pc % bus.iwram.len ..];
    const max_fill = 128;
    const cycles_per_store = 2;
    const capacity = @min(max_fill, limit, budget / cycles_per_store, (code.len -| 8) / 4);
    var count: u32 = 0;
    while (count < capacity) : (count += 1) {
        if (std.mem.readInt(u32, code[count * 4 ..][0..4], .little) != word) break;
    }
    if (count < 2) return .{};
    const output = bus.ramTransferSpan(u16, address, count) orelse return .{};
    const value: u16 = @truncate(cpu.readRegister(source));
    const samples: [max_fill]u16 = @splat(std.mem.nativeToLittle(u16, value));
    bus.copyMappedVram(u16, address, output, std.mem.sliceAsBytes(samples[0..count]));
    cpu.writeGeneralRegister(base, address + count * 2);
    cpu.instruction_address = pc + count * 4;
    queue.* = .{
        bus.iwramWord(cpu.instruction_address),
        bus.iwramWord(cpu.instruction_address + 4),
    };
    return .{ .steps = count, .cycles = cycles_per_store * count };
}

test "An indexed ARM jump batches VRAM stores across the background boundary" {
    const Machine = @import("machine.zig");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    const pc = Bus.iwram_base + 0x200;
    bus.writeData(u32, pc, 0xe08f_f106); // ADD pc, pc, r6, LSL #2.
    for (0..20) |index| {
        bus.writeData(u32, pc + 8 + @as(u32, @intCast(4 * index)), 0xe0c5_70b2);
    }
    const destination = Bus.vram_base + 0xfff0;
    bus.writeData(u16, destination + 2, 0x527a); // An unchanged halfword.
    machine.cpu.instruction_address = pc;
    machine.cpu.cpsr = 0x1f;
    machine.cpu.registers[5] = destination;
    machine.cpu.registers[6] = 2;
    machine.cpu.registers[7] = 0x527a;
    machine.cpu.refillArmPipeline(bus);

    var reference = machine;
    const steps = 13;
    for (0..steps) |_| try reference.stepTimed();
    const budget = reference.elapsed_cycles;
    const run = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, budget, false);
    try std.testing.expectEqual(steps, run.steps);
    try std.testing.expectEqual(budget, run.cycles);
    bus.advanceWithinDisplayInterval(run.cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
}

pub noinline fn copy(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const source = cpu.registers[0];
    const destination = cpu.registers[1];
    if (source >> 24 != 6 or destination >> 24 != 6 or destination & 3 != 0 or
        cpu.mode() == .fiq or
        bus.matrix != null or bus.observed_read != null or bus.immediate_dma_at != null or
        bus.dma_active) return .{};
    const pc = cpu.instruction_address;
    const offset = pc % bus.iwram.len;
    const code = bus.iwram[offset..];
    const count_bytes = queue[1] == subtract;
    const remaining = cpu.registers[2];
    if (count_bytes and remaining == 0) return .{};
    const byte_count: u32 = if (count_bytes) @min(remaining, 4) else 4;
    const partial = byte_count < 4;
    const steps: usize = if (count_bytes) byte_count * 6 - 3 else straight.len;
    const instructions: []const u32 = if (count_bytes) counted[0..steps] else &straight;
    const size = steps * 4;
    if (code.len < size + 8 or limit < steps) return .{};
    if (!matches(code, instructions)) return .{};

    const threshold = cpu.registers[9];
    const partial_stores: u64 = if (count_bytes)
        byte_count - @max(1, @min(byte_count, threshold))
    else
        0;
    // A partial word takes a two-fetch branch instead of the final two-beat store.
    const period = steps + 2 + 2 * byte_count + partial_stores * 2;
    if (budget < period) return .{};
    const exit = if (partial)
        @import("arm.zig").armBranchTarget(
            pc + @as(u32, @intCast(size - 4)),
            instructions[steps - 1],
        )
    else
        0;
    if (partial and (exit >> 24 != 3 or (exit + 4) >> 24 != 3)) return .{};
    var count: u32 = 1;
    if (!count_bytes) {
        const capacity = @min(4, limit / steps, budget / period, (code.len - 8) / size);
        while (count < capacity) : (count += 1) {
            if (!matches(code[count * size ..], instructions)) break;
        }
    }

    const input = bus.ramTransferSpan(u8, source, count * byte_count) orelse return .{};
    const output = bus.ramTransferSpan(u32, destination, count) orelse return .{};
    if (count_bytes) {
        // Intermediate stores can feed subsequent source bytes in an overlapping copy.
        const from = @intFromPtr(input.ptr);
        const to = @intFromPtr(output.ptr);
        if (partial_stores != 0 and from < to + 4 and to < from + byte_count) return .{};
    }

    var word: u32 = undefined;
    for (0..count) |index| {
        const address = destination + @as(u32, @intCast(index * 4));
        const bytes = output[index * 4 ..][0..4];
        const samples = input[index * byte_count ..];
        word = switch (byte_count) {
            1 => samples[0],
            2 => std.mem.readInt(u16, samples[0..2], .little),
            3 => std.mem.readInt(u24, samples[0..3], .little),
            4 => std.mem.readInt(u32, samples[0..4], .little),
            else => unreachable,
        };
        if (count_bytes) {
            if (byte_count > 1 and threshold <= 1) {
                bus.storeMappedVram(u32, address, bytes, word & 0xff);
            }
            if (byte_count > 2 and threshold <= 2) {
                bus.storeMappedVram(u32, address, bytes, word & 0xffff);
            }
            if (!partial and threshold <= 3) {
                bus.storeMappedVram(u32, address, bytes, word & 0xff_ffff);
            }
        }
        if (!partial) bus.storeMappedVram(u32, address, bytes, word);
    }
    if (count_bytes) {
        const before = remaining - (byte_count - 1);
        const last = Cpu.addWithCarry(before, ~@as(u32, 1), true);
        cpu.registers[2] = last.value;
        cpu.writeFlags(last.flags);
    }
    cpu.registers[0] = source + count * byte_count;
    if (!partial) cpu.registers[1] = destination + count * 4;
    if (byte_count != 1) cpu.registers[3] = word >> @intCast((byte_count - 1) * 8);
    cpu.registers[8] = word;
    cpu.instruction_address = if (partial) exit else pc + @as(u32, @intCast(count * size));
    queue.* = .{
        bus.iwramWord(cpu.instruction_address),
        bus.iwramWord(cpu.instruction_address + 4),
    };
    cpu.internal_cycles += count * byte_count;
    return .{ .steps = count * steps, .cycles = count * period };
}

fn matches(code: []const u8, instructions: []const u32) bool {
    for (instructions, 0..) |word, i| {
        if (std.mem.readInt(u32, code[i * 4 ..][0..4], .little) != word) return false;
    }
    return true;
}

test "ARM byte packing preserves ordered VRAM stores and flags" {
    const Machine = @import("machine.zig");
    for (0..5) |bytes| {
        const with_count = bytes != 0;
        var initial: Machine = undefined;
        initial.initCartridge(&.{});
        const bus = &initial.bus;
        const pc = Bus.iwram_base + 0x500;
        const input = Bus.vram_base + 1;
        const destination = Bus.vram_base + if (with_count) @as(u32, 32) else 4;
        for (0..16) |i| {
            const address = Bus.vram_base + @as(u32, @intCast(i * 2));
            bus.writeData(u16, address, @intCast(0x101 * i));
        }
        const pattern: []const u32 = if (with_count) &counted else &straight;
        const groups: usize = if (with_count) 1 else 4;
        for (0..groups) |group| {
            for (pattern, 0..) |word, i| {
                bus.writeData(u32, pc + @as(u32, @intCast((group * pattern.len + i) * 4)), word);
            }
        }
        initial.cpu.instruction_address = pc;
        initial.cpu.registers[0] = input;
        initial.cpu.registers[1] = destination;
        initial.cpu.registers[2] = @intCast(bytes);
        initial.cpu.registers[9] = 2;
        initial.cpu.refillArmPipeline(bus);
        var reference = initial;
        const limit = if (with_count) bytes * 6 - 3 else groups * pattern.len;
        for (0..limit) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const span = initial.cpu.runMappedArm(bus, bus.codeMapping(.iwram), limit, budget, false);
        try std.testing.expectEqual(limit, span.steps);
        try std.testing.expectEqual(budget, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, initial.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}
