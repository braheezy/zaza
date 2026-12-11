//! Batch an ARM linear interpolation loop that mixes into EWRAM halfwords.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const words = [_]u32{
    0xe282_3001, // ADD r3,r2,#1
    0xe153_000a, // CMP r3,r10
    0x2a00_0026, // BHS to sample boundary handling
    0xe1d2_60d0, // LDRSB r6,[r2]
    0xe1d3_70d0, // LDRSB r7,[r3]
    0xe047_7006, // SUB r7,r7,r6
    0xe00b_3008, // AND r3,r11,r8
    0xe003_0397, // MUL r3,r7,r3
    0xe086_3643, // ADD r3,r6,r3,ASR #12
    0xe006_0493, // MUL r6,r3,r4
    0xe1d1_70f0, // LDRSH r7,[r1]
    0xe087_7446, // ADD r7,r7,r6,ASR #8
    0xe0c1_70b2, // STRH r7,[r1],#2
    0xe08b_b00e, // ADD r11,r11,lr
    0xe35b_0a01, // CMP r11,#4096
    0x3a00_0003, // BLO to SUBS
    0xe082_262b, // ADD r2,r2,r11,LSR #12
    0xe00b_b008, // AND r11,r11,r8
    0xe152_000a, // CMP r2,r10
    0x2a00_0006, // BHS to sample boundary handling
    0xe259_9001, // SUBS r9,r9,#1
    0x1aff_ffe9, // BNE to first ADD
};
pub const backedge = words[words.len - 1];
const encoded = blk: {
    var bytes: [words.len * 4]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    break :blk bytes;
};

pub inline fn starts(pair: [2]u32) bool {
    return pair[0] == words[0] and pair[1] == words[1];
}

/// Leave sample-boundary and final iterations to the instruction runner.
pub noinline fn repeat(cpu: *Cpu, bus: *Bus, pair: [2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    if (!starts(pair) or limit < words.len or cpu.mode() == .fiq or
        bus.matrix != null or bus.hasCartridgeGpio() or bus.observed_read != null or
        bus.dma_active or bus.immediate_dma_at != null) return .{};
    const pc = cpu.instruction_address;
    const offset = pc % bus.ewram.len;
    const code_size = encoded.len + 8;
    if (offset + code_size > bus.ewram.len or !std.mem.eql(u8, bus.ewram[offset..][0..encoded.len], &encoded)) return .{};

    const destination = cpu.registers[1];
    var source = cpu.registers[2];
    const end = cpu.registers[10];
    const remaining = cpu.registers[9];
    if (destination >> 24 != 2 or destination & 1 != 0 or remaining < 2 or
        source >> 24 != 8 or end >> 24 != 8 or source >= end) return .{};
    const fetch = timing.ramAccessCycles(u32, 2);
    const rom_read = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0);
    const data_cycles = 2 * timing.ramAccessCycles(u16, 2) + 2 * @as(u64, rom_read);
    // Every instruction fetches from EWRAM. Each ROM read starts a new sequence.
    const fixed_cycles = (words.len + 2) * fetch + data_cycles;
    const possible: u32 = @intCast(@min(limit / words.len, budget / fixed_cycles, remaining - 1));
    if (possible == 0) return .{};
    const output = bus.ramTransferSpan(u16, destination, possible) orelse return .{};
    const output_offset = destination % bus.ewram.len;
    if (output_offset < offset + code_size and offset < output_offset + output.len) return .{};

    const stride = cpu.readRegister(Cpu.link_register);
    const mask = cpu.registers[8];
    const gain = cpu.registers[4];
    const gain_cycles = timing.multiplyCycles(gain, true);
    var phase = cpu.registers[11];
    var run: Cpu.InstructionRun = .{};
    var retired: u32 = 0;
    var internal: u64 = 0;
    var interpolated: u32 = undefined;
    var product: u32 = undefined;
    var mixed: u32 = undefined;
    for (0..possible) |i| {
        const next_sample = source + 1;
        if (next_sample >= end or next_sample - Bus.rom_base >= bus.rom.len) break;
        var next_phase = phase +% stride;
        var next_source = source;
        const short = next_phase < 4096;
        if (!short) {
            next_source +%= next_phase >> 12;
            next_phase &= mask;
            if (next_source >= end) break;
        }
        const fraction = phase & mask;
        const extra = 3 + @as(u64, gain_cycles) + timing.multiplyCycles(fraction, true);
        // Taking BLO skips four instructions and adds two refill fetches.
        const cycles = fixed_cycles + extra - @as(u64, if (short) 2 * fetch else 0);
        const steps = words.len - @as(usize, if (short) 4 else 0);
        if (cycles > budget - run.cycles) break;

        const sample = Cpu.signExtendByte(bus.rom[source - Bus.rom_base]);
        const following = Cpu.signExtendByte(bus.rom[next_sample - Bus.rom_base]);
        interpolated = sample +% arithmeticShift((following -% sample) *% fraction, 12);
        product = interpolated *% gain;
        const halfword = output[2 * i ..][0..2];
        mixed = Cpu.signedHalfwordValue(std.mem.readInt(u16, halfword, .little), 0) +% arithmeticShift(product, 8);
        std.mem.writeInt(u16, halfword, @truncate(mixed), .little);
        source = next_source;
        phase = next_phase;
        internal += extra;
        retired += 1;
        run.steps += steps;
        run.cycles += cycles;
    }
    if (retired == 0) return run;
    cpu.registers[1] = destination + 2 * retired;
    cpu.registers[2] = source;
    cpu.registers[3] = interpolated;
    cpu.registers[6] = product;
    cpu.registers[7] = mixed;
    cpu.registers[9] = remaining - retired;
    cpu.registers[11] = phase;
    cpu.writeFlags(Cpu.addWithCarry(remaining - retired + 1, ~@as(u32, 1), true).flags);
    cpu.internal_cycles += internal;
    return run;
}

fn arithmeticShift(value: u32, comptime amount: u5) u32 {
    return @bitCast(@as(i32, @bitCast(value)) >> amount);
}

test "EWRAM ARM interpolation matches timed execution on both phase paths" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 0x9f, 0x70, 0x89, 0x34, 0x15, 0x80, 0x80, 0x7f };
    const start = Bus.ewram_base;
    const branch = start + (words.len - 1) * 4;
    const limit = 1 + 18 + 22 + 18;
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        @memcpy(bus.ewram[0..encoded.len], &encoded);
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        const destination = Bus.ewram_base + 0x200;
        @memset(bus.ramTransferSpan(u16, destination, 4).?, 0x9a);
        machine.cpu.cpsr = 0x92;
        machine.cpu.instruction_address = branch;
        machine.cpu.registers[1] = destination;
        machine.cpu.registers[2] = Bus.rom_base;
        machine.cpu.registers[4] = 0x102;
        machine.cpu.registers[8] = 0xffff_0fff;
        machine.cpu.registers[9] = 5;
        machine.cpu.registers[10] = Bus.rom_base + rom.len;
        machine.cpu.registers[11] = 500;
        machine.cpu.writeGeneralRegister(Cpu.link_register, 2048);
        machine.cpu.refillArmPipeline(bus);

        var reference = machine;
        for (0..limit) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles - machine.elapsed_cycles;
        const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.ewram), limit, budget, false);
        try std.testing.expectEqual(limit, span.steps);
        try std.testing.expectEqual(budget, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);

        machine.cpu.cpsr = 0x91;
        try std.testing.expectEqual(0, repeat(&machine.cpu, bus, machine.cpu.pipeline.?, limit, budget).steps);
    }
}
