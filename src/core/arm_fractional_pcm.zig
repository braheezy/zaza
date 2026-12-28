//! Batch interpolated and packed signed PCM accumulators.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const load = 0xe895_4403;
const multiply = 0x1009_0c97;
const multiply_al = 0xe009_0c97;
const sample_count = 4;
const word_count = 1 + sample_count * 9 + 1;
const Stride = enum { indexed, unit, fractional };

const packed_samples = 16;
const packed_words = packed_samples * 9 / 2;
const packed_code = blk: {
    var words: [packed_words]u32 = undefined;
    var i = 0;
    for (0..packed_samples) |sample_index| {
        const lane: u32 = @intCast(6 + 2 * (sample_index / 4) + sample_index % 2);
        words[i] = 0xe1d3_e0d0; // LDRSB lr, [r3].
        words[i + 1] = if (sample_index % 4 < 2)
            0x1020_049e | lane << 16 | lane << 12 // MLANE lane, lr, r4, lane.
        else
            0xe00e_049e; // MUL lr, lr, r4.
        i += 2;
        if (sample_index % 4 >= 2) {
            words[i] = 0xe080_080e | lane << 16 | lane << 12 |
                (if (sample_index == 6) @as(u32, 1 << 20) else 0);
            i += 1;
        }
        words[i] = if (sample_index == 12 or sample_index == 14) 0xe091_1005 else 0xe0b1_1005;
        words[i + 1] = 0xe0b3_3002;
        i += 2;
    }
    break :blk words;
};
const packed_body = blk: {
    var bytes: [(packed_words - 2) * 4]u8 = undefined;
    for (packed_code[2..], 0..) |word, index| {
        std.mem.writeInt(u32, bytes[index * 4 ..][0..4], word, .little);
    }
    break :blk bytes;
};

pub const signed_pcm_entry = packed_code[0];

pub inline fn startsSignedPcm(queue: [2]u32) bool {
    return queue[0] == signed_pcm_entry and queue[1] == packed_code[1];
}

pub noinline fn mixSignedPcm(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    if (limit < packed_words or budget < packed_words + packed_samples * 4 or
        bus.matrix != null or bus.observed_read != null or bus.dma_active or
        bus.immediate_dma_at != null) return .{};
    const pc = cpu.instruction_address;
    const code_offset = pc % bus.iwram.len;
    const code_bytes = packed_words * 4;
    if (code_offset + code_bytes + 8 > bus.iwram.len or
        (pc + code_bytes + 4) >> 24 != 3 or
        !std.mem.eql(u8, bus.iwram[code_offset + 8 ..][0..packed_body.len], &packed_body)) return .{};

    var accumulators: [8]u32 = undefined;
    for (&accumulators, 6..) |*value, register| value.* = cpu.readRegister(@intCast(register));
    const gain = cpu.registers[4];
    const whole = cpu.registers[2];
    const fraction = cpu.registers[5];
    var phase = cpu.registers[1];
    var source = cpu.registers[3];
    var flags = cpu.readFlags();
    var lr: u32 = undefined;
    const multiply_cycles = timing.multiplyCycles(gain, true);
    var internal: u64 = packed_samples;
    var data_cycles: u64 = 0;
    // Each signed sample load follows a work RAM instruction fetch.
    for (0..packed_samples) |index| {
        const offset = source & 0x01ff_ffff;
        if (source < Bus.rom_base or source >= 0x0d00_0000 or
            offset >= bus.rom.len or bus.gpioRegister(source)) return .{};
        data_cycles += timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, @truncate(source >> 25));
        lr = Cpu.signExtendByte(bus.rom[offset]);
        const lane = 2 * (index / 4) + index % 2;
        if (index % 4 < 2) {
            if (!flags.zero) {
                accumulators[lane] +%= lr *% gain;
                internal += @as(u64, multiply_cycles) + 1;
            }
        } else {
            lr *%= gain;
            internal += multiply_cycles;
            const sum = Cpu.addWithCarry(accumulators[lane], lr << 16, false);
            accumulators[lane] = sum.value;
            if (index == 6) flags = sum.flags;
        }
        const phase_step = Cpu.addWithCarry(phase, fraction, flags.carry and index != 12 and index != 14);
        phase = phase_step.value;
        const next = Cpu.addWithCarry(source, whole, phase_step.flags.carry);
        source = next.value;
        flags = next.flags;
    }
    const cycles = packed_words + data_cycles + internal;
    if (cycles > budget) return .{};

    for (accumulators, 6..) |value, register| cpu.writeGeneralRegister(@intCast(register), value);
    cpu.registers[1] = phase;
    cpu.registers[3] = source;
    cpu.writeGeneralRegister(14, lr);
    cpu.writeFlags(flags);
    cpu.instruction_address = pc + code_bytes;
    queue.* = .{ bus.iwramWord(pc + code_bytes), bus.iwramWord(pc + code_bytes + 4) };
    cpu.internal_cycles += internal;
    return .{ .steps = packed_words, .cycles = cycles };
}

fn instructions(comptime stride: Stride) [word_count]u32 {
    var code: [word_count]u32 = @splat(0);
    code[0] = load;
    for ([_]u4{ 0, 1, 10, 14 }, 0..) |output_register, index| {
        const first = 1 + index * 9;
        const register: u32 = output_register;
        code[first..][0..9].* = .{
            multiply,
            if (stride == .fractional) 0xe1a0_9b49 else 0xe096_9bc9,
            switch (stride) {
                .indexed => 0xe087_7004,
                .unit => 0xe08c_6006,
                .fractional => 0xe099_9086,
            },
            0x1020_099b | register << 16 | register << 12,
            if (stride == .indexed) 0xe083_3ba7 else 0xe097_7004,
            switch (stride) {
                .indexed => 0xe1d3_60d0,
                .unit => 0x51f3_60d1,
                .fractional => 0x508c_6006,
            },
            if (stride == .fractional) 0x51f3_c0d1 else 0xe1f3_c0d1,
            if (stride == .fractional) 0x505c_c006 else 0xe05c_c006,
            0xe1c7_70c2,
        };
    }
    code[code.len - 1] = 0xe8a5_4403;
    return code;
}

fn encodedBody(comptime stride: Stride) [(word_count - 2) * 4]u8 {
    const words = instructions(stride);
    var bytes: [(word_count - 2) * 4]u8 = undefined;
    for (words[2..], 0..) |word, index| {
        std.mem.writeInt(u32, bytes[index * 4 ..][0..4], word, .little);
    }
    return bytes;
}

const indexed_body = encodedBody(.indexed);
const unit_body = encodedBody(.unit);
const fractional_body = encodedBody(.fractional);

pub inline fn starts(pair: [2]u32) bool {
    return pair[0] == load and (pair[1] == multiply or pair[1] == multiply_al);
}

inline fn readSample(bus: *const Bus, address: u32, reads: *u64) ?u32 {
    if (address >> 24 != 3) return null;
    reads.* += 1;
    return Cpu.signExtendByte(bus.iwram[address % bus.iwram.len]);
}

pub noinline fn mix(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const block_beats = 2 * sample_count;
    const base_cycles = word_count + block_beats + 1;
    if (limit < word_count or budget < base_cycles or bus.matrix != null or
        bus.observed_read != null or bus.dma_active or bus.immediate_dma_at != null)
    {
        return .{};
    }
    const pc = cpu.instruction_address;
    const code_offset = pc % bus.iwram.len;
    const code_bytes: u32 = word_count * 4;
    if (code_offset + code_bytes + 8 > bus.iwram.len) return .{};
    // The mixer can replace the interpolation sequence when the pitch changes.
    const stride: Stride = switch (bus.iwramWord(pc + 12)) {
        0xe087_7004 => .indexed,
        0xe08c_6006 => .unit,
        0xe099_9086 => .fractional,
        else => return .{},
    };
    const body = switch (stride) {
        .indexed => &indexed_body,
        .unit => &unit_body,
        .fractional => &fractional_body,
    };
    if (!std.mem.eql(u8, bus.iwram[code_offset + 8 ..][0..body.len], body)) return .{};

    const output = cpu.registers[5];
    if (output >> 24 != 3 or output & 3 != 0) return .{};
    const offset = output % bus.iwram.len;
    const output_bytes = sample_count * 4;
    if (offset + output_bytes > bus.iwram.len or
        (offset < code_offset + code_bytes + 8 and code_offset < offset + output_bytes)) return .{};
    const buffer = bus.iwram[offset..][0..output_bytes];
    var mixed_words: [sample_count]u32 = undefined;
    var source = cpu.registers[3];
    const pitch = cpu.registers[4];
    const mask: u32 = @bitCast(@as(i32, @bitCast(cpu.registers[2])) >> 1);
    const gain = cpu.registers[11];
    var sample = cpu.registers[6];
    var phase = cpu.registers[7];
    var mixed_sample = cpu.registers[9];
    var difference = cpu.registers[12];
    var flags = cpu.readFlags();
    var internal: u64 = 1;
    var reads: u64 = 0;
    for (&mixed_words, 0..) |*word, index| {
        word.* = std.mem.readInt(u32, buffer[index * 4 ..][0..4], .little);
        if (!flags.zero or (index == 0 and queue[1] == multiply_al)) {
            mixed_sample = phase *% difference;
            internal += timing.multiplyCycles(difference, true);
        }
        const scaled: i32 = @bitCast(mixed_sample);
        mixed_sample = if (stride == .fractional)
            (sample << 1) +% @as(u32, @bitCast(scaled >> 22))
        else
            sample +% @as(u32, @bitCast(scaled >> 23));
        if (mixed_sample != 0) {
            word.* +%= mixed_sample *% gain;
            internal += @as(u64, timing.multiplyCycles(mixed_sample, true)) + 1;
        }

        const phase_step = Cpu.addWithCarry(phase, pitch, false);
        phase = phase_step.value;
        flags = phase_step.flags;
        switch (stride) {
            .indexed => {
                source +%= phase >> 23;
                sample = readSample(bus, source, &reads) orelse return .{};
            },
            .unit => {
                sample +%= difference;
                if (!flags.negative) {
                    source +%= 1;
                    sample = readSample(bus, source, &reads) orelse return .{};
                }
            },
            .fractional => if (!flags.negative) {
                sample +%= difference;
            },
        }
        if (stride != .fractional or !flags.negative) {
            source +%= 1;
            const next = readSample(bus, source, &reads) orelse return .{};
            const subtract = Cpu.addWithCarry(next, ~sample, true);
            difference = subtract.value;
            flags = subtract.flags;
        }
        phase &= ~mask;
    }
    internal += reads;
    const data_cycles = block_beats + reads;
    const cycles = word_count + data_cycles + internal;
    if (cycles > budget) return .{};
    for (mixed_words, [_]u4{ 0, 1, 10, 14 }, 0..) |word, register, index| {
        std.mem.writeInt(u32, buffer[index * 4 ..][0..4], word, .little);
        cpu.registers[register] = word;
    }
    cpu.registers[3] = source;
    cpu.registers[5] = output + output_bytes;
    cpu.registers[6] = sample;
    cpu.registers[7] = phase;
    cpu.registers[9] = mixed_sample;
    cpu.registers[12] = difference;
    cpu.writeFlags(flags);
    cpu.instruction_address = pc + code_bytes;
    queue.* = .{ bus.iwramWord(pc + code_bytes), bus.iwramWord(pc + code_bytes + 4) };
    cpu.internal_cycles += internal;
    bus.iwram_data_cycles += data_cycles;
    return .{ .steps = word_count, .cycles = cycles, .last_iwram_bus = mixed_words[3] };
}

test "ARM packed PCM preserves flags and timing across the patched stride variants" {
    inline for ([_]Stride{ .indexed, .unit, .fractional }) |stride| {
        try testStride(instructions(stride), multiply_al, 0x90_0000);
        try testStride(instructions(stride), multiply, 0xffd0_0000);
    }
}

test "ARM signed PCM carries across all packed accumulator lanes" {
    const Machine = @import("machine.zig");
    const pc = Bus.iwram_base + 0x100;
    const source = Bus.rom_base + 0x100;
    var rom: [0x140]u8 = @splat(0);
    for (rom[0x100..], 0..) |*sample, index| sample.* = @truncate(0x91 + index * 13);
    for ([_]u32{ 0, 1 }) |whole_pitch| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        for (packed_code, 0..) |word, index| {
            bus.writeData(u32, pc + @as(u32, @intCast(index * 4)), word);
        }
        machine.cpu.cpsr = 0x6000_001f;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[1..6].* = .{ 0x8000_0000, whole_pitch, source, 0xff00, 0x5800_0000 };
        @memset(machine.cpu.registers[6..14], 0xf800_2f23);
        machine.cpu.refillArmPipeline(bus);

        var reference = machine;
        for (0..packed_words) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const run = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), packed_words, budget, false);
        try std.testing.expectEqual(packed_words, run.steps);
        try std.testing.expectEqual(budget, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}

fn testStride(words: [word_count]u32, first_multiply: u32, pitch: u32) !void {
    const Machine = @import("machine.zig");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    const pc = Bus.iwram_base + 0x100;
    const source = Bus.iwram_base + 0x400;
    const output = Bus.iwram_base + 0x600;
    for (words, 0..) |word, index| {
        const address = pc + @as(u32, @intCast(index * 4));
        bus.writeData(u32, address, if (index == 1) first_multiply else word);
    }
    const samples = [_]u8{ 0x82, 0x82, 0x80, 4, 0x7c, 0xfe, 20, 10, 0xff };
    @memcpy(bus.iwram[0x400 .. 0x400 + samples.len], &samples);
    bus.writeData(u32, output + 4, 0xf55f_7218);
    bus.writeData(u32, output + 12, 0x1133_00f1);
    machine.cpu.cpsr = 0x4000_001f;
    machine.cpu.instruction_address = pc;
    machine.cpu.registers[2] = 0xff00_0000;
    machine.cpu.registers[3] = source;
    machine.cpu.registers[4] = pitch;
    machine.cpu.registers[5] = output;
    machine.cpu.registers[6] = 0xffff_ff82;
    machine.cpu.registers[7] = 0x61_0000;
    machine.cpu.registers[9] = 0x78000;
    machine.cpu.registers[11] = 0x187;
    machine.cpu.registers[12] = 6;
    machine.cpu.refillArmPipeline(bus);

    var reference = machine;
    for (0..words.len) |_| try reference.stepTimed();
    const budget = reference.elapsed_cycles;
    const run = machine.cpu.runMappedArm(
        bus,
        bus.codeMapping(.iwram),
        words.len,
        budget,
        false,
    );
    try std.testing.expectEqual(words.len, run.steps);
    try std.testing.expectEqual(budget, run.cycles);
    bus.advanceWithinDisplayInterval(run.cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
}
