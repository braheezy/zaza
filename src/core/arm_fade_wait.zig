//! Repeat the no-write iterations of ARM fade loops synchronized by a RAM byte.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const fade_in = [_]u32{
    0xe7dc_3001, // LDRB r3, [r12, r1].
    0xe353_0000, // CMP r3, #0.
    0xe1a0_3442, // ASR r3, r2, #8.
    0x1060_2002, // RSBNE r2, r0, r2.
    0x11c4_35b4, // STRHNE r3, [r4, #84].
    0x17cc_e001, // STRBNE lr, [r12, r1].
    0xe352_0000, // CMP r2, #0.
    0xcaff_fff7, // BGT to the byte load.
};

const fade_out = [_]u32{
    0xe7de_300c, // LDRB r3, [lr, r12].
    0xe1a0_2441, // ASR r2, r1, #8.
    0xe353_0000, // CMP r3, #0.
    0x1060_1001, // RSBNE r1, r0, r1.
    0xe262_3010, // RSB r3, r2, #16.
    0x11c5_35b4, // STRHNE r3, [r5, #84].
    0x17ce_400c, // STRBNE r4, [lr, r12].
    0xe351_0000, // CMP r1, #0.
    0xcaff_fff6, // BGT to the byte load.
};

pub const fade_in_branch = fade_in[fade_in.len - 1];
pub const fade_out_branch = fade_out[fade_out.len - 1];

/// Enter after a taken back edge, with an already-refilled instruction queue.
pub noinline fn repeat(
    cpu: *Cpu,
    bus: *Bus,
    pair: [2]u32,
    limit: usize,
    budget: u64,
    first: u8,
    sequential: u8,
    initial: timing.CartridgePrefetch,
    comptime increasing: bool,
) Cpu.InstructionRun {
    const words = if (increasing) &fade_in else &fade_out;
    const count = words.len;
    if (limit < count or budget < count or pair[0] != words[0] or pair[1] != words[1] or
        bus.rtc != null or bus.observed_read != null) return .{};
    const pc = cpu.instruction_address;
    const offset = pc & 0x01ff_ffff;
    const lookahead: u32 = count * 4 + 8;
    if (pc & 0x1ffff > 0x20000 - lookahead or offset + lookahead > bus.rom.len) return .{};
    const code = bus.rom[offset..][0..lookahead];
    const encoded = comptime blk: {
        var bytes: [count * 4]u8 = undefined;
        for (words, 0..) |word, index| {
            std.mem.writeInt(u32, bytes[index * 4 ..][0..4], word, .little);
        }
        break :blk bytes;
    };
    if (!std.mem.eql(u8, code[8..encoded.len], encoded[8..])) return .{};

    const address = if (increasing)
        cpu.readRegister(12) +% cpu.registers[1]
    else
        cpu.readRegister(14) +% cpu.readRegister(12);
    const counter = cpu.registers[if (increasing) 2 else 1];
    if (@as(i32, @bitCast(counter)) <= 0) return .{};
    const flag = bus.workRamBytes(u8, address) orelse return .{};
    if (flag[0] != 0) return .{};

    const region: u8 = @truncate(address >> 24);
    const data_cycles = timing.ramAccessCycles(u8, region);
    var fetch = 2 * @as(u64, first) + count * @as(u64, sequential);
    if (bus.prefetchEnabled()) {
        fetch = 0;
        var fifo = initial;
        for (0..count) |index| {
            const miss = if (index == 1) first else sequential;
            const fetch_address = pc + 8 + @as(u32, @intCast(index * 4));
            fetch += fifo.fetch(u32, fetch_address, .sequential, miss, sequential / 2, first, index == 1);
            if (index == 0) fifo.advance(data_cycles + 1);
        }
        fetch += fifo.refill(u32, pc, first, sequential);
        if (!std.meta.eql(fifo, initial)) return .{};
    }
    const cycles = fetch + data_cycles + 1;
    const repeats = @min(limit / count, budget / cycles);
    if (repeats == 0) return .{};

    const shifted: u32 = @bitCast(@as(i32, @bitCast(counter)) >> 8);
    if (increasing) {
        cpu.registers[3] = shifted;
    } else {
        cpu.registers[2] = shifted;
        cpu.registers[3] = 16 -% shifted;
    }
    cpu.writeFlags(Cpu.addWithCarry(counter, ~@as(u32, 0), true).flags);
    cpu.internal_cycles += repeats;
    bus.rom_fetch_cycles += repeats * fetch;
    if (region == 3) {
        bus.iwram_data_cycles += repeats * data_cycles;
        bus.noteIwramAccess(u8, address, flag[0]);
    }
    return .{ .steps = repeats * count, .cycles = repeats * cycles };
}

test "ARM fade wait batches match timed execution up to the RAM flag update" {
    const Machine = @import("machine.zig");
    inline for (.{ true, false }) |increasing| {
        const words = if (increasing) &fade_in else &fade_out;
        var rom: [(words.len + 2) * 4]u8 = @splat(0);
        for (words, 0..) |word, index| {
            std.mem.writeInt(u32, rom[index * 4 ..][0..4], word, .little);
        }
        for ([_]u16{ 0, 0x401c }, [_]u32{ Bus.iwram_base, Bus.ewram_base }) |waitcnt, flag_address| {
            var machine: Machine = undefined;
            machine.initCartridge(&rom);
            machine.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            machine.cpu.registers[if (increasing) 2 else 1] = 4096;
            machine.cpu.writeGeneralRegister(12, if (increasing) flag_address else 0);
            machine.cpu.writeGeneralRegister(14, if (increasing) 0 else flag_address);
            machine.cpu.registers[if (increasing) 4 else 5] = Bus.dispcnt_address;
            var reference = machine;
            for (0..words.len) |_| try reference.stepTimed();
            const first_iteration = reference.elapsed_cycles;
            for (0..words.len) |_| try reference.stepTimed();
            const steady_iteration = reference.elapsed_cycles - first_iteration;
            for (0..2 * words.len) |_| try reference.stepTimed();
            const budget = first_iteration + 3 * steady_iteration;
            const span = @import("arm.zig").runRomTransfers(&machine.cpu, &machine.bus, 4 * words.len, budget);
            try std.testing.expectEqual(4 * words.len, span.steps);
            try std.testing.expectEqual(reference.elapsed_cycles, span.cycles);
            machine.bus.advanceWithinDisplayInterval(span.cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            machine.bus.workRamBytes(u8, flag_address).?[0] = 1;
            const resumed = @import("arm.zig").runRomTransfers(&machine.cpu, &machine.bus, 4 * words.len, budget);
            // The conditional MMIO store now belongs to timed execution.
            try std.testing.expectEqual(if (increasing) @as(usize, 4) else 5, resumed.steps);
        }
    }
}
