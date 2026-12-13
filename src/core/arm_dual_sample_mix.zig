//! Mix two signed sample streams into a work RAM byte buffer.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const mapped_entries = [_]u32{words[0]};

const words = [_]u32{
    0xe1a0_c824, // LSR r12,r4,#16
    0xe192_c0dc, // LDRSB r12,[r2,r12]
    0xe00d_039c, // MUL sp,r12,r3
    0xe1a0_c829, // LSR r12,r9,#16
    0xe197_c0dc, // LDRSB r12,[r7,r12]
    0xe02d_d89c, // MLA sp,r12,r8,sp
    0xe1a0_d4cd, // ASR sp,sp,#9
    0xe4c1_d001, // STRB sp,[r1],#1
    0xe084_4006, // ADD r4,r4,r6
    0xe154_0005, // CMP r4,r5
    0x259f_c034, // LDRHS r12,[pc,#0x34]
    0x2044_400c, // SUBHS r4,r4,r12
    0xe089_900b, // ADD r9,r9,r11
    0xe159_000a, // CMP r9,r10
    0x259f_c028, // LDRHS r12,[pc,#0x28]
    0x2049_900c, // SUBHS r9,r9,r12
    0xe25e_e001, // SUBS lr,lr,#1
    0x1aff_ffed, // BNE
};
pub inline fn starts(queue: [2]u32) bool {
    return queue[0] == words[0] and queue[1] == words[1];
}
const first_literal = 10 * 4;
const second_literal = 14 * 4;
const encoded = blk: {
    var bytes: [words.len * 4]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    break :blk bytes;
};

const Source = struct {
    bytes: []const u8,
    cycles: u8,
    iwram_cycles: u8 = 0,

    fn mapped(bus: *const Bus, address: u32, output_region: u8) ?Source {
        const region: u8 = @truncate(address >> 24);
        // Leave reads that may observe writes from this loop to the interpreter.
        if (region == output_region) return null;
        return switch (region) {
            2 => .{ .bytes = bus.ewram[address % bus.ewram.len ..], .cycles = timing.ramAccessCycles(u8, 2) },
            3 => .{ .bytes = bus.iwram[address % bus.iwram.len ..], .cycles = 1, .iwram_cycles = 1 },
            8, 9 => blk: {
                const offset = address - Bus.rom_base;
                if (offset >= bus.rom.len) return null;
                break :blk .{
                    .bytes = bus.rom[offset..@min(bus.rom.len, 0x0200_0000)],
                    .cycles = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0),
                };
            },
            else => null,
        };
    }
};

fn literalAddress(code: []const u8, offset: usize) ?usize {
    const word = std.mem.readInt(u32, code[offset..][0..4], .little);
    if (word & 0xffff_f000 != 0x259f_c000) return null;
    const address = offset + 8 + (word & 0xfff);
    return if (address & 3 == 0 and address + 4 <= code.len) address else null;
}

/// The last iteration executes the ordinary exit.
pub noinline fn repeat(cpu: *Cpu, bus: *Bus, queue: [2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    if (!starts(queue) or limit < words.len or
        bus.matrix != null or bus.hasCartridgeGpio() or bus.observed_read != null or
        bus.dma_active or bus.immediate_dma_at != null) return .{};
    const pc = cpu.instruction_address;
    const code_offset = pc % bus.iwram.len;
    const code = bus.iwram[code_offset..];
    const fetch_size = encoded.len + 8;
    if (code.len < fetch_size or
        !std.mem.eql(u8, code[0..first_literal], encoded[0..first_literal]) or
        !std.mem.eql(u8, code[first_literal + 4 .. second_literal], encoded[first_literal + 4 .. second_literal]) or
        !std.mem.eql(u8, code[second_literal + 4 .. encoded.len], encoded[second_literal + 4 ..])) return .{};
    const first_address = literalAddress(code, first_literal) orelse return .{};
    const second_address = literalAddress(code, second_literal) orelse return .{};

    const destination = cpu.registers[1];
    const output_region: u8 = @truncate(destination >> 24);
    if (output_region != 2 and output_region != 3) return .{};
    const first_source = Source.mapped(bus, cpu.registers[2], output_region) orelse return .{};
    const second_source = Source.mapped(bus, cpu.registers[7], output_region) orelse return .{};
    const remaining = cpu.readRegister(Cpu.link_register);
    if (remaining < 2) return .{};
    const first_period = std.mem.readInt(u32, code[first_address..][0..4], .little);
    const second_period = std.mem.readInt(u32, code[second_address..][0..4], .little);
    const first_gain = cpu.registers[3];
    const second_gain = cpu.registers[8];
    // Two signed loads and MLA add one internal cycle each, in addition to MUL timing.
    const base_internal: u64 = 3 + @as(u64, timing.multiplyCycles(first_gain, true)) +
        timing.multiplyCycles(second_gain, true);
    const store: u64 = timing.ramAccessCycles(u8, output_region);
    const base_cycles = words.len + 2 + @as(u64, first_source.cycles) + second_source.cycles + store + base_internal;
    const count: u32 = @intCast(@min(limit / words.len, budget / base_cycles, remaining - 1));
    if (count == 0) return .{};
    const output = bus.ramTransferSpan(u8, destination, count) orelse return .{};
    if (output_region == 3) {
        const output_offset = destination % bus.iwram.len;
        const code_size = @max(fetch_size, first_address + 4, second_address + 4);
        if (output_offset < code_offset + code_size and code_offset < output_offset + count) return .{};
    }

    var first_phase = cpu.registers[4];
    var second_phase = cpu.registers[9];
    const first_step = cpu.registers[6];
    const second_step = cpu.registers[11];
    const first_end = cpu.registers[5];
    const second_end = cpu.registers[10];
    var retired: u32 = 0;
    var cycles: u64 = 0;
    var period_loads: u64 = 0;
    var scratch: u32 = undefined;
    var mixed: u32 = undefined;
    for (output) |*byte| {
        const first_index = first_phase >> 16;
        const second_index = second_phase >> 16;
        if (first_index >= first_source.bytes.len or second_index >= second_source.bytes.len) break;
        const first_next = first_phase +% first_step;
        const second_next = second_phase +% second_step;
        const wrap_first = first_next >= first_end;
        const wrap_second = second_next >= second_end;
        const loads = @as(u64, @intFromBool(wrap_first)) + @intFromBool(wrap_second);
        // Each taken IWRAM literal load adds a data beat and an internal cycle.
        const cost = base_cycles + 2 * loads;
        if (cost > budget - cycles) break;

        const first = Cpu.signExtendByte(first_source.bytes[first_index]);
        const second = Cpu.signExtendByte(second_source.bytes[second_index]);
        const sum: i32 = @bitCast(first *% first_gain +% second *% second_gain);
        mixed = @bitCast(sum >> 9);
        byte.* = @truncate(mixed);
        first_phase = first_next -% (if (wrap_first) first_period else 0);
        second_phase = second_next -% (if (wrap_second) second_period else 0);
        scratch = if (wrap_second) second_period else if (wrap_first) first_period else second;
        period_loads += loads;
        cycles += cost;
        retired += 1;
    }
    if (retired == 0) return .{};
    cpu.registers[1] += retired;
    cpu.registers[4] = first_phase;
    cpu.registers[9] = second_phase;
    cpu.registers[12] = scratch;
    cpu.writeGeneralRegister(Cpu.stack_pointer, mixed);
    cpu.writeGeneralRegister(Cpu.link_register, remaining - retired);
    cpu.writeFlags(Cpu.addWithCarry(remaining - retired + 1, ~@as(u32, 1), true).flags);
    cpu.internal_cycles += base_internal * retired + period_loads;
    const iwram_cycles = @as(u64, first_source.iwram_cycles) + second_source.iwram_cycles + @intFromBool(output_region == 3);
    bus.iwram_data_cycles += period_loads + iwram_cycles * retired;
    return .{ .steps = retired * words.len, .cycles = cycles };
}

test "dual sample mixer matches timed ARM steps at wraps and device deadlines" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 0x9f, 0x70, 0x89, 0x34, 0x15, 0x80, 0x80, 0x7f };
    const cases = [_]struct { destination: u32, first: u32, second: u32, status: u32 }{
        .{ .destination = Bus.iwram_base, .first = Bus.rom_base, .second = Bus.rom_base + 4, .status = 0x92 },
        .{ .destination = Bus.iwram_base, .first = Bus.ewram_base, .second = Bus.rom_base + 4, .status = 0x92 },
        .{ .destination = Bus.ewram_base, .first = Bus.rom_base, .second = Bus.iwram_base + 4, .status = 0x9b },
        .{ .destination = Bus.ewram_base, .first = Bus.iwram_base, .second = Bus.iwram_base + 4, .status = 0x9b },
    };
    for (cases) |case| {
        var initial: Machine = undefined;
        initial.initCartridge(&rom);
        const bus = &initial.bus;
        @memcpy(bus.ewram[0..rom.len], &rom);
        @memcpy(bus.iwram[0..rom.len], &rom);
        const offset = 0x300;
        @memcpy(bus.iwram[offset..][0..encoded.len], &encoded);
        const first_address: usize = if (case.status == 0x92) 0x64 else 0x68;
        const second_address: usize = if (case.status == 0x92) 0x68 else 0x74;
        for ([_]usize{ first_literal, second_literal }, [_]usize{ first_address, second_address }, [_]u32{ 0x18000, 0x10000 }) |instruction, address, period| {
            const word = 0x259f_c000 | @as(u32, @intCast(address - instruction - 8));
            std.mem.writeInt(u32, bus.iwram[offset + instruction ..][0..4], word, .little);
            std.mem.writeInt(u32, bus.iwram[offset + address ..][0..4], period, .little);
        }
        initial.cpu.cpsr = case.status;
        bus.writeData(u16, Bus.waitcnt_address, if (case.status == 0x92) 0x45b7 else 0);
        initial.cpu.registers[1..13].* = .{
            case.destination, case.first, 0xff12_ac00, 0x10000, 0x28000, 0x10000,
            case.second,      0x1af,      0x3000,      0x16000, 0x9000,  0,
        };
        const start = Bus.iwram_base + offset;
        initial.cpu.instruction_address = start + (words.len - 1) * 4;
        initial.cpu.writeGeneralRegister(Cpu.stack_pointer, Bus.iwram_base + 0x7000);
        initial.cpu.writeGeneralRegister(Cpu.link_register, 6);
        initial.cpu.refillArmPipeline(bus);
        for ([_]usize{ 1, 2, 4 }) |iterations| {
            const limit = 1 + iterations * words.len;
            var scalar = initial;
            for (0..limit) |_| try scalar.stepTimed();
            const budget = scalar.elapsed_cycles - initial.elapsed_cycles;
            var batched = initial;
            const run = batched.cpu.runMappedArm(&batched.bus, batched.bus.codeMapping(.iwram), limit, budget, false);
            try std.testing.expectEqual(limit, run.steps);
            try std.testing.expectEqual(budget, run.cycles);
            batched.bus.advanceWithinDisplayInterval(run.cycles);
            try std.testing.expectEqualDeep(scalar.cpu, batched.cpu);
            try std.testing.expectEqualDeep(scalar.bus, batched.bus);
        }
        var blocked = initial;
        try blocked.stepTimed();
        const before = blocked;
        const run = repeat(&blocked.cpu, &blocked.bus, blocked.cpu.pipeline.?, words.len, 1);
        try std.testing.expectEqual(0, run.steps);
        try std.testing.expectEqualDeep(before.cpu, blocked.cpu);
        try std.testing.expectEqualDeep(before.bus, blocked.bus);

        // The first pass can still have the old words queued after an IWRAM write.
        blocked.bus.iwram[offset] ^= 1;
        const stale = repeat(&blocked.cpu, &blocked.bus, blocked.cpu.pipeline.?, words.len * 2, 200);
        try std.testing.expectEqual(0, stale.steps);
        blocked.bus.iwram[offset] ^= 1;
        const repeated = repeat(&blocked.cpu, &blocked.bus, blocked.cpu.pipeline.?, words.len * 2, 200);
        try std.testing.expectEqual(words.len * 2, repeated.steps);
    }
}
