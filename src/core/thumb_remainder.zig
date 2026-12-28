//! Retire complete iterations of the Thumb unsigned remainder loop.
const std = @import("std");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const back_edge = 0xe7d9;
pub const cartridge_candidate = 3;

const words = [_]u16{
    0x2200, 0x4288, 0xd300, 0x1a40, // Subtract the current divisor when it fits.
    0x084c, 0x42a0, 0xd305, 0x1b00,
    0x469c, 0x2401, 0x41e3, 0x431a,
    0x4663, 0x088c, 0x42a0, 0xd305,
    0x1b00, 0x469c, 0x2402, 0x41e3,
    0x431a, 0x4663, 0x08cc, 0x42a0,
    0xd305, 0x1b00, 0x469c, 0x2403,
    0x41e3, 0x431a, 0x4663,
    0x469c, 0x2800, 0xd003, 0x091b, 0xd001, 0x0909, back_edge, // Exit or advance four bits.
};
const code = blk: {
    var bytes: [words.len * 2]u8 = undefined;
    for (words, 0..) |word, index| std.mem.writeInt(u16, bytes[index * 2 ..][0..2], word, .little);
    break :blk bytes;
};

pub inline fn starts(rom: []const u8, pc: u32) bool {
    const offset = pc & 0x01ff_ffff;
    return offset + 8 <= rom.len and std.mem.readInt(u64, rom[offset..][0..8], .little) ==
        std.mem.readInt(u64, code[0..8], .little);
}

// Charge the actual branch refills. A short forward branch can retain the
// in-flight prefetch even after the ROR clock has been consumed.
fn prefetchIteration(fifo: *timing.CartridgePrefetch, pc: u32, taken: u64, first: u8, sequential: u8) u64 {
    var fetch: u64 = 0;
    var index: usize = 0;
    while (index < words.len) {
        const address = pc + @as(u32, @intCast(index * 2));
        fetch += fifo.consume(u16, address + 4, first);
        if (words[index] == 0x41e3) fifo.advance(1);
        if (taken & (@as(u64, 1) << @as(u6, @intCast(index))) != 0) {
            index = if (words[index] == back_edge) 0 else index + 2 + (words[index] & 0xff);
            fetch += fifo.refill(u16, pc + @as(u32, @intCast(index * 2)), first, sequential);
            if (index == 0) break;
        } else index += 1;
    }
    return fetch;
}

pub noinline fn run(
    cpu: *Cpu,
    rom: []const u8,
    limit: usize,
    budget: u64,
    waits: struct { first: u8, sequential: u8, prefetch: ?*timing.CartridgePrefetch },
) struct { steps: usize = 0, cycles: u64 = 0, fetch: u64 = 0 } {
    const pc = cpu.instruction_address;
    const offset = pc & 0x01ff_ffff;
    const span = code.len + 4;
    if (offset + span > rom.len or (pc & 0x1_ffff) + span > 0x2_0000 or
        !std.mem.eql(u8, rom[offset..][0..code.len], &code)) return .{};

    var steps: usize = 0;
    var cycles: u64 = 0;
    var fetch: u64 = 0;
    while (limit - steps >= 15 and cycles < budget) {
        var remainder = cpu.registers[0];
        const divisor = cpu.registers[1];
        const mask = cpu.registers[3];
        var correction: u32 = 0;
        var scratch: u32 = undefined;
        var iteration_steps: usize = 3;
        // The final branch either returns to the loop or jumps to the correction.
        var branches: u64 = 1;
        var taken: u64 = 0;
        var internal: u64 = 0;
        if (remainder < divisor) {
            branches += 1;
            taken |= 1 << 2;
        } else {
            remainder -= divisor;
            iteration_steps += 1;
        }

        inline for ([_]u5{ 1, 2, 3 }, [_]u6{ 6, 15, 24 }) |shift, branch_index| {
            scratch = divisor >> shift;
            iteration_steps += 3;
            if (remainder < scratch) {
                branches += 1;
                taken |= @as(u64, 1) << branch_index;
            } else {
                remainder -= scratch;
                scratch = shift;
                correction |= std.math.rotr(u32, mask, shift);
                iteration_steps += 6;
                internal += 1;
            }
        }

        const next_mask = if (remainder == 0) mask else mask >> 4;
        const again = remainder != 0 and next_mask != 0;
        const next_divisor = if (again) divisor >> 4 else divisor;
        taken |= if (remainder == 0) @as(u64, 1) << 33 else if (again) @as(u64, 1) << 37 else @as(u64, 1) << 35;
        iteration_steps += 3 + 2 * @as(usize, @intFromBool(remainder != 0)) +
            2 * @as(usize, @intFromBool(again));
        var fifo = if (waits.prefetch) |active| active.* else timing.CartridgePrefetch{};
        const iteration_fetch = if (waits.prefetch != null)
            prefetchIteration(&fifo, pc, taken, waits.first, waits.sequential)
        else
            (iteration_steps - internal) * @as(u64, waits.sequential) + internal * waits.first + branches * (@as(u64, waits.first) + waits.sequential);
        const iteration_cycles = iteration_fetch + internal;
        if (iteration_steps > limit - steps or iteration_cycles > budget - cycles) break;
        if (waits.prefetch) |active| active.* = fifo;

        cpu.registers[0..5].* = .{ remainder, next_divisor, correction, next_mask, scratch };
        cpu.writeGeneralRegister(12, mask);
        cpu.writeFlags(.{
            .zero = !again or next_divisor == 0,
            .carry = remainder == 0 or (if (again) divisor else mask) & 8 != 0,
        });
        cpu.internal_cycles += internal;
        steps += iteration_steps;
        cycles += iteration_cycles;
        fetch += iteration_fetch;
        if (!again) {
            cpu.instruction_address = pc + @as(u32, code.len);
            break;
        }
    }
    return .{ .steps = steps, .cycles = cycles, .fetch = fetch };
}

test "Thumb remainder batches agree with single steps at both exits and the backedge" {
    const Machine = @import("machine.zig");
    const Bus = @import("bus.zig");
    var rom: [512]u8 = @splat(0);
    std.mem.writeInt(u16, rom[0..2], 0xd204, .little); // BHS into the remainder loop.
    @memcpy(rom[12..][0..code.len], &code);
    const cases = [_][3]u32{
        .{ 0x8000, 0x8000, 0x8000 },
        .{ 0xef, 0, 1 },
        .{ 0x67ff, 0x7000, 0x1000 },
        .{ 0x9007, 0x5000, 0x8 },
    };
    for ([_]u16{ 0, 0x45b7 }) |waitcnt| {
        for (cases) |registers| {
            var initial: Machine = undefined;
            initial.initCartridge(&rom);
            initial.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            initial.cpu.cpsr = 0xf000_0031; // Check the banked r12 write in FIQ mode.
            initial.cpu.registers[0] = registers[0];
            initial.cpu.registers[1] = registers[1];
            initial.cpu.registers[3] = registers[2];
            initial.cpu.refillThumbPipeline(&initial.bus);
            for ([_]usize{ 17, 42, 110 }) |limit| {
                var batched = initial;
                var scalar = initial;
                const mapping = batched.bus.codeMapping(.rom);
                const run_result = batched.cpu.runRomThumb(&batched.bus, mapping, limit, 700);
                for (0..run_result.steps) |_| try scalar.stepTimed();
                try std.testing.expectEqual(limit, run_result.steps);
                try std.testing.expectEqual(scalar.elapsed_cycles, run_result.cycles);
                batched.bus.advanceWithinDisplayInterval(run_result.cycles);
                try std.testing.expectEqualDeep(scalar.cpu, batched.cpu);
                try std.testing.expectEqualDeep(scalar.bus, batched.bus);
            }
        }
    }
}
