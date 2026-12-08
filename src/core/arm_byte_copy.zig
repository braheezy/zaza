//! Batch taken ARM byte-copy iterations from Game Pak ROM to work RAM.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const backedge = 0x1aff_fffb; // BNE back over three preceding instructions.

/// Enter after an IWRAM backedge, with the next two live opcodes in the queue.
pub noinline fn repeat(
    cpu: *Cpu,
    bus: *Bus,
    pc: u32,
    pair: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (limit < 4 or pair[0] & 0xfff0_0fff != 0xe4d0_0001 or
        pair[1] & 0xfff0_0fff != 0xe250_0001 or (pair[1] >> 16 ^ pair[1] >> 12) & 15 != 0 or
        bus.matrix != null or bus.rtc != null or bus.observed_read != null or
        bus.dma_active or bus.immediate_dma_at != null) return .{};

    const offset = pc % bus.iwram.len;
    if (offset + 24 > bus.iwram.len) return .{};
    const code = bus.iwram[offset..][0..24];
    const store = std.mem.readInt(u32, code[8..12], .little);
    if (store & 0xfff0_0fff != 0xe4c0_0001 or (store ^ pair[0]) & 0xf000 != 0 or
        std.mem.readInt(u32, code[12..16], .little) != backedge) return .{};

    const source_register: u4 = @truncate(pair[0] >> 16);
    const byte_register: u4 = @truncate(pair[0] >> 12);
    const count_register: u4 = @truncate(pair[1] >> 12);
    const destination_register: u4 = @truncate(store >> 16);
    var used: u16 = 0;
    for ([_]u4{ source_register, byte_register, count_register, destination_register }) |reg| {
        const bit = @as(u16, 1) << reg;
        if (reg == 15 or used & bit != 0) return .{};
        used |= bit;
    }

    const source = cpu.readRegister(source_register);
    const destination = cpu.readRegister(destination_register);
    const remaining = cpu.readRegister(count_register);
    const region: u8 = @truncate(destination >> 24);
    if (source < Bus.rom_base or source >= 0x0d00_0000 or (region != 2 and region != 3) or
        remaining <= 1) return .{};
    const rom_offset = source & 0x01ff_ffff;
    const window: u2 = @truncate(source >> 25);
    const read = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, window);
    const write = timing.ramAccessCycles(u8, region);
    // IWRAM fetches break the Game Pak data sequence. The taken branch refills two words.
    const period = 6 + @as(u64, read) + 1 + write;
    const bytes: u32 = @intCast(@min(limit / 4, budget / period, remaining - 1));
    if (bytes < 2 or bytes > 0x0d00_0000 - source or rom_offset + bytes > 0x0200_0000 or
        rom_offset + bytes > bus.rom.len) return .{};
    if (bus.hasCartridgeGpio() and rom_offset < 0xca and rom_offset + bytes > 0xc4) return .{};

    const input = bus.rom[rom_offset..][0..bytes];
    const output = bus.ramTransferSpan(u8, destination, bytes) orelse return .{};
    if (overlaps(input, output) or (region == 3 and overlaps(code, output))) return .{};
    @memcpy(output, input);
    cpu.writeGeneralRegister(source_register, source + bytes);
    cpu.writeGeneralRegister(destination_register, destination + bytes);
    cpu.writeGeneralRegister(byte_register, input[bytes - 1]);
    cpu.writeGeneralRegister(count_register, remaining - bytes);
    cpu.writeFlags(Cpu.addWithCarry(remaining - bytes + 1, ~@as(u32, 1), true).flags);
    cpu.internal_cycles += bytes;
    if (region == 3) bus.iwram_data_cycles += bytes;
    return .{ .steps = @as(usize, bytes) * 4, .cycles = bytes * period };
}

fn overlaps(a: []const u8, b: []const u8) bool {
    const a_start = @intFromPtr(a.ptr);
    const b_start = @intFromPtr(b.ptr);
    return a_start < b_start + b.len and b_start < a_start + a.len;
}

test "IWRAM ARM Game Pak byte copies match timed instructions and guard writable code" {
    const Machine = @import("machine.zig");
    const words = [_]u32{
        0xe4dc_3001, // LDRB r3, [r12], #1.
        0xe252_2001, // SUBS r2, r2, #1.
        0xe4c4_3001, // STRB r3, [r4], #1.
        backedge,
    };
    const rom = [_]u8{ 0x10, 0x01, 0x83, 0x49, 0x00, 0x33, 0xff, 0x29, 0x07 };
    for ([_]u16{ 0, 0x43df }, [_]u32{ Bus.ewram_base, Bus.iwram_base }) |waitcnt, ram| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        for (words, 0..) |word, index| {
            std.mem.writeInt(u32, bus.iwram[index * 4 ..][0..4], word, .little);
        }
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = Bus.iwram_base;
        machine.cpu.registers[12] = Bus.rom_base + 1;
        machine.cpu.registers[4] = ram + 0x101;
        machine.cpu.registers[2] = 7;
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;
        const limit = 6 * words.len;
        for (0..limit) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const queue = machine.cpu.pipeline.?;
        const code = bus.codeMapping(.iwram);
        machine.cpu.registers[4] = Bus.iwram_base + 8;
        try std.testing.expectEqual(0, repeat(&machine.cpu, bus, Bus.iwram_base, queue, limit, budget).steps);
        machine.cpu.registers[4] = ram + 0x101;
        try std.testing.expectEqual(0, repeat(&machine.cpu, bus, Bus.iwram_base, queue, limit, 1).steps);
        const span = machine.cpu.runMappedArm(bus, code, limit, budget, false);
        try std.testing.expectEqual(limit, span.steps);
        try std.testing.expectEqual(budget, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}
