//! Batch a scanline record write, scroll advance and sprite status update.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const words = [_]u32{
    0xe3a0_ea06, 0xe38e_e406, 0xe08e_e180, // lr = 0x06006000 + r0 * 8.
    0xe5dd_08d8, 0xe350_0000, 0x13a0_000a, // Build the window control halfword.
    0xe31b_0601, 0x1380_0005, 0xe1ce_00b2,
    0xe5dd_09b1, 0xe08d_1000, 0xe5d1_18a4, // Combine the two selected page bytes.
    0xe220_0001, 0xe08d_0000, 0xe5d0_08a4,
    0xe180_0301, 0xe59d_18b0, 0xe3c1_10c3,
    0xe181_1000, 0xe1ce_10b0, 0xe59d_09b0,
    0xe5dd_1a2f, 0xe181_1400, 0xe1ce_10b4,
    0xe280_0001, 0xe210_10ff, 0x0240_0c01, // Advance the scroll counter and wrap.
    0xe351_00f0, 0x0280_0e11, 0xe3c0_0b3f,
    0xe58d_09b0,
    0xe3a0_2c67, 0xe382_2406, 0xe1d2_20b0, // Read the VRAM line tag.
    0xe202_20ff, 0xe152_000c, 0x1a00_0000,
    0xe5cd_2a2b, 0xe5dd_2a2b, 0xe15c_0002,
    0x038b_b501,
};
const conversion = [_]u32{
    0xe1de_80b0, 0xe318_0b02, 0x0a00_002f, // Read the line mode, branch to the alternate record.
    0xe3a0_7b01, 0xe387_7001, 0xe008_0328,
    0xe210_2001, 0x1387_7902, 0xe028_0328,
    0xe310_0001, 0x1387_7901,
    0xe1de_00b2, 0xe200_000c, 0xe187_7000, 0xe187_7807, // Assemble the control word.
    0xe1de_00b4, 0xe200_10ff, 0xe318_0040, 0x1381_1c01,
    0xe281_5008, 0xe200_0cff, 0xe180_0802, 0xe040_040a,
    0xe185_5400,
    0xe0c9_70b2, 0xe48c_5004, // Emit the control halfword and position word.
    0xe28e_e008, 0xe1b0_4fe4,
    0x428e_e008, 0x41a0_4fe4,
    0xe28a_a001, 0xe35a_00a0,
    0x3aff_ffde,
};
const alternate = [_]u32{ 0xe59f_7008, 0xe3a0_0401, 0xe040_580a, 0xeaff_ffe0 };
const alternate_offset = 0xcc;
const encoded = encode(&words);
const encoded_conversion = encode(&conversion);
const encoded_alternate = encode(&alternate);

fn encode(comptime opcodes: []const u32) [opcodes.len * 4]u8 {
    var bytes: [opcodes.len * 4]u8 = undefined;
    for (opcodes, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    return bytes;
}

pub inline fn isEntryBranch(word: u32) bool {
    return word == 0x1a00_0016 or word == 0xea00_0001 or word == conversion[conversion.len - 1];
}

pub inline fn runFromQueue(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (queue[0] == words[0] and queue[1] == words[1]) return run(cpu, bus, queue, limit, budget);
    if (queue[0] == conversion[0] and queue[1] == conversion[1]) return convert(cpu, bus, limit, budget);
    return .{};
}

noinline fn run(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const internal = 9;
    const line = cpu.registers[0];
    const scratch = cpu.registers[Cpu.stack_pointer];
    const region: u8 = @truncate(scratch >> 24);
    // The record must precede the line tag, with no overlap between its stores and that read.
    if (line >= (0x6700 - 0x6000) / 8 or (region != 2 and region != 3) or scratch & 3 != 0 or
        limit < words.len or
        bus.matrix != null or bus.immediate_dma_at != null or bus.dma_active or bus.observed_read != null) return .{};
    const pc = cpu.instruction_address;
    const code_offset = pc % bus.iwram.len;
    const code = bus.iwram[code_offset..];
    if (code.len < encoded.len + 8 or !std.mem.eql(u8, code[0..encoded.len], &encoded)) return .{};
    const data = bus.ramTransferSpan(u8, scratch, 0xa30) orelse return .{};
    if (region == 3) {
        const scratch_offset = scratch % bus.iwram.len;
        if (scratch_offset < code_offset + encoded.len + 8 and code_offset < scratch_offset + data.len) return .{};
    }

    if (bus.videoTimingMayStall(Bus.vram_base + 0x6700)) return .{};
    const tag = bus.vram[0x6700];
    const current_line = cpu.registers[12];
    const record_tag = tag == current_line;
    const byte_cycles = timing.ramAccessCycles(u8, region);
    const word_cycles = timing.ramAccessCycles(u32, region);
    const video_cycles = timing.ramAccessCycles(u16, 6);
    const ram_cycles = (6 + @as(u64, @intFromBool(record_tag))) * byte_cycles + 3 * word_cycles;
    // BNE skips one STRB and refills two words on the mismatch path.
    const cycles = words.len + internal + 4 * video_cycles + ram_cycles + @intFromBool(!record_tag);
    if (cycles > budget) return .{};

    const address = Bus.vram_base + 0x6000 + line * 8;
    const record = bus.vram[0x6000 + line * 8 ..][0..6];
    const window: u16 = (if (data[0x8d8] != 0) @as(u16, 10) else 0) |
        (if (cpu.registers[11] & 0x0010_0000 != 0) @as(u16, 5) else 0);
    const index: usize = data[0x9b1];
    const page = (@as(u32, data[0x8a4 + index]) << 6) | data[0x8a4 + (index ^ 1)];
    const control = (std.mem.readInt(u32, data[0x8b0..][0..4], .little) & ~@as(u32, 195)) | page;
    const scroll = std.mem.readInt(u32, data[0x9b0..][0..4], .little);
    bus.storeMappedVram(u16, address + 2, record[2..4], window);
    bus.storeMappedVram(u16, address, record[0..2], @truncate(control));
    bus.storeMappedVram(u16, address + 4, record[4..6], @truncate(data[0xa2f] | (scroll << 8)));

    const incremented = scroll +% 1;
    const low = incremented & 255;
    const advanced = switch (low) {
        0 => incremented -% 256,
        240 => incremented +% 272,
        else => incremented,
    } & ~@as(u32, 64512);
    std.mem.writeInt(u32, data[0x9b0..][0..4], advanced, .little);
    if (record_tag) data[0xa2b] = tag;
    const seen = data[0xa2b];
    if (seen == current_line) cpu.registers[11] |= 0x0040_0000;

    cpu.registers[0..3].* = .{ advanced, low, seen };
    cpu.registers[Cpu.link_register] = address;
    cpu.writeFlags(Cpu.addWithCarry(current_line, ~@as(u32, seen), true).flags);
    cpu.internal_cycles += internal;
    if (region == 3) bus.iwram_data_cycles += ram_cycles;
    cpu.instruction_address = pc + @as(u32, encoded.len);
    queue.* = .{ bus.iwramWord(cpu.instruction_address), bus.iwramWord(cpu.instruction_address + 4) };
    return .{ .steps = words.len - @intFromBool(!record_tag), .cycles = cycles };
}

/// Convert VRAM line records into control and position tables up to the device deadline.
noinline fn convert(cpu: *Cpu, bus: *Bus, limit: usize, budget: u64) Cpu.InstructionRun {
    const regular_steps = conversion.len;
    const alternate_steps = 3 + alternate.len + 9;
    const regular_cycles = regular_steps + 11;
    const alternate_cycles = alternate_steps + 13;
    const input = cpu.registers[Cpu.link_register];
    const output_half = cpu.registers[9];
    const output_word = cpu.registers[12];
    var line = cpu.registers[10];
    if (line >= 159 or (input | output_half) & 1 != 0 or output_word & 3 != 0 or
        input >> 24 != 6 or output_half >> 24 != 6 or output_word >> 24 != 6 or
        bus.matrix != null or bus.immediate_dma_at != null or bus.dma_active or bus.observed_read != null) return .{};
    const capacity: u32 = @intCast(@min(159 - line, limit / alternate_steps, budget / alternate_cycles));
    if (capacity == 0) return .{};
    const code = bus.iwram[cpu.instruction_address % bus.iwram.len ..];
    if (code.len < alternate_offset + 24 or
        !std.mem.eql(u8, code[0..encoded_conversion.len], &encoded_conversion) or
        !std.mem.eql(u8, code[alternate_offset..][0..encoded_alternate.len], &encoded_alternate)) return .{};

    const source = bus.ramTransferSpan(u16, input, capacity * 8) orelse return .{};
    const controls = bus.ramTransferSpan(u16, output_half, capacity) orelse return .{};
    const positions = bus.ramTransferSpan(u32, output_word, capacity) orelse return .{};
    const literal = std.mem.readInt(u32, code[alternate_offset + 16 ..][0..4], .little);
    var phase = cpu.registers[4];
    var offset: u32 = 0;
    var count: u32 = 0;
    var scratch = cpu.registers[0];
    var screen_x = cpu.registers[1];
    var page = cpu.registers[2];
    var position = cpu.registers[5];
    var control = cpu.registers[7];
    var mode = cpu.registers[8];
    var internal: u64 = 0;
    var iwram_data: u64 = 0;
    var run_result: Cpu.InstructionRun = .{};
    while (count < capacity) : (count += 1) {
        const header = source[offset..][0..6];
        const next_mode: u32 = std.mem.readInt(u16, header[0..2], .little);
        if (next_mode & 0x800 != 0) {
            if (regular_steps > limit - run_result.steps or regular_cycles > budget - run_result.cycles) break;
            const control_bits: u32 = std.mem.readInt(u16, header[2..4], .little);
            const coordinates: u32 = std.mem.readInt(u16, header[4..6], .little);
            const paired_bit = next_mode >> 6;
            page = next_mode & paired_bit & 1;
            const enabled = (next_mode ^ paired_bit) & 1;
            const packed_control = 0x401 | (page << 15) | (enabled << 14) | (control_bits & 12);
            control = packed_control * 0x0001_0001;
            screen_x = (coordinates & 255) | ((next_mode & 64) << 2);
            scratch = ((coordinates & 0xff00) | (page << 16)) -% (line << 8);
            position = (screen_x + 8) | (scratch << 8);
            internal += 3;
            run_result.steps += regular_steps;
            run_result.cycles += regular_cycles;
        } else {
            if (alternate_steps > limit - run_result.steps or alternate_cycles > budget - run_result.cycles) break;
            control = literal;
            scratch = 0x0100_0000;
            position = scratch -% (line << 16);
            internal += 2;
            iwram_data += 1;
            run_result.steps += alternate_steps;
            run_result.cycles += alternate_cycles;
        }
        mode = next_mode;
        bus.storeMappedVram(u16, output_half + count * 2, controls[count * 2 ..][0..2], @truncate(control));
        bus.storeMappedVram(u32, output_word + count * 4, positions[count * 4 ..][0..4], position);
        line += 1;
        phase = std.math.rotl(u32, phase, 1);
        offset += 8;
        if (phase & 0x8000_0000 != 0) {
            phase = std.math.rotl(u32, phase, 1);
            offset += 8;
        }
    }
    if (count == 0) return .{};
    cpu.registers[0..3].* = .{ scratch, screen_x, page };
    cpu.registers[4..6].* = .{ phase, position };
    cpu.registers[7..11].* = .{ control, mode, output_half + count * 2, line };
    cpu.registers[12] = output_word + count * 4;
    cpu.registers[Cpu.link_register] = input + offset;
    cpu.writeFlags(Cpu.addWithCarry(line, ~@as(u32, 160), true).flags);
    cpu.internal_cycles += internal;
    bus.iwram_data_cycles += iwram_data;
    return run_result;
}

test "mapped scanline record preserves timing, scroll wraps and the line tag branch" {
    const Machine = @import("machine.zig");
    for ([_]u32{ Bus.ewram_base + 0x200, Bus.iwram_base + 0x0082_7400 }) |scratch| {
        for ([_]u32{ 0xff, 0xef, 0x123, 0x148 }, 0..) |scroll, index| {
            var machine: Machine = undefined;
            machine.initCartridge(&.{});
            const pc = Bus.iwram_base + 0x400;
            const tag_matches = index % 2 != 0;
            @memcpy(machine.bus.iwram[0x400..][0..encoded.len], &encoded);
            const data = machine.bus.ramTransferSpan(u8, scratch, 0xa30).?;
            std.mem.writeInt(u32, data[0x8b0..][0..4], 0xabc, .little);
            std.mem.writeInt(u32, data[0x9b0..][0..4], scroll, .little);
            data[0x8d8] = @intFromBool(tag_matches);
            data[0x8a4] = 2;
            data[0x8a5] = 3;
            data[0x9b1] = @intFromBool(tag_matches);
            data[0xa2b] = 77;
            data[0xa2f] = 32;
            machine.bus.vram[0x6700] = if (tag_matches) 23 else 100;
            machine.cpu.cpsr = 0x1f;
            machine.cpu.instruction_address = pc;
            machine.cpu.registers[0] = 7;
            machine.cpu.registers[11] = if (tag_matches) 0 else 0x0010_0000;
            machine.cpu.registers[12] = if (tag_matches) 23 else 77;
            machine.cpu.registers[Cpu.stack_pointer] = scratch;
            machine.cpu.refillArmPipeline(&machine.bus);

            var reference = machine;
            const steps = words.len - @intFromBool(!tag_matches);
            for (0..steps) |_| try reference.stepTimed();
            const budget = reference.elapsed_cycles - machine.elapsed_cycles;
            const span = machine.cpu.runMappedArm(&machine.bus, machine.bus.codeMapping(.iwram), words.len, budget, false);
            try std.testing.expectEqual(steps, span.steps);
            try std.testing.expectEqual(budget, span.cycles);
            machine.bus.advanceWithinDisplayInterval(span.cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
        }
    }
}

test "scanline conversion matches timed steps through both formats and phase advances" {
    const Machine = @import("machine.zig");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    const code = bus.iwram[0x400..];
    @memcpy(code[0..encoded_conversion.len], &encoded_conversion);
    @memcpy(code[alternate_offset..][0..encoded_alternate.len], &encoded_alternate);
    std.mem.writeInt(u32, code[alternate_offset + 16 ..][0..4], 0x1234_4321, .little);
    for ([_]u16{ 0x0841, 0x0000, 0x0801 }, [_]u32{ 0, 16, 24 }) |header, offset| {
        bus.writeData(u16, Bus.vram_base + offset, header);
        bus.writeData(u16, Bus.vram_base + offset + 2, 0x23dc);
        bus.writeData(u16, Bus.vram_base + offset + 4, 0xab32);
    }
    const pc = Bus.iwram_base + 0x400;
    machine.cpu.cpsr = 0x1f;
    machine.cpu.instruction_address = pc;
    machine.cpu.registers[4] = 0x4000_0000;
    machine.cpu.registers[9] = Bus.vram_base + 0x100;
    machine.cpu.registers[10] = 10;
    machine.cpu.registers[12] = Bus.vram_base + 0x200;
    machine.cpu.registers[Cpu.link_register] = Bus.vram_base;
    machine.cpu.refillArmPipeline(bus);

    const steps = 2 * conversion.len + 16;
    var reference = machine;
    for (0..steps) |_| try reference.stepTimed();
    const budget = reference.elapsed_cycles - machine.elapsed_cycles;
    const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, budget, false);
    try std.testing.expectEqual(steps, span.steps);
    try std.testing.expectEqual(budget, span.cycles);
    bus.advanceWithinDisplayInterval(span.cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
}
