//! Batch IWRAM ARM PCM mixing and clipping loops.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const mapped_entries = [_]u32{ fractional_mono[0], fractional_stereo[0], wave[0], saturated_sample[0], sample_index, planar_sample[0] };

const interpolated_words = [_]u32{
    // Read consecutive signed samples, then interpolate using the phase fraction.
    0xe1a0_572c, 0xe1b5_30d9, 0xe1d5_40d1, 0xe044_4003,
    0xe00c_5007, 0xe004_0495, 0xe083_3724,
    // Accumulate one word per channel and advance the output and phase.
    0xe891_0030,
    0xe024_4b93, 0xe025_5a93, 0xe8a1_0030, 0xe08c_c006,
};
pub const interpolated_entry = interpolated_words[0];
const interpolated_code = encodedCode(&interpolated_words);

pub inline fn startsInterpolatedWords(queue: [2]u32) bool {
    return queue[0] == interpolated_entry and queue[1] == interpolated_words[1];
}

pub noinline fn mixInterpolatedWords(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    const steps = interpolated_words.len;
    const size = interpolated_code.len;
    const pc = cpu.instruction_address;
    if (limit < steps or bus.matrix != null or bus.observed_read != null or bus.dma_active or
        bus.immediate_dma_at != null) return .{};
    const code_offset = pc % bus.iwram.len;
    const code = bus.iwram[code_offset..];
    const capacity = @min(limit / steps, (code.len -| 8) / size, (0x0400_0000 - pc -| 8) / size);
    const source = cpu.registers[9];
    const step = cpu.registers[6];
    const mask = cpu.registers[7];
    const left_gain = cpu.registers[11];
    const right_gain = cpu.registers[10];
    const read = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0);
    const block_beats = 4 * timing.ramAccessCycles(u32, 3);
    const base_internal = 5 + @as(u64, timing.multiplyCycles(left_gain, true)) + timing.multiplyCycles(right_gain, true);
    const base_cycles = steps + 2 * @as(u64, read) + block_beats + base_internal;
    var output = cpu.registers[1];
    var phase = cpu.registers[12];
    if (source >> 25 != Bus.rom_base >> 25 or output & 3 != 0) return .{};

    var sample: u32 = undefined;
    var left: u32 = undefined;
    var right: u32 = undefined;
    var cycles: u64 = 0;
    var internal: u64 = 0;
    var count: usize = 0;
    while (count < capacity and budget - cycles > base_cycles) {
        const entry = code[count * size ..][0 .. size + 8];
        if (!std.mem.eql(u8, entry[0..size], &interpolated_code)) break;
        const address = source + (phase >> 14);
        const offset = address & 0x01ff_ffff;
        if (address >> 25 != Bus.rom_base >> 25 or offset + 2 > @min(bus.rom.len, 0x0200_0000) or
            bus.gpioRegister(address) or bus.gpioRegister(address + 1)) break;
        if (output >> 24 != 3) break;
        const accumulators = bus.ramWordSpan(output, 2) orelse break;
        if (overlaps(entry, accumulators)) break;
        const first = Cpu.signExtendByte(bus.rom[offset]);
        const difference = Cpu.signExtendByte(bus.rom[offset + 1]) -% first;
        const multiply = timing.multiplyCycles(difference, true);
        const cost = base_cycles + multiply;
        if (cost > budget - cycles) break;
        sample = first +% (((phase & mask) *% difference) >> 14);
        left = std.mem.readInt(u32, accumulators[0..4], .little) +% sample *% left_gain;
        right = std.mem.readInt(u32, accumulators[4..8], .little) +% sample *% right_gain;
        std.mem.writeInt(u32, accumulators[0..4], left, .little);
        std.mem.writeInt(u32, accumulators[4..8], right, .little);
        output += 8;
        phase +%= step;
        cycles += cost;
        internal += base_internal + multiply;
        count += 1;
    }
    if (count == 0) return .{};
    cpu.registers[1] = output;
    cpu.registers[3..6].* = .{ sample, left, right };
    cpu.registers[12] = phase;
    cpu.instruction_address = pc + @as(u32, @intCast(count * size));
    queue.* = .{ bus.iwramWord(cpu.instruction_address), bus.iwramWord(cpu.instruction_address + 4) };
    cpu.internal_cycles += internal;
    bus.iwram_data_cycles += count * @as(u64, block_beats);
    return .{ .steps = count * steps, .cycles = cycles };
}

test "ARM stereo interpolated words preserve the fractional mix and timed fetches" {
    const Machine = @import("machine.zig");
    const pc = Bus.iwram_base + 0x100;
    const output = Bus.iwram_base + 0x500;
    const source = Bus.rom_base;
    const samples = [_]u8{ 0x02, 0x80, 0xf4, 0x40, 0x18, 0xce, 0xdd, 0x7e };
    for ([_]u16{ 0, 0x4314 }) |waitcnt| {
        var machine: Machine = undefined;
        machine.initCartridge(&samples);
        const bus = &machine.bus;
        for (0..4) |index| {
            @memcpy(bus.iwram[0x100 + index * interpolated_code.len ..][0..interpolated_code.len], &interpolated_code);
        }
        for (0..8) |index| {
            const offset: u32 = @intCast(index * 4);
            bus.writeData(u32, output + offset, 0x1234_5678 - offset * 11);
        }
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        machine.cpu.instruction_address = pc;
        machine.cpu.cpsr = 0xa000_001f;
        machine.cpu.registers[1] = output;
        machine.cpu.registers[6] = 0x5400;
        machine.cpu.registers[7] = 0x3fff;
        machine.cpu.registers[9..13].* = .{ source, 0xfe34, 0x2b, 0x3000 };
        machine.cpu.refillArmPipeline(bus);

        var reference = machine;
        const steps = 4 * interpolated_words.len;
        for (0..steps) |_| try reference.stepTimed();
        const elapsed = reference.elapsed_cycles;
        const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, elapsed, false);
        try std.testing.expectEqual(steps, span.steps);
        try std.testing.expectEqual(elapsed, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}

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

const phased_stereo = [_]u32{
    0xe1d2_30d0, 0xe006_0493, // Signed sample and left gain.
    0xe1d1_70f0, 0xe1d1_c0f2, 0xe087_7446, // Load both channels and mix left.
    0xe006_0593, 0xe08c_c446, 0xe0c1_70b2, 0xe0c1_c0b2, // Mix right and store.
    0xe08b_b00e, 0xe35b_0a01, 0x3a00_0003, // Skip source advance below one sample.
    0xe082_262b, 0xe00b_b008, 0xe152_000a, 0x2a00_0006, // Advance, wrap phase, check end.
    0xe259_9001, 0x1aff_ffed,
};
pub const phased_entry = phased_stereo[0];

pub inline fn startsPhasedStereo(pair: [2]u32) bool {
    return pair[0] == phased_entry and pair[1] == phased_stereo[1];
}

/// Repeat fractional stereo pairs while both the sample and output counters keep running.
pub noinline fn repeatPhasedStereo(cpu: *Cpu, bus: *Bus, pc: u32, pair: [2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    const short_steps = phased_stereo.len - 4;
    if (limit < short_steps or budget < short_steps or bus.dma_active or
        bus.immediate_dma_at != null or bus.matrix != null) return .{};
    const code = verifiedCode(&phased_stereo, bus, pc, pair) orelse return .{};
    const out_region: u8 = @truncate(cpu.registers[1] >> 24);
    if (cpu.registers[1] & 1 != 0 or (out_region != 2 and out_region != 3)) return .{};
    const left_gain = cpu.registers[4];
    const right_gain = cpu.registers[5];
    const internal = 3 + @as(u64, timing.multiplyCycles(left_gain, true)) + timing.multiplyCycles(right_gain, true);
    const writes_and_reads = 4 * @as(u64, timing.ramAccessCycles(u16, out_region));
    const read = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0);
    const phase_step = cpu.readRegister(14);
    var output = cpu.registers[1];
    var source = cpu.registers[2];
    var phase = cpu.registers[11];
    var remaining = cpu.registers[9];
    var internal_total: u64 = 0;
    var data_total: u64 = 0;
    var run: Cpu.InstructionRun = .{};
    while (remaining > 1 and limit - run.steps >= short_steps) {
        const sum = phase +% phase_step;
        const advance = sum >= 0x1000;
        const next_source = source +% (sum >> 12);
        const steps = if (advance) phased_stereo.len else short_steps;
        const refills: u64 = if (advance) 2 else 4;
        const cycles = steps + refills + internal + writes_and_reads + read;
        if (steps > limit - run.steps or cycles > budget - run.cycles) break;
        if (advance and next_source >= cpu.registers[10]) break;
        const index = source -% Bus.rom_base;
        if (index >= @min(bus.rom.len, 0x0200_0000) or bus.gpioRegister(source) or output >> 24 != out_region) break;
        const channels = bus.ramTransferSpan(u16, output, 2) orelse break;
        if (out_region == 3 and overlaps(code, channels)) break;

        const sample = Cpu.signExtendByte(bus.rom[index]);
        const left = accumulateShifted(channels[0..2], sample *% left_gain, 8);
        const product = sample *% right_gain;
        const right = accumulateShifted(channels[2..4], product, 8);
        std.mem.writeInt(u16, channels[0..2], @truncate(left), .little);
        std.mem.writeInt(u16, channels[2..4], @truncate(right), .little);
        cpu.registers[3] = sample;
        cpu.registers[6] = product;
        cpu.registers[7] = left;
        cpu.registers[12] = right;
        output +%= 4;
        source = if (advance) next_source else source;
        phase = if (advance) sum & cpu.registers[8] else sum;
        remaining -= 1;
        internal_total += internal;
        data_total += writes_and_reads;
        run.steps += steps;
        run.cycles += cycles;
    }
    if (run.steps == 0) return run;
    cpu.registers[1] = output;
    cpu.registers[2] = source;
    cpu.registers[9] = remaining;
    cpu.registers[11] = phase;
    cpu.writeFlags(Cpu.addWithCarry(remaining + 1, ~@as(u32, 1), true).flags);
    cpu.internal_cycles += internal_total;
    if (out_region == 3) bus.iwram_data_cycles += data_total;
    return run;
}

const planar_sample = [_]u32{
    0xe080_c424, // ADD r12, r0, r4, LSR #8.
    0xe1dc_80d0, // LDRSB r8, [r12].
    0xe1d1_c0f0, // LDRSH r12, [r1].
    0xe02c_c896, // MLA r12, r6, r8, r12.
    0xe0c1_c0b2, // STRH r12, [r1], #2.
    0xe1d2_c0f0, // LDRSH r12, [r2].
    0xe02c_c897, // MLA r12, r7, r8, r12.
    0xe0c2_c0b2, // STRH r12, [r2], #2.
    0xe084_4005, // ADD r4, r4, r5.
};
const planar_compare: u32 = 0xe151_0003;
const planar_backedge: u32 = 0x3aff_fff4;
const planar_quad_backedge: u32 = 0x3aff_ffd9;

const fractional_backedge: u32 = 0x8aff_ffeb;
const fractional_mono = [_]u32{
    0xe1d3_80d0, // LDRSB r8,[r3].
    0xe1d1_c0f0, // LDRSH r12,[r1].
    0xe1d1_00f2, // LDRSH r0,[r1,#2].
    0xe02c_c798, // MLA r12,r8,r7,r12.
    0xe020_0798, // MLA r0,r8,r7,r0.
    0xe095_5006, // ADDS r5,r5,r6.
    0xe0a3_3004, // ADC r3,r3,r4.
    0xe0c1_c0b2, // STRH r12,[r1],#2.
    0xe0c1_00b2, // STRH r0,[r1],#2.
};
const fractional_stereo = [_]u32{
    0xe1d3_90d0, // LDRSB r9,[r3].
    0xe1d1_00f0, // LDRSH r0,[r1].
    0xe1d1_c0f2, // LDRSH r12,[r1,#2].
    0xe020_0799, // MLA r0,r9,r7,r0.
    0xe02c_c899, // MLA r12,r9,r8,r12.
    fractional_mono[5],
    fractional_mono[6],
    fractional_mono[8],
    fractional_mono[7],
};

fn fractionalInstructions(comptime mono: bool) [20]u32 {
    const sample = if (mono) fractional_mono else fractional_stereo;
    return sample ** 2 ++ [_]u32{ 0xe252_2002, fractional_backedge }; // SUBS r2,r2,#2; BHI.
}

pub inline fn startsFractional(pair: [2]u32) bool {
    return (pair[0] == fractional_mono[0] and pair[1] == fractional_mono[1]) or
        (pair[0] == fractional_stereo[0] and pair[1] == fractional_stereo[1]);
}

fn planarInstructions(comptime samples: usize) [samples * planar_sample.len + 2]u32 {
    return planar_sample ** samples ++ [_]u32{ planar_compare, if (samples == 1) planar_backedge else planar_quad_backedge };
}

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

const double_bytes = [_]u32{
    0xe1d0_c0d0, // LDRSB r12, [r0].
    0xe08c_c00c, // ADD r12, r12, r12.
    0xe15c_0002, 0xa1a0_c002, // Clip values at or above r2.
    0xe15c_0003, 0xb1a0_c003, // Clip values below r3.
    0xe4c0_c001, // STRB r12, [r0], #1.
    0xe251_1001, 0x8aff_fff6, // SUBS r1, r1, #1; BHI.
};

pub const double_backedge = double_bytes[double_bytes.len - 1];

/// Double signed PCM bytes in place, leaving the terminal branch to the interpreter.
pub noinline fn doubleAndClip(
    cpu: *Cpu,
    bus: *Bus,
    queue: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const remaining = cpu.registers[1];
    const address = cpu.registers[0];
    const region: u8 = @truncate(address >> 24);
    if (remaining < 2 or (region != 2 and region != 3) or
        cpu.registers[2] != 127 or cpu.registers[3] != 0xffff_ff80 or
        bus.matrix != null or bus.immediate_dma_at != null or bus.dma_active) return .{};
    const memory_cycles = 2 * @as(u64, timing.ramAccessCycles(u8, region));
    const period = double_bytes.len + 2 + 1 + memory_cycles;
    const count: u32 = @intCast(@min(128, limit / double_bytes.len, budget / period, remaining - 1));
    if (count == 0) return .{};
    const code = verifiedCode(&double_bytes, bus, cpu.instruction_address, queue) orelse return .{};
    const samples = bus.ramTransferSpan(u8, address, count) orelse return .{};
    if (region == 3 and overlaps(samples, code)) return .{};
    for (samples) |*byte| {
        const signed: i8 = @bitCast(byte.*);
        const clipped: i8 = @intCast(std.math.clamp(2 * @as(i16, signed), -128, 127));
        byte.* = @bitCast(clipped);
    }
    cpu.registers[0] = address + count;
    cpu.registers[1] = remaining - count;
    cpu.registers[12] = Cpu.signExtendByte(samples[count - 1]);
    cpu.writeFlags(Cpu.addWithCarry(remaining - count + 1, ~@as(u32, 1), true).flags);
    cpu.internal_cycles += count;
    if (region == 3) bus.iwram_data_cycles += memory_cycles * count;
    return .{ .steps = double_bytes.len * count, .cycles = period * count };
}

const word_mix = [_]u32{
    0xe1a0_c008, 0xe492_7004, 0xe08c_c007, // Start from r8 and add the first stream.
    0xe493_7004, 0xe08c_c007,
    0xe494_7004, 0xe04c_c007, // Subtract the third and fourth streams.
    0xe495_7004, 0xe04c_c007,
    0xe496_7004, 0xe08c_c007,
    0xe02c_c008, 0xe480_c004, // XOR the bias and write the packed result.
    0xe251_1004, 0x8aff_fff0,
};
pub const word_mix_backedge = word_mix[word_mix.len - 1];

const wave_sample = [_]u32{ 0xe082_2003, 0xe009_7832, 0xe7d4_c007, 0xe4c0_c001 };
const wave = [_]u32{ 0xe79a_4105, 0xe156_0005, 0x8285_5001, 0xb245_5001 } ++
    wave_sample ** 8 ++ [_]u32{ 0xe251_1008, 0x8aff_ffd9 };

pub inline fn startsWave(queue: [2]u32) bool {
    return queue[0] == wave[0] and queue[1] == wave[1];
}

/// Generate eight indexed waveform samples per taken ARM iteration.
pub noinline fn generateWave(
    cpu: *Cpu,
    bus: *Bus,
    queue: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const internal = 17; // The table load, eight register shifts and eight sample loads.
    const data_cycles = 17; // The table read and eight sample reads and writes.
    const period = wave.len + 2 + internal + data_cycles;
    const remaining = cpu.registers[1];
    const destination = cpu.registers[0];
    const table = cpu.registers[10];
    const mask = cpu.registers[9];
    if (remaining <= 8 or destination >> 24 != 3 or table >> 24 != 3 or table & 3 != 0 or
        mask >= bus.iwram.len or bus.matrix != null or bus.dma_active or bus.immediate_dma_at != null) return .{};
    const capacity: u32 = @intCast(@min((remaining - 1) / 8, limit / wave.len, budget / period));
    if (capacity == 0) return .{};
    const code = verifiedCode(&wave, bus, cpu.instruction_address, queue) orelse return .{};
    const output = bus.ramTransferSpan(u8, destination, capacity * 8) orelse return .{};
    if (overlaps(output, code)) return .{};

    const increment = cpu.registers[3];
    const target = cpu.registers[6];
    const shift: u8 = @truncate(cpu.registers[8]);
    const amount: u5 = @truncate(shift);
    const sample_mask = if (shift < 32) mask else 0;
    var phase = cpu.registers[2];
    var selection = cpu.registers[5];
    var base: u32 = undefined;
    var index: u32 = undefined;
    var value: u8 = undefined;
    var count: u32 = 0;
    while (count < capacity) : (count += 1) {
        const slot = table +% (selection << 2);
        if (slot >> 24 != 3) break;
        const next_base = bus.iwramWord(slot);
        if (next_base >> 24 != 3) break;
        const source = bus.ramTransferSpan(u8, next_base, mask + 1) orelse break;
        const below = target > selection;
        const above = @as(i32, @bitCast(target)) < @as(i32, @bitCast(selection));
        selection = selection +% @as(u32, @intFromBool(below)) -% @as(u32, @intFromBool(above));
        base = next_base;
        for (output[count * 8 ..][0..8]) |*byte| {
            phase +%= increment;
            index = (phase >> amount) & sample_mask;
            value = source[index];
            byte.* = value;
        }
    }
    if (count == 0) return .{};
    const produced = count * 8;
    cpu.registers[0] = destination + produced;
    cpu.registers[1] = remaining - produced;
    cpu.registers[2] = phase;
    cpu.registers[4] = base;
    cpu.registers[5] = selection;
    cpu.registers[7] = index;
    cpu.registers[12] = value;
    cpu.writeFlags(Cpu.addWithCarry(remaining - produced + 8, ~@as(u32, 8), true).flags);
    cpu.internal_cycles += internal * count;
    bus.iwram_data_cycles += data_cycles * count;
    return .{ .steps = wave.len * count, .cycles = period * count };
}

/// Mix five IWRAM streams with the original wrapping word arithmetic.
pub noinline fn mixWords(
    cpu: *Cpu,
    bus: *Bus,
    queue: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const period = word_mix.len + 2 + 6 + 5;
    const remaining = cpu.registers[1];
    if (remaining <= 4 or bus.matrix != null or bus.dma_active or bus.immediate_dma_at != null) return .{};
    const count: u32 = @intCast(@min(128, (remaining - 1) / 4, limit / word_mix.len, budget / period));
    if (count == 0) return .{};
    const code = verifiedCode(&word_mix, bus, cpu.instruction_address, queue) orelse return .{};
    const destination = cpu.registers[0];
    if (destination >> 24 != 3 or destination & 3 != 0) return .{};
    const output = bus.ramWordSpan(destination, count) orelse return .{};
    if (overlaps(output, code)) return .{};
    var inputs: [5][]const u8 = undefined;
    for (&inputs, cpu.registers[2..7]) |*input, address| {
        if (address >> 24 != 3 or address & 3 != 0) return .{};
        input.* = bus.ramWordSpan(address, count) orelse return .{};
    }
    const bias = cpu.registers[8];
    var last_sample: u32 = undefined;
    var mixed: u32 = undefined;
    for (0..count) |index| {
        const offset = index * 4;
        const first = std.mem.readInt(u32, inputs[0][offset..][0..4], .little);
        const second = std.mem.readInt(u32, inputs[1][offset..][0..4], .little);
        const third = std.mem.readInt(u32, inputs[2][offset..][0..4], .little);
        const fourth = std.mem.readInt(u32, inputs[3][offset..][0..4], .little);
        last_sample = std.mem.readInt(u32, inputs[4][offset..][0..4], .little);
        mixed = (bias +% first +% second -% third -% fourth +% last_sample) ^ bias;
        std.mem.writeInt(u32, output[offset..][0..4], mixed, .little);
    }
    cpu.registers[0] = destination + 4 * count;
    cpu.registers[1] = remaining - 4 * count;
    for (cpu.registers[2..7]) |*address| address.* += 4 * count;
    cpu.registers[7] = last_sample;
    cpu.registers[12] = mixed;
    cpu.writeFlags(Cpu.addWithCarry(remaining - 4 * count + 4, ~@as(u32, 4), true).flags);
    cpu.internal_cycles += 5 * count;
    bus.iwram_data_cycles += 6 * count;
    return .{ .steps = word_mix.len * count, .cycles = period * count };
}

const saturated_sample = [_]u32{
    0xe194_60d5, // LDRSB r6, [r4, r5].
    0xe005_0196, // MUL r5, r6, r1.
    0xe1d0_60d0, // LDRSB r6, [r0].
    0xe086_5645, // ADD r5, r6, r5, ASR #12.
    0xe375_0080, // CMN r5, #128.
    0xb3e0_507f, // MVNLT r5, #127.
    0xe355_007f, // CMP r5, #127.
    0xc3a0_507f, // MOVGT r5, #127.
    0xe4c0_5001, // STRB r5, [r0], #1.
    0xe087_7003, // ADD r7, r7, r3.
};
const sample_index = 0xe1a0_57a7; // LSR r5, r7, #15.
const saturated_counted = [_]u32{sample_index} ++ saturated_sample ++ [_]u32{
    0xe157_0788, // CMP r7, r8, LSL #15.
    0x8a00_0004, // BHI to sample wrap handling.
    0xe25b_b001, // SUBS r11, r11, #1.
    0x1aff_fff0, // BNE to LSR.
};
const saturated_indexed = [_]u32{sample_index} ++ saturated_sample ++ [_]u32{
    sample_index, // Keep the next sample index available to the wrap handler.
    0xe157_0788,
    0x8a00_0002,
    0xe25b_b001,
    0x1aff_ffef,
};
const saturated_bounded = saturated_sample ++ [_]u32{
    0xe157_0008, // CMP r7, r8.
    sample_index,
    0x3aff_fff2, // BLO to LDRSB.
};

pub inline fn startsSaturated(pair: [2]u32) bool {
    return (pair[0] == sample_index and pair[1] == saturated_sample[0]) or
        (pair[0] == saturated_sample[0] and pair[1] == saturated_sample[1]);
}

const SaturatedLoop = struct {
    code: []const u8,
    gain_shift: u5,
    steps: usize,
    counted: bool,
    keeps_index: bool,

    fn init(bus: *Bus, pc: u32, pair: [2]u32) ?SaturatedLoop {
        if (!startsSaturated(pair) or bus.observed_read != null) return null;
        const code = bus.iwram[pc % bus.iwram.len ..];
        if (code.len < saturated_bounded.len * 4 + 8) return null;
        if (pair[0] != sample_index) return match(code, &saturated_bounded, false, true);
        if (readCodeWord(code, 1 + saturated_sample.len) == sample_index)
            return match(code, &saturated_indexed, true, true);
        return match(code, &saturated_counted, true, false);
    }

    fn match(
        code: []const u8,
        comptime words: []const u32,
        comptime counted: bool,
        comptime keeps_index: bool,
    ) ?SaturatedLoop {
        const expected = comptime encodedCode(words);
        const span = expected.len + 8;
        if (code.len < span) return null;
        const gain_index = 3 + @as(usize, @intFromBool(counted));
        const gain_offset = 4 * gain_index;
        const gain = readCodeWord(code, gain_index);
        if (gain & ~@as(u32, 0x0f80) != words[gain_index] & ~@as(u32, 0x0f80)) return null;
        if (!std.mem.eql(u8, code[0..gain_offset], expected[0..gain_offset])) return null;
        if (counted) {
            const wrap_index = words.len - 3;
            const wrap = 4 * wrap_index;
            // This batch ends before the wrap branch is taken, regardless of its displacement.
            if (readCodeWord(code, wrap_index) >> 24 != 0x8a or
                !std.mem.eql(u8, code[gain_offset + 4 .. wrap], expected[gain_offset + 4 .. wrap]) or
                !std.mem.eql(u8, code[wrap + 4 .. expected.len], expected[wrap + 4 ..])) return null;
        } else if (!std.mem.eql(u8, code[gain_offset + 4 .. expected.len], expected[gain_offset + 4 ..])) return null;
        const shift: u5 = @truncate(gain >> 7);
        return .{
            .code = code[0..span],
            .gain_shift = if (shift == 0) 31 else shift, // ASR #32 sign-extends the product.
            .steps = words.len,
            .counted = counted,
            .keeps_index = keeps_index,
        };
    }

    fn readCodeWord(code: []const u8, index: usize) u32 {
        return std.mem.readInt(u32, code[index * 4 ..][0..4], .little);
    }
};

/// Mix while the taken backedge stays within the sample and destination spans.
pub noinline fn saturated(
    cpu: *Cpu,
    bus: *Bus,
    pair: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (bus.matrix != null or bus.dma_active or bus.immediate_dma_at != null) return .{};
    const loop = SaturatedLoop.init(bus, cpu.instruction_address, pair) orelse return .{};
    const counted = loop.counted;
    const steps = loop.steps;
    if (limit < steps) return .{};

    const destination = cpu.registers[0];
    const region: u8 = @truncate(destination >> 24);
    if (region != 2 and region != 3) return .{};
    const gain = cpu.registers[1];
    const stride = cpu.registers[3];
    const source = cpu.registers[4];
    var phase = cpu.registers[7];
    const end = if (counted) cpu.registers[8] << 15 else cpu.registers[8];
    const remaining = cpu.registers[11];
    if (stride == 0 or phase >= end or source >> 25 != Bus.rom_base >> 25) return .{};
    if (counted and remaining <= 1) return .{};
    if (!counted and cpu.registers[5] != phase >> 15) return .{};

    const ram_cycles = 2 * @as(u64, timing.ramAccessCycles(u8, region));
    const rom_cycles = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0);
    const internal = 2 + @as(u64, timing.multiplyCycles(gain, true)); // Two loads and MUL.
    const cycles = steps + 2 + ram_cycles + rom_cycles + internal;
    // Keep wrap handling and the terminal iteration on the ordinary runner.
    const phase_span = (end - phase - @intFromBool(!counted)) / stride;
    const iterations: u32 = @intCast(@min(
        limit / steps,
        budget / cycles,
        phase_span,
        if (counted) remaining - 1 else phase_span,
    ));
    if (iterations == 0) return .{};
    const output = bus.ramTransferSpan(u8, destination, iterations) orelse return .{};
    if (region == 3 and overlaps(output, loop.code)) return .{};
    const source_offset = source - Bus.rom_base;
    const first = source_offset + (phase >> 15);
    const last = source_offset + ((phase + (iterations - 1) * stride) >> 15);
    // The first 256 bytes include the cartridge GPIO register area.
    if (first < 0x100 or last >= @min(bus.rom.len, 0x0200_0000)) return .{};
    const input = bus.rom[source_offset..][0 .. last - source_offset + 1];

    const signed_gain: i32 = @bitCast(gain);
    var last_byte: i32 = undefined;
    var mixed: i32 = undefined;
    for (output) |*byte| {
        const sample: i8 = @bitCast(input[phase >> 15]);
        last_byte = @as(i8, @bitCast(byte.*));
        const weighted = @as(i32, sample) *% signed_gain;
        mixed = std.math.clamp(last_byte + (weighted >> loop.gain_shift), -128, 127);
        byte.* = @bitCast(@as(i8, @intCast(mixed)));
        phase += stride;
    }

    cpu.registers[0] = destination + iterations;
    cpu.registers[5] = if (loop.keeps_index) phase >> 15 else @bitCast(mixed);
    cpu.registers[6] = @bitCast(last_byte);
    cpu.registers[7] = phase;
    cpu.internal_cycles += internal * iterations;
    if (region == 3) bus.iwram_data_cycles += ram_cycles * iterations;
    if (counted) {
        const left = remaining - iterations;
        cpu.registers[11] = left;
        cpu.writeFlags(Cpu.addWithCarry(left + 1, ~@as(u32, 1), true).flags);
    } else {
        cpu.writeFlags(Cpu.addWithCarry(phase, ~end, true).flags);
    }
    return .{ .steps = @as(usize, iterations) * steps, .cycles = cycles * iterations };
}

fn encodedCode(comptime words: []const u32) [words.len * 4]u8 {
    var bytes: [words.len * 4]u8 = undefined;
    for (words, 0..) |word, index| std.mem.writeInt(u32, bytes[index * 4 ..][0..4], word, .little);
    return bytes;
}

fn verifiedCode(comptime words: []const u32, bus: *Bus, pc: u32, pair: [2]u32) ?[]const u8 {
    const lookahead = words.len * 4 + 8;
    const offset = pc % bus.iwram.len;
    if (pair[0] != words[0] or pair[1] != words[1] or offset + lookahead > bus.iwram.len or
        bus.observed_read != null) return null;
    const code = bus.iwram[offset..][0..lookahead];
    const encoded = comptime encodedCode(words);
    // The backedge refills the queue from live RAM, which can differ from the entry queue.
    if (!std.mem.eql(u8, code[0..encoded.len], &encoded)) return null;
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

pub inline fn startsPlanar(pair: [2]u32) bool {
    return pair[0] == planar_sample[0] and pair[1] == planar_sample[1];
}

/// Accumulate cartridge samples into separate IWRAM channels using the shared ARM register bank.
pub noinline fn planar(cpu: *Cpu, bus: *Bus, pair: [2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    const pc = cpu.instruction_address;
    return if (bus.iwramWord(pc +% @as(u32, planar_sample.len * 4)) == planar_compare)
        repeatPlanar(cpu, bus, pc, pair, limit, budget, 1)
    else
        repeatPlanar(cpu, bus, pc, pair, limit, budget, 4);
}

/// Accumulate two complete sample pairs per taken backedge.
pub noinline fn fractional(
    cpu: *Cpu,
    bus: *Bus,
    pair: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const count = fractionalInstructions(true).len;
    if (limit < count or bus.matrix != null or bus.hasCartridgeGpio() or
        bus.dma_active or bus.immediate_dma_at != null) return .{};
    const mono = pair[0] == fractional_mono[0];
    const pc = cpu.instruction_address;
    const code = if (mono)
        verifiedCode(&fractionalInstructions(true), bus, pc, pair) orelse return .{}
    else
        verifiedCode(&fractionalInstructions(false), bus, pc, pair) orelse return .{};
    const remaining = cpu.registers[2];
    if (remaining <= 2) return .{};

    const output = cpu.registers[1];
    const region: u8 = @truncate(output >> 24);
    if ((region != 2 and region != 3) or output & 1 != 0) return .{};
    const left_gain = cpu.registers[7];
    const right_gain = cpu.registers[if (mono) 7 else 8];
    const halfword_cycles = timing.ramAccessCycles(u16, region);
    const reads_and_writes = 4 * @as(u64, halfword_cycles);
    // Three loads complete internally and each MLA uses an extra accumulate cycle.
    const internal: u64 = 5 + @as(u64, timing.multiplyCycles(left_gain, true)) +
        timing.multiplyCycles(right_gain, true);
    const sample_cycles = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0);
    const cycles = count + 2 + 2 * (reads_and_writes + internal + sample_cycles);
    const groups: u32 = @intCast(@min(limit / count, budget / cycles, (remaining - 1) / 2));
    if (groups == 0) return .{};
    const destinations = bus.ramTransferSpan(u16, output, groups * 4) orelse return .{};
    if (region == 3 and overlaps(destinations, code)) return .{};

    const rom_end = Bus.rom_base + @min(bus.rom.len, 0x0200_0000);
    const stride = cpu.registers[4];
    const fraction = cpu.registers[6];
    var address = cpu.registers[3];
    var phase = cpu.registers[5];
    var retired: u32 = 0;
    var last_sample: u32 = undefined;
    var last_left: u32 = undefined;
    var last_right: u32 = undefined;
    for (0..groups) |group| {
        const first_phase = phase +% fraction;
        const second = address +% stride +% @intFromBool(first_phase < phase);
        // Validate both signed loads before updating either accumulator.
        if (address < Bus.rom_base or address >= rom_end or second < Bus.rom_base or
            second >= rom_end) break;
        const input = [2]u32{
            Cpu.signExtendByte(bus.rom[address - Bus.rom_base]),
            Cpu.signExtendByte(bus.rom[second - Bus.rom_base]),
        };
        for (input, 0..) |sample, lane| {
            const offset = group * 8 + lane * 4;
            const left = destinations[offset..][0..2];
            const right = destinations[offset + 2 ..][0..2];
            last_sample = sample;
            last_left = Cpu.signedHalfwordValue(std.mem.readInt(u16, left, .little), 0) +%
                sample *% left_gain;
            last_right = Cpu.signedHalfwordValue(std.mem.readInt(u16, right, .little), 0) +%
                sample *% right_gain;
            std.mem.writeInt(u16, left, @truncate(last_left), .little);
            std.mem.writeInt(u16, right, @truncate(last_right), .little);
        }
        phase = first_phase +% fraction;
        address = second +% stride +% @intFromBool(phase < first_phase);
        retired += 1;
    }
    if (retired == 0) return .{};
    cpu.registers[if (mono) 8 else 9] = last_sample;
    cpu.registers[if (mono) 12 else 0] = last_left;
    cpu.registers[if (mono) 0 else 12] = last_right;
    cpu.registers[1] += retired * 8;
    cpu.registers[2] -= retired * 2;
    cpu.registers[3] = address;
    cpu.registers[5] = phase;
    cpu.writeFlags(Cpu.addWithCarry(cpu.registers[2] + 2, ~@as(u32, 2), true).flags);
    cpu.internal_cycles += 2 * retired * internal;
    if (region == 3) bus.iwram_data_cycles += 2 * retired * reads_and_writes;
    return .{ .steps = retired * count, .cycles = retired * cycles };
}

fn repeatPlanar(
    cpu: *Cpu,
    bus: *Bus,
    pc: u32,
    pair: [2]u32,
    limit: usize,
    budget: u64,
    comptime samples: usize,
) Cpu.InstructionRun {
    const words = comptime planarInstructions(samples);
    // Each signed byte costs one multiply clock plus one MLA cycle per channel.
    // Three loads complete internally, and two halfword reads and writes use IWRAM.
    const internal_per_sample = 7;
    const fixed_cycles = words.len + 2 + samples * (4 + internal_per_sample);
    if (limit < words.len or budget < fixed_cycles or bus.matrix != null or
        bus.dma_active or bus.immediate_dma_at != null) return .{};
    const code = verifiedCode(&words, bus, pc, pair) orelse return .{};

    const left_address = cpu.registers[1];
    const right_address = cpu.registers[2];
    const end = cpu.registers[3];
    if (left_address >> 24 != 3 or right_address >> 24 != 3 or end >> 24 != 3 or
        (left_address | right_address) & 1 != 0 or end <= left_address) return .{};
    const groups: usize = @intCast(@min(limit / words.len, (end - left_address - 1) / (2 * samples), budget / fixed_cycles));
    if (groups == 0) return .{};
    const count: u32 = @intCast(groups * samples);
    const left = bus.ramTransferSpan(u16, left_address, count) orelse return .{};
    const right = bus.ramTransferSpan(u16, right_address, count) orelse return .{};
    if (overlaps(left, code) or overlaps(right, code)) return .{};

    const source = cpu.registers[0];
    const stride = cpu.registers[5];
    const left_gain = cpu.registers[6];
    const right_gain = cpu.registers[7];
    var phase = cpu.registers[4];
    var run: Cpu.InstructionRun = .{};
    var last_sample: u32 = undefined;
    var last_mix: u32 = undefined;
    groups_loop: for (0..groups) |group| {
        var input: [samples]u32 = undefined;
        var next_phase = phase;
        var cycles: u64 = fixed_cycles;
        // Validate every read and the full group budget before writing either channel.
        for (&input) |*sample| {
            const address = source +% (next_phase >> 8);
            const offset = address & 0x01ff_ffff;
            if (address < Bus.rom_base or address >= 0x0d00_0000 or offset >= bus.rom.len or
                bus.gpioRegister(address)) break :groups_loop;
            sample.* = Cpu.signExtendByte(bus.rom[offset]);
            cycles += timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, @truncate(address >> 25));
            next_phase +%= stride;
        }
        if (cycles > budget - run.cycles) break;
        for (input, 0..) |sample, lane| {
            const offset = (group * samples + lane) * 2;
            const left_sample = left[offset..][0..2];
            const right_sample = right[offset..][0..2];
            const left_mix = Cpu.signedHalfwordValue(std.mem.readInt(u16, left_sample, .little), 0) +% sample *% left_gain;
            std.mem.writeInt(u16, left_sample, @truncate(left_mix), .little);
            last_mix = Cpu.signedHalfwordValue(std.mem.readInt(u16, right_sample, .little), 0) +% sample *% right_gain;
            std.mem.writeInt(u16, right_sample, @truncate(last_mix), .little);
            last_sample = sample;
        }
        phase = next_phase;
        run.steps += words.len;
        run.cycles += cycles;
    }
    if (run.steps == 0) return run;
    const mixed: u32 = @intCast(run.steps / words.len * samples);
    cpu.registers[1] += mixed * 2;
    cpu.registers[2] += mixed * 2;
    cpu.registers[4] = phase;
    cpu.registers[8] = last_sample;
    cpu.registers[12] = last_mix;
    cpu.writeFlags(Cpu.addWithCarry(cpu.registers[1], ~end, true).flags);
    cpu.internal_cycles += @as(u64, mixed) * internal_per_sample;
    bus.iwram_data_cycles += @as(u64, mixed) * 4;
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
    return accumulateShifted(bytes, product, 6);
}

inline fn accumulateShifted(bytes: *const [2]u8, product: u32, comptime shift: u5) u32 {
    const old: i32 = std.mem.readInt(i16, bytes, .little);
    const scaled = @as(i32, @bitCast(product)) >> shift;
    return @bitCast(old +% scaled);
}

test "ARM phased stereo matches timed steps through both phase paths" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 0x80, 0x7f, 0x10, 0xe0, 0xff, 0xfe, 0x01, 0x20 } ** 2;
    const start = Bus.iwram_base + 0x100;
    const limit = 1 + 18 + 14 + 18;
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        const encoded = comptime encodedCode(&phased_stereo);
        @memcpy(bus.iwram[0x100..][0..encoded.len], &encoded);
        const output = if (waitcnt == 0) Bus.iwram_base + 0x1002 else Bus.ewram_base + 0x1002;
        @memset(bus.ramTransferSpan(u16, output, 6).?, 0x82);
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        machine.cpu.cpsr = 0xd2;
        machine.cpu.instruction_address = start + (phased_stereo.len - 1) * 4;
        machine.cpu.registers[1] = output;
        machine.cpu.registers[2] = Bus.rom_base;
        machine.cpu.registers[4] = 0x12345;
        machine.cpu.registers[5] = 0xffff_ffbc;
        machine.cpu.registers[8] = 0xfff;
        machine.cpu.registers[9] = 8;
        machine.cpu.registers[10] = Bus.rom_base + rom.len;
        machine.cpu.registers[11] = 0x800;
        machine.cpu.writeGeneralRegister(14, 0x800);
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;
        for (0..limit) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const pair = [2]u32{ phased_stereo[0], phased_stereo[1] };
        try std.testing.expectEqual(0, repeatPhasedStereo(&machine.cpu, bus, start, pair, limit, 1).steps);
        var at_loop = machine;
        try at_loop.stepTimed();
        const batch = repeatPhasedStereo(&at_loop.cpu, &at_loop.bus, start, pair, limit - 1, budget - at_loop.elapsed_cycles);
        try std.testing.expectEqual(limit - 1, batch.steps);
        try std.testing.expectEqual(budget - at_loop.elapsed_cycles, batch.cycles);
        const run = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), limit, budget, false);
        try std.testing.expectEqual(limit, run.steps);
        try std.testing.expectEqual(budget, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}

test "ARM planar stereo preserves IRQ registers and timing through taken backedges" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 0x80, 0x70, 0xfe, 0x11, 0x08, 0x2c, 0x55, 0xff } ** 2;
    inline for (.{ 1, 4 }) |samples| {
        const words = comptime planarInstructions(samples);
        const limit = words.len * 3;
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            var machine: Machine = undefined;
            machine.initCartridge(&rom);
            const bus = &machine.bus;
            const start = Bus.iwram_base + 0x100;
            for (words, 0..) |word, index| {
                std.mem.writeInt(u32, bus.iwram[0x100 + index * 4 ..][0..4], word, .little);
            }
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            machine.cpu.cpsr = 0xd2;
            machine.cpu.instruction_address = start;
            machine.cpu.registers[0] = Bus.rom_base;
            machine.cpu.registers[1] = Bus.iwram_base + 0x1000;
            // Exercise ordered updates even when the two output planes alias.
            machine.cpu.registers[2] = Bus.iwram_base + if (waitcnt == 0) @as(u32, 0x1000) else 0x2000;
            machine.cpu.registers[3] = machine.cpu.registers[1] + 2 * (samples * 3 + 1);
            machine.cpu.registers[5] = 1 << 8;
            machine.cpu.registers[6] = 97;
            machine.cpu.registers[7] = @bitCast(@as(i32, -83));
            machine.cpu.refillArmPipeline(bus);
            var reference = machine;
            for (0..limit) |_| try reference.stepTimed();
            const budget = reference.elapsed_cycles;
            const queue = machine.cpu.pipeline.?;
            try std.testing.expectEqual(0, repeatPlanar(&machine.cpu, bus, start, queue, limit, 1, samples).steps);
            const right = machine.cpu.registers[2];
            machine.cpu.registers[2] = start + @as(u32, @intCast(bus.iwram.len));
            try std.testing.expectEqual(0, repeatPlanar(&machine.cpu, bus, start, queue, limit, budget, samples).steps);
            machine.cpu.registers[2] = right;
            const mixed = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), limit, budget, false);
            try std.testing.expectEqual(limit, mixed.steps);
            try std.testing.expectEqual(budget, mixed.cycles);
            bus.advanceWithinDisplayInterval(mixed.cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, bus.*);
        }
    }
}

test "ARM fractional sample pairs match timed stepping through carries and two RAM banks" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 0x80, 0x70, 0xfe, 0x11, 0x08, 0x2c, 0x55, 0xff } ** 2;
    inline for (.{ true, false }) |mono| {
        const words = comptime fractionalInstructions(mono);
        const limit = words.len * 3;
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            var machine: Machine = undefined;
            machine.initCartridge(&rom);
            const bus = &machine.bus;
            const start = Bus.iwram_base + 0x100;
            for (words, 0..) |word, index| {
                std.mem.writeInt(u32, bus.iwram[0x100 + index * 4 ..][0..4], word, .little);
            }
            const region = if (waitcnt == 0) Bus.iwram_base else Bus.ewram_base;
            const output = region + 0x1002;
            @memset(bus.ramTransferSpan(u16, output, 16).?, 0x82);
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            machine.cpu.cpsr = 0x1f;
            machine.cpu.instruction_address = start;
            machine.cpu.registers[1] = output;
            machine.cpu.registers[2] = 8;
            machine.cpu.registers[3] = Bus.rom_base + 1;
            machine.cpu.registers[4] = 1;
            machine.cpu.registers[5] = 0xc000_0000;
            machine.cpu.registers[6] = 0x4000_0000;
            machine.cpu.registers[7] = 511;
            machine.cpu.registers[8] = @bitCast(@as(i32, -83));
            machine.cpu.refillArmPipeline(bus);
            var reference = machine;
            for (0..limit) |_| try reference.stepTimed();
            const budget = reference.elapsed_cycles;
            const queue = machine.cpu.pipeline.?;
            try std.testing.expectEqual(0, fractional(&machine.cpu, bus, queue, limit, 1).steps);
            bus.iwram[0x100] ^= 1;
            try std.testing.expectEqual(0, fractional(&machine.cpu, bus, queue, limit, budget).steps);
            bus.iwram[0x100] ^= 1;
            const code = bus.codeMapping(.iwram);
            const mixed = machine.cpu.runMappedArm(bus, code, limit, budget, false);
            try std.testing.expectEqual(limit, mixed.steps);
            try std.testing.expectEqual(budget, mixed.cycles);
            bus.advanceWithinDisplayInterval(mixed.cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, bus.*);
        }
    }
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

test "signed PCM doubling and clipping matches timed stepping in IRQ mode" {
    const Machine = @import("machine.zig");
    const input = [_]u8{ 0xc0, 0xc1, 0xbf, 0x80, 0x7f, 0x3f, 0xff, 0, 0x40 };
    for ([_]u32{ Bus.iwram_base + 0x200, Bus.ewram_base }) |address| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const bus = &machine.bus;
        const pc = Bus.iwram_base + 0x100;
        for (double_bytes, 0..) |word, index| {
            std.mem.writeInt(u32, bus.iwram[0x100 + index * 4 ..][0..4], word, .little);
        }
        @memcpy(bus.ramTransferSpan(u8, address, input.len).?, &input);
        machine.cpu.cpsr = 0x92;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[0..4].* = .{ address, input.len, 127, 0xffff_ff80 };
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;
        const limit = 8 * double_bytes.len;
        for (0..limit) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles - machine.elapsed_cycles;
        const run = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), limit, budget, false);
        try std.testing.expectEqual(limit, run.steps);
        try std.testing.expectEqual(budget, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}

test "packed PCM word accumulation preserves aliasing and wrapping carry in IRQ mode" {
    const Machine = @import("machine.zig");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    const pc = Bus.iwram_base + 0x100;
    for (word_mix, 0..) |word, index| {
        std.mem.writeInt(u32, bus.iwram[0x100 + index * 4 ..][0..4], word, .little);
    }
    const sources = [_]u32{ 0x300, 0x400, 0x500, 0x600, 0x700 };
    for (sources, 0..) |source, lane| {
        const seed: u32 = @intCast(lane + 1);
        for (0..5) |index| {
            const data = bus.iwram[source + index * 4 ..][0..4];
            std.mem.writeInt(u32, data, 0xf09a_c78b *% (seed + @as(u32, @intCast(index))), .little);
        }
    }
    machine.cpu.cpsr = 0x92;
    machine.cpu.instruction_address = pc;
    machine.cpu.registers[0] = Bus.iwram_base + sources[2] + 4;
    machine.cpu.registers[1] = 20;
    for (machine.cpu.registers[2..7], sources) |*reg, offset| reg.* = Bus.iwram_base + offset;
    machine.cpu.registers[8] = 0x8080_8080;
    machine.cpu.refillArmPipeline(bus);
    var reference = machine;
    const steps = word_mix.len * 4;
    for (0..steps) |_| try reference.stepTimed();
    const budget = reference.elapsed_cycles - machine.elapsed_cycles;
    const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, budget, false);
    try std.testing.expectEqual(steps, span.steps);
    try std.testing.expectEqual(budget, span.cycles);
    bus.advanceWithinDisplayInterval(span.cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
}

test "ARM waveform generation preserves table selection and register shift timing" {
    const Machine = @import("machine.zig");
    for ([_]u32{ 0, 16, 32, 0x100 }) |shift| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const bus = &machine.bus;
        const pc = Bus.iwram_base + 0x100;
        const table = Bus.iwram_base + 0x500;
        const destination = Bus.iwram_base + 0x600;
        for (wave, 0..) |word, index| {
            std.mem.writeInt(u32, bus.iwram[0x100 + index * 4 ..][0..4], word, .little);
        }
        for (0..4) |index| {
            const entry: u32 = @intCast(index * 4);
            bus.writeData(u32, table + entry, Bus.iwram_base + 0x300 + entry);
            bus.writeData(u32, Bus.iwram_base + 0x300 + entry, 0xff2a_0c09 +% (12381 * entry));
        }
        machine.cpu.cpsr = 0x92;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[0..4].* = .{ destination, 32, 0xffff_fff0, 0x13125 };
        machine.cpu.registers[5] = 0;
        machine.cpu.registers[6] = 2;
        machine.cpu.registers[8..11].* = .{ shift, 3, table };
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;
        const steps = wave.len * 3;
        for (0..steps) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles - machine.elapsed_cycles;
        const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, budget, false);
        try std.testing.expectEqual(steps, span.steps);
        try std.testing.expectEqual(budget, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}

test "ARM saturated byte mixing preserves clipping, phase and taken backedges" {
    const Machine = @import("machine.zig");
    const Form = enum { counted, indexed, bounded };
    const Fixture = struct { form: Form, output: u32, gain: u32, shift: u5 = 12 };
    for ([_]Fixture{
        .{ .form = .counted, .output = Bus.iwram_base, .gain = 0x2800 },
        .{ .form = .bounded, .output = Bus.ewram_base, .gain = 0xa05c },
        .{ .form = .counted, .output = Bus.iwram_base, .gain = 0xffff_8500, .shift = 13 },
        .{ .form = .indexed, .output = Bus.ewram_base, .gain = 0x3a00, .shift = 13 },
        .{ .form = .bounded, .output = Bus.ewram_base, .gain = 0xffff_9850, .shift = 0 },
    }) |fixture| {
        var rom: [0x110]u8 = @splat(0);
        @memcpy(rom[0x100..][0..6], &[_]u8{ 127, 128, 12, 251, 48, 192 });
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        const pc = Bus.iwram_base + 0x100;
        const destination = fixture.output + 0x400;
        const counted = fixture.form != .bounded;
        const words: []const u32 = switch (fixture.form) {
            .counted => &saturated_counted,
            .indexed => &saturated_indexed,
            .bounded => &saturated_bounded,
        };
        for (words, 0..) |word, index| {
            const opcode = if (index == 3 + @as(usize, @intFromBool(counted)))
                (word & ~@as(u32, 0x0f80)) | (@as(u32, fixture.shift) << 7)
            else if (counted and index == words.len - 3)
                0x8a00_0013
            else
                word;
            bus.writeData(u32, pc + @as(u32, @intCast(index * 4)), opcode);
        }
        for ([_]u8{ 125, 128, 0, 251 }, 0..) |byte, index| {
            bus.writeData(u8, destination + @as(u32, @intCast(index)), byte);
        }
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[0] = destination;
        machine.cpu.registers[1] = fixture.gain;
        machine.cpu.registers[3] = 0x9000;
        machine.cpu.registers[4] = Bus.rom_base + 0x100;
        machine.cpu.registers[5] = 0;
        machine.cpu.registers[7] = 0x4000;
        machine.cpu.registers[8] = if (counted) 5 else 0x30000;
        machine.cpu.registers[11] = 5;
        machine.cpu.refillArmPipeline(bus);

        const verified = SaturatedLoop.init(bus, pc, machine.cpu.pipeline.?) orelse return error.ExpectedSaturatedLoop;
        try std.testing.expectEqual(words.len, verified.steps);
        try std.testing.expectEqual(if (fixture.shift == 0) @as(u5, 31) else fixture.shift, verified.gain_shift);
        var reference = machine;
        const count = 4 * words.len;
        for (0..count) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const code = bus.codeMapping(.iwram);
        const run = machine.cpu.runMappedArm(bus, code, count, budget, false);
        try std.testing.expectEqual(count, run.steps);
        try std.testing.expectEqual(budget, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}
