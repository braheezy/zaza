//! Batch taken iterations of an IWRAM ARM indexed bitmap blit.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const instructions = [_]u32{
    0xe591_7000, // LDR r7, [r1].
    0xe7d8_2449, // LDRB r2, [r8, r9, ASR #8].
    0xe089_900a, // ADD r9, r9, r10.
    0xe352_0000, // CMP r2, #0.
    0x13c7_70ff, // BICNE r7, r7, #0xff.
    0x1087_7002, // ADDNE r7, r7, r2.
    0xe7d8_2449,
    0xe089_900a,
    0xe352_0000,
    0x13c7_7cff, // BICNE r7, r7, #0xff00.
    0x1087_7402, // ADDNE r7, r7, r2, LSL #8.
    0xe7d8_2449,
    0xe089_900a,
    0xe352_0000,
    0x13c7_78ff, // BICNE r7, r7, #0xff0000.
    0x1087_7802, // ADDNE r7, r7, r2, LSL #16.
    0xe7d8_2449,
    0xe089_900a,
    0xe352_0000,
    0x13c7_74ff, // BICNE r7, r7, #0xff000000.
    0x1087_7c02, // ADDNE r7, r7, r2, LSL #24.
    0xe581_7000, // STR r7, [r1].
    0xe281_1004, // ADD r1, r1, #4.
    0xe256_6001, // SUBS r6, r6, #1.
    0x1aff_ffe6, // BNE to the word load.
};

const internal_cycles = 5; // Four byte loads and one word load.
const cycles_per_word: u64 = instructions.len + 2 + internal_cycles +
    4 * timing.ramAccessCycles(u8, 2) + 2 * timing.ramAccessCycles(u32, 6);
pub const entry = instructions[0];

pub inline fn starts(pair: [2]u32) bool {
    return pair[0] == instructions[0] and pair[1] == instructions[1];
}

/// Enter at the word load with the live queue from the unbanked ARM runner.
pub noinline fn repeat(
    cpu: *Cpu,
    bus: *Bus,
    pc: u32,
    pair: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (limit < instructions.len or budget < cycles_per_word or
        !starts(pair) or
        bus.observed_read != null or bus.dma_active or bus.immediate_dma_at != null) return .{};

    const offset = pc % bus.iwram.len;
    const code_size = instructions.len * @sizeOf(u32);
    if (offset + code_size + 8 > bus.iwram.len) return .{};
    const encoded = comptime blk: {
        var bytes: [code_size]u8 = undefined;
        for (instructions, 0..) |word, index| {
            std.mem.writeInt(u32, bytes[index * 4 ..][0..4], word, .little);
        }
        break :blk bytes;
    };
    // Later iterations refill both prefetched words from the live code.
    if (!std.mem.eql(u8, bus.iwram[offset..][0..code_size], &encoded)) return .{};

    const destination = cpu.registers[1];
    const remaining = cpu.registers[6];
    if (remaining <= 1 or destination & 3 != 0 or destination < Bus.vram_base or
        destination >= Bus.vram_base + bus.vram.len) return .{};
    const mapped_words = (Bus.vram_base + bus.vram.len - destination) / 4;
    // The final iteration falls through and is left to the instruction runner.
    const words: u32 = @intCast(@min(limit / instructions.len, budget / cycles_per_word, remaining - 1, mapped_words));
    const output = bus.ramWordSpan(destination, words) orelse return .{};

    const source = cpu.registers[8];
    var phase: i32 = @bitCast(cpu.registers[9]);
    const stride: i32 = @bitCast(cpu.registers[10]);
    const last_phase = @as(i64, phase) + @as(i64, stride) * (4 * @as(i64, words) - 1);
    // Without a signed wrap the effective addresses are monotonic. Validate
    // both endpoints before writing any pixels. The unused final phase may wrap.
    if (last_phase < std.math.minInt(i32) or last_phase > std.math.maxInt(i32)) return .{};
    const first_address = @as(i64, source) + (phase >> 8);
    const last_address = @as(i64, source) + (last_phase >> 8);
    if (first_address >> 24 != 2 or last_address >> 24 != 2) return .{};

    var last_byte: u8 = undefined;
    for (0..words) |index| {
        const pixels = output[4 * index ..][0..4];
        var samples: @Vector(4, u8) = undefined;
        inline for (0..4) |lane| {
            const displacement: u32 = @bitCast(phase >> 8);
            samples[lane] = bus.ewram[(source +% displacement) % bus.ewram.len];
            phase +%= stride;
        }
        const blended: [4]u8 = @select(u8, samples != @as(@Vector(4, u8), @splat(0)), samples, pixels.*);
        const address = destination + @as(u32, @intCast(index)) * 4;
        bus.storeMappedVram(u32, address, pixels, std.mem.readInt(u32, &blended, .little));
        last_byte = samples[3];
    }

    cpu.registers[1] = destination + 4 * words;
    cpu.registers[2] = last_byte;
    cpu.registers[6] = remaining - words;
    cpu.registers[7] = std.mem.readInt(u32, output[output.len - 4 ..][0..4], .little);
    cpu.registers[9] = @bitCast(phase);
    cpu.writeFlags(Cpu.addWithCarry(remaining - words + 1, ~@as(u32, 1), true).flags);
    cpu.internal_cycles += @as(u64, words) * internal_cycles;
    return .{ .steps = words * instructions.len, .cycles = words * cycles_per_word };
}

test "IWRAM ARM indexed bitmap blits match timed execution" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{0} ** 4;
    const start = Bus.iwram_base;
    const branch = start + (instructions.len - 1) * 4;
    // Three taken iterations, followed by the fallthrough and its final flags.
    const limit = 1 + 4 * instructions.len;
    for ([_]i32{ 255, -383 }) |stride| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        for (instructions, 0..) |word, index| {
            std.mem.writeInt(u32, bus.iwram[4 * index ..][0..4], word, .little);
        }
        // Read across an EWRAM mirror and write across the VRAM revision boundary.
        for (0..24) |i| {
            const offset = (bus.ewram.len - 12 + i) % bus.ewram.len;
            bus.ewram[offset] = if (i % 3 == 0) 0 else @intCast(i);
        }
        const destination = Bus.vram_base + 0xfff8;
        @memset(bus.ramWordSpan(destination, 4).?, 0x82);
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = branch;
        machine.cpu.registers[1] = destination;
        machine.cpu.registers[6] = 4;
        machine.cpu.registers[8] = Bus.ewram_base + bus.ewram.len;
        machine.cpu.registers[9] = if (stride < 0) 11 * 256 else @bitCast(@as(i32, -5 * 256));
        machine.cpu.registers[10] = @bitCast(stride);
        machine.cpu.refillArmPipeline(bus);

        var reference = machine;
        for (0..limit) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const pair: [2]u32 = instructions[0..2].*;
        try std.testing.expectEqual(0, repeat(&machine.cpu, bus, start, pair, limit, cycles_per_word - 1).steps);
        bus.iwram[8] ^= 1;
        try std.testing.expectEqual(0, repeat(&machine.cpu, bus, start, pair, limit, budget).steps);
        bus.iwram[8] ^= 1;
        bus.iwram[0] ^= 1;
        try std.testing.expectEqual(0, repeat(&machine.cpu, bus, start, pair, limit, budget).steps);
        bus.iwram[0] ^= 1;

        const original_phase = machine.cpu.registers[9];
        machine.cpu.registers[9] = std.math.maxInt(i32);
        machine.cpu.registers[10] = 1;
        try std.testing.expectEqual(0, repeat(&machine.cpu, bus, start, pair, limit, budget).steps);
        machine.cpu.registers[9] = original_phase;
        machine.cpu.registers[10] = @bitCast(stride);

        const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), limit, budget, false);
        try std.testing.expectEqual(limit, span.steps);
        try std.testing.expectEqual(budget, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}
