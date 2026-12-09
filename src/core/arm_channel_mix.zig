//! Batch the common ARM prefix that mixes a signed sample and updates its phase.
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

pub inline fn starts(pair: [2]u32) bool {
    return pair[0] == instructions[0] and pair[1] == instructions[1];
}

/// Enter with r8–r12 in their shared bank and an IWRAM instruction queue.
pub noinline fn mix(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    std.debug.assert(starts(queue.*));
    const size: u32 = instructions.len * 4;
    const pc = cpu.instruction_address;
    const offset = pc % bus.iwram.len;
    if (limit < instructions.len or offset + size + 8 > bus.iwram.len or
        bus.matrix != null or bus.observed_read != null or bus.dma_active or
        bus.immediate_dma_at != null) return .{};
    const encoded = comptime blk: {
        var bytes: [size]u8 = undefined;
        for (instructions, 0..) |word, index| {
            std.mem.writeInt(u32, bytes[4 * index ..][0..4], word, .little);
        }
        break :blk bytes;
    };
    const code = bus.iwram[offset..][0 .. size + 8];
    if (!std.mem.eql(u8, code[8..size], encoded[8..])) return .{};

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
