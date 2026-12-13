//! Batch BIOS division loops and unrolled ARM quotient steps.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");

pub const normalize_backedge = 0x9aff_fffb;
pub const divide_backedge = 0x3aff_fffa;

const quotient_adc = 0xe0a2_2002;
const quotient_cmp = 0xe150_0001;
const quotient_sub = 0x2040_0001;
const quotient_words = 3;
const quotient_bytes = quotient_words * 4;
const unrolled_code: [32 * quotient_bytes]u8 = blk: {
    var bytes: [32 * quotient_bytes]u8 = undefined;
    for (0..32) |index| {
        const shift: u32 = @intCast((31 - index) << 7);
        const offset = index * quotient_bytes;
        std.mem.writeInt(u32, bytes[offset..][0..4], quotient_cmp | shift, .little);
        std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], quotient_adc, .little);
        std.mem.writeInt(u32, bytes[offset + 8 ..][0..4], quotient_sub | shift, .little);
    }
    break :blk bytes;
};

pub inline fn startsUnrolled(queue: [2]u32) bool {
    return queue[1] == quotient_adc and queue[0] & 0xffff_f07f == quotient_cmp;
}

/// Retire a contiguous prefix of CMP/ADC/SUBHS quotient steps.
pub noinline fn unrolled(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (bus.dma_active or bus.immediate_dma_at != null) return .{};
    const first_shift: u5 = @truncate(queue[0] >> 7);
    const denominator = cpu.registers[1];
    if (denominator == 0 or @clz(denominator) < first_shift) return .{};
    const pc = cpu.instruction_address;
    const offset = pc % bus.iwram.len;
    if (offset + 8 > bus.iwram.len) return .{};
    const available = (bus.iwram.len - offset - 8) / quotient_bytes;
    const count = @min(
        @as(usize, first_shift) + 1,
        limit / quotient_words,
        budget / quotient_words,
        available,
    );
    if (count == 0) return .{};
    const size: u32 = @intCast(count * quotient_bytes);
    const expected = (@as(usize, 31) - first_shift) * quotient_bytes;
    if (!std.mem.eql(u8, bus.iwram[offset..][0..size], unrolled_code[expected..][0..size])) {
        return .{};
    }

    const shift: u5 = first_shift - @as(u5, @intCast(count - 1));
    const divisor = denominator << shift;
    const capacity: u32 = @truncate((@as(u64, 1) << @as(u6, @intCast(count))) - 1);
    const numerator = cpu.registers[0];
    const quotient = @min(numerator / divisor, capacity);
    const remainder = numerator - quotient * divisor;
    cpu.registers[0] = remainder;
    const previous: u64 = cpu.registers[2];
    cpu.registers[2] = @truncate((previous << @as(u6, @intCast(count))) | quotient);
    const last_dividend = remainder + (if (quotient & 1 != 0) divisor else 0);
    cpu.writeFlags(Cpu.addWithCarry(last_dividend, ~divisor, true).flags);
    const next = pc + size;
    cpu.instruction_address = next;
    queue.* = .{ bus.iwramWord(next), bus.iwramWord(next + 4) };
    return .{ .steps = count * quotient_words, .cycles = count * quotient_words };
}

/// Enter with both refill words already fetched by the taken branch.
pub noinline fn normalize(
    cpu: *Cpu,
    code: anytype,
    target: u32,
    queue: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (queue[0] != 0x91a0_2082 or queue[1] != 0x91a0_30a3 or
        !code.contains(target +% 16) or code.read(u32, target +% 8) != 0xe152_00a0 or
        code.read(u32, target +% 12) != normalize_backedge) return .{};
    const divisor = cpu.registers[2];
    const bound = cpu.registers[0] >> 1;
    if (divisor == 0 or divisor > bound) return .{};

    // Both shifts execute while the comparison remains unsigned lower or same.
    var shifts = @clz(divisor) - @clz(bound);
    if (divisor << @as(u5, @intCast(shifts)) > bound) shifts -= 1;
    const steps = 4;
    const cycles = steps + 2;
    const count: usize = @intCast(@min(limit / steps, budget / cycles, shifts));
    if (count == 0) return .{};
    const shift: u5 = @intCast(count);
    cpu.registers[2] = divisor << shift;
    cpu.registers[3] >>= shift;
    cpu.writeFlags(Cpu.addWithCarry(cpu.registers[2], ~bound, true).flags);
    return .{ .steps = count * steps, .cycles = count * cycles };
}

/// Preserve the carry-producing final iteration for the ordinary runner.
pub noinline fn divide(
    cpu: *Cpu,
    code: anytype,
    target: u32,
    queue: [2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (queue[0] != 0xe1a0_20a2 or queue[1] != 0xe150_0002 or
        !code.contains(target +% 20) or code.read(u32, target +% 8) != 0x2040_0002 or
        code.read(u32, target +% 12) != 0xe0b3_3003 or
        code.read(u32, target +% 16) != divide_backedge) return .{};
    var quotient = cpu.registers[3];
    if (quotient == 0) return .{};
    const steps = 5;
    const cycles = steps + 2;
    const count: usize = @intCast(@min(limit / steps, budget / cycles, @clz(quotient)));
    if (count == 0) return .{};

    var remainder = cpu.registers[0];
    var divisor = cpu.registers[2];
    var previous: u32 = undefined;
    var bit: bool = undefined;
    for (0..count) |_| {
        divisor >>= 1;
        bit = remainder >= divisor;
        if (bit) remainder -= divisor;
        previous = quotient;
        quotient = quotient << 1 | @intFromBool(bit);
    }
    cpu.registers[0] = remainder;
    cpu.registers[2] = divisor;
    cpu.registers[3] = quotient;
    cpu.writeFlags(Cpu.addWithCarry(previous, previous, bit).flags);
    return .{ .steps = count * steps, .cycles = count * cycles };
}

test "BIOS division spans match single stepping at both quotient loops" {
    const Machine = @import("machine.zig");
    const cases = [_]struct { pc: u32, registers: [4]u32, flags: u4 }{
        .{ .pc = 0xfac, .registers = .{ 0xffff_ffff, 1, 2, 0x8000_0000 }, .flags = 8 },
        .{ .pc = 0xfcc, .registers = .{ 17, 5, 16, 0x100 }, .flags = 0 },
        .{ .pc = 0x1004, .registers = .{ 65001, 7, 32768, 0x10000 }, .flags = 0 },
    };
    for (cases) |case| {
        var initial: Machine = undefined;
        initial.initBios(&.{}, @embedFile("emibios"));
        initial.cpu.registers[0..4].* = case.registers;
        initial.cpu.cpsr |= @as(u32, case.flags) << 28;
        initial.cpu.instruction_address = case.pc;
        initial.cpu.refillArmPipeline(&initial.bus);
        for ([_]u64{ 7, 31, 93 }) |budget| {
            var batched = initial;
            var scalar = initial;
            const mapping = batched.bus.codeMapping(.bios);
            const run = batched.cpu.runBiosArm(&batched.bus, mapping, 64, budget);
            errdefer std.debug.print(
                "Division loop at 0x{x}, budget {d}, {d} retired, scalar PC 0x{x}, batched PC 0x{x}\n",
                .{ case.pc, budget, run.steps, scalar.cpu.instruction_address, batched.cpu.instruction_address },
            );
            for (0..run.steps) |_| try scalar.stepTimed();
            try std.testing.expect(run.steps != 0 and run.cycles <= budget);
            try std.testing.expectEqual(scalar.elapsed_cycles, run.cycles);
            batched.bus.advanceWithinDisplayInterval(run.cycles);
            try std.testing.expectEqualDeep(scalar.cpu, batched.cpu);
            try std.testing.expectEqualDeep(scalar.bus, batched.bus);
        }
    }
}

test "Unrolled IWRAM quotient steps preserve arithmetic and flags on partial runs" {
    const Machine = @import("machine.zig");
    const Fixture = struct { shift: u5, count: usize, numerator: u32, denominator: u32 };
    for ([_]Fixture{
        .{ .shift = 31, .count = 32, .numerator = 0xf120_0034, .denominator = 1 },
        .{ .shift = 11, .count = 7, .numerator = 20851, .denominator = 9 },
        .{ .shift = 4, .count = 5, .numerator = 62892, .denominator = 17 },
    }) |fixture| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const bus = &machine.bus;
        const offset = 0x100;
        @memcpy(bus.iwram[offset..][0..unrolled_code.len], &unrolled_code);
        machine.cpu.cpsr = 0x1f;
        const start_shift = 31 - @as(u32, fixture.shift);
        const entry = Bus.iwram_base + offset + start_shift * quotient_bytes;
        machine.cpu.instruction_address = entry - 4;
        bus.writeData(u32, entry - 4, 0xeaff_ffff); // B to the first quotient step.
        machine.cpu.registers[0] = fixture.numerator;
        machine.cpu.registers[1] = fixture.denominator;
        machine.cpu.registers[2] = 0x8ca0_5003;
        machine.cpu.refillArmPipeline(bus);

        var reference = machine;
        const steps = 1 + fixture.count * quotient_words;
        for (0..steps) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const mapping = bus.codeMapping(.iwram);
        const run = machine.cpu.runMappedArm(bus, mapping, steps, budget, false);
        try std.testing.expectEqual(steps, run.steps);
        try std.testing.expectEqual(budget, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}
