//! Batch ARM stereo accumulation over a list of active sound voices in IWRAM.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

const instructions = [_]u32{
    0xe49a_7004, // LDR r7, [r10], #4.
    0xe357_0000, // CMP r7, #0.
    0x0a00_0015, // BEQ to output.
    0xe8b7_000c, // LDM r7!, {r2, r3}.
    0xe1d2_10d0, // LDRSB r1, [r2].
    0xe024_4391, // MLA r4, r1, r3, r4.
    0xe597_3010, // LDR r3, [r7, #16].
    0xe029_9391, // MLA r9, r1, r3, r9.
    0xe897_010a, // LDM r7, {r1, r3, r8}.
    0xe081_1003, // ADD r1, r1, r3.
    0xe1c7_10b0, // STRH r1, [r7].
    0xe082_2821, // ADD r2, r2, r1, LSR #16.
    0xe152_0008, // CMP r2, r8.
    0x3507_2008, // STRLO r2, [r7, #-8].
    0x3aff_fff0, // BLO to the list load.
};
const code_size = instructions.len * 4;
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

pub fn matches(bus: *const Bus, pc: u32) bool {
    const offset = pc % bus.iwram.len;
    return offset + code_size + 8 <= bus.iwram.len and
        std.mem.eql(u8, bus.iwram[offset..][0..code_size], &encoded);
}

pub noinline fn mix(
    cpu: *Cpu,
    bus: *Bus,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (limit < instructions.len or bus.matrix != null or bus.dma_active or
        bus.immediate_dma_at != null or bus.observed_read != null) return .{};
    const code_offset = cpu.instruction_address % bus.iwram.len;
    if (!matches(bus, cpu.instruction_address)) return .{};
    const first_rom = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0);
    const iwram_beats = 9; // One list load, six record loads and two record writes.
    const base_internal = 7; // Five loads and the two MLA accumulation cycles.
    const base_cycles = instructions.len + 2 + iwram_beats + first_rom + base_internal;
    var run: Cpu.InstructionRun = .{};
    var left = cpu.registers[4];
    var right = cpu.registers[9];
    var list = cpu.registers[10];
    while (limit - run.steps >= instructions.len and budget - run.cycles >= base_cycles) {
        if (list >> 24 != 3 or list & 3 != 0) break;
        const voice = bus.iwramWord(list);
        if (voice >> 24 != 3 or voice & 3 != 0) break;
        const offset = voice % bus.iwram.len;
        if (offset + 28 > bus.iwram.len or
            (offset < code_offset + code_size + 8 and code_offset < offset + 12)) break;
        const record = bus.iwram[offset..][0..28];
        const source = std.mem.readInt(u32, record[0..4], .little);
        const left_gain = std.mem.readInt(u32, record[4..8], .little);
        const increment = std.mem.readInt(u32, record[12..16], .little);
        const end = std.mem.readInt(u32, record[16..20], .little);
        const right_gain = std.mem.readInt(u32, record[24..28], .little);
        const phase = std.mem.readInt(u32, record[8..12], .little) +% increment;
        const next = source +% (phase >> 16);
        // Finish at the usual backedge. The interpreter handles end and wrap cases.
        if (next >= end or source >> 25 != Bus.rom_base >> 25) break;
        const rom_offset = source - Bus.rom_base;
        if (rom_offset < 0x100 or rom_offset >= bus.rom.len) break;
        const multiplies = @as(u64, timing.multiplyCycles(left_gain, true)) +
            timing.multiplyCycles(right_gain, true);
        const cycles = base_cycles + multiplies;
        if (cycles > budget - run.cycles) break;

        const sample = Cpu.signExtendByte(bus.rom[rom_offset]);
        left +%= sample *% left_gain;
        right +%= sample *% right_gain;
        std.mem.writeInt(u32, record[0..4], next, .little);
        std.mem.writeInt(u16, record[8..10], @truncate(phase), .little);
        list += 4;
        cpu.registers[1] = phase;
        cpu.registers[2] = next;
        cpu.registers[3] = increment;
        cpu.registers[7] = voice + 8;
        cpu.registers[8] = end;
        cpu.internal_cycles += base_internal + multiplies;
        bus.iwram_data_cycles += iwram_beats;
        run.steps += instructions.len;
        run.cycles += cycles;
    }
    if (run.steps != 0) {
        cpu.registers[4] = left;
        cpu.registers[9] = right;
        cpu.registers[10] = list;
        cpu.writeFlags(Cpu.addWithCarry(cpu.registers[2], ~cpu.registers[8], true).flags);
    }
    return run;
}

test "ARM stereo voice batches preserve phase writes and accumulator timing" {
    const Machine = @import("machine.zig");
    var rom: [0x120]u8 = @splat(0);
    rom[0x100] = 0x86;
    rom[0x101] = 0x32;
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    const bus = &machine.bus;
    const pc = Bus.iwram_base + 0x100;
    const list = Bus.iwram_base + 0x500;
    const voice = Bus.iwram_base + 0x700;
    @memcpy(bus.iwram[0x100..][0..code_size], &encoded);
    bus.writeData(u32, list, voice);
    bus.writeData(u32, list + 4, voice);
    bus.writeData(u32, voice, Bus.rom_base + 0x100);
    bus.writeData(u32, voice + 4, 0x813);
    bus.writeData(u32, voice + 8, 0xf500);
    bus.writeData(u32, voice + 12, 0x1040);
    bus.writeData(u32, voice + 16, Bus.rom_base + 0x110);
    bus.writeData(u32, voice + 24, 0xffff_0051);
    machine.cpu.cpsr = 0x1f;
    machine.cpu.instruction_address = pc;
    machine.cpu.registers[4] = 0xfeee_0075;
    machine.cpu.registers[9] = 0x8151_8262;
    machine.cpu.registers[10] = list;
    machine.cpu.refillArmPipeline(bus);

    var reference = machine;
    const steps = 2 * instructions.len;
    for (0..steps) |_| try reference.stepTimed();
    const budget = reference.elapsed_cycles;
    const code = bus.codeMapping(.iwram);
    const run = machine.cpu.runMappedArm(bus, code, steps, budget, false);
    try std.testing.expectEqual(steps, run.steps);
    try std.testing.expectEqual(budget, run.cycles);
    bus.advanceWithinDisplayInterval(run.cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, bus.*);
}
