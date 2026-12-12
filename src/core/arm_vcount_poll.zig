//! Batch ARM scanline polls within one device interval.
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const std = @import("std");
const timing = @import("timing.zig");

pub const load_mask = 0xfff0_00f0;
pub const load_opcode = 0xe1d0_00b0;

/// Enter at a queued LDRH that the work RAM transfer handler could not complete.
pub noinline fn repeat(
    cpu: *Cpu,
    bus: *const Bus,
    target: u32,
    queue: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    // LDRH value,[base,#imm]; optional AND value,value,#255; CMP; branch.
    const load = queue[0];
    const value_register: u4 = @truncate(load >> 12);
    const base_register: u4 = @truncate(load >> 16);
    if (value_register == 15 or base_register == 15 or value_register == base_register) return .{};
    const masked = queue[1] == 0xe200_00ff | (@as(u32, value_register) * 0x0001_1000);
    const steps: u32 = if (masked) 4 else 3;
    // One IWRAM fetch per instruction, two refill fetches, one I/O read and one load completion cycle.
    const cycles = steps + 4;
    const repetitions: usize = @intCast(@min(limit / steps, budget / cycles));
    if (repetitions < 2) return .{};

    const offset = (load >> 4 & 0xf0) | (load & 0xf);
    if (cpu.readRegister(base_register) +% offset != Bus.vcount_address) return .{};
    if (bus.rtc != null or bus.observed_read != null or bus.dma_active or
        bus.immediate_dma_at != null) return .{};
    // Keep even the discarded lookahead fetches inside this IWRAM mirror.
    if (target % bus.iwram.len + (steps + 2) * @sizeOf(u32) > bus.iwram.len) return .{};
    // A branch refill must see the same instructions as the current pipeline.
    if (bus.iwramWord(target) != load or bus.iwramWord(target + 4) != queue[1]) return .{};
    const compare = if (masked) bus.iwramWord(target + 8) else queue[1];
    if (compare & 0xffff_ff00 != 0xe350_0000 | (@as(u32, value_register) << 16)) return .{};
    const branch = bus.iwramWord(target + (steps - 1) * @sizeOf(u32));
    const backedge = if (masked) @as(u32, 0x9aff_fffb) else 0x9aff_fffc;
    if (branch | 0x1000_0000 != backedge) return .{};

    // VCOUNT stays constant because the caller ends the budget before the next LCD edge.
    const line: u32 = bus.vcount;
    const flags = Cpu.addWithCarry(line, ~(compare & 0xff), true).flags;
    if (!Cpu.conditionPassed(@truncate(branch >> 28), flags)) return .{};

    cpu.writeGeneralRegister(value_register, line);
    cpu.writeFlags(flags);
    cpu.internal_cycles += repetitions;
    return .{ .steps = repetitions * steps, .cycles = @as(u64, repetitions) * cycles };
}

/// Repeat a cartridge VCOUNT poll after a taken backedge.
pub noinline fn repeatCartridge(
    cpu: *Cpu,
    bus: *Bus,
    queue: [2]u32,
    branch: u32,
    limit: usize,
    budget: u64,
    first: u8,
    sequential: u8,
    initial: timing.CartridgePrefetch,
) Cpu.InstructionRun {
    const short = branch | 0x1000_0000 == 0x1aff_fffc;
    const steps: u32 = if (short) 3 else 7;
    const load_index: u32 = if (short) 0 else 2;
    const span = (steps + 2) * 4;
    const pc = cpu.instruction_address;
    const offset = pc & 0x01ff_ffff;
    if (limit < steps or budget < steps or offset + span > bus.rom.len or
        pc & 0x1ffff > 0x20000 - span or bus.rtc != null or bus.observed_read != null) return .{};
    const reg: u4 = @truncate(queue[0] >> 12);
    if (reg == 15) return .{};
    const rd = @as(u32, reg) << 12;
    const rn = @as(u32, reg) << 16;
    const code = bus.rom[offset..][0..span];
    const compare = if (short) queue[1] else std.mem.readInt(u32, code[20..24], .little);
    if (compare & 0xffff_ff00 != 0xe350_0000 | rn) return .{};
    if (short) {
        const load = queue[0];
        const base: u4 = @truncate(load >> 16);
        if (load & load_mask != load_opcode or base == 15 or base == reg) return .{};
        const displacement = (load >> 4 & 0xf0) | (load & 0xf);
        if (cpu.readRegister(base) +% displacement != Bus.vcount_address) return .{};
        if (std.mem.readInt(u32, code[8..12], .little) != branch) return .{};
    } else {
        // The longer loop rebuilds the address, then normalizes the halfword before CMP.
        if (queue[0] & 0xffff_0fff != 0xe3a0_0301 or queue[1] != 0xe280_0006 | rn | rd or
            std.mem.readInt(u32, code[8..12], .little) != 0xe1d0_00b0 | rn | rd or
            std.mem.readInt(u32, code[12..16], .little) != 0xe1a0_0800 | rd | reg or
            std.mem.readInt(u32, code[16..20], .little) != 0xe1a0_0820 | rd | reg or
            std.mem.readInt(u32, code[24..28], .little) != branch) return .{};
    }

    const line: u32 = bus.vcount;
    const flags = Cpu.addWithCarry(line, ~(compare & 0xff), true).flags;
    if (!Cpu.conditionPassed(@truncate(branch >> 28), flags)) return .{};
    const data_and_internal = 2;
    var fetches = 2 * @as(u64, first) + steps * @as(u64, sequential);
    if (bus.prefetchEnabled()) {
        var fifo = initial;
        fetches = 0;
        for (0..steps) |index| {
            const miss = if (index == load_index + 1) first else sequential;
            const address = pc + 8 + @as(u32, @intCast(4 * index));
            fetches += fifo.fetch(u32, address, .sequential, miss, sequential / 2);
            if (index == load_index) fifo.advance(data_and_internal);
        }
        fetches += @as(u64, fifo.fetch(u32, pc, .nonsequential, first, sequential / 2)) + sequential;
        fifo.next_address = pc + 8;
        if (!std.meta.eql(fifo, initial)) return .{};
    }
    const cycles = fetches + data_and_internal;
    const repeats = @min(limit / steps, budget / cycles);
    if (repeats == 0) return .{};

    cpu.writeGeneralRegister(reg, line);
    cpu.writeFlags(flags);
    cpu.internal_cycles += repeats;
    bus.rom_fetch_cycles += repeats * fetches;
    return .{ .steps = repeats * steps, .cycles = repeats * cycles };
}

test "cartridge VCOUNT polls with a fixed base repeat through both wait-state modes" {
    const Machine = @import("machine.zig");
    const words = [_]u32{
        0xe1d1_20b6, // LDRH r2,[r1,#6].
        0xe352_00a0, // CMP r2,#160.
        0x1aff_fffc, // BNE to LDRH.
        0xe3a0_402a, // MOV r4,#42.
        0xeaff_fffe, // B to self.
    };
    for ([_]u16{ 0, 0x4314 }) |waitcnt| {
        var machine: Machine = undefined;
        machine.initCartridge(std.mem.asBytes(&words));
        machine.cpu.registers[1] = Bus.dispstat_address - 4;
        const bus = &machine.bus;
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        var reference = machine;
        const limit = 24;
        for (0..limit) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles - machine.elapsed_cycles;
        const arm = @import("arm.zig");
        const span = arm.runRomDisplayTransfers(&machine.cpu, bus, limit, budget + 64);
        try std.testing.expectEqual(limit, span.steps);
        try std.testing.expectEqual(budget, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}

test "cartridge VCOUNT address setup batches preserve prefetch and timed fetches" {
    const Machine = @import("machine.zig");
    const words = [_]u32{
        0xe3a0_3301, // MOV r3,#0x04000000.
        0xe283_3006, // ADD r3,r3,#6.
        0xe1d3_30b0, // LDRH r3,[r3].
        0xe1a0_3803, // LSL r3,r3,#16.
        0xe1a0_3823, // LSR r3,r3,#16.
        0xe353_0001, // CMP r3,#1.
        0x1aff_fff8, // BNE to MOV.
        0xe3a0_402a, // MOV r4,#42.
        0xeaff_fffe, // B to self.
        0,
        0,
    };
    for ([_]u16{ 0, 0x4314 }) |waitcnt| {
        var machine: Machine = undefined;
        machine.initCartridge(std.mem.asBytes(&words));
        const bus = &machine.bus;
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        // Start at the status load after running the leading ALU instructions.
        for (0..2) |_| try machine.stepTimed();
        var reference = machine;
        const limit = 5 + 7 * 6;
        for (0..limit) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles - machine.elapsed_cycles;
        const span = @import("arm.zig").runRomDisplayTransfers(&machine.cpu, bus, limit, budget + 64);
        try std.testing.expectEqual(limit, span.steps);
        try std.testing.expectEqual(budget, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}
