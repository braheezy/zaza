//! Resume the BIOS interrupt wait when the wake did not satisfy its flag mask.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");

const halt = 0x17a8;
pub const resume_pc = halt + 4;
const words = [_]u32{
    0xe5cc_3301, // STRB r3,[r12,#0x301] (HALTCNT).
    0xeaff_ffff, // B to the next word.
    0xe1a0_0000, // MOV r0,r0.
    0xe5cc_3208, // STRB r3,[r12,#0x208] (IME).
    0xe15c_20b8, // LDRH r2,[r12,#-8] (BIOS interrupt flags).
    0xe011_0002, // ANDS r0,r1,r2.
    0x11c2_2000, // BICNE r2,r2,r0.
    0x114c_20b8, // STRHNE r2,[r12,#-8].
    0xe5cc_4208, // STRB r4,[r12,#0x208].
    0x0a00_0004, // BEQ to the retry branch.
    0xe1a0_0000,
    0xe1a0_0000,
    0xe1a0_0000,
    0xe8bd_4010,
    0xe12f_ff1e,
    0xeaff_ffef, // B back to the HALTCNT write.
};
const encoded = blk: {
    var bytes: [words.len * 4]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    break :blk bytes;
};
const steps = 11;
// Eleven BIOS fetches, three two-word refills, three I/O beats, one
// IWRAM flag read, its load completion and HALT entry.
const cycles = 23;

pub noinline fn retry(cpu: *Cpu, bus: *Bus, limit: usize, budget: u64) Cpu.InstructionRun {
    if (limit < steps or budget < cycles or cpu.instruction_address != resume_pc or !cpu.inArmState() or
        bus.power_mode != .running or bus.hasEnabledInterrupt() or bus.rtc != null or
        bus.dma_active or bus.immediate_dma_at != null or bus.observed_read != null) return .{};
    const queue = cpu.pipeline orelse return .{};
    const image = bus.bios orelse return .{};
    if (queue[0] != words[1] or queue[1] != words[2] or
        !std.mem.eql(u8, image[halt..][0..encoded.len], &encoded) or
        cpu.readRegister(12) != Bus.dispcnt_address or cpu.readRegister(3) != 0) return .{};
    const flags = std.mem.readInt(u16, bus.iwram[0x7ff8..][0..2], .little);
    if (flags & cpu.readRegister(1) != 0) return .{};

    cpu.registers[0] = 0;
    cpu.registers[2] = flags;
    var status = cpu.readFlags();
    status.zero = true;
    status.negative = false;
    cpu.writeFlags(status);
    cpu.internal_cycles += 1;
    bus.ime_enabled = cpu.registers[4] & 1 != 0;
    bus.power_mode = .halt;
    bus.finishRamCodeRun(cycles - 1, 1, words[2]);
    bus.bios_fetch_word = words[2];
    bus.iwram_data_cycles += 1;
    bus.noteIwramAccess(u16, Bus.iwram_base + 0x7ff8, flags);
    return .{ .steps = steps, .cycles = cycles };
}

test "IntrWait retries match timed execution and leave a matching wake to the BIOS" {
    const Machine = @import("machine.zig");
    var machine: Machine = undefined;
    machine.initCartridgeWithBios(&.{}, @embedFile("emibios"));
    const bus = &machine.bus;
    machine.cpu.cpsr = 0xb000_0013;
    machine.cpu.instruction_address = resume_pc;
    machine.cpu.registers[1] = 1;
    machine.cpu.registers[4] = 1;
    machine.cpu.registers[12] = Bus.dispcnt_address;
    machine.cpu.refillArmPipeline(bus);
    bus.writeData(u16, Bus.iwram_base + 0x7ff8, 2);
    var reference = machine;
    for (0..steps) |_| try reference.stepTimed();

    try std.testing.expectEqual(0, retry(&machine.cpu, bus, steps, cycles - 1).steps);
    bus.iwram[0x7ff8] = 1;
    try std.testing.expectEqual(0, retry(&machine.cpu, bus, steps, cycles).steps);
    bus.iwram[0x7ff8] = 2;
    const batch = retry(&machine.cpu, bus, steps, cycles);
    try std.testing.expectEqual(steps, batch.steps);
    try std.testing.expectEqual(reference.elapsed_cycles - machine.elapsed_cycles, batch.cycles);
    bus.advanceWithinDisplayInterval(batch.cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
}
