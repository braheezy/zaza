//! Batch ARM channel updates that mix a signed sample and advance its phase.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const instructions = [_]u32{
    0xe911_1f00, // LDMDB r1, {r8-r12}.
    0xe08a_a00b, // ADD r10, r10, r11.
    0xe1dc_b0d0, // LDRSB r11, [r12].
    0xe026_689b, // MLA r6, r11, r8, r6.
    0xe141_a0bc, // STRH r10, [r1, #-12].
    0xe08c_c82a, // ADD r12, r12, r10, LSR #16.
    0xe15c_0009, // CMP r12, r9.
};

pub inline fn isChannelLoad(word: u32) bool {
    const lr_bit = 1 << Cpu.link_register;
    return word & ~@as(u32, lr_bit) == instructions[0];
}

pub noinline fn mix(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    if (queue[0] == instructions[0] and queue[1] == instructions[1]) return mixMono(cpu, bus, queue, limit, budget);
    if (queue[0] == stereo_prefix[0] and queue[1] == stereo_prefix[1]) return mixStereo(cpu, bus, queue, limit, budget);
    return .{};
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
    return .{ .steps = words.len, .cycles = cycles };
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
