//! Batch two table-driven ADPCM samples from a verified IWRAM ARM sequence.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const instructions = [_]u32{
    // Read the byte, decode the upper nibble, and calculate its PCM sample.
    0xe4d8_c001, 0xe1a0_3285, 0xe59f_1134, 0xe22c_c0ec, 0xe1a0_022c, 0xe183_3080,
    0xe191_20f3, 0xe08e_e002, 0xe51b_2034, 0xe3e0_1b02, 0xe51b_3038, 0xe15e_0002,
    0xa1a0_e002, 0xe15e_0001, 0xd1a0_e003, 0xe1a0_41ce, 0xe004_0499, 0xe200_0007,
    0xe59f_20f8, 0xe180_0185, 0xe7d2_5000,
    // Decode the lower nibble, write both samples, and advance the output cursor.
    0xe20c_100f, 0xe1a0_3285, 0xe183_3081,
    0xe59f_10dc, 0xe191_20f3, 0xe08e_e002, 0xe51b_2034, 0xe51b_302c, 0xe15e_0002,
    0xa1a0_e002, 0xe0c3_40b2, 0xe3e0_2b02, 0xe51b_1038, 0xe15e_0002, 0xd1a0_e001,
    0xe1a0_41ce, 0xe004_0499, 0xe50b_302c, 0xe51b_102c, 0xe20c_c007, 0xe59f_309c,
    0xe18c_c185, 0xe7d3_500c, 0xe0c1_40b2, 0xe50b_102c,
};
pub const entry = instructions[0];
const code_size: u32 = instructions.len * 4;
const delta_literal = 0x144;
const index_literal = 0x148;
const lower_compare: u32 = 0xffff_f7ff; // -2049.
const encoded: [code_size]u8 = blk: {
    var bytes: [code_size]u8 = undefined;
    for (instructions, 0..) |word, i| {
        std.mem.writeInt(u32, bytes[4 * i ..][0..4], word, .little);
    }
    break :blk bytes;
};

pub inline fn starts(pair: [2]u32) bool {
    return pair[0] == instructions[0] and pair[1] == instructions[1];
}

pub noinline fn decode(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (limit < instructions.len or bus.observed_read != null or bus.immediate_dma_at != null or
        bus.dma_active or bus.matrix != null) return .{};
    const pc = cpu.instruction_address;
    const code_offset = pc % bus.iwram.len;
    if (code_offset + index_literal + 4 > bus.iwram.len) return .{};
    const code = bus.iwram[code_offset..][0 .. index_literal + 4];
    if (!std.mem.eql(u8, code[0..code_size], &encoded)) return .{};
    const deltas = std.mem.readInt(u32, code[delta_literal..][0..4], .little);
    const indices = std.mem.readInt(u32, code[index_literal..][0..4], .little);
    if (deltas & 1 != 0) return .{};

    const locals_address = cpu.registers[11] -% 0x38;
    if (locals_address >> 24 != 3 or locals_address & 3 != 0) return .{};
    const locals_offset = locals_address % bus.iwram.len;
    if (locals_offset + 16 > bus.iwram.len) return .{};
    const locals = bus.iwram[locals_offset..][0..16];
    if (overlaps(locals, code)) return .{};
    const minimum = std.mem.readInt(i32, locals[0..4], .little);
    const maximum = std.mem.readInt(i32, locals[4..8], .little);
    const output_address = std.mem.readInt(u32, locals[12..16], .little);
    const region: u8 = @truncate(output_address >> 24);
    if ((region != 2 and region != 3) or output_address & 1 != 0) return .{};
    const output = bus.ramTransferSpan(u16, output_address, 2) orelse return .{};
    if (overlaps(output, code) or overlaps(output, locals)) return .{};

    const source = cpu.registers[8];
    const byte = (romBytes(bus, source, 1) orelse return .{})[0] ^ 0xec;
    const decoder: Decoder = .{
        .deltas = deltas,
        .indices = indices,
        .minimum = minimum,
        .maximum = maximum,
    };
    const first = decoder.nibble(
        bus,
        @truncate(byte >> 4),
        cpu.registers[5],
        @bitCast(cpu.registers[14]),
    ) orelse return .{};
    const second = decoder.nibble(bus, @truncate(byte), first.step, first.predictor) orelse
        return .{};

    const first_scale: u32 = @bitCast(first.predictor >> 3);
    const second_scale: u32 = @bitCast(second.predictor >> 3);
    const internal: u64 = 15 + @as(u64, timing.multiplyCycles(first_scale, true)) +
        timing.multiplyCycles(second_scale, true);
    // Ten IWRAM reads and two cursor stores. IWRAM fetches separate the five ROM reads.
    const iwram_beats = 12;
    const rom_cycles = 5 * @as(u64, timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0));
    const output_cycles = 2 * @as(u64, timing.ramAccessCycles(u16, region));
    const cycles = instructions.len + internal + iwram_beats + rom_cycles + output_cycles;
    if (cycles > budget) return .{};

    const gain = cpu.registers[9];
    const second_sample = second_scale *% gain;
    std.mem.writeInt(u16, output[0..2], @truncate(first_scale *% gain), .little);
    std.mem.writeInt(u16, output[2..4], @truncate(second_sample), .little);
    std.mem.writeInt(u32, locals[12..16], output_address + 4, .little);
    cpu.registers[0] = first.index;
    cpu.registers[1] = output_address + 4;
    cpu.registers[2] = lower_compare;
    cpu.registers[3] = indices;
    cpu.registers[4] = second_sample;
    cpu.registers[5] = second.step;
    cpu.registers[8] = source + 1;
    cpu.registers[12] = second.index;
    cpu.registers[14] = @bitCast(second.predictor);
    const compare = Cpu.addWithCarry(@bitCast(second.before_lower_clip), ~lower_compare, true);
    cpu.writeFlags(compare.flags);
    cpu.internal_cycles += internal;
    bus.iwram_data_cycles += iwram_beats + (if (region == 3) output_cycles else 0);
    cpu.instruction_address = pc + code_size;
    queue.* = .{ bus.iwramWord(pc + code_size), bus.iwramWord(pc + code_size + 4) };
    return .{ .steps = instructions.len, .cycles = cycles, .last_iwram_bus = output_address + 4 };
}

const Decoder = struct {
    deltas: u32,
    indices: u32,
    minimum: i32,
    maximum: i32,

    const Decoded = struct { index: u32, step: u8, before_lower_clip: i32, predictor: i32 };

    fn nibble(self: Decoder, bus: *const Bus, code: u4, step: u32, predictor: i32) ?Decoded {
        const delta_address = self.deltas +% ((step << 5) | (@as(u32, code) << 1));
        const delta_bytes = romBytes(bus, delta_address, 2) orelse return null;
        const delta = std.mem.readInt(i16, delta_bytes, .little);
        const clipped_high = @min(predictor +% delta, self.maximum);
        const index = (step << 3) | (code & 7);
        const index_byte = (romBytes(bus, self.indices +% index, 1) orelse return null)[0];
        return .{
            .index = index,
            .step = index_byte,
            .before_lower_clip = clipped_high,
            .predictor = if (clipped_high <= -2049) self.minimum else clipped_high,
        };
    }
};

fn romBytes(bus: *const Bus, address: u32, comptime size: usize) ?*const [size]u8 {
    if (address >> 25 != Bus.rom_base >> 25) return null;
    const offset = address - Bus.rom_base;
    if (offset < 0x100 or offset + size > bus.rom.len) return null;
    return bus.rom[offset..][0..size];
}

fn overlaps(a: []const u8, b: []const u8) bool {
    const a_start = @intFromPtr(a.ptr);
    const b_start = @intFromPtr(b.ptr);
    return a_start < b_start + b.len and b_start < a_start + a.len;
}

test "ARM ADPCM pairs preserve clipping, table addressing and timing" {
    const Machine = @import("machine.zig");
    const Fixture = struct { delta: i16, predictor: i32, region: u32 };
    for ([_]Fixture{
        .{ .delta = 60, .predictor = 2010, .region = Bus.iwram_base },
        .{ .delta = -60, .predictor = -2000, .region = Bus.ewram_base },
    }) |fixture| {
        var rom: [0x500]u8 = @splat(0);
        rom[0x100] = 0x92;
        for (0..128) |index| {
            std.mem.writeInt(i16, rom[0x200 + 2 * index ..][0..2], fixture.delta, .little);
        }
        for (rom[0x400..], 0..) |*index, i| index.* = @truncate(i % 4);
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        const pc = Bus.iwram_base + 0x100;
        const frame = Bus.iwram_base + 0x600;
        @memcpy(bus.iwram[0x100..][0..code_size], &encoded);
        bus.writeData(u32, pc + delta_literal, Bus.rom_base + 0x200);
        bus.writeData(u32, pc + index_literal, Bus.rom_base + 0x400);
        bus.writeData(u32, frame - 0x38, @bitCast(@as(i32, -2048)));
        bus.writeData(u32, frame - 0x34, 2047);
        bus.writeData(u32, frame - 0x2c, fixture.region + 0x800);
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[5] = 3;
        machine.cpu.registers[8] = Bus.rom_base + 0x100;
        machine.cpu.registers[9] = 0xffff_0187;
        machine.cpu.registers[11] = frame;
        machine.cpu.registers[14] = @bitCast(fixture.predictor);
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;

        for (instructions) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const mapping = bus.codeMapping(.iwram);
        const run = machine.cpu.runMappedArm(bus, mapping, instructions.len, budget, false);
        try std.testing.expectEqual(instructions.len, run.steps);
        try std.testing.expectEqual(budget, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}
