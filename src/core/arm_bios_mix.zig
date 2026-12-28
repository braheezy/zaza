//! Batch fixed-phase iterations of the BIOS stereo interpolation loop.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const instructions = [_]u32{
    0xe152_000c, // CMP r2, r12 (phase boundary).
    0x2a00_0021, // BHS to source advance.
    0xe1a0_0000, // NOP.
    0xe1d1_40d1, // LDRSB r4, [r1, #1].
    0xe1d1_30d0, // LDRSB r3, [r1].
    0xe044_4003, // SUB r4, r4, r3.
    0xe007_029b, // MUL r7, r11, r2.
    0xe004_0497, // MUL r4, r7, r4.
    0xe083_3bc4, // ADD r3, r3, r4, ASR #23.
    0xe004_0993, // MUL r4, r3, r9.
    0xe003_0e93, // MUL r3, r3, lr.
    0xe5d0_7000, // LDRB r7, [r0].
    0xe087_4444, // ADD r4, r7, r4, ASR #8.
    0xe4c0_4001, // STRB r4, [r0], #1.
    0xe7d0_7006, // LDRB r7, [r0, r6].
    0xe087_3443, // ADD r3, r7, r3, ASR #8.
    0xe7c0_3006, // STRB r3, [r0, r6].
    0xe082_2008, // ADD r2, r2, r8.
    0xe255_5001, // SUBS r5, r5, #1.
    0xcaff_ffeb, // BGT to the phase check.
};
pub const backedge = instructions[instructions.len - 1];

pub noinline fn repeatFixedPhase(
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
    const phase = cpu.registers[2];
    const remaining = cpu.registers[5];
    if (cpu.readRegister(8) != 0 or phase >= cpu.readRegister(12) or
        @as(i32, @bitCast(remaining)) <= 1) return .{};

    const source = cpu.registers[1];
    const offset = source & 0x01ff_ffff;
    var input_cycles: u8 = 2;
    const sample = if (source < Bus.bios_size_bytes - 1) bios[source..][0..2] else sample: {
        if (source < Bus.rom_base or source >= 0x0cff_ffff or
            (source ^ (source + 1)) >> 25 != 0 or offset + 2 > bus.rom.len or
            bus.matrix != null or bus.gpioRegister(source) or bus.gpioRegister(source + 1)) return .{};
        const window: u2 = @truncate(source >> 25);
        input_cycles = 2 * timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, window);
        break :sample bus.rom[offset..][0..2];
    };
    const low: i32 = @as(i8, @bitCast(sample[0]));
    const high: i32 = @as(i8, @bitCast(sample[1]));
    const difference: u32 = @bitCast(high - low);
    const left_gain = cpu.readRegister(9);
    const right_gain = cpu.readRegister(14);
    const internal = 4 + @as(u64, timing.multiplyCycles(phase, true)) +
        timing.multiplyCycles(difference, true) + timing.multiplyCycles(left_gain, true) +
        timing.multiplyCycles(right_gain, true);

    const left_address = cpu.registers[0];
    const right_address = left_address +% 1 +% cpu.registers[6];
    const left_region: u8 = @truncate(left_address >> 24);
    const right_region: u8 = @truncate(right_address >> 24);
    if ((left_region != 2 and left_region != 3) or
        (right_region != 2 and right_region != 3)) return .{};
    const left_cycles = 2 * timing.ramAccessCycles(u8, left_region);
    const right_cycles = 2 * timing.ramAccessCycles(u8, right_region);
    const period = count + 2 + internal + input_cycles + left_cycles + right_cycles;
    const samples: u32 = @intCast(@min(limit / count, budget / period, remaining - 1));
    if (samples == 0) return .{};
    const left = bus.ramTransferSpan(u8, left_address, samples) orelse return .{};
    const right = bus.ramTransferSpan(u8, right_address, samples) orelse return .{};
    if (@intFromPtr(left.ptr) < @intFromPtr(right.ptr) + right.len and
        @intFromPtr(right.ptr) < @intFromPtr(left.ptr) + left.len) return .{};

    const product = cpu.readRegister(11) *% phase *% difference;
    const interpolated: u32 = @bitCast(low +% (@as(i32, @bitCast(product)) >> 23));
    const left_delta: u32 = @bitCast(@as(i32, @bitCast(interpolated *% left_gain)) >> 8);
    const right_delta: u32 = @bitCast(@as(i32, @bitCast(interpolated *% right_gain)) >> 8);
    const last_left = left[samples - 1];
    const last_right = right[samples - 1];
    addBytes(left, @truncate(left_delta));
    addBytes(right, @truncate(right_delta));

    cpu.registers[0] += samples;
    cpu.registers[3] = last_right +% right_delta;
    cpu.registers[4] = last_left +% left_delta;
    cpu.registers[5] = remaining - samples;
    cpu.registers[7] = last_right;
    cpu.writeFlags(Cpu.addWithCarry(cpu.registers[5] + 1, ~@as(u32, 1), true).flags);
    cpu.internal_cycles += samples * internal;
    if (left_region == 3) bus.iwram_data_cycles += @as(u64, samples) * left_cycles;
    if (right_region == 3) bus.iwram_data_cycles += @as(u64, samples) * right_cycles;
    for (samples -| 4..samples) |index| {
        const lane_offset: u32 = @intCast(index);
        if (left_region == 3) bus.noteIwramAccess(u8, left_address + lane_offset, left[index]);
        if (right_region == 3) bus.noteIwramAccess(u8, right_address + lane_offset, right[index]);
    }
    return .{ .steps = samples * count, .cycles = samples * period };
}

fn addBytes(bytes: []u8, delta: u8) void {
    if (delta == 0) return;
    const Vec = @Vector(16, u8);
    const deltas: Vec = @splat(delta);
    var offset: usize = 0;
    while (offset + 16 <= bytes.len) : (offset += 16) {
        const lane_bytes = bytes[offset..][0..16];
        lane_bytes.* = @as(Vec, lane_bytes.*) +% deltas;
    }
    for (bytes[offset..]) |*byte| byte.* +%= delta;
}

test "BIOS ARM fixed-phase audio matches timed mixer iterations" {
    const Machine = @import("machine.zig");
    const rom = [_]u8{ 0x81, 0x79 };
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    for (instructions, 0..) |word, index| {
        std.mem.writeInt(u32, bios[index * 4 ..][0..4], word, .little);
    }
    bios[0x200..][0..2].* = rom;
    for ([_]u32{ 0x200, Bus.rom_base }) |source| {
        var machine: Machine = undefined;
        machine.initBios(&rom, &bios);
        const bus = &machine.bus;
        machine.cpu.registers[0] = Bus.ewram_base;
        machine.cpu.registers[1] = source;
        machine.cpu.registers[2] = 17;
        machine.cpu.registers[5] = 20;
        machine.cpu.registers[6] = 63;
        machine.cpu.writeGeneralRegister(9, 127);
        machine.cpu.writeGeneralRegister(11, 0x00f0_0000);
        machine.cpu.writeGeneralRegister(12, 256);
        machine.cpu.writeGeneralRegister(14, @bitCast(@as(i32, -224)));
        for (bus.ewram[0..128], 0..) |*byte, index| byte.* = @truncate(index * 37);
        var reference = machine;
        const limit = 18 * instructions.len;
        for (0..limit) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const queue = machine.cpu.pipeline.?;
        try std.testing.expectEqual(0, repeatFixedPhase(&machine.cpu, bus, 0, queue, limit, 1).steps);
        const mixed = machine.cpu.runBiosArm(bus, bus.codeMapping(.bios), limit, budget);
        try std.testing.expectEqual(limit, mixed.steps);
        try std.testing.expectEqual(budget, mixed.cycles);
        bus.advanceWithinDisplayInterval(mixed.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}
