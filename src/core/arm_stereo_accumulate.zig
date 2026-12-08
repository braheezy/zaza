//! Batch taken iterations of an IWRAM ARM stereo sample accumulation loop.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const instructions = [_]u32{
    0xe1a0_a722, // LSR r10, r2, #14.
    0xe191_90da, // LDRSB r9, [r1, r10].
    0xe1d0_a0f0, // LDRSH r10, [r0].
    0xe00b_0997, // MUL r11, r7, r9.
    0xe08a_a34b, // ADD r10, r10, r11, ASR #6.
    0xe0c0_a0b2, // STRH r10, [r0], #2.
    0xe1d0_a0f0, // LDRSH r10, [r0].
    0xe00b_0998, // MUL r11, r8, r9.
    0xe08a_a34b, // ADD r10, r10, r11, ASR #6.
    0xe0c0_a0b2, // STRH r10, [r0], #2.
    0xe082_2003, // ADD r2, r2, r3.
    0xe150_0006, // CMP r0, r6.
    0xbaff_fff2, // BLT to LSR.
};
pub const backedge = instructions[instructions.len - 1];

const clamp_instructions = [_]u32{
    0xe0d0_c0f2, // LDRSH r12, [r0], #2.
    0xe37c_007f, // CMN r12, #127.
    0xd3e0_c07e, // MVNLE r12, #126.
    0xe35c_007f, // CMP r12, #127.
    0xa3a0_c07f, // MOVGE r12, #127.
    0xe4c1_c001, // STRB r12, [r1], #1.
    0xe0d0_c0f2,
    0xe37c_007f,
    0xd3e0_c07e,
    0xe35c_007f,
    0xa3a0_c07f,
    0xe4c2_c001, // STRB r12, [r2], #1.
    0xe150_0003, // CMP r0, r3.
    0xbaff_fff1, // BLT to the first load.
};
pub const clamp_backedge = clamp_instructions[clamp_instructions.len - 1];

fn verifiedCode(comptime words: []const u32, bus: *Bus, pc: u32, pair: [2]u32) ?[]const u8 {
    const lookahead = words.len * 4 + 8;
    const offset = pc % bus.iwram.len;
    if (pair[0] != words[0] or pair[1] != words[1] or offset + lookahead > bus.iwram.len or
        bus.observed_read != null) return null;
    const code = bus.iwram[offset..][0..lookahead];
    const encoded = comptime blk: {
        var bytes: [words.len * 4]u8 = undefined;
        for (words, 0..) |word, index| {
            std.mem.writeInt(u32, bytes[index * 4 ..][0..4], word, .little);
        }
        break :blk bytes;
    };
    if (!std.mem.eql(u8, code[8..encoded.len], encoded[8..])) return null;
    return code;
}

fn overlaps(a: []const u8, b: []const u8) bool {
    const a_start = @intFromPtr(a.ptr);
    const b_start = @intFromPtr(b.ptr);
    return a_start < b_start + b.len and b_start < a_start + a.len;
}

/// Enter after the backedge from an unbanked ARM runner with a known device deadline.
pub noinline fn repeat(
    cpu: *Cpu,
    bus: *Bus,
    pc: u32,
    pair: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const count = instructions.len;
    if (limit < count or budget < count) return .{};
    const code = verifiedCode(&instructions, bus, pc, pair) orelse return .{};

    const output = cpu.registers[0];
    const end = cpu.registers[6];
    const region: u8 = @truncate(output >> 24);
    if ((region != 2 and region != 3) or end >> 24 != region or end <= output +| 4 or
        output & 3 != 0) return .{};
    const possible: u32 = @intCast(@min(limit / count, (end - output - 1) / 4, budget / count));
    if (possible == 0) return .{};
    const destinations = bus.ramWordSpan(output, possible) orelse return .{};
    if (region == 3 and overlaps(destinations, code)) return .{};

    const halfword_cycles = timing.ramAccessCycles(u16, region);
    // Three loads complete internally. Each multiply takes one cycle for a signed byte.
    const internal = 5;
    const base_cycles = count + 2 + 4 * @as(u64, halfword_cycles) + internal;
    var run: Cpu.InstructionRun = .{};
    var phase = cpu.registers[2];
    var last_sample: u32 = 0;
    var last_mix: u32 = 0;
    var last_product: u32 = 0;
    for (0..possible) |index| {
        const address = cpu.registers[1] +% (phase >> 14);
        const offset = address & 0x01ff_ffff;
        const source_region: u8 = @truncate(address >> 24);
        var sample_cycles: u8 = undefined;
        const byte = if (bus.workRamBytes(u8, address)) |ram| ram: {
            sample_cycles = timing.ramAccessCycles(u8, source_region);
            break :ram ram[0];
        } else rom: {
            if (source_region < 8 or source_region >= 13 or offset >= bus.rom.len or
                bus.matrix != null or bus.gpioRegister(address)) break;
            // The IWRAM fetch precedes each ROM data access, breaking its sequence.
            sample_cycles = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, @truncate(address >> 25));
            break :rom bus.rom[offset];
        };
        if (budget - run.cycles < base_cycles + sample_cycles) break;
        const word = destinations[index * 4 ..][0..4];
        const sample: u32 = @bitCast(@as(i32, @as(i8, @bitCast(byte))));
        const left = accumulate(word[0..2], sample *% cpu.registers[7]);
        const right_product = sample *% cpu.registers[8];
        const right = accumulate(word[2..4], right_product);
        std.mem.writeInt(u16, word[0..2], @truncate(left), .little);
        std.mem.writeInt(u16, word[2..4], @truncate(right), .little);
        phase +%= cpu.registers[3];
        last_sample = sample;
        last_mix = right;
        last_product = right_product;
        if (source_region == 3) bus.iwram_data_cycles += sample_cycles;
        run.steps += count;
        run.cycles += base_cycles + sample_cycles;
    }
    if (run.steps == 0) return run;
    const iterations = run.steps / count;
    cpu.registers[0] += @intCast(iterations * 4);
    cpu.registers[2] = phase;
    cpu.registers[9..12].* = .{ last_sample, last_mix, last_product };
    cpu.writeFlags(Cpu.addWithCarry(cpu.registers[0], ~end, true).flags);
    cpu.internal_cycles += iterations * internal;
    if (region == 3) bus.iwram_data_cycles += iterations * 4 * halfword_cycles;
    return run;
}

/// Convert accumulated signed halfwords to two streams of clipped PCM bytes.
pub noinline fn clampToBytes(
    cpu: *Cpu,
    bus: *Bus,
    pc: u32,
    pair: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const count = clamp_instructions.len;
    if (limit < count or budget < count) return .{};
    const code = verifiedCode(&clamp_instructions, bus, pc, pair) orelse return .{};
    const source = cpu.registers[0];
    const end = cpu.registers[3];
    const source_region: u8 = @truncate(source >> 24);
    const left_region: u8 = @truncate(cpu.registers[1] >> 24);
    const right_region: u8 = @truncate(cpu.registers[2] >> 24);
    if ((source_region != 2 and source_region != 3) or
        (left_region != 2 and left_region != 3) or
        (right_region != 2 and right_region != 3) or
        end >> 24 != source_region or end <= source +| 4 or source & 3 != 0) return .{};
    const internal = 2;
    const read = timing.ramAccessCycles(u16, source_region);
    const write_left = timing.ramAccessCycles(u8, left_region);
    const write_right = timing.ramAccessCycles(u8, right_region);
    const period = count + 2 + internal + 2 * @as(u64, read) + write_left + write_right;
    const iterations: u32 = @intCast(@min(limit / count, (end - source - 1) / 4, budget / period));
    if (iterations == 0) return .{};
    const samples = bus.ramWordSpan(source, iterations) orelse return .{};
    const left = bus.ramTransferSpan(u8, cpu.registers[1], iterations) orelse return .{};
    const right = bus.ramTransferSpan(u8, cpu.registers[2], iterations) orelse return .{};
    if ((left_region == 3 and overlaps(left, code)) or
        (right_region == 3 and overlaps(right, code))) return .{};
    var last: i32 = 0;
    for (0..iterations) |index| {
        const pair_bytes = samples[index * 4 ..][0..4];
        const clipped = std.math.clamp(std.mem.readInt(i16, pair_bytes[0..2], .little), -127, 127);
        left[index] = @bitCast(@as(i8, @intCast(clipped)));
        last = std.math.clamp(std.mem.readInt(i16, pair_bytes[2..4], .little), -127, 127);
        right[index] = @bitCast(@as(i8, @intCast(last)));
    }
    cpu.registers[0] += iterations * 4;
    cpu.registers[1] += iterations;
    cpu.registers[2] += iterations;
    cpu.registers[12] = @bitCast(last);
    cpu.writeFlags(Cpu.addWithCarry(cpu.registers[0], ~end, true).flags);
    cpu.internal_cycles += @as(u64, iterations) * internal;
    if (source_region == 3) bus.iwram_data_cycles += @as(u64, iterations) * 2 * read;
    if (left_region == 3) bus.iwram_data_cycles += @as(u64, iterations) * write_left;
    if (right_region == 3) bus.iwram_data_cycles += @as(u64, iterations) * write_right;
    return .{ .steps = iterations * count, .cycles = iterations * period };
}

inline fn accumulate(bytes: *const [2]u8, product: u32) u32 {
    const old: i32 = std.mem.readInt(i16, bytes, .little);
    const scaled = @as(i32, @bitCast(product)) >> 6;
    return @bitCast(old +% scaled);
}

test "ARM stereo accumulation matches timed stepping through the taken backedge" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 0x80, 0x70, 0xfe, 0x11, 0x08, 0x2c, 0x55, 0xff };
    for ([_]u32{ Bus.iwram_base, Bus.ewram_base }) |region| {
        const output = region + 0x1000;
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        const start = Bus.iwram_base + 0x100;
        const code = bus.codeMapping(.iwram);
        for (instructions, 0..) |word, index| {
            std.mem.writeInt(u32, bus.iwram[0x100 + index * 4 ..][0..4], word, .little);
        }
        const bytes = bus.ramWordSpan(output, 5).?;
        @memset(bytes, 0x82);
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = start;
        machine.cpu.registers[0] = output;
        machine.cpu.registers[1] = if (region == Bus.iwram_base) Bus.rom_base else Bus.iwram_base + 0x200;
        @memcpy(bus.iwram[0x200..][0..rom.len], &rom);
        machine.cpu.registers[3] = 1 << 14;
        machine.cpu.registers[6] = output + 20;
        machine.cpu.registers[7] = 100;
        machine.cpu.registers[8] = @bitCast(@as(i32, -70));
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;
        const limit = 4 * instructions.len;
        for (0..limit) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const queue = machine.cpu.pipeline.?;
        try std.testing.expectEqual(0, repeat(&machine.cpu, bus, start, queue, limit, 1).steps);
        bus.iwram[0x108] ^= 1;
        try std.testing.expectEqual(0, repeat(&machine.cpu, bus, start, queue, limit, budget).steps);
        bus.iwram[0x108] ^= 1;
        const mixed = machine.cpu.runMappedArm(bus, code, limit, budget, false);
        try std.testing.expectEqual(limit, mixed.steps);
        try std.testing.expectEqual(budget, mixed.cycles);
        bus.advanceWithinDisplayInterval(mixed.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}

test "ARM PCM clipping matches timed stepping with overlapping sound buffers" {
    const Machine = @import("machine.zig");
    const samples = [_]i16{ -128, 8192, 127, -32768, -60, 43, 32767, 128, 0, 0 };
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    const pc = Bus.iwram_base + 0x100;
    for (clamp_instructions, 0..) |word, index| {
        std.mem.writeInt(u32, bus.iwram[0x100 + index * 4 ..][0..4], word, .little);
    }
    for (samples, 0..) |sample, index| {
        std.mem.writeInt(i16, bus.iwram[0x200 + index * 2 ..][0..2], sample, .little);
    }
    machine.cpu.cpsr = 0x1f;
    machine.cpu.instruction_address = pc;
    machine.cpu.registers[0..4].* = .{
        Bus.iwram_base + 0x200,
        Bus.iwram_base + 0x202,
        Bus.ewram_base,
        Bus.iwram_base + 0x200 + 2 * samples.len,
    };
    machine.cpu.refillArmPipeline(bus);
    var reference = machine;
    const limit = 4 * clamp_instructions.len;
    for (0..limit) |_| try reference.stepTimed();
    const budget = reference.elapsed_cycles;
    const code = bus.codeMapping(.iwram);
    const span = machine.cpu.runMappedArm(bus, code, limit, budget, false);
    try std.testing.expectEqual(limit, span.steps);
    try std.testing.expectEqual(budget, span.cycles);
    bus.advanceWithinDisplayInterval(span.cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
}
