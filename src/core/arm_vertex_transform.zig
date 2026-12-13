//! Batch an ARM fixed-point vertex transform with an optional morph target.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const mapped_entries = [_]u32{instructions[0]};

const instructions = [_]u32{
    // Load the packed header and the signed XYZ coordinates.
    0xe0d0_60b2, 0xe0d0_50b2, 0xe186_6805, 0xe0d0_30f2, 0xe0d0_40f2, 0xe0d0_50f2,
    0xe581_600c, 0xe1d2_91fa, 0xe1b0_9009, 0x0a00_000b,
    // Morph toward the second vertex if the weight is nonzero.
    0xe0da_60f2, 0xe0da_70f2,
    0xe0da_80f6, 0xe046_6003, 0xe047_7004, 0xe048_8005, 0xe006_0699, 0xe007_0799,
    0xe008_0899, 0xe083_3546, 0xe084_4547, 0xe085_5548,
    // Scale XYZ, multiply by the column-major matrix, then shift each result.
    0xe592_9058, 0xe006_0993,
    0xe007_0994, 0xe008_0995, 0xe1a0_3546, 0xe1a0_4547, 0xe1a0_5548, 0xe592_9034,
    0xe006_0993, 0xe592_9040, 0xe026_6994, 0xe592_904c, 0xe026_6995, 0xe592_9038,
    0xe007_0993, 0xe592_9044, 0xe027_7994, 0xe592_9050, 0xe027_7995, 0xe592_903c,
    0xe008_0993, 0xe592_9048, 0xe028_8994, 0xe592_9054, 0xe028_8995, 0xe1a0_3546,
    0xe1a0_4547, 0xe1a0_5548,
    // Optionally project XY, track their signed minima, and store the vertex.
    0xe1d2_93b2, 0xe1b0_9009, 0x1a00_0004, 0xe043_6005,
    0xe1a0_60c6, 0xe086_6004, 0xe083_3005, 0xe1a0_4006, 0xe154_000e, 0xb1a0_e004,
    0xe153_000b, 0xb1a0_b003, 0xe8a1_0038, 0xe281_1004, 0xe25c_c001, 0x1aff_ffbd,
};

const code_size: u32 = instructions.len * @sizeOf(u32);
const encoded: [code_size]u8 = blk: {
    var bytes: [code_size]u8 = undefined;
    for (instructions, 0..) |word, index| {
        std.mem.writeInt(u32, bytes[index * 4 ..][0..4], word, .little);
    }
    break :blk bytes;
};

pub inline fn starts(pair: [2]u32) bool {
    return pair[0] == instructions[0] and pair[1] == instructions[1];
}

pub noinline fn transform(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (bus.observed_read != null or bus.immediate_dma_at != null or bus.dma_active or
        bus.matrix != null) return .{};
    const pc = cpu.instruction_address;
    const code_offset = pc % bus.iwram.len;
    if (code_offset + code_size + 8 > bus.iwram.len or (pc + code_size + 4) >> 24 != 3) {
        return .{};
    }
    const live = bus.iwram[code_offset..][0 .. code_size + 8];
    if (!std.mem.eql(u8, live[0..code_size], &encoded)) return .{};

    const parameter_address = cpu.registers[2];
    if (parameter_address >> 24 != 3 or parameter_address & 3 != 0) return .{};
    const parameter_offset = parameter_address % bus.iwram.len;
    if (parameter_offset + 92 > bus.iwram.len) return .{};
    const parameters = bus.iwram[parameter_offset..][0..92];
    const weight = signedHalf(parameters[26..28]);
    const projection = std.mem.readInt(u16, parameters[50..52], .little);
    const scale = std.mem.readInt(u32, parameters[88..92], .little);
    var matrix: [3][3]u32 = undefined;
    var multiply_cycles: u64 = 3 * @as(u64, timing.multiplyCycles(scale, true)) + 6; // MLA.
    inline for (0..3) |row| {
        inline for (0..3) |column| {
            const offset = 52 + 4 * (row + 3 * column);
            const coefficient = std.mem.readInt(u32, parameters[offset..][0..4], .little);
            matrix[row][column] = coefficient;
            multiply_cycles += timing.multiplyCycles(coefficient, true);
        }
    }

    const morph = weight != 0;
    const project = projection == 0;
    const rom_reads: u64 = if (morph) 8 else 5;
    const iwram_beats = 16; // Twelve loads, one STR and three STM data beats.
    const load_cycles = rom_reads + 12;
    const steps = instructions.len - (if (morph) @as(usize, 0) else 12) -
        (if (project) @as(usize, 0) else 5);
    const refills = 2 * (@as(u64, @intFromBool(!morph)) + @intFromBool(!project));
    // Interleaved IWRAM instruction fetches break the ROM data sequence.
    const rom_cycles = rom_reads * timing.gamePakAccessCycles(u16, .nonsequential, bus.waitcnt, 0);
    const base_cycles = steps + refills + iwram_beats + load_cycles + multiply_cycles + rom_cycles;

    var run: Cpu.InstructionRun = .{};
    while (limit - run.steps >= steps and budget - run.cycles >= base_cycles) {
        const output_address = cpu.registers[1];
        if (output_address >> 24 != 3 or output_address & 3 != 0) break;
        const output_offset = output_address % bus.iwram.len;
        if (output_offset + 16 > bus.iwram.len or
            overlaps(output_offset, 16, code_offset, code_size + 8) or
            overlaps(output_offset, 16, parameter_offset, parameters.len)) break;
        const source = cpu.registers[0];
        const data = romVertex(bus, source, 10) orelse break;
        const header = std.mem.readInt(u32, data[0..4], .little);
        var xyz: [3]u32 = undefined;
        inline for (0..3) |axis| {
            xyz[axis] = signedHalf(data[4 + 2 * axis ..][0..2]);
        }
        var extra_cycles: u64 = 0;
        if (morph) {
            const target = romVertex(bus, cpu.registers[10], 6) orelse break;
            inline for (0..3) |axis| {
                const delta = signedHalf(target[2 * axis ..][0..2]) -% xyz[axis];
                extra_cycles += timing.multiplyCycles(delta, true);
                xyz[axis] +%= shiftRight(delta *% weight, 10);
            }
        }
        const count = Cpu.addWithCarry(cpu.registers[12], ~@as(u32, 1), true);
        const taken = count.value != 0;
        const cycles = base_cycles + extra_cycles + (if (taken) @as(u64, 2) else 0);
        if (cycles > budget - run.cycles) break;

        inline for (&xyz) |*value| value.* = shiftRight(value.* *% scale, 10);
        var sums: [3]u32 = undefined;
        inline for (0..3) |row| {
            sums[row] = xyz[0] *% matrix[row][0] +% xyz[1] *% matrix[row][1] +%
                xyz[2] *% matrix[row][2];
        }
        inline for (0..3) |axis| xyz[axis] = shiftRight(sums[axis], 10);
        if (project) {
            sums[0] = shiftRight(xyz[0] -% xyz[2], 1) +% xyz[1];
            xyz[0] +%= xyz[2];
            xyz[1] = sums[0];
        }

        const output = bus.iwram[output_offset..][0..16];
        inline for (xyz, 0..) |coordinate, axis| {
            std.mem.writeInt(u32, output[4 * axis ..][0..4], coordinate, .little);
        }
        std.mem.writeInt(u32, output[12..16], header, .little);
        cpu.registers[0] = source + 10;
        cpu.registers[1] = output_address + 16;
        cpu.registers[3..6].* = xyz;
        cpu.registers[6..9].* = sums;
        cpu.registers[9] = projection;
        if (morph) cpu.registers[10] += 10;
        cpu.registers[11] = @bitCast(@min(asSigned(cpu.registers[11]), asSigned(xyz[0])));
        cpu.registers[12] = count.value;
        cpu.registers[14] = @bitCast(@min(asSigned(cpu.registers[14]), asSigned(xyz[1])));
        cpu.writeFlags(count.flags);
        cpu.internal_cycles += load_cycles + multiply_cycles + extra_cycles;
        bus.iwram_data_cycles += iwram_beats;
        run.steps += steps;
        run.cycles += cycles;
        if (!taken) {
            cpu.instruction_address = pc + code_size;
            queue.* = .{ bus.iwramWord(pc + code_size), bus.iwramWord(pc + code_size + 4) };
            break;
        }
    }
    return run;
}

fn romVertex(bus: *Bus, address: u32, comptime len: usize) ?*const [len]u8 {
    if (address >> 25 != Bus.rom_base >> 25 or address & 1 != 0) return null;
    const offset = address - Bus.rom_base;
    // Leave cartridge header and GPIO accesses to the ordinary bus.
    if (offset < 0x100 or offset + len > bus.rom.len or offset + len > 0x0200_0000) return null;
    return bus.rom[offset..][0..len];
}

fn overlaps(a: usize, a_len: usize, b: usize, b_len: usize) bool {
    return a < b + b_len and b < a + a_len;
}

fn signedHalf(bytes: *const [2]u8) u32 {
    return @bitCast(@as(i32, std.mem.readInt(i16, bytes, .little)));
}

fn asSigned(value: u32) i32 {
    return @bitCast(value);
}

fn shiftRight(value: u32, comptime amount: u5) u32 {
    return @bitCast(asSigned(value) >> amount);
}

test "ARM vertex batches preserve both conditional paths and the final refill" {
    const Machine = @import("machine.zig");
    for ([_]i16{ 0, -721 }) |weight| {
        for ([_]u16{ 0, 0xc041 }) |projection| {
            var rom: [0x200]u8 = @splat(0);
            for (rom[0x100..], 0..) |*byte, index| byte.* = @truncate(index *% 59 +% 113);
            var machine: Machine = undefined;
            machine.initCartridge(&rom);
            const bus = &machine.bus;
            const pc = Bus.iwram_base + 0x100;
            const output = Bus.iwram_base + 0x400;
            const parameters = Bus.iwram_base + 0x800;
            @memcpy(bus.iwram[0x100..][0..code_size], &encoded);
            bus.writeData(u16, parameters + 26, @bitCast(weight));
            bus.writeData(u16, parameters + 50, projection);
            for (0..10) |index| {
                const value: i32 = @as(i32, @intCast(index)) * 527 - 2817;
                const address = parameters + 52 + 4 * @as(u32, @intCast(index));
                bus.writeData(u32, address, @bitCast(value));
            }
            machine.cpu.cpsr = 0x1f;
            machine.cpu.instruction_address = pc;
            machine.cpu.registers[0] = Bus.rom_base + 0x100;
            machine.cpu.registers[1] = output;
            machine.cpu.registers[2] = parameters;
            machine.cpu.registers[10] = Bus.rom_base + 0x140;
            machine.cpu.registers[11] = 0x7fff_ffff;
            machine.cpu.registers[12] = 2;
            machine.cpu.registers[14] = 0x7fff_ffff;
            machine.cpu.refillArmPipeline(bus);

            var reference = machine;
            const steps = 2 * (instructions.len - (if (weight == 0) @as(usize, 12) else 0) -
                (if (projection != 0) @as(usize, 5) else 0));
            for (0..steps) |_| try reference.stepTimed();

            const budget = reference.elapsed_cycles;
            var pair = machine.cpu.pipeline.?;
            try std.testing.expectEqual(0, transform(&machine.cpu, bus, &pair, 1, budget).steps);
            bus.iwram[0x108] ^= 1;
            const altered = transform(&machine.cpu, bus, &pair, steps, budget);
            try std.testing.expectEqual(0, altered.steps);
            bus.iwram[0x108] ^= 1;
            const code = bus.codeMapping(.iwram);
            const run = machine.cpu.runMappedArm(bus, code, steps, budget, false);
            try std.testing.expectEqual(steps, run.steps);
            try std.testing.expectEqual(budget, run.cycles);
            bus.advanceWithinDisplayInterval(run.cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, bus.*);
        }
    }
}
