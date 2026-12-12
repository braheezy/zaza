//! Accumulate signed samples from four fixed-point phases and map the sum through a byte table.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const backedge = 0xbaff_ffe6;
const instructions = [_]u32{
    0xe1a0_c5c1, // ASR r12, r1, #11.
    0xe190_c0dc, // LDRSB r12, [r0, r12].
    0xe3a0_e000, // MOV lr, #gain.
    0xe00b_0c9e, // MUL r11, lr, r12.
    0xe1b0_c5c2, // ASRS r12, r2, #11.
    0x1190_c0dc, // LDRSBNE r12, [r0, r12].
    0x13a0_e000, // MOVNE lr, #gain.
    0x102b_bc9e, // MLANE r11, lr, r12, r11.
    0xe1b0_c5c3, // ASRS r12, r3, #11.
    0x1190_c0dc,
    0x13a0_e000,
    0x102b_bc9e,
    0xe1b0_c5c4, // ASRS r12, r4, #11.
    0x1190_c0dc,
    0x13a0_e000,
    0x102b_bc9e,
    0xe59f_c060, // LDR r12, [pc, #96].
    0xe7dc_b44b, // LDRB r11, [r12, r11, ASR #8].
    0xe4c9_b001, // STRB r11, [r9], #1.
    0xe081_1005, // ADD r1, r1, r5.
    0xe082_2006,
    0xe083_3007,
    0xe084_4008,
    0xe159_000a, // CMP r9, r10.
    backedge,
};
const table_literal = 16 * 4 + 8 + 96;

/// The final iteration falls through in the mapped interpreter.
pub noinline fn repeat(
    cpu: *Cpu,
    bus: *Bus,
    pc: u32,
    queue: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const steps = instructions.len;
    if (limit < steps or queue[0] != instructions[0] or queue[1] != instructions[1] or
        bus.matrix != null or bus.observed_read != null or bus.dma_active or
        bus.immediate_dma_at != null or bus.hasCartridgeGpio()) return .{};

    const destination = cpu.registers[9];
    const end = cpu.registers[10];
    if (destination >> 24 != 3 or end >> 24 != 3 or end <= destination + 1) return .{};
    const rom_access: u64 = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0);
    const base_internal = 4; // Signed sample, MUL, table pointer load and table lookup.
    const base_cost = steps + 2 + 2 + base_internal + 2 * rom_access;
    const count: u32 = @intCast(@min(end - destination - 1, limit / steps, budget / base_cost));
    if (count == 0) return .{};

    const code_offset = pc % bus.iwram.len;
    const code_size = table_literal + 4;
    if (code_offset + code_size > bus.iwram.len) return .{};
    const code = bus.iwram[code_offset..][0..code_size];
    const output_offset = destination % bus.iwram.len;
    if (output_offset + count > bus.iwram.len or
        (output_offset < code_offset + code_size and
            code_offset < output_offset + count)) return .{};
    const output = bus.iwram[output_offset..][0..count];

    var gains: [4]u32 = undefined;
    inline for (instructions, 0..) |opcode, i| {
        const word = std.mem.readInt(u32, code[i * 4 ..][0..4], .little);
        if (i == 2 or i == 6 or i == 10 or i == 14) {
            if (word & 0xffff_f000 != opcode) return .{};
            gains[(i - 2) / 4] = @import("arm.zig").armImmediateValue(@truncate(word));
        } else if (word != opcode) return .{};
    }
    const table = std.mem.readInt(u32, code[table_literal..][0..4], .little);
    const rom = bus.rom[0..@min(bus.rom.len, 0x0200_0000)];
    const sample_offset = cpu.registers[0] -% Bus.rom_base;
    const table_offset = table -% Bus.rom_base;
    if (sample_offset >= rom.len or table_offset >= rom.len) return .{};

    var phases = cpu.registers[1..5].*;
    const strides = cpu.registers[5..9].*;
    var retired: u32 = 0;
    var cycles: u64 = 0;
    var internal: u64 = 0;
    var last_gain: u32 = undefined;
    var last_byte: u8 = undefined;
    samples: for (output) |*byte| {
        var mixed: u32 = 0;
        var gain = gains[0];
        var voices: u64 = 0;
        inline for (0..4) |i| {
            const phase: i32 = @bitCast(phases[i]);
            const index: i32 = phase >> 11;
            if (i == 0 or index != 0) {
                const offset = sample_offset +% @as(u32, @bitCast(index));
                if (offset >= rom.len) break :samples;
                gain = gains[i];
                mixed +%= Cpu.signExtendByte(rom[offset]) *% gain;
                voices += 1;
            }
        }
        const sum: i32 = @bitCast(mixed);
        const lookup = table_offset +% @as(u32, @bitCast(sum >> 8));
        if (lookup >= rom.len) break;
        // An additional voice takes one load cycle and two MLA internal cycles.
        const optional = voices - 1;
        const cost = base_cost + optional * (rom_access + 3);
        if (cost > budget - cycles) break;

        last_gain = gain;
        last_byte = rom[lookup];
        byte.* = last_byte;
        for (&phases, strides) |*phase, stride| phase.* +%= stride;
        cycles += cost;
        internal += base_internal + optional * 3;
        retired += 1;
    }
    if (retired == 0) return .{};

    const next = destination + retired;
    cpu.registers[1..5].* = phases;
    cpu.registers[9] = next;
    cpu.registers[11] = last_byte;
    cpu.registers[12] = table;
    cpu.writeGeneralRegister(Cpu.link_register, last_gain);
    cpu.writeFlags(Cpu.addWithCarry(next, ~end, true).flags);
    cpu.internal_cycles += internal;
    bus.iwram_data_cycles += @as(u64, retired) * 2;
    return .{ .steps = retired * steps, .cycles = cycles };
}

test "phase mixer preserves conditional voices, patched gains and timed loop exits" {
    const Machine = @import("machine.zig");
    var rom: [512]u8 = undefined;
    for (&rom, 0..) |*byte, index| byte.* = @truncate(index * 37);
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        var initial: Machine = undefined;
        initial.initCartridge(&rom);
        const bus = &initial.bus;
        const pc = Bus.iwram_base + 0x200;
        for (instructions, 0..) |word, index| {
            bus.writeData(u32, pc + @as(u32, @intCast(index * 4)), word);
        }
        bus.writeData(u32, pc + 2 * 4, instructions[2] | 117);
        bus.writeData(u32, pc + 6 * 4, instructions[6] | 0xf04);
        bus.writeData(u32, pc + 10 * 4, instructions[10] | 89);
        bus.writeData(u32, pc + table_literal, Bus.rom_base + 256);
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        initial.cpu.cpsr = 0x8000_009f;
        initial.cpu.instruction_address = pc + (instructions.len - 1) * 4;
        initial.cpu.registers[0..11].* = .{
            Bus.rom_base + 32,   0x800, 0, 0xffff_f800, 0,
            0x800,               0x800, 0, 0,           Bus.iwram_base + 32,
            Bus.iwram_base + 37,
        };
        initial.cpu.refillArmPipeline(bus);
        for ([_]usize{ 1, 3, 5 }) |iterations| {
            const limit = 1 + iterations * instructions.len;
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
