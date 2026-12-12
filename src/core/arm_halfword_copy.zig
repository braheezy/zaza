//! Copy consecutive post-indexed ARM halfwords from cartridge or work RAM to VRAM.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const load = 0xe0d1_30b2; // LDRH r3, [r1], #2.
const store = 0xe0c0_30b2; // STRH r3, [r0], #2.
const max_pairs = 8;

pub inline fn starts(queue: [2]u32) bool {
    return queue[0] == load and queue[1] == store;
}

pub noinline fn copy(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const from = cpu.registers[1];
    const to = cpu.registers[0];
    const region: u8 = @truncate(from >> 24);
    if ((from | to) & 1 != 0 or to >> 24 != 6 or bus.immediate_dma_at != null or
        bus.matrix != null or bus.dma_active or bus.observed_read != null) return .{};
    const cartridge = from >= Bus.rom_base and from < 0x0d00_0000;
    if (!cartridge and region != 2 and region != 3) return .{};
    const read: u64 = if (cartridge)
        timing.gamePakAccessCycles(u16, .nonsequential, bus.waitcnt, @truncate(from >> 25))
    else
        timing.ramAccessCycles(u16, region);
    const period = 2 + 1 + read + timing.ramAccessCycles(u16, 6);
    const capacity: u32 = @intCast(@min(max_pairs, limit / 2, budget / period));
    if (capacity < 2) return .{};
    const pc = cpu.instruction_address;
    const offset = pc % bus.iwram.len;
    if (offset + 24 > bus.iwram.len) return .{};
    const available: u32 = @intCast((bus.iwram.len - offset - 8) / 8);
    var count: u32 = 1;
    while (count < @min(capacity, available)) : (count += 1) {
        const next = pc + count * 8;
        if (bus.iwramWord(next) != load or bus.iwramWord(next + 4) != store) break;
    }
    if (count < 2) return .{};

    const size = count * 2;
    const source = if (cartridge) blk: {
        const address = from & 0x01ff_ffff;
        if (address + size > 0x0200_0000 or address + size > bus.rom.len or
            (bus.hasCartridgeGpio() and address < 0xca and address + size > 0xc4)) return .{};
        break :blk bus.rom[address..][0..size];
    } else bus.ramTransferSpan(u16, from, count) orelse return .{};
    const target = bus.ramTransferSpan(u16, to, count) orelse return .{};
    bus.copyMappedVram(u16, to, target, source);

    cpu.registers[0] += size;
    cpu.registers[1] += size;
    cpu.registers[3] = std.mem.readInt(u16, source[size - 2 ..][0..2], .little);
    cpu.instruction_address = pc + count * 8;
    queue.* = .{
        bus.iwramWord(cpu.instruction_address),
        bus.iwramWord(cpu.instruction_address + 4),
    };
    cpu.internal_cycles += count;
    if (region == 3) bus.iwram_data_cycles += count;
    return .{ .steps = count * 2, .cycles = count * period };
}

test "consecutive ARM halfword copies match timed VRAM writes and the next pipeline" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    for ([_]u32{ Bus.rom_base, Bus.ewram_base }) |source| {
        var initial: Machine = undefined;
        initial.initCartridge(&rom);
        const pc = Bus.iwram_base + 0x100;
        @memcpy(initial.bus.ewram[0..rom.len], &rom);
        initial.bus.writeData(u16, Bus.waitcnt_address, 0x4317);
        for (0..4) |index| {
            const address = pc + @as(u32, @intCast(index * 8));
            initial.bus.writeData(u32, address, load);
            initial.bus.writeData(u32, address + 4, store);
        }
        initial.cpu.registers[0] = Bus.vram_base + 0x18020;
        initial.cpu.registers[1] = source;
        initial.cpu.instruction_address = pc;
        initial.cpu.refillArmPipeline(&initial.bus);
        for ([_]usize{ 4, 8 }) |limit| {
            var reference = initial;
            for (0..limit) |_| try reference.stepTimed();
            const budget = reference.elapsed_cycles - initial.elapsed_cycles;
            var batched = initial;
            const run = batched.cpu.runMappedArm(
                &batched.bus,
                batched.bus.codeMapping(.iwram),
                limit,
                budget,
                false,
            );
            try std.testing.expectEqual(limit, run.steps);
            try std.testing.expectEqual(budget, run.cycles);
            batched.bus.advanceWithinDisplayInterval(run.cycles);
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
        }
    }
}
