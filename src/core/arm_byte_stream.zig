//! Batch IWRAM ARM bit-buffer reads and overlapping byte copies.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const mapped_entries = [_]u32{ back_reference[0], ring_reference[0], one_bit[0], bit_field[0] };

const back_reference = [_]u32{
    0xe750_800c, // LDRB r8, [r0, -r12].
    0xe4c0_8001, // STRB r8, [r0], #1.
    0xe259_9001, // SUBS r9, r9, #1.
    0x1aff_fffb, // BNE to the load.
};
const ring_reference = [_]u32{
    // Load the back-reference length and read a byte at the ring's source index.
    0xe59c_3014, 0xe353_0000, 0x0a00_000f, 0xe59c_1010, 0xe59c_300c, 0xe7d6_2001,
    // Write the byte into the ring and to the output, then wrap both indices.
    0xe7c6_2003, 0xe283_3001, 0xe4c7_2001, 0xe003_3004, 0xe58c_300c, 0xe281_1001,
    // Update the two lengths and branch to the loop condition.
    0xe59c_3014, 0xe001_1004, 0xe58c_1010, 0xe243_3001, 0xe58c_3014, 0xe24e_e001,
    0xea00_002e,
};
const ring_check_offset: u32 = (ring_reference.len + 1 + 0x2e) * 4;
const ring_check = [_]u32{ 0xe35e_0000, 0x1aff_ffbb }; // CMP lr, #0; BNE to the load.
const ring_size = 4096;
const one_bit = [_]u32{
    0xe25a_a001, // SUBS r10, r10, #1.
    0x4491_6004, // LDRMI r6, [r1], #4.
    0x43a0_a01f, // MOVMI r10, #31.
    0xe096_6006, // ADDS r6, r6, r6.
};
const bit_field = [_]u32{
    // Refill an empty buffer, then take min(requested, available) bits.
    0xe35a_0000, 0x0491_6004, 0x03a0_a020, 0xe1a0_b008, 0xe15b_000a, 0x81a0_b00a,
    0xe26b_7020, 0xe1a0_7736, 0xe1a0_6b16, 0xe04a_a00b, 0xe058_800b, 0x012f_ff1e,
    // With bits still missing, refill and append the remaining bits.
    0xe491_6004, 0xe268_a020, 0xe1a0_ba36, 0xe08b_7817, 0xe1a0_6816, 0xe12f_ff1e,
};
const bit_field_prefix = 12; // Through BXEQ.

pub const Operation = enum { copy, ring, bit, bits };

pub inline fn match(queue: [2]u32) ?Operation {
    return switch (queue[0]) {
        back_reference[0] => if (queue[1] == back_reference[1]) .copy else null,
        ring_reference[0] => if (queue[1] == ring_reference[1]) .ring else null,
        one_bit[0] => if (queue[1] == one_bit[1]) .bit else null,
        bit_field[0] => if (queue[1] == bit_field[1]) .bits else null,
        else => null,
    };
}

pub noinline fn run(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
    operation: Operation,
) Cpu.InstructionRun {
    if (bus.observed_read != null or bus.dma_active or bus.immediate_dma_at != null) return .{};
    return switch (operation) {
        .copy => copy(cpu, bus, queue, limit, budget),
        .ring => copyRing(cpu, bus, limit, budget),
        .bit => consumeBit(cpu, bus, queue, limit, budget),
        .bits => extractBits(cpu, bus, queue, limit, budget),
    };
}

fn copyRing(cpu: *Cpu, bus: *Bus, limit: usize, budget: u64) Cpu.InstructionRun {
    const steps = ring_reference.len + ring_check.len;
    const iwram_cycles = 9 * timing.ramAccessCycles(u8, 3);
    const taken_cycles = steps + 4 + iwram_cycles + timing.ramAccessCycles(u8, 2) + 5;
    const output = cpu.registers[7];
    const state = cpu.registers[12];
    const remaining = cpu.registers[14];
    const pc = cpu.instruction_address;
    if (limit < steps or budget < taken_cycles or remaining <= 1 or
        cpu.registers[4] != ring_size - 1 or cpu.registers[6] != state +% 26 or
        state >> 24 != 3 or state & 3 != 0 or output >> 24 != 2) return .{};
    const offset = state % bus.iwram.len;
    const len = 26 + ring_size;
    const dest = output % bus.ewram.len;
    const code_offset = pc % bus.iwram.len;
    if (offset + len > bus.iwram.len or
        (offset < code_offset + ring_check_offset + 16 and code_offset < offset + len) or
        !liveCode(bus, pc, &ring_reference) or !liveCode(bus, pc + ring_check_offset, &ring_check)) return .{};
    const bytes = bus.iwram[offset..][0..len];
    var write = std.mem.readInt(u32, bytes[12..16], .little);
    var read = std.mem.readInt(u32, bytes[16..20], .little);
    const pending = std.mem.readInt(u32, bytes[20..24], .little);
    const count: u32 = @intCast(@min(pending, remaining - 1, limit / steps, budget / taken_cycles, bus.ewram.len - dest));
    if (count == 0 or write >= ring_size or read >= ring_size) return .{};
    const ring = bytes[26..];
    const out = bus.ewram[dest..][0..count];
    for (out) |*byte| {
        byte.* = ring[read];
        ring[write] = byte.*;
        read = (read + 1) & (ring_size - 1);
        write = (write + 1) & (ring_size - 1);
    }
    std.mem.writeInt(u32, bytes[12..16], write, .little);
    std.mem.writeInt(u32, bytes[16..20], read, .little);
    std.mem.writeInt(u32, bytes[20..24], pending - count, .little);
    cpu.registers[1] = read;
    cpu.registers[2] = out[count - 1];
    cpu.registers[3] = pending - count;
    cpu.registers[7] = output + count;
    cpu.registers[14] = remaining - count;
    cpu.writeFlags(Cpu.addWithCarry(remaining - count, ~@as(u32, 0), true).flags);
    cpu.internal_cycles += 5 * @as(u64, count);
    bus.iwram_data_cycles += iwram_cycles * @as(u64, count);
    return .{ .steps = steps * @as(usize, count), .cycles = taken_cycles * @as(u64, count) };
}

fn copy(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    const pc = cpu.instruction_address;
    if (!liveCode(bus, pc, &back_reference)) return .{};
    const destination = cpu.registers[0];
    const length = cpu.registers[9];
    const distance = cpu.registers[12];
    if (destination >> 24 != 2 or length == 0 or distance == 0) return .{};
    const offset = destination % bus.ewram.len;
    if (distance > offset) return .{};
    const taken_cycles = back_reference.len + 2 * timing.ramAccessCycles(u8, 2) + 1 + 2;
    const span = @min(length, limit / back_reference.len, bus.ewram.len - offset);
    // The final BNE falls through and saves the two refill cycles.
    const retires: u32 = if (span == length and length * @as(u64, taken_cycles) - 2 <= budget)
        length
    else
        @intCast(@min(span, budget / taken_cycles));
    if (retires == 0) return .{};
    const output = bus.ewram[offset..][0..retires];
    if (distance == 1) {
        @memset(output, bus.ewram[offset - 1]);
    } else {
        const from = offset - distance;
        var written = @min(distance, retires);
        @memcpy(output[0..written], bus.ewram[from..][0..written]);
        // The next copy can read bytes written by previous iterations.
        while (written < retires) {
            const count = @min(written, retires - written);
            @memcpy(output[written..][0..count], output[0..count]);
            written += count;
        }
    }

    const remaining = length - retires;
    const taken = remaining != 0;
    cpu.registers[0] = destination + retires;
    cpu.registers[8] = output[retires - 1];
    cpu.registers[9] = remaining;
    cpu.writeFlags(Cpu.addWithCarry(remaining +% 1, ~@as(u32, 1), true).flags);
    cpu.internal_cycles += retires;
    if (!taken) moveQueue(cpu, bus, queue, pc + @as(u32, back_reference.len * 4));
    return .{
        .steps = @as(usize, retires) * back_reference.len,
        .cycles = @as(u64, retires) * taken_cycles - (if (taken) @as(u64, 0) else 2),
    };
}

fn consumeBit(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    const pc = cpu.instruction_address;
    const available = cpu.registers[10];
    if (limit < one_bit.len or budget < one_bit.len or available > 32 or
        !liveCode(bus, pc, &one_bit)) return .{};
    var word = cpu.registers[6];
    var cycles: u64 = one_bit.len;
    if (available == 0) {
        cycles += romWordCycles(bus) + 1;
        if (cycles > budget) return .{};
        word = romWord(bus, cpu.registers[1]) orelse return .{};
        cpu.internal_cycles += 1;
        cpu.registers[1] += 4;
    }
    const arithmetic = Cpu.addWithCarry(word, word, false);
    cpu.registers[6] = arithmetic.value;
    cpu.registers[10] = (if (available == 0) @as(u32, 32) else available) - 1;
    cpu.writeFlags(arithmetic.flags);
    moveQueue(cpu, bus, queue, pc + @as(u32, one_bit.len * 4));
    return .{ .steps = one_bit.len, .cycles = cycles };
}

fn extractBits(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    const pc = cpu.instruction_address;
    const requested = cpu.registers[8];
    const available = cpu.registers[10];
    const target = cpu.registers[14];
    if (requested > 32 or available > 32 or target & 1 != 0 or
        target >> 24 != 3 or (target + 4) >> 24 != 3) return .{};
    const refill = available == 0;
    const width = if (refill) @as(u32, 32) else available;
    const prefix = @min(requested, width);
    const suffix = requested - prefix;
    const crosses = suffix != 0;
    const steps = if (crosses) bit_field.len else bit_field_prefix;
    const loads: u64 = @intFromBool(refill or crosses);
    const internal = (if (crosses) @as(u64, 5) else 2) + loads; // Shifts and load completion.
    const cycles = steps + 2 + internal + loads * romWordCycles(bus);
    if (limit < steps or cycles > budget or !liveCode(bus, pc, &bit_field)) return .{};

    const source = cpu.registers[1];
    var buffer = if (refill) romWord(bus, source) orelse return .{} else cpu.registers[6];
    var value = highBits(buffer, prefix);
    var bits_left = width - prefix;
    var scratch = prefix;
    buffer = shiftLeft(buffer, prefix);
    if (crosses) {
        const next_word = romWord(bus, source) orelse return .{};
        scratch = highBits(next_word, suffix);
        value = shiftLeft(value, suffix) +% scratch;
        buffer = shiftLeft(next_word, suffix);
        bits_left = 32 - suffix;
    }
    cpu.registers[1] = source + @as(u32, @intCast(loads)) * 4;
    cpu.registers[6] = buffer;
    cpu.registers[7] = value;
    cpu.registers[8] = suffix;
    cpu.registers[10] = bits_left;
    cpu.registers[11] = scratch;
    cpu.writeFlags(Cpu.addWithCarry(requested, ~prefix, true).flags);
    cpu.internal_cycles += internal;
    moveQueue(cpu, bus, queue, target & ~@as(u32, 3));
    return .{ .steps = steps, .cycles = cycles };
}

fn liveCode(bus: *const Bus, pc: u32, comptime words: []const u32) bool {
    const size = words.len * 4;
    const offset = pc % bus.iwram.len;
    if (offset + size + 8 > bus.iwram.len or (pc + size + 4) >> 24 != 3) return false;
    const encoded: [size]u8 = comptime blk: {
        var bytes: [size]u8 = undefined;
        for (words, 0..) |word, index| {
            std.mem.writeInt(u32, bytes[index * 4 ..][0..4], word, .little);
        }
        break :blk bytes;
    };
    return std.mem.eql(u8, bus.iwram[offset..][0..size], &encoded);
}

fn romWord(bus: *const Bus, address: u32) ?u32 {
    if (bus.matrix != null or address >> 25 != Bus.rom_base >> 25 or address & 3 != 0) {
        return null;
    }
    const offset = address - Bus.rom_base;
    // The cartridge header contains the GPIO register area.
    if (offset < 0x100 or offset + 4 > bus.rom.len) return null;
    return std.mem.readInt(u32, bus.rom[offset..][0..4], .little);
}

fn romWordCycles(bus: *const Bus) u64 {
    return timing.gamePakAccessCycles(u32, .nonsequential, bus.waitcnt, 0);
}

fn highBits(word: u32, width: u32) u32 {
    return @intCast(@as(u64, word) >> @as(u6, @intCast(32 - width)));
}

fn shiftLeft(word: u32, amount: u32) u32 {
    return @truncate(@as(u64, word) << @as(u6, @intCast(amount)));
}

fn moveQueue(cpu: *Cpu, bus: *const Bus, queue: *[2]u32, pc: u32) void {
    cpu.instruction_address = pc;
    queue.* = .{ bus.iwramWord(pc), bus.iwramWord(pc + 4) };
}

test "ARM byte copies preserve overlapped reads and taken or untaken branches" {
    const Machine = @import("machine.zig");
    const Fixture = struct { distance: u32, count: u32 };
    for ([_]Fixture{
        .{ .distance = 1, .count = 24 },
        .{ .distance = 3, .count = 16 },
        .{ .distance = 32, .count = 24 },
    }) |fixture| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const bus = &machine.bus;
        const pc = Bus.iwram_base + 0x100;
        writeCode(bus, pc, &back_reference);
        for (bus.ewram[0..64], 0..) |*byte, index| byte.* = @truncate(index * 31);
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[0] = Bus.ewram_base + 64;
        machine.cpu.registers[9] = 24;
        machine.cpu.registers[12] = fixture.distance;
        machine.cpu.refillArmPipeline(bus);

        try compareTimed(&machine, fixture.count * back_reference.len);
    }
}

test "ARM ring copies preserve overlapping references across the wrap" {
    const Machine = @import("machine.zig");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    const pc = Bus.iwram_base + 0x100;
    const state = Bus.iwram_base + 0x500;
    writeCode(bus, pc, &ring_reference);
    writeCode(bus, pc + ring_check_offset, &ring_check);
    bus.writeData(u32, state + 12, ring_size - 1);
    bus.writeData(u32, state + 16, ring_size - 3);
    bus.writeData(u32, state + 20, 6);
    bus.writeData(u8, state + 26 + ring_size - 3, 0xe5);
    bus.writeData(u8, state + 26 + ring_size - 2, 0x42);
    machine.cpu.instruction_address = pc;
    machine.cpu.cpsr = 0x1f;
    machine.cpu.registers[4] = ring_size - 1;
    machine.cpu.registers[6] = state + 26;
    machine.cpu.registers[7] = Bus.ewram_base + 0x600;
    machine.cpu.registers[12] = state;
    machine.cpu.registers[14] = 8;
    machine.cpu.refillArmPipeline(bus);

    try compareTimed(&machine, 6 * (ring_reference.len + ring_check.len));
}

test "ARM bit-buffer reads preserve word-boundary refills and ARM return state" {
    const Machine = @import("machine.zig");
    const Fixture = struct { available: u32, requested: u32, operation: Operation };
    var rom: [0x108]u8 = @splat(0);
    std.mem.writeInt(u32, rom[0x100..0x104], 0xf294_4ab3, .little);
    std.mem.writeInt(u32, rom[0x104..0x108], 0xb262_4a59, .little);
    for ([_]Fixture{
        .{ .available = 0, .requested = 1, .operation = .bit },
        .{ .available = 12, .requested = 1, .operation = .bit },
        .{ .available = 0, .requested = 0, .operation = .bits },
        .{ .available = 0, .requested = 32, .operation = .bits },
        .{ .available = 9, .requested = 8, .operation = .bits },
        .{ .available = 7, .requested = 8, .operation = .bits },
    }) |fixture| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        const pc = Bus.iwram_base + 0x100;
        const words: []const u32 = if (fixture.operation == .bit) &one_bit else &bit_field;
        writeCode(bus, pc, words);
        bus.writeData(u32, pc + 0x100, 0xe3a0_21ff);
        bus.writeData(u32, pc + 0x104, 0xe3a0_305c);
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[1] = Bus.rom_base + 0x100;
        machine.cpu.registers[6] = 0xfc4d_c7a2;
        machine.cpu.registers[8] = fixture.requested;
        machine.cpu.registers[10] = fixture.available;
        machine.cpu.registers[14] = pc + 0x100;
        machine.cpu.refillArmPipeline(bus);

        const crosses = fixture.available != 0 and fixture.requested > fixture.available;
        const steps = if (fixture.operation == .bit or crosses) words.len else bit_field_prefix;
        try compareTimed(&machine, steps);
    }
}

fn writeCode(bus: *Bus, pc: u32, words: []const u32) void {
    for (words, 0..) |word, index| {
        bus.writeData(u32, pc + @as(u32, @intCast(4 * index)), word);
    }
}

fn compareTimed(machine: *@import("machine.zig"), steps: usize) !void {
    var reference = machine.*;
    for (0..steps) |_| try reference.stepTimed();
    const bus = &machine.bus;
    const code = bus.codeMapping(.iwram);
    const elapsed = reference.elapsed_cycles;
    const span = machine.cpu.runMappedArm(bus, code, steps, elapsed, false);
    try std.testing.expectEqual(steps, span.steps);
    try std.testing.expectEqual(elapsed, span.cycles);
    bus.advanceWithinDisplayInterval(span.cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, bus.*);
}
