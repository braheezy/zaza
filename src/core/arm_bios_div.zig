//! Batch taken iterations of the BIOS ARM division loops.
const Cpu = @import("cpu.zig");

pub const normalize_backedge = 0x9aff_fffb;
pub const divide_backedge = 0x3aff_fffa;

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
    const std = @import("std");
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
