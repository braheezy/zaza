//! Batch taken iterations of the BIOS LZ backreference loop that packs halfwords.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const instructions = [_]u32{
    0xe1a0_0000, // NOP.
    0xe233_3008, // EORS r3, r3, #8 (select the byte lane).
    0x03a0_8000, // MOVEQ r8, #0.
    0xe1a0_0000,
    0xe1a0_0000,
    0xe5f2_9001, // LDRB r9, [r2, #1]!.
    0xe1a0_0000,
    0xe188_8319, // ORR r8, r8, r9, LSL r3.
    0xe1a0_ee1e, // LSL lr, lr, lr.
    0xe1a0_ee1e,
    0xe1a0_0000,
    0x10c1_80b2, // STRHNE r8, [r1], #2.
    0xe255_5001, // SUBS r5, r5, #1.
    0xe1a0_0000,
    0x1aff_fff0, // BNE to the start.
};
pub const backedge = instructions[instructions.len - 1];

pub noinline fn repeat(
    cpu: *Cpu,
    bus: *Bus,
    pc: u32,
    pair: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const count = instructions.len;
    const size = count * 4;
    if (limit < count or budget < count or pair[0] != instructions[0] or
        pair[1] != instructions[1] or bus.observed_read != null or
        bus.immediate_dma_at != null or bus.dma_active) return .{};
    const bios = bus.bios orelse return .{};
    if (pc + size + 8 > bios.len) return .{};
    const encoded = comptime blk: {
        var bytes: [size]u8 = undefined;
        for (instructions, 0..) |word, index| {
            std.mem.writeInt(u32, bytes[index * 4 ..][0..4], word, .little);
        }
        break :blk bytes;
    };
    if (!std.mem.eql(u8, bios[pc + 8 ..][0 .. size - 8], encoded[8..])) return .{};

    var lane = cpu.registers[3];
    var destination = cpu.registers[1];
    var source = cpu.registers[2];
    if ((lane != 0 and lane != 8) or destination & 1 != 0) return .{};
    var packed_halfword = cpu.readRegister(8);
    var byte = cpu.readRegister(9);
    var link = cpu.readRegister(14);
    const internal = 4;
    const base_cycles = count + 2 + internal;
    const remaining = cpu.registers[5];
    const possible = @min(limit / count, remaining -| 1);
    var run: Cpu.InstructionRun = .{};
    for (0..possible) |_| {
        const address = source +% 1;
        if (bus.videoTimingMayStall(address) or bus.videoTimingMayStall(destination)) break;
        const region: u8 = @truncate(address >> 24);
        const input = (if (region == 6)
            bus.videoRamBytes(u8, address)
        else
            bus.workRamBytes(u8, address)) orelse break;
        const read_cycles = timing.ramAccessCycles(u8, region);
        const next_lane = lane ^ 8;
        const dest_region: u8 = @truncate(destination >> 24);
        const output = if (next_lane == 8)
            (if (dest_region == 6)
                bus.videoRamBytes(u16, destination)
            else
                bus.workRamBytes(u16, destination)) orelse break
        else
            null;
        const write_cycles = if (output != null) timing.ramAccessCycles(u16, dest_region) else 0;
        const cycles = base_cycles + @as(u64, read_cycles) + write_cycles;
        if (cycles > budget - run.cycles) break;

        byte = input[0];
        if (region == 3) bus.noteIwramAccess(u8, address, @truncate(byte));
        if (output) |bytes| {
            packed_halfword |= byte << 8;
            const value: u16 = @truncate(packed_halfword);
            if (dest_region == 6) {
                bus.storeMappedVram(u16, destination, bytes, value);
            } else {
                std.mem.writeInt(u16, bytes, value, .little);
            }
            if (dest_region == 3) {
                bus.iwram_data_cycles += write_cycles;
                bus.noteIwramAccess(u16, destination, value);
            }
            destination +%= 2;
        } else {
            packed_halfword = byte;
        }
        link = shiftByLowByte(shiftByLowByte(link));
        lane = next_lane;
        source = address;
        if (region == 3) bus.iwram_data_cycles += read_cycles;
        run.steps += count;
        run.cycles += cycles;
    }
    if (run.steps == 0) return run;
    const iterations = run.steps / count;
    const last_operand = remaining - @as(u32, @intCast(iterations)) + 1;
    cpu.registers[1..4].* = .{ destination, source, lane };
    cpu.registers[5] = last_operand - 1;
    cpu.writeGeneralRegister(8, packed_halfword);
    cpu.writeGeneralRegister(9, byte);
    cpu.writeGeneralRegister(14, link);
    cpu.writeFlags(Cpu.addWithCarry(last_operand, ~@as(u32, 1), true).flags);
    cpu.internal_cycles += iterations * internal;
    return run;
}

inline fn shiftByLowByte(value: u32) u32 {
    const amount: u8 = @truncate(value);
    return if (amount < 32) value << @as(u5, @truncate(amount)) else 0;
}

test "BIOS ARM backreference batches preserve overlapping copy and cycle effects" {
    const Machine = @import("machine.zig");
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    for (instructions, 0..) |word, index| {
        std.mem.writeInt(u32, bios[index * 4 ..][0..4], word, .little);
    }
    for ([_]u32{ Bus.iwram_base, Bus.vram_base }) |base| {
        for ([_]u32{ 0, 8 }) |lane| {
            var machine: Machine = undefined;
            machine.initBios(&.{}, &bios);
            const bus = &machine.bus;
            const destination = base + 8;
            bus.writeData(u32, destination - 4, 0x1234_abcd);
            machine.cpu.registers[1..4].* = .{ destination, destination - 3, lane };
            machine.cpu.registers[5] = 9;
            machine.cpu.writeGeneralRegister(8, 0xab);
            machine.cpu.writeGeneralRegister(14, 1);
            var reference = machine;
            const limit = 4 * instructions.len;
            for (0..limit) |_| try reference.stepTimed();
            const budget = reference.elapsed_cycles;
            const queue = machine.cpu.pipeline.?;
            try std.testing.expectEqual(0, repeat(&machine.cpu, bus, 0, queue, limit, 1).steps);
            const copy = machine.cpu.runBiosArm(bus, bus.codeMapping(.bios), limit, budget);
            try std.testing.expectEqual(limit, copy.steps);
            try std.testing.expectEqual(budget, copy.cycles);
            bus.advanceWithinDisplayInterval(copy.cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
        }
    }
}
