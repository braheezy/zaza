//! Batch byte operations followed by a conditional ARM IWRAM table dispatch.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");

const operand = 0xe4d5_0001; // LDRB r0, [r5], #1.
const read = 0xe7dd_3000; // LDRB r3, [sp, r0].
const rotate = [_]u32{
    0xe31a_0102, // TST r10, #0x80000000.
    0x1383_3c01, // ORRNE r3, r3, #256.
    0xe1a0_af83, // LSL r10, r3, #31.
    0xe1a0_30a3, // LSR r3, r3, #1.
    0xe7cd_3000, // STRB r3, [sp, r0].
};
const opcode_fetch = 0xb4d5_1001; // LDRBLT r1, [r5], #1.
const opcode_jump = 0xb79c_f101; // LDRLT pc, [r12, r1, LSL #2].

pub inline fn starts(queue: [2]u32) bool {
    return queue[0] == operand and queue[1] == read;
}

pub noinline fn run(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (limit < 6 or bus.observed_read != null or bus.dma_active or
        bus.immediate_dma_at != null or bus.matrix != null) return .{};
    const pc = cpu.instruction_address;
    const offset = pc % bus.iwram.len;
    const live = bus.iwram[offset..];
    if (live.len < 32) return .{};
    const action = std.mem.readInt(u32, live[8..12], .little);
    const is_rotate = action == rotate[0];
    const steps: usize = if (is_rotate) 10 else 6;
    const tail = (steps - 3) * 4;
    const size = steps * 4;
    if (limit < steps or live.len < size + 8) return .{};
    if (is_rotate) {
        inline for (rotate[1..], 3..) |word, index| {
            if (std.mem.readInt(u32, live[index * 4 ..][0..4], .little) != word) return .{};
        }
    } else if (action != 0xe203_70ff and action != 0xe203_80ff and action != 0xe203_90ff) {
        return .{}; // AND r7/r8/r9, r3, #255.
    }
    const add = std.mem.readInt(u32, live[tail..][0..4], .little);
    if (add & 0xffff_f000 != 0xe294_4000 or
        std.mem.readInt(u32, live[tail + 4 ..][0..4], .little) != opcode_fetch or
        std.mem.readInt(u32, live[tail + 8 ..][0..4], .little) != opcode_jump) return .{};

    const arith = Cpu.addWithCarry(
        cpu.registers[4],
        @import("arm.zig").armImmediateValue(@truncate(add)),
        false,
    );
    const jump = arith.flags.negative != arith.flags.overflow;
    const source = cpu.registers[5];
    const stack = cpu.readRegister(Cpu.stack_pointer);
    if (source >> 24 != 2 or stack >> 24 != 3) return .{};
    const source_offset = source % bus.ewram.len;
    if (jump and source_offset + 2 > bus.ewram.len) return .{};
    // The two byte loads cost six cycles beyond their fetches. A taken
    // dispatch adds one more EWRAM load and the IWRAM table read and refill.
    const cycles: u64 = steps + 6 + @as(u64, @intFromBool(is_rotate)) +
        (if (jump) @as(u64, 8) else 0);
    if (cycles > budget) return .{};

    const index = bus.ewram[source_offset];
    const address = stack +% index;
    if (address >> 24 != 3) return .{};
    const byte_offset = address % bus.iwram.len;
    if (is_rotate and byte_offset >= offset and byte_offset < offset + size + 8) return .{};
    const byte = bus.iwram[byte_offset];
    var result: u32 = byte;
    var target = pc + @as(u32, @intCast(size));
    var opcode: u8 = undefined;
    if (jump) {
        opcode = bus.ewram[source_offset + 1];
        const slot = cpu.registers[12] +% (@as(u32, opcode) * 4);
        if (slot >> 24 != 3 or slot & 3 != 0) return .{};
        if (is_rotate and slot % bus.iwram.len == (byte_offset & ~@as(usize, 3))) return .{};
        target = bus.iwramWord(slot) & ~@as(u32, 3);
        if (target >> 24 != 3 or (target + 4) >> 24 != 3) return .{};
    }

    if (is_rotate) {
        result = (@as(u32, byte) >> 1) | ((cpu.registers[10] >> 31) << 7);
        cpu.registers[10] = @as(u32, byte) << 31;
        bus.iwram[byte_offset] = @truncate(result);
    } else {
        const register: u4 = @truncate(action >> 12);
        cpu.registers[register] = byte;
    }
    cpu.registers[0] = index;
    cpu.registers[3] = result;
    cpu.registers[4] = arith.value;
    cpu.registers[5] = source + 1 + @as(u32, @intFromBool(jump));
    if (jump) cpu.registers[1] = opcode;
    cpu.writeFlags(arith.flags);
    cpu.instruction_address = target;
    queue.* = .{ bus.iwramWord(target), bus.iwramWord(target + 4) };
    cpu.internal_cycles += if (jump) @as(u64, 4) else 2;
    bus.iwram_data_cycles += 1 + @as(u64, @intFromBool(is_rotate)) + @intFromBool(jump);
    return .{ .steps = steps, .cycles = cycles };
}

test "indexed ARM byte operations preserve taken and untaken table dispatch" {
    const Machine = @import("machine.zig");
    for ([_]bool{ false, true }) |rotating| {
        for ([_]u32{ 0, 0xf000_0000 }) |counter| {
            var machine: Machine = undefined;
            machine.initCartridge(&.{});
            const bus = &machine.bus;
            const pc = Bus.iwram_base + 0x100;
            const destination = Bus.iwram_base + 0x300;
            const table = Bus.iwram_base + 0x700;
            const action: []const u32 = if (rotating) &rotate else &.{0xe203_90ff};
            const words = [_]u32{ operand, read };
            for (words, 0..) |word, index| {
                bus.writeData(u32, pc + @as(u32, @intCast(index * 4)), word);
            }
            for (action, 2..) |word, index| {
                bus.writeData(u32, pc + @as(u32, @intCast(index * 4)), word);
            }
            const tail = pc + @as(u32, @intCast((words.len + action.len) * 4));
            bus.writeData(u32, tail, 0xe294_4405);
            bus.writeData(u32, tail + 4, opcode_fetch);
            bus.writeData(u32, tail + 8, opcode_jump);
            bus.writeData(u32, table + 12, destination + 8);
            bus.writeData(u8, Bus.ewram_base, 5);
            bus.writeData(u8, Bus.ewram_base + 1, 3);
            bus.writeData(u8, destination + 5, 0x53);
            machine.cpu.cpsr = 0x1f;
            machine.cpu.instruction_address = pc;
            machine.cpu.registers[4] = counter;
            machine.cpu.registers[5] = Bus.ewram_base;
            machine.cpu.registers[10] = 0x8000_0000;
            machine.cpu.registers[12] = table;
            machine.cpu.registers[13] = destination;
            machine.cpu.refillArmPipeline(bus);
            var reference = machine;
            const steps = words.len + action.len + 3;
            for (0..steps) |_| try reference.stepTimed();
            const budget = reference.elapsed_cycles;
            const code = bus.codeMapping(.iwram);
            const span = machine.cpu.runMappedArm(bus, code, steps, budget, true);
            try std.testing.expectEqual(steps, span.steps);
            try std.testing.expectEqual(budget, span.cycles);
            bus.advanceWithinDisplayInterval(span.cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, bus.*);
        }
    }
}
