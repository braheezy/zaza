//! Batch ARM sample mixing and feedback loops.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const mapped_entries = [_]u32{byte_steps[0]};
pub const mixer_load_mask = 0xfe50_f000;
pub const mixer_load = 0xe410_3000;

const byte_voice_head = [_]u32{
    // Read a signed byte and its left gain. The sign selects the multiply path.
    0xe5d0_6002, 0xe5d8_1000, 0xe311_0080, 0x1a00_0003,
    0xe004_0691, 0xe5d0_6003, 0xe005_0691, 0xea00_0007,
    0xe3a0_2c01, 0xe042_1001, 0xe004_0691, 0xe5d0_6003,
    0xe005_0691, 0xe3a0_2000, 0xe042_4004, 0xe042_5005,
};

fn addByteVoice(comptime displacement: u32) [20]u32 {
    return .{
        0xe5d0_6002 | displacement, 0xe5d8_1000 | displacement, 0xe311_0080,                0x1a00_0005,
        0xe002_0691,                0xe084_4002,                0xe5d0_6003 | displacement, 0xe002_0691,
        0xe085_5002,                0xea00_0009,                0xe3a0_2c01,                0xe042_1001,
        0xe002_0691,                0xe5d0_6003 | displacement, 0xe003_0691,                0xe3a0_1000,
        0xe041_2002,                0xe041_3003,                0xe084_4002,                0xe085_5003,
    };
}

const byte_voice_loop = byte_voice_head ++ addByteVoice(16) ++ addByteVoice(32) ++ addByteVoice(48) ++ addByteVoice(64) ++ [_]u32{
    // Round and write to two byte streams sixteen bytes apart.
    0xe284_4080, 0xe285_5080, 0xe1a0_4424, 0xe1a0_5425, 0xe5c7_5010,
    0xe4c7_4001, 0xe288_8001, 0xe59f_1034, 0xe151_0007, 0x1aff_ff95,
};
const byte_voice_size: u32 = byte_voice_loop.len * 4;
const byte_voice_end_literal: u32 = 0x1d8;
pub const byte_voices_entry = byte_voice_head[0];

pub inline fn startsByteVoices(queue: [2]u32) bool {
    return queue[0] == byte_voices_entry and queue[1] == byte_voice_head[1];
}

/// Mix five signed byte streams into stereo, preserving the per-voice sign branches.
pub noinline fn mixByteVoices(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    const pc = cpu.instruction_address;
    const code_start = pc % bus.iwram.len;
    const literal_end = code_start + byte_voice_end_literal + 4;
    const max_steps = 78; // A negative sample adds four instructions to each voice.
    const internal_cycles = 26; // Sixteen loads and ten short multiplies.
    const data_cycles = 18; // The loads and the two output stores.
    const max_cycles = max_steps + internal_cycles + data_cycles + 12; // Six taken branches.
    if (limit < max_steps or budget < max_cycles or literal_end > bus.iwram.len or
        (pc + byte_voice_end_literal) >> 24 != 3) return .{};
    _ = mixerLoopCode(&byte_voice_loop, bus, pc) orelse return .{};

    const end = bus.iwramWord(pc + byte_voice_end_literal);
    const output = cpu.registers[7];
    const source = cpu.registers[8];
    const gains = cpu.registers[0];
    if (end <= output or output >> 24 != 3 or source >> 24 != 3 or gains >> 24 != 3) return .{};
    const count: u32 = @intCast(@min(end - output, limit / max_steps, budget / max_cycles));
    const destination = bus.ramTransferSpan(u8, output, count + 16) orelse return .{};
    const samples = bus.ramTransferSpan(u8, source, count + 64) orelse return .{};
    const levels = bus.ramTransferSpan(u8, gains, 68) orelse return .{};
    const dst = output % bus.iwram.len;
    for ([_][]const u8{ samples, levels, bus.iwram[code_start..literal_end] }) |input| {
        const offset = @intFromPtr(input.ptr) - @intFromPtr(&bus.iwram);
        if (dst < offset + input.len and offset < dst + destination.len) return .{};
    }

    var steps: usize = 0;
    var left: u32 = 0;
    var right: u32 = 0;
    var product: u32 = undefined;
    var negative_right = cpu.registers[3];
    for (0..count) |index| {
        left = 0;
        right = 0;
        steps += 58; // Five positive voices followed by the output and backedge.
        inline for (0..5) |voice| {
            const offset = voice * 16;
            const byte = samples[index + offset];
            const signed = Cpu.signExtendByte(byte);
            const left_product = signed *% levels[offset + 2];
            const right_product = signed *% levels[offset + 3];
            left +%= left_product;
            right +%= right_product;
            if (byte & 0x80 != 0) {
                steps += 4;
                if (voice != 0) {
                    product = left_product;
                    negative_right = right_product;
                }
            } else if (voice != 0) {
                product = right_product;
            }
        }
        left = (left +% 128) >> 8;
        right = (right +% 128) >> 8;
        destination[index + 16] = @truncate(right);
        destination[index] = @truncate(left);
    }
    const next = output + count;
    cpu.registers[1..9].* = .{ end, product, negative_right, left, right, levels[67], next, source + count };
    cpu.writeFlags(Cpu.addWithCarry(end, ~next, true).flags);
    const taken = next != end;
    if (!taken) {
        cpu.instruction_address = pc + byte_voice_size;
        queue.* = .{ bus.iwramWord(cpu.instruction_address), bus.iwramWord(cpu.instruction_address + 4) };
    }
    cpu.internal_cycles += @as(u64, count) * internal_cycles;
    bus.iwram_data_cycles += @as(u64, count) * data_cycles;
    return .{ .steps = steps, .cycles = steps + @as(u64, count) * (internal_cycles + data_cycles + 12) - @as(u64, if (taken) 0 else 2) };
}

test "ARM stereo byte voices preserve sign branches and interleaved output" {
    const Machine = @import("machine.zig");
    const pc = Bus.iwram_base + 0x100;
    const source = Bus.iwram_base + 0x700;
    const gains = Bus.iwram_base + 0x800;
    const output = Bus.iwram_base + 0x900;
    for ([_]u32{ 2, 3 }) |samples| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const bus = &machine.bus;
        for (byte_voice_loop, 0..) |word, index| {
            bus.writeData(u32, pc + @as(u32, @intCast(index * 4)), word);
        }
        bus.writeData(u32, pc + byte_voice_end_literal, output + 3);
        for (0..5) |voice| {
            const offset: u32 = @intCast(16 * voice);
            bus.writeData(u8, gains + offset + 2, @intCast(voice * 31 + 7));
            bus.writeData(u8, gains + offset + 3, @intCast(voice * 29 + 9));
            for (0..3) |index| {
                bus.writeData(u8, source + offset + @as(u32, @intCast(index)), @truncate(voice * 37 + index * 89));
            }
        }
        machine.cpu.instruction_address = pc;
        machine.cpu.cpsr = 0x1f;
        machine.cpu.registers[0] = gains;
        machine.cpu.registers[3] = 0xfeed_babe;
        machine.cpu.registers[7..9].* = .{ output, source };
        machine.cpu.refillArmPipeline(bus);

        var reference = machine;
        const next = if (samples == 3) pc + byte_voice_size else pc;
        var steps: usize = 0;
        for (0..samples * 78) |_| {
            try reference.stepTimed();
            steps += 1;
            if (reference.cpu.registers[7] == output + samples and reference.cpu.instruction_address == next) break;
        } else return error.IncompleteMix;
        const elapsed = reference.elapsed_cycles;
        const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, elapsed + 80, false);
        try std.testing.expectEqual(steps, span.steps);
        try std.testing.expectEqual(elapsed, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}

const instructions = [_]u32{
    0xe911_1f00, // LDMDB r1, {r8-r12}.
    0xe08a_a00b, // ADD r10, r10, r11.
    0xe1dc_b0d0, // LDRSB r11, [r12].
    0xe026_689b, // MLA r6, r11, r8, r6.
    0xe141_a0bc, // STRH r10, [r1, #-12].
    0xe08c_c82a, // ADD r12, r12, r10, LSR #16.
    0xe15c_0009, // CMP r12, r9.
};

const phase_quad = [_]u32{
    0xe891_1620, // LDM r1, {r5,r9,r10,r12}.
    0xe1d3_00d0, // LDRSB r0, [r3].
    0xe097_7008, // ADDS r7, r7, r8.
    0xe0a3_3004, // ADC r3, r3, r4.
    0xe025_5096, // MLA r5, r6, r0, r5.
    0xe1d3_00d0,
    0xe097_7008,
    0xe0a3_3004,
    0xe029_9096, // MLA r9, r6, r0, r9.
    0xe1d3_00d0,
    0xe097_7008,
    0xe0a3_3004,
    0xe02a_a096, // MLA r10, r6, r0, r10.
    0xe1d3_00d0,
    0xe097_7008,
    0xe0a3_3004,
    0xe02c_c096, // MLA r12, r6, r0, r12.
    0xe8a1_1620, // STM r1!, {r5,r9,r10,r12}.
};

const indexed_voices = [_]u32{
    0xe490_3028, // LDR r3,[r0],#40.
    0xe353_0000, // CMP r3,#0.
    0xe1a0_3104, // LSL r3,r4,#2.
    0x0797_3003, // LDREQ r3,[r7,r3].
    0x059c_2000, // LDREQ r2,[r12].
    0x0193_10de, // LDRSBEQ r1,[r3,lr].
    0x0025_5192, // MLAEQ r5,r2,r1,r5.
    0xe28c_c028, // ADD r12,r12,#40.
    0xe284_4001, // ADD r4,r4,#1.
    0xe354_0003, // CMP r4,#3.
    0xdaff_fff4, // BLE to the first load.
};

const unrolled_voices = [_]u32{
    0xe3a0_0000, 0xe1a0_e000, // Reset the sum and first voice index.
    0xe597_301c, 0xe153_0000, 0x1a00_0004, // Check voice 0.
    0xe796_3000, 0xe59f_02dc, 0xe193_10dc,
    0xe590_2010, 0xe000_0192, 0xe1a0_400e,
    0xe28e_e001, 0xe597_3044, 0xe1a0_510e,
    0xe353_0000, 0x1a00_0004,
    0xe796_3005, 0xe193_10dc, 0xe59f_32ac, 0xe593_2038, 0xe020_0192, // Voice 1.
    0xe284_e002, 0xe597_306c, 0xe1a0_a10e, 0xe353_0000, 0x1a00_0004,
    0xe796_300a, 0xe193_10dc, 0xe59f_3284, 0xe593_2060, 0xe020_0192, // Voice 2.
    0xe284_e003, 0xe597_3094, 0xe1a0_810e, 0xe353_0000, 0x1a00_0004,
    0xe796_3008, 0xe193_10dc, 0xe59f_325c, 0xe593_2088, 0xe020_0192, // Voice 3.
    0xe1a0_e005, 0xe51b_102c, 0xe59f_2240, 0xe782_0101, // Store an interleaved sum.
    0xe281_1002, 0xe28c_c001, 0xe50b_102c, 0xe35c_0007,
    0xdaff_ffcd,
};
pub const unrolled_voices_entry = unrolled_voices[0];
const voice_output_literal = 0x2f4;
const voice_gain_literal = 0x2fc;
const voice_record_bytes = 40;

pub inline fn startsUnrolledVoices(queue: [2]u32) bool {
    return queue[0] == unrolled_voices_entry and queue[1] == unrolled_voices[1];
}

/// Mix four checked IWRAM voice records into one channel of a word buffer.
pub noinline fn mixUnrolledVoices(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const index = cpu.registers[12];
    if (index >= 8 or cpu.mode() == .fiq) return .{};
    const pc = cpu.instruction_address;
    const code = mixerLoopCode(&unrolled_voices, bus, pc) orelse return .{};
    const code_offset = pc % bus.iwram.len;
    const literal_size = voice_gain_literal + 4;
    if (code_offset + literal_size > bus.iwram.len) return .{};
    const instructions_and_literals = bus.iwram[code_offset..][0..literal_size];
    const output_base = readWord(instructions_and_literals, voice_output_literal);
    const gain_base = readWord(instructions_and_literals, voice_gain_literal);

    const cursor_address = cpu.registers[11] -% 44;
    const state_address = cpu.registers[7] +% 28;
    const table_address = cpu.registers[6];
    const gains_address = gain_base +% 16;
    if (!isIwramWord(cursor_address) or !isIwramWord(state_address) or !isIwramWord(table_address) or
        !isIwramWord(gains_address) or !isIwramWord(output_base)) return .{};
    const record_words = (3 * voice_record_bytes + 4) / 4;
    const states = bus.ramWordSpan(state_address, record_words) orelse return .{};
    const gains = bus.ramWordSpan(gains_address, record_words) orelse return .{};
    const table = bus.ramWordSpan(table_address, 4) orelse return .{};
    const cursor_word = (bus.ramWordSpan(cursor_address, 1) orelse return .{})[0..4];

    var active: u32 = 0;
    var steps: u32 = unrolled_voices.len;
    var internal: u64 = 6; // Four state loads, the cursor and the output pointer.
    var refills: u64 = 0;
    for (0..4) |voice| {
        if (readWord(states, voice * voice_record_bytes) == 0) {
            active |= @as(u32, 1) << @intCast(voice);
            internal += if (voice == 0) 5 else 6; // Four reads and signed-byte MUL or MLA.
        } else {
            steps -= 5;
            refills += 2;
        }
    }
    const beats = 8 + 4 * @as(u64, @popCount(active));
    const repeat_cycles = steps + internal + beats + refills + 2;
    const remaining = 8 - index;
    const capacity: u32 = @intCast(@min(remaining, limit / steps));
    const count: u32 = @intCast(if (capacity == remaining and capacity * repeat_cycles - 2 <= budget)
        capacity
    else
        @min(capacity, budget / repeat_cycles));
    if (count == 0) return .{};
    const cursor = readWord(cursor_word, 0);
    if (cursor >= bus.iwram.len / 4) return .{};
    const output_address = output_base + cursor * 4;
    if (!isIwramWord(output_address)) return .{};
    const output = bus.ramWordSpan(output_address, 2 * count - 1) orelse return .{};
    if (spansOverlap(cursor_word, output)) return .{};
    for ([_][]const u8{ instructions_and_literals, states, gains, table }) |read| {
        if (spansOverlap(read, output) or spansOverlap(read, cursor_word)) return .{};
    }

    var tracks: [4][]const u8 = @splat(&.{});
    var volumes: [4]u32 = @splat(0);
    for (&tracks, &volumes, 0..) |*track, *volume, voice| {
        if (active & (@as(u32, 1) << @intCast(voice)) == 0) continue;
        const address = readWord(table, voice * 4) +% index;
        if (address >> 24 != 3) return .{};
        track.* = bus.ramTransferSpan(u8, address, count) orelse return .{};
        if (spansOverlap(track.*, output) or spansOverlap(track.*, cursor_word)) return .{};
        volume.* = readWord(gains, voice * voice_record_bytes);
    }

    var sum: u32 = undefined;
    var last_sample = cpu.registers[1];
    for (0..count) |sample| {
        sum = 0;
        for (tracks, volumes) |track, volume| {
            if (track.len == 0) continue;
            last_sample = Cpu.signExtendByte(track[sample]);
            sum +%= last_sample *% volume;
        }
        std.mem.writeInt(u32, output[sample * 8 ..][0..4], sum, .little);
    }
    const next_cursor = cursor + 2 * count;
    std.mem.writeInt(u32, cursor_word, next_cursor, .little);
    cpu.registers[0] = sum;
    cpu.registers[1] = next_cursor;
    cpu.registers[2] = output_base;
    cpu.registers[3] = if (active & 8 != 0) gain_base else readWord(states, 3 * voice_record_bytes);
    cpu.registers[4] = 0;
    cpu.registers[5] = 4;
    cpu.registers[8] = 12;
    cpu.registers[10] = 8;
    cpu.registers[12] = index + count;
    cpu.writeGeneralRegister(Cpu.link_register, 4);
    cpu.writeFlags(Cpu.addWithCarry(index + count, ~@as(u32, 7), true).flags);
    cpu.internal_cycles += internal * count;
    bus.iwram_data_cycles += beats * count;
    const finished = index + count == 8;
    if (finished) finishMixerLoop(cpu, queue, unrolled_voices.len, code);
    return .{ .steps = steps * count, .cycles = repeat_cycles * count - 2 * @as(u64, @intFromBool(finished)) };
}

fn readWord(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn spansOverlap(a: []const u8, b: []const u8) bool {
    const a_start = @intFromPtr(a.ptr);
    const b_start = @intFromPtr(b.ptr);
    return a_start < b_start + b.len and b_start < a_start + a.len;
}

test "unrolled voices preserve the IRQ bank and finish before the next device edge" {
    const Machine = @import("machine.zig");
    const pc = Bus.iwram_base + 0x100;
    const output = Bus.iwram_base + 0x1000;
    const states = Bus.iwram_base + 0x2000;
    const gains = Bus.iwram_base + 0x2400;
    const table = Bus.iwram_base + 0x2800;
    const cursor = Bus.iwram_base + 0x2c00;
    const input = Bus.iwram_base + 0x3000;
    const Fixture = struct { active: u4, iterations: u8 };
    for ([_]Fixture{
        .{ .active = 0, .iterations = 3 },
        .{ .active = 5, .iterations = 4 },
        .{ .active = 15, .iterations = 5 },
    }) |fixture| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const bus = &machine.bus;
        for (unrolled_voices, 0..) |word, i| bus.writeData(u32, pc + @as(u32, @intCast(i * 4)), word);
        bus.writeData(u32, pc + voice_output_literal, output);
        bus.writeData(u32, pc + voice_gain_literal, gains);
        bus.writeData(u32, cursor, 1);
        for (0..4) |voice_index| {
            const voice: u32 = @intCast(voice_index);
            const state: u32 = @intFromBool(fixture.active & (@as(u4, 1) << @intCast(voice)) == 0);
            bus.writeData(u32, states + voice_record_bytes * voice + 28, state);
            bus.writeData(u32, gains + voice_record_bytes * voice + 16, 71 -% voice * 53);
            bus.writeData(u32, table + voice * 4, input + voice * 8);
            bus.writeData(u32, input + voice * 8, 0xfa12_7860 + voice);
            bus.writeData(u32, input + voice * 8 + 4, 0x9876_34fe + voice);
        }
        machine.cpu.cpsr = 0x92;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[6] = table;
        machine.cpu.registers[7] = states;
        machine.cpu.registers[11] = cursor + 44;
        machine.cpu.registers[12] = 3;
        machine.cpu.writeGeneralRegister(Cpu.link_register, 0x0200_4321);
        machine.cpu.refillArmPipeline(bus);

        var reference = machine;
        const steps = (unrolled_voices.len - 5 * (4 - @as(usize, @popCount(fixture.active)))) * fixture.iterations;
        for (0..steps) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        var queue = machine.cpu.pipeline.?;
        try std.testing.expectEqual(0, mixUnrolledVoices(&machine.cpu, bus, &queue, steps, 1).steps);
        const run = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, budget, true);
        try std.testing.expectEqual(steps, run.steps);
        try std.testing.expectEqual(budget, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}

const feedback = [_]u32{
    0xe59c_3000, // LDR r3,[r12].
    0xe1a0_110e, // LSL r1,lr,#2.
    0xe790_2001, // LDR r2,[r0,r1].
    0xe585_3000, // STR r3,[r5].
    0xe1a0_20c2, // ASR r2,r2,#1.
    0xe58c_2000, // STR r2,[r12].
    0xe082_2003, // ADD r2,r2,r3.
    0xe584_2000, // STR r2,[r4].
    0xe28e_e001, // ADD lr,lr,#1.
    0xe780_2001, // STR r2,[r0,r1].
    0xe35e_000f, // CMP lr,#15.
    0xdaff_fff3, // BLE to the first load.
};

pub inline fn mayStartMixerLoop(word: u32) bool {
    // Both loops start with an unconditional immediate word load into r3.
    return word & mixer_load_mask == mixer_load;
}

pub noinline fn mixLoop(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (queue[0] == indexed_voices[0] and queue[1] == indexed_voices[1]) {
        return mixIndexedVoices(cpu, bus, queue, limit, budget);
    }
    if (queue[0] == feedback[0] and queue[1] == feedback[1]) {
        return mixFeedback(cpu, bus, queue, limit, budget);
    }
    return .{};
}

pub inline fn isChannelLoad(word: u32) bool {
    const lr_bit = 1 << Cpu.link_register;
    return word & ~@as(u32, lr_bit) == instructions[0] or word == quiet_words[0] or
        word == phase_quad[0];
}

pub noinline fn mix(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    if (queue[0] == instructions[0] and queue[1] == instructions[1]) return mixMono(cpu, bus, queue, limit, budget);
    if (queue[0] == stereo_prefix[0] and queue[1] == stereo_prefix[1]) return mixStereo(cpu, bus, queue, limit, budget);
    if (queue[0] == quiet_words[0] and queue[1] == quiet_words[1]) return mixQuietWords(cpu, bus, queue, limit, budget);
    if (queue[0] == phase_quad[0] and queue[1] == phase_quad[1]) {
        return mixPhaseQuad(cpu, bus, queue, limit, budget);
    }
    return .{};
}

fn mixPhaseQuad(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const steps = phase_quad.len;
    const internal = 13; // LDM, four signed loads and four MLAs with byte multipliers.
    const data_cycles = 8;
    if (limit < steps or bus.hasCartridgeGpio()) return .{};
    const pc = cpu.instruction_address;
    const code = channelCode(&phase_quad, bus, pc) orelse return .{};
    const destination = cpu.registers[1];
    if (!isIwramWord(destination)) return .{};
    const target = bus.ramWordSpan(destination, 4) orelse return .{};
    const code_offset = pc % bus.iwram.len;
    const target_offset = destination % bus.iwram.len;
    if (target_offset < code_offset + code.len and code_offset < target_offset + target.len) {
        return .{};
    }

    const rom = bus.rom[0..@min(bus.rom.len, 0x0200_0000)];
    const read: u64 = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0);
    const cycles = steps + internal + data_cycles + 4 * read;
    if (cycles > budget) return .{};
    var address = cpu.registers[3];
    var phase = cpu.registers[7];
    var output: [4]u32 = undefined;
    var sample: u32 = undefined;
    var last_flags: @TypeOf(cpu.readFlags()) = undefined;
    for (&output, 0..) |*value, index| {
        const offset = address -% Bus.rom_base;
        if (offset >= rom.len) return .{};
        sample = Cpu.signExtendByte(rom[offset]);
        const advance = Cpu.addWithCarry(phase, cpu.registers[8], false);
        phase = advance.value;
        last_flags = advance.flags;
        address +%= cpu.registers[4] +% @as(u32, @intFromBool(advance.flags.carry));
        const previous = std.mem.readInt(u32, target[index * 4 ..][0..4], .little);
        value.* = previous +% sample *% cpu.registers[6];
    }
    for (output, 0..) |value, index| {
        std.mem.writeInt(u32, target[index * 4 ..][0..4], value, .little);
    }
    cpu.registers[0] = sample;
    cpu.registers[1] += 16;
    cpu.registers[3] = address;
    cpu.registers[7] = phase;
    cpu.registers[5] = output[0];
    cpu.registers[9] = output[1];
    cpu.registers[10] = output[2];
    cpu.registers[12] = output[3];
    cpu.writeFlags(last_flags);
    cpu.internal_cycles += internal;
    bus.iwram_data_cycles += data_cycles;
    finishMixerLoop(cpu, queue, steps, code);
    return .{ .steps = steps, .cycles = cycles, .last_iwram_bus = output[3] };
}

test "four mixed words match timed ARM sampling through fractional carry" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 1, 0x80, 0x31, 0x72, 0x95, 5, 9, 10, 11 };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    const bus = &machine.bus;
    const pc = Bus.iwram_base + 0x100;
    for (phase_quad, 0..) |word, index| {
        bus.writeData(u32, pc + @as(u32, @intCast(index * 4)), word);
    }
    bus.writeData(u16, Bus.waitcnt_address, 0x4317);
    machine.cpu.instruction_address = pc;
    machine.cpu.registers[1] = Bus.iwram_base + 0x200;
    machine.cpu.registers[3] = Bus.rom_base;
    machine.cpu.registers[4] = 1;
    machine.cpu.registers[6] = 0xffff_3ac3;
    machine.cpu.registers[7] = 0x8000_0000;
    machine.cpu.registers[8] = 0x6000_0000;
    machine.cpu.refillArmPipeline(bus);
    var reference = machine;
    for (0..phase_quad.len) |_| try reference.stepTimed();
    const budget = reference.elapsed_cycles;
    const run = machine.cpu.runMappedArm(
        bus,
        bus.codeMapping(.iwram),
        phase_quad.len,
        budget,
        false,
    );
    try std.testing.expectEqual(phase_quad.len, run.steps);
    try std.testing.expectEqual(budget, run.cycles);
    bus.advanceWithinDisplayInterval(run.cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, bus.*);
}

fn channelCode(comptime words: []const u32, bus: *Bus, pc: u32) ?*const [words.len * 4 + 8]u8 {
    const size = words.len * 4;
    const offset = pc % bus.iwram.len;
    if (offset + size + 8 > bus.iwram.len or bus.matrix != null or bus.observed_read != null or
        bus.dma_active or bus.immediate_dma_at != null) return null;
    const encoded = comptime blk: {
        var bytes: [size]u8 = undefined;
        for (words, 0..) |word, index| {
            std.mem.writeInt(u32, bytes[4 * index ..][0..4], word, .little);
        }
        break :blk bytes;
    };
    const code = bus.iwram[offset..][0 .. size + 8];
    if (!std.mem.eql(u8, code[8..size], encoded[8..])) return null;
    return code;
}

fn mixerLoopCode(comptime words: []const u32, bus: *Bus, pc: u32) ?*const [words.len * 4 + 8]u8 {
    const code = channelCode(words, bus, pc) orelse return null;
    // A taken backedge refills both instructions from live IWRAM.
    if (bus.iwramWord(pc) != words[0] or bus.iwramWord(pc + 4) != words[1]) return null;
    return code;
}

fn finishMixerLoop(cpu: *Cpu, queue: *[2]u32, comptime count: usize, code: []const u8) void {
    const size: u32 = @intCast(count * 4);
    cpu.instruction_address += size;
    queue.* = .{
        std.mem.readInt(u32, code[size..][0..4], .little),
        std.mem.readInt(u32, code[size + 4 ..][0..4], .little),
    };
}

test "ARM mixer loops preserve the IRQ bank, predication and ordered feedback writes" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 0x80, 0x7f, 0xea, 0x43 };
    inline for (.{ &indexed_voices, &feedback }, 0..) |words, fixture| {
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            var machine: Machine = undefined;
            machine.initCartridge(&rom);
            const bus = &machine.bus;
            const code = Bus.iwram_base + 0x100;
            const state = Bus.iwram_base + 0x300;
            const gains = Bus.iwram_base + 0x400;
            const table = Bus.iwram_base + 0x500;
            const samples = Bus.iwram_base + 0x600;
            for (words, 0..) |word, index| {
                bus.writeData(u32, code + @as(u32, @intCast(index * 4)), word);
            }
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            machine.cpu.cpsr = 0x92;
            machine.cpu.instruction_address = code;
            const iterations: usize = if (fixture == 0) 4 else 16;
            if (fixture == 0) {
                for (0..4) |index| {
                    const channel: u32 = @intCast(index);
                    bus.writeData(u32, state + channel * 40, channel & 1);
                    bus.writeData(u32, gains + channel * 40, 0xffff_ffde);
                }
                bus.writeData(u32, table, Bus.rom_base);
                bus.writeData(u32, table + 8, samples);
                bus.writeData(u8, samples + 1, 0x81);
                machine.cpu.registers[0] = state;
                machine.cpu.registers[7] = table;
                machine.cpu.registers[12] = gains;
                machine.cpu.writeGeneralRegister(Cpu.link_register, 1);
            } else {
                for (0..16) |index| {
                    const sample: i32 = @as(i32, @intCast(index)) * 99 - 333;
                    bus.writeData(u32, samples + @as(u32, @intCast(index * 4)), @bitCast(sample));
                }
                bus.writeData(u32, state, 13);
                machine.cpu.registers[0] = samples;
                // The scratch write aliases a future filter input.
                machine.cpu.registers[4] = samples + 4;
                machine.cpu.registers[5] = gains;
                machine.cpu.registers[12] = state;
            }
            machine.cpu.refillArmPipeline(bus);
            var reference = machine;
            const limit = iterations * words.len;
            for (0..limit) |_| try reference.stepTimed();
            const budget = reference.elapsed_cycles;
            const mapping = bus.codeMapping(.iwram);
            const run = machine.cpu.runMappedArm(bus, mapping, limit, budget + 2, false);
            try std.testing.expectEqual(limit, run.steps);
            try std.testing.expectEqual(budget, run.cycles);
            bus.advanceWithinDisplayInterval(run.cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, bus.*);
        }
    }
}

fn isIwramWord(address: u32) bool {
    return address >> 24 == 3 and address & 3 == 0;
}

fn mixIndexedVoices(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const steps = indexed_voices.len;
    if (limit < steps or budget < steps + 2 or cpu.registers[4] >= 4) return .{};
    const code = mixerLoopCode(&indexed_voices, bus, cpu.instruction_address) orelse return .{};
    const table = cpu.registers[7];
    const sample_index = cpu.readRegister(Cpu.link_register);
    var channel = cpu.registers[4];
    var state = cpu.registers[0];
    var gain_address = cpu.registers[12];
    var accumulator = cpu.registers[5];
    var source = cpu.registers[3];
    var sample = cpu.registers[1];
    var gain = cpu.registers[2];
    var internal: u64 = 0;
    var iwram_cycles: u64 = 0;
    var run: Cpu.InstructionRun = .{};
    for (0..@min(4 - channel, limit / steps)) |_| {
        if (!isIwramWord(state)) break;
        const active = bus.iwramWord(state) == 0;
        const offset = channel * 4;
        const refill: u64 = if (channel == 3) 0 else 2;
        var next_internal: u64 = 1;
        var next_iwram: u64 = 1;
        var rom_cycles: u64 = 0;
        var next_source = offset;
        var next_sample = sample;
        var next_gain = gain;
        if (active) {
            const entry = table +% offset;
            if (!isIwramWord(entry) or !isIwramWord(gain_address)) break;
            next_source = bus.iwramWord(entry);
            next_gain = bus.iwramWord(gain_address);
            const address = next_source +% sample_index;
            next_internal += 5; // Three loads and one signed-byte MLA.
            next_iwram += 2;
            if (address >> 24 == 3) {
                next_sample = Cpu.signExtendByte(bus.iwram[address % bus.iwram.len]);
                next_iwram += 1;
            } else {
                const rom_offset = address & 0x01ff_ffff;
                if (address < Bus.rom_base or address >= 0x0d00_0000 or
                    rom_offset >= bus.rom.len or bus.gpioRegister(address)) break;
                next_sample = Cpu.signExtendByte(bus.rom[rom_offset]);
                rom_cycles = timing.gamePakAccessCycles(
                    u8,
                    .nonsequential,
                    bus.waitcnt,
                    @truncate(address >> 25),
                );
            }
        }
        const cycles = steps + refill + next_internal + next_iwram + rom_cycles;
        if (cycles > budget - run.cycles) break;
        if (active) accumulator +%= next_sample *% next_gain;
        internal += next_internal;
        iwram_cycles += next_iwram;
        run.steps += steps;
        run.cycles += cycles;
        source = next_source;
        sample = next_sample;
        gain = next_gain;
        state +%= 40;
        gain_address +%= 40;
        channel += 1;
    }
    if (run.steps == 0) return run;
    cpu.registers[0..6].* = .{ state, sample, gain, source, channel, accumulator };
    cpu.registers[12] = gain_address;
    cpu.writeFlags(Cpu.addWithCarry(channel, ~@as(u32, 3), true).flags);
    cpu.internal_cycles += internal;
    bus.iwram_data_cycles += iwram_cycles;
    if (channel == 4) finishMixerLoop(cpu, queue, steps, code);
    return run;
}

fn mixFeedback(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const steps = feedback.len;
    const internal_cycles = 2;
    const data_cycles = 6;
    const taken_cycles = steps + internal_cycles + data_cycles + 2;
    if (limit < steps or budget < taken_cycles) return .{};
    const index = cpu.readRegister(Cpu.link_register);
    if (index >= 16) return .{};
    const code = mixerLoopCode(&feedback, bus, cpu.instruction_address) orelse return .{};
    const iterations: u32 = @intCast(@min(16 - index, limit / steps, budget / taken_cycles));
    const sample_address = cpu.registers[0] +% (index * 4);
    const addresses = [4]u32{ sample_address, cpu.registers[4], cpu.registers[5], cpu.registers[12] };
    const code_offset = cpu.instruction_address % bus.iwram.len;
    for (addresses, 0..) |address, slot| {
        if (!isIwramWord(address)) return .{};
        const offset = address % bus.iwram.len;
        const size = if (slot == 0) iterations * 4 else 4;
        if (offset + size > bus.iwram.len or
            (offset < code_offset + code.len and code_offset < offset + size)) return .{};
    }
    const samples = bus.ramWordSpan(sample_address, iterations).?;
    const mixed = bus.ramWordSpan(addresses[1], 1).?[0..4];
    const previous = bus.ramWordSpan(addresses[2], 1).?[0..4];
    const state = bus.ramWordSpan(addresses[3], 1).?[0..4];
    var prior: u32 = undefined;
    var output: u32 = undefined;
    for (0..iterations) |iteration| {
        const slot = samples[iteration * 4 ..][0..4];
        prior = std.mem.readInt(u32, state, .little);
        const input: i32 = @bitCast(std.mem.readInt(u32, slot, .little));
        const half: u32 = @bitCast(input >> 1);
        output = half +% prior;
        // Preserve the order of writes even when data words share a RAM address.
        std.mem.writeInt(u32, previous, prior, .little);
        std.mem.writeInt(u32, state, half, .little);
        std.mem.writeInt(u32, mixed, output, .little);
        std.mem.writeInt(u32, slot, output, .little);
    }
    const next = index + iterations;
    cpu.registers[1..4].* = .{ (next - 1) * 4, output, prior };
    cpu.writeGeneralRegister(Cpu.link_register, next);
    cpu.writeFlags(Cpu.addWithCarry(next, ~@as(u32, 15), true).flags);
    cpu.internal_cycles += iterations * internal_cycles;
    bus.iwram_data_cycles += iterations * data_cycles;
    if (next == 16) finishMixerLoop(cpu, queue, steps, code);
    return .{
        .steps = iterations * steps,
        .cycles = iterations * taken_cycles - 2 * @as(u64, @intFromBool(next == 16)),
    };
}

/// Enter with r8–r12 in their shared bank and an IWRAM instruction queue.
fn mixMono(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const size: u32 = instructions.len * 4;
    const pc = cpu.instruction_address;
    const offset = pc % bus.iwram.len;
    if (limit < instructions.len) return .{};
    const code = channelCode(&instructions, bus, pc) orelse return .{};

    const record_start = cpu.registers[1] -% 20;
    const region: u8 = @truncate(record_start >> 24);
    if ((region != 2 and region != 3) or record_start & 3 != 0) return .{};
    const record = bus.ramWordSpan(record_start, 5) orelse return .{};
    if (region == 3) {
        // The phase store cannot change an instruction or a queued fetch in this batch.
        const phase_offset = (record_start + 8) % bus.iwram.len;
        if (phase_offset >= offset and phase_offset < offset + size + 8) return .{};
    }
    const gain = std.mem.readInt(u32, record[0..4], .little);
    const end = std.mem.readInt(u32, record[4..8], .little);
    const phase = std.mem.readInt(u32, record[8..12], .little) +%
        std.mem.readInt(u32, record[12..16], .little);
    const address = std.mem.readInt(u32, record[16..20], .little);
    if (address < Bus.rom_base or address >= 0x0d00_0000 or bus.gpioRegister(address)) return .{};
    const rom_offset = address & 0x01ff_ffff;
    if (rom_offset >= bus.rom.len) return .{};
    const read = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, @truncate(address >> 25));
    // LDM and LDRSB each complete internally. MLA adds one cycle to MUL.
    const internal: u64 = 3 + timing.multiplyCycles(gain, true);
    const ram_cycles: u64 = 5 * timing.ramAccessCycles(u32, region) + timing.ramAccessCycles(u16, region);
    const cycles = instructions.len + ram_cycles + read + internal;
    if (budget < cycles) return .{};

    const sample = Cpu.signExtendByte(bus.rom[rom_offset]);
    const next_address = address +% (phase >> 16);
    std.mem.writeInt(u16, record[8..10], @truncate(phase), .little);
    cpu.registers[6] +%= sample *% gain;
    cpu.registers[8..13].* = .{ gain, end, phase, sample, next_address };
    cpu.writeFlags(Cpu.addWithCarry(next_address, ~end, true).flags);
    cpu.internal_cycles += internal;
    if (region == 3) bus.iwram_data_cycles += ram_cycles;
    cpu.instruction_address = pc + size;
    queue.* = .{
        std.mem.readInt(u32, code[size..][0..4], .little),
        std.mem.readInt(u32, code[size + 4 ..][0..4], .little),
    };
    return .{ .steps = instructions.len, .cycles = cycles };
}

const stereo_prefix = [_]u32{
    0xe911_5f00, // LDMDB r1, {r8-r12, lr}.
    0xe08b_b00c, // ADD r11, r11, r12.
    0xe1de_c0d0, // LDRSB r12, [lr].
    0xe026_699c, // MLA r6, r12, r9, r6.
    0xe027_789c, // MLA r7, r12, r8, r7.
    0xe141_b0bc, // STRH r11, [r1, #-12].
    0xe08e_e82b, // ADD lr, lr, r11, LSR #16.
    0xe15e_000a, // CMP lr, r10.
};
const looped = stereo_prefix ++ [_]u32{
    0xa511_a01c, // LDRGE r10, [r1, #-28].
    0xa04e_e00a, // SUBGE lr, lr, r10.
    0xe501_e004, // STR lr, [r1, #-4].
};
const one_shot = stereo_prefix ++ [_]u32{
    0xa3a0_a001, // MOVGE r10, #1.
    0xa501_f04c, // STRGE pc, [r1, #-76].
    0xa501_a048, // STRGE r10, [r1, #-72].
    0xb501_e004, // STRLT lr, [r1, #-4].
};

/// Advance one stereo voice, including its loop or end-of-sample update.
fn mixStereo(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    const pc = cpu.instruction_address;
    if (bus.iwramWord(pc +% @as(u32, stereo_prefix.len * 4)) == looped[stereo_prefix.len]) {
        return mixStereoVoice(&looped, cpu, bus, queue, limit, budget);
    }
    return mixStereoVoice(&one_shot, cpu, bus, queue, limit, budget);
}

fn mixStereoVoice(
    comptime words: []const u32,
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const pc = cpu.instruction_address;
    const size: u32 = words.len * 4;
    if (limit < words.len) return .{};
    const code = channelCode(words, bus, pc) orelse return .{};
    const record_start = cpu.registers[1] -% 76;
    const region: u8 = @truncate(record_start >> 24);
    if ((region != 2 and region != 3) or record_start & 3 != 0) return .{};
    const record = (bus.ramWordSpan(record_start, 19) orelse return .{})[0..76];
    if (region == 3) {
        const start = record_start % bus.iwram.len;
        const code_start = pc % bus.iwram.len;
        if (start < code_start + code.len and code_start < start + record.len) return .{};
    }

    const right_gain = std.mem.readInt(u32, record[52..56], .little);
    const left_gain = std.mem.readInt(u32, record[56..60], .little);
    const end = std.mem.readInt(u32, record[60..64], .little);
    const phase = std.mem.readInt(u32, record[64..68], .little) +% std.mem.readInt(u32, record[68..72], .little);
    const address = std.mem.readInt(u32, record[72..76], .little);
    if (address < Bus.rom_base or address >= 0x0d00_0000 or bus.gpioRegister(address)) return .{};
    const rom_offset = address & 0x01ff_ffff;
    if (rom_offset >= bus.rom.len) return .{};
    const read = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, @truncate(address >> 25));
    var next = address +% (phase >> 16);
    const flags = Cpu.addWithCarry(next, ~end, true).flags;
    const ended = flags.negative == flags.overflow;
    const word_cycles = timing.ramAccessCycles(u32, region);
    const ram_cycles = (@as(u64, 7) + @intFromBool(ended)) * word_cycles + timing.ramAccessCycles(u16, region);
    // Two loads complete internally, each MLA adds one cycle, and the loop
    // length load occurs only when a repeating sample wraps.
    const looping = words.len == looped.len;
    const internal = @as(u64, 4) + timing.multiplyCycles(left_gain, true) +
        timing.multiplyCycles(right_gain, true) + @intFromBool(looping and ended);
    const cycles = words.len + ram_cycles + read + internal;
    if (budget < cycles) return .{};

    const sample = Cpu.signExtendByte(bus.rom[rom_offset]);
    var threshold = end;
    if (ended) {
        if (looping) {
            threshold = std.mem.readInt(u32, record[48..52], .little);
            next -%= threshold;
        } else {
            threshold = 1;
            // The PC store observes the instruction address plus twelve.
            const disable = pc +% @as(u32, (stereo_prefix.len + 1) * 4 + 12);
            std.mem.writeInt(u32, record[0..4], disable, .little);
            std.mem.writeInt(u32, record[4..8], threshold, .little);
        }
    }
    if (looping or !ended) std.mem.writeInt(u32, record[72..76], next, .little);
    std.mem.writeInt(u16, record[64..66], @truncate(phase), .little);
    cpu.registers[6] +%= sample *% left_gain;
    cpu.registers[7] +%= sample *% right_gain;
    cpu.registers[8..13].* = .{ right_gain, left_gain, threshold, phase, sample };
    cpu.writeGeneralRegister(Cpu.link_register, next);
    cpu.writeFlags(flags);
    cpu.internal_cycles += internal;
    if (region == 3) bus.iwram_data_cycles += ram_cycles;
    cpu.instruction_address = pc +% size;
    queue.* = .{
        std.mem.readInt(u32, code[size..][0..4], .little),
        std.mem.readInt(u32, code[size + 4 ..][0..4], .little),
    };
    return .{
        .steps = words.len,
        .cycles = cycles,
        .last_iwram_bus = if (region == 3 and (looping or !ended)) next else null,
    };
}

const quiet_words = [_]u32{
    0xe8bc_00f0, // LDMIA r12!,{r4-r7}.
    0xe7db_0428, // LDRB r0,[r11,r8,LSR #8].
    0xe024_4099, // MLA r4,r9,r0,r4.
    0xe088_800a, // ADD r8,r8,r10.
    0xe7db_0428,
    0xe025_5099,
    0xe088_800a,
    0xe7db_0428,
    0xe026_6099,
    0xe088_800a,
    0xe7db_0428,
    0xe027_7099,
    0xe088_800a,
    0xe8a1_00f0, // STMIA r1!,{r4-r7}.
    0xe252_2004, // SUBS r2,r2,#4.
    0x0a00_0014, // BEQ to the mixer epilogue.
    0xe153_0008, // CMP r3,r8.
    0xcaff_ffed, // BGT to LDMIA.
};
const quiet_exit_offset = (15 + 2 + 0x14) * 4;

/// A zero-gain voice with a fixed phase leaves each in-place accumulator unchanged.
fn mixQuietWords(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    const steps = quiet_words.len;
    const pc = cpu.instruction_address;
    const offset = pc % bus.iwram.len;
    const buffer = cpu.registers[1];
    const region: u8 = @truncate(buffer >> 24);
    if (cpu.registers[9] != 0 or cpu.registers[10] != 0 or buffer & 3 != 0 or
        buffer != cpu.registers[12] or (region != 2 and region != 3)) return .{};
    const remaining = cpu.registers[2];
    if (remaining == 0 or remaining & 3 != 0 or limit < steps - 2 or budget < steps - 2) return .{};
    const code = channelCode(&quiet_words, bus, pc) orelse return .{};
    if (offset + quiet_exit_offset + 8 > bus.iwram.len or
        std.mem.readInt(u32, code[0..4], .little) != queue[0] or
        std.mem.readInt(u32, code[4..8], .little) != queue[1]) return .{};
    const phase = cpu.registers[8];
    const end = cpu.registers[3];
    const flags = Cpu.addWithCarry(end, ~phase, true).flags;
    if (!Cpu.conditionPassed(12, flags)) return .{};

    const address = cpu.registers[11] +% (phase >> 8);
    const rom_offset = address & 0x01ff_ffff;
    var read_cycles: u8 = 1;
    const sample: u8 = if (address >= Bus.unused_high_base) open: {
        if (bus.rtcMinuteIrqEnabled() or bus.sound_dma_requests != 0) return .{};
        // The last LDRB sees the ADD two instructions ahead in the pipeline.
        const shift: u5 = @intCast((address & 3) * 8);
        break :open @truncate(quiet_words[12] >> shift);
    } else rom: {
        if (address < Bus.rom_base or address >= 0x0d00_0000 or rom_offset >= bus.rom.len or
            bus.gpioRegister(address)) return .{};
        read_cycles = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, @truncate(address >> 25));
        break :rom bus.rom[rom_offset];
    };
    // One LDM and four reads each complete internally. Each MLA takes two cycles.
    const internal = 13;
    const ram_cycles: u64 = 8 * timing.ramAccessCycles(u32, region);
    const period = steps + 2 + internal + ram_cycles + 4 * @as(u64, read_cycles);
    const before_exit = remaining / 4 - 1;
    const regular: u32 = @intCast(@min(before_exit, limit / steps, budget / period));
    const finished = regular == before_exit and limit - regular * steps >= steps - 2 and
        budget - regular * period >= period - 2;
    const groups = regular + @intFromBool(finished);
    if (groups == 0) return .{};
    const words = groups * 4;
    const accumulators = bus.ramWordSpan(buffer, words) orelse return .{};
    const last = accumulators[accumulators.len - 16 ..][0..16];
    // With the same input and output address, STM writes back the words LDM read.
    inline for (0..4) |index| {
        cpu.registers[4 + index] = std.mem.readInt(u32, last[4 * index ..][0..4], .little);
    }
    cpu.registers[0] = sample;
    cpu.registers[1] +%= words * 4;
    cpu.registers[2] -= words;
    cpu.registers[12] = cpu.registers[1];
    cpu.internal_cycles += @as(u64, groups) * internal;
    if (region == 3) bus.iwram_data_cycles += groups * ram_cycles;
    if (finished) {
        const target = pc + quiet_exit_offset;
        cpu.instruction_address = target;
        queue.* = .{ bus.iwramWord(target), bus.iwramWord(target + 4) };
        cpu.writeFlags(Cpu.addWithCarry(4, ~@as(u32, 4), true).flags);
        return .{ .steps = groups * steps - 2, .cycles = groups * period - 2 };
    }
    cpu.writeFlags(flags);
    return .{ .steps = groups * steps, .cycles = groups * period };
}

const byte_steps = [_]u32{
    0xe154_000a, // CMP r4,r10.
    0xaa00_0012, // BGE to the sample end handler.
    0xe1a0_6644, // ASR r6,r4,#12.
    0xe084_4005, // ADD r4,r4,r5.
    0xe193_70d6, // LDRSB r7,[r3,r6].
    0xe1d1_80d0, // LDRSB r8,[r1].
    0xe007_0799, // MUL r7,r9,r7.
    0xe088_7447, // ADD r7,r8,r7,ASR #8.
    0xe4c1_7001, // STRB r7,[r1],#1.
    0xe252_2001, // SUBS r2,r2,#1.
    0x1aff_fff4, // BNE to CMP.
};

test "quiet ARM word mixing preserves open bus, registers and both branch refills" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 0x09, 0x33, 0xff, 0x80 };
    const pc = Bus.iwram_base;
    for ([_]u32{ Bus.ewram_base + 0x100, Bus.iwram_base + 0x1000 }) |buffer| {
        for ([_]u32{ Bus.rom_base + 1, Bus.unused_high_base + 2 }) |source| {
            for ([_]u32{ 12, 16 }) |count| {
                var machine: Machine = undefined;
                machine.initCartridge(&rom);
                const bus = &machine.bus;
                for (quiet_words, 0..) |word, index| {
                    std.mem.writeInt(u32, bus.iwram[index * 4 ..][0..4], word, .little);
                }
                for (0..count) |index| {
                    const offset: u32 = @intCast(4 * index);
                    bus.writeData(u32, buffer + offset, 0x1234_5678 + offset);
                }
                bus.writeData(u16, Bus.waitcnt_address, 0x4314);
                machine.cpu.cpsr = 0xd2;
                machine.cpu.instruction_address = pc;
                machine.cpu.registers[1] = buffer;
                machine.cpu.registers[2] = count;
                machine.cpu.registers[3] = 12;
                machine.cpu.registers[11] = source;
                machine.cpu.registers[12] = buffer;
                machine.cpu.refillArmPipeline(bus);

                var reference = machine;
                const limit = quiet_words.len * 3 - @as(usize, if (count == 12) 2 else 0);
                for (0..limit) |_| try reference.stepTimed();
                const budget = reference.elapsed_cycles;
                const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), limit, budget, false);
                try std.testing.expectEqual(limit, span.steps);
                try std.testing.expectEqual(budget, span.cycles);
                bus.advanceWithinDisplayInterval(span.cycles);
                try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
                try std.testing.expectEqualDeep(reference.bus, bus.*);
            }
        }
    }
}
pub inline fn startsBytes(queue: [2]u32) bool {
    return queue[0] == byte_steps[0] and queue[1] == byte_steps[1];
}

/// Accumulate signed cartridge samples into consecutive work RAM bytes.
/// Both exits remain queued for the mapped interpreter.
pub noinline fn repeatBytes(cpu: *Cpu, bus: *Bus, queue: [2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    const count = byte_steps.len;
    if (limit < count or !startsBytes(queue)) return .{};
    const pc = cpu.instruction_address;
    const code = channelCode(&byte_steps, bus, pc) orelse return .{};
    const output = cpu.registers[1];
    const region: u8 = @truncate(output >> 24);
    if (region != 2 and region != 3) return .{};
    const source = cpu.registers[3];
    if (source < Bus.rom_base or source >= 0x0d00_0000) return .{};
    // Both loads complete internally. The signed-byte multiplier takes one more cycle.
    const internal = 3;
    const ram_cycles: u64 = 2 * timing.ramAccessCycles(u8, region);
    const period = count + 2 + internal + ram_cycles +
        timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, @truncate(source >> 25));
    const samples: u32 = @intCast(@min(cpu.registers[2] -| 1, limit / count, budget / period));
    if (samples == 0) return .{};
    const output_bytes = bus.ramTransferSpan(u8, output, samples) orelse return .{};
    if (region == 3) {
        const start = output % bus.iwram.len;
        const code_start = pc % bus.iwram.len;
        if (start < code_start + code.len and code_start < start + samples) return .{};
    }

    const gain = cpu.registers[9];
    const end: i32 = @bitCast(cpu.registers[10]);
    const stride = cpu.registers[5];
    var phase = cpu.registers[4];
    var mixed: u32 = 0;
    var index: u32 = undefined;
    var accumulator: u32 = undefined;
    var value: u32 = undefined;
    for (output_bytes) |*byte| {
        const position: i32 = @bitCast(phase);
        if (position >= end) break;
        const sample_index: u32 = @bitCast(position >> 12);
        const address = source +% sample_index;
        const offset = address & 0x01ff_ffff;
        if ((source ^ address) >> 25 != 0 or offset >= bus.rom.len or bus.gpioRegister(address)) break;
        index = sample_index;
        accumulator = Cpu.signExtendByte(byte.*);
        const product: i32 = @bitCast(Cpu.signExtendByte(bus.rom[offset]) *% gain);
        value = accumulator +% @as(u32, @bitCast(product >> 8));
        byte.* = @truncate(value);
        phase +%= stride;
        mixed += 1;
    }
    if (mixed == 0) return .{};
    cpu.registers[1] +%= mixed;
    const last_count = cpu.registers[2] - mixed + 1;
    cpu.registers[2] = last_count - 1;
    cpu.registers[4] = phase;
    cpu.registers[6..9].* = .{ index, value, accumulator };
    cpu.writeFlags(Cpu.addWithCarry(last_count, ~@as(u32, 1), true).flags);
    cpu.internal_cycles += @as(u64, mixed) * internal;
    if (region == 3) bus.iwram_data_cycles += mixed * ram_cycles;
    return .{ .steps = mixed * count, .cycles = mixed * period };
}

test "ARM byte sample batches preserve signed phase, flags and the next exit" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 0x7f, 0x80, 0x21, 0xf1, 0x33, 0x44 };
    const pc = Bus.iwram_base;
    const limit = byte_steps.len * 4;
    for ([_]u32{ Bus.iwram_base, Bus.ewram_base }) |base| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        const output = base + 0x100;
        for (byte_steps, 0..) |word, index| {
            std.mem.writeInt(u32, bus.iwram[index * 4 ..][0..4], word, .little);
        }
        @memset(bus.ramTransferSpan(u8, output, 5).?, 0x81);
        bus.writeData(u16, Bus.waitcnt_address, 0x4314);
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[1..6].* = .{ output, 5, Bus.rom_base + 2, @bitCast(@as(i32, -8192)), 4096 };
        machine.cpu.registers[9] = @bitCast(@as(i32, -355));
        machine.cpu.registers[10] = 8192;
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;
        for (0..limit) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const queue = machine.cpu.pipeline.?;
        const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), limit, budget, false);
        try std.testing.expectEqual(limit, span.steps);
        try std.testing.expectEqual(budget, span.cycles);
        try std.testing.expectEqual(0, repeatBytes(&machine.cpu, bus, queue, limit, budget).steps);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}

test "IRQ channel mix prefix matches timed execution with cartridge samples" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 0x7f, 0x80, 0xfe, 0x21 };
    const cases = [_]struct { base: u32, waitcnt: u16, gain: u32 }{
        .{ .base = Bus.ewram_base, .waitcnt = 0, .gain = 2 },
        .{ .base = Bus.ewram_base, .waitcnt = 0x43df, .gain = 0xfffe_ffff },
        .{ .base = Bus.iwram_base, .waitcnt = 0, .gain = 2 },
        .{ .base = Bus.iwram_base, .waitcnt = 0x43df, .gain = 0xfffe_ffff },
    };
    for (cases) |case| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        const record = case.base + 0x100;
        const record_words = [_]u32{ case.gain, Bus.rom_base + 2, 0xfea0, 0x0200, Bus.rom_base + 1 };
        for (record_words, 0..) |word, index| bus.writeData(u32, record + @as(u32, @intCast(4 * index)), word);
        for (instructions, 0..) |word, index| {
            std.mem.writeInt(u32, bus.iwram[4 * index ..][0..4], word, .little);
        }
        bus.writeData(u16, Bus.waitcnt_address, case.waitcnt);
        machine.cpu.cpsr = 0xd2;
        machine.cpu.instruction_address = Bus.iwram_base;
        machine.cpu.registers[1] = record + 20;
        machine.cpu.registers[6] = 0x20;
        machine.cpu.refillArmPipeline(bus);

        if (case.base == Bus.iwram_base) {
            // The mirrored record would write its phase over CMP at offset 24.
            std.mem.writeInt(u32, bus.iwram[32..36], Bus.rom_base + 1, .little);
            machine.cpu.registers[1] = Bus.iwram_base + @as(u32, @intCast(bus.iwram.len)) + 36;
            var aliased_queue = machine.cpu.pipeline.?;
            try std.testing.expectEqual(0, mix(&machine.cpu, bus, &aliased_queue, instructions.len, 128).steps);
            machine.cpu.registers[1] = record + 20;
        }

        var reference = machine;
        for (0..instructions.len) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        var queue = machine.cpu.pipeline.?;
        try std.testing.expectEqual(0, mix(&machine.cpu, bus, &queue, instructions.len, budget - 1).steps);
        try std.testing.expectEqual(machine.cpu.pipeline.?, queue);
        bus.iwram[8] ^= 1;
        try std.testing.expectEqual(0, mix(&machine.cpu, bus, &queue, instructions.len, budget).steps);
        bus.iwram[8] ^= 1;

        const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), instructions.len, budget, false);
        try std.testing.expectEqual(instructions.len, span.steps);
        try std.testing.expectEqual(budget, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}

test "ARM stereo voice mixing preserves the banked sample pointer and channel end state" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 0x7f, 0x80, 0xfe, 0x21 };
    const pc = Bus.iwram_base;
    inline for (.{ &looped, &one_shot }) |words| {
        for ([_]u32{ Bus.iwram_base, Bus.ewram_base }) |base| {
            for ([_]u32{ 2, 3 }) |end| {
                var machine: Machine = undefined;
                machine.initCartridge(&rom);
                const bus = &machine.bus;
                const record = base + 0x100;
                const fields = [_]u32{ 2, 0xfffe_ffff, 67, Bus.rom_base + end, 0xfea0, 0x0200, Bus.rom_base + 1 };
                for (fields, 0..) |word, index| {
                    bus.writeData(u32, record + 48 + @as(u32, @intCast(index * 4)), word);
                }
                for (words, 0..) |word, index| {
                    std.mem.writeInt(u32, bus.iwram[4 * index ..][0..4], word, .little);
                }
                bus.writeData(u16, Bus.waitcnt_address, 0x43df);
                machine.cpu.cpsr = 0xd2;
                machine.cpu.instruction_address = pc;
                machine.cpu.registers[1] = record + 76;
                machine.cpu.registers[6..8].* = .{ 23, 31 };
                machine.cpu.writeGeneralRegister(Cpu.link_register, 0x1234);
                machine.cpu.refillArmPipeline(bus);

                var reference = machine;
                for (0..words.len) |_| try reference.stepTimed();
                const budget = reference.elapsed_cycles;
                var queue = machine.cpu.pipeline.?;
                try std.testing.expectEqual(0, mixStereo(&machine.cpu, bus, &queue, words.len, budget - 1).steps);
                const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), words.len, budget, false);
                try std.testing.expectEqual(words.len, span.steps);
                try std.testing.expectEqual(budget, span.cycles);
                bus.advanceWithinDisplayInterval(span.cycles);
                try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
                try std.testing.expectEqualDeep(reference.bus, bus.*);
            }
        }
    }
}
